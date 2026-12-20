// G4 DNS 分流：域名后缀规则、最长后缀匹配、metric/创建顺序决胜、
// 默认隧道 DNS 与系统 DNS 兜底、按会话代次隔离的缓存。
// 该模块不依赖平台 API，主机测试直接执行同一份实现。

export const DNS_SOURCE_SYSTEM: string = 'system';
export const DNS_SOURCE_TUNNEL: string = 'tunnel';

// 单条隧道允许配置的域名后缀规则上限，防止配置膨胀掩盖错误。
export const DNS_MAX_RULES_PER_TUNNEL: number = 32;
export const DNS_MAX_DOMAIN_LENGTH: number = 253;
export const DNS_CACHE_MAX_ENTRIES: number = 512;
export const DNS_CACHE_MAX_TTL_MS: number = 24 * 60 * 60 * 1000;

export class DnsRuleError extends Error {
  constructor(message: string) {
    super(message);
  }
}

// 隧道的 DNS 归属：服务器列表 + 域名后缀规则。
export class TunnelDnsConfig {
  tunnelId: string = '';
  metric: number = 100;
  createdOrder: number = 0;
  servers: string[] = [];
  // 已归一化的域名后缀（小写、无前导点）。
  domains: string[] = [];
}

export class DnsRouteDecision {
  // system 或 tunnel
  source: string = DNS_SOURCE_SYSTEM;
  tunnelId: string = '';
  servers: string[] = [];
  // 命中的后缀；系统 DNS 时为空。
  matchedSuffix: string = '';
  // 命中原因：suffix / default-tunnel / system
  reason: string = '';
}

// 缓存条目绑定会话代次，换网络或重连后旧条目不可复用。
export class DnsCacheEntry {
  key: string = '';
  generation: number = 0;
  expiresAt: number = 0;
  addresses: string[] = [];
  rcode: string = 'NOERROR';
}

// 严格校验并归一化域名后缀：小写、去除首尾点、拒绝通配与非法标签。
export function normalizeDnsSuffix(value: string): string {
  let domain: string = value.trim().toLowerCase();
  if (domain.startsWith('.')) {
    domain = domain.substring(1);
  }
  if (domain.endsWith('.')) {
    domain = domain.substring(0, domain.length - 1);
  }
  if (domain.length === 0 || domain.length > DNS_MAX_DOMAIN_LENGTH) {
    throw new DnsRuleError('域名后缀长度无效');
  }
  if (domain.includes('*') || domain.includes('/') || domain.includes(' ') ||
      domain.includes('\t') || domain.includes(':')) {
    throw new DnsRuleError('域名后缀包含不支持的字符');
  }
  const labels: string[] = domain.split('.');
  if (labels.length < 2) {
    throw new DnsRuleError('域名后缀至少需要两个标签');
  }
  for (let index: number = 0; index < labels.length; index++) {
    const label: string = labels[index];
    if (label.length === 0 || label.length > 63) {
      throw new DnsRuleError('域名标签长度无效');
    }
    if (!/^[a-z0-9_-]+$/.test(label)) {
      throw new DnsRuleError('域名标签包含不支持的字符');
    }
    if (label.startsWith('-') || label.endsWith('-')) {
      throw new DnsRuleError('域名标签不能以连字符开头或结尾');
    }
  }
  return domain;
}

// 逗号/换行分隔的规则列表；去重并保持声明顺序。
export function parseDnsSuffixList(value: string): string[] {
  const result: string[] = [];
  const parts: string[] = value.split(/[,\r\n]/);
  for (let index: number = 0; index < parts.length; index++) {
    const raw: string = parts[index].trim();
    if (raw.length === 0) {
      continue;
    }
    const suffix: string = normalizeDnsSuffix(raw);
    if (!result.includes(suffix)) {
      result.push(suffix);
    }
  }
  if (result.length > DNS_MAX_RULES_PER_TUNNEL) {
    throw new DnsRuleError('单条隧道的域名规则过多');
  }
  return result;
}

// 按 DNS 标签边界匹配：example.com 命中 www.example.com 与 example.com，
// 但不命中 badexample.com。
export function domainMatchesSuffix(name: string, suffix: string): boolean {
  const target: string = name.toLowerCase();
  if (target === suffix) {
    return true;
  }
  if (!target.endsWith(suffix)) {
    return false;
  }
  // 边界必须是 '.'，否则是标签部分匹配。
  return target.charAt(target.length - suffix.length - 1) === '.';
}

// 归一化查询名：小写、去掉末尾根点、拒绝空标签与非法字符。
export function normalizeDnsName(name: string): string {
  let value: string = name.trim().toLowerCase();
  if (value.endsWith('.')) {
    value = value.substring(0, value.length - 1);
  }
  if (value.length === 0 || value.length > DNS_MAX_DOMAIN_LENGTH) {
    throw new DnsRuleError('查询名长度无效');
  }
  const labels: string[] = value.split('.');
  for (let index: number = 0; index < labels.length; index++) {
    if (labels[index].length === 0 || labels[index].length > 63) {
      throw new DnsRuleError('查询名标签长度无效');
    }
  }
  return value;
}

export class DnsRouter {
  private tunnels: TunnelDnsConfig[] = [];
  private sessionGeneration: number = 0;
  private cache: Map<string, DnsCacheEntry> = new Map();
  private cacheSweep: number = 0;

  // 冻结本轮已选集合；未选中的隧道不参与 DNS 归属。
  attach(tunnels: TunnelDnsConfig[], sessionGeneration: number): void {
    this.tunnels = [];
    const seen: Set<string> = new Set<string>();
    for (let index: number = 0; index < tunnels.length; index++) {
      const tunnel: TunnelDnsConfig = tunnels[index];
      if (tunnel.tunnelId.length === 0 || seen.has(tunnel.tunnelId)) {
        throw new DnsRuleError('DNS 隧道 ID 重复或为空');
      }
      seen.add(tunnel.tunnelId);
      this.tunnels.push(tunnel);
    }
    this.sessionGeneration = sessionGeneration;
    // 换会话代次必须清空缓存，避免旧出口的结果被复用。
    this.cache.clear();
    this.cacheSweep = 0;
  }

  session(): number {
    return this.sessionGeneration;
  }

  // 默认 DNS 隧道必须属于已选集合；否则明确拒绝，不能静默降级为系统 DNS。
  resolve(name: string, defaultDnsTunnelId: string): DnsRouteDecision {
    const query: string = normalizeDnsName(name);
    const decision: DnsRouteDecision = new DnsRouteDecision();
    let winner: TunnelDnsConfig | undefined = undefined;
    let winnerSuffix: string = '';
    for (let index: number = 0; index < this.tunnels.length; index++) {
      const tunnel: TunnelDnsConfig = this.tunnels[index];
      for (let rule: number = 0; rule < tunnel.domains.length; rule++) {
        const suffix: string = tunnel.domains[rule];
        if (!domainMatchesSuffix(query, suffix)) {
          continue;
        }
        if (winner === undefined || this.prefer(tunnel, suffix, winner, winnerSuffix)) {
          winner = tunnel;
          winnerSuffix = suffix;
        }
      }
    }
    if (winner !== undefined) {
      decision.source = DNS_SOURCE_TUNNEL;
      decision.tunnelId = winner.tunnelId;
      decision.servers = winner.servers.slice();
      decision.matchedSuffix = winnerSuffix;
      decision.reason = 'suffix';
      return decision;
    }
    if (defaultDnsTunnelId.length > 0) {
      const chosen: TunnelDnsConfig | undefined = this.byId(defaultDnsTunnelId);
      if (chosen === undefined) {
        throw new DnsRuleError('默认 DNS 隧道不在本次已选集合内');
      }
      decision.source = DNS_SOURCE_TUNNEL;
      decision.tunnelId = chosen.tunnelId;
      decision.servers = chosen.servers.slice();
      decision.reason = 'default-tunnel';
      return decision;
    }
    decision.source = DNS_SOURCE_SYSTEM;
    decision.reason = 'system';
    return decision;
  }

  // 最长后缀优先；同后缀按 metric 较小、创建顺序较早决胜。
  private prefer(candidate: TunnelDnsConfig, candidateSuffix: string,
    current: TunnelDnsConfig, currentSuffix: string): boolean {
    if (candidateSuffix.length !== currentSuffix.length) {
      return candidateSuffix.length > currentSuffix.length;
    }
    if (candidate.metric !== current.metric) {
      return candidate.metric < current.metric;
    }
    return candidate.createdOrder < current.createdOrder;
  }

  private byId(id: string): TunnelDnsConfig | undefined {
    for (let index: number = 0; index < this.tunnels.length; index++) {
      if (this.tunnels[index].tunnelId === id) {
        return this.tunnels[index];
      }
    }
    return undefined;
  }

  // 缓存键同时绑定查询类型、出口隧道与会话代次。
  private cacheKey(name: string, type: number, decision: DnsRouteDecision): string {
    const egress: string = decision.source === DNS_SOURCE_TUNNEL ? decision.tunnelId : DNS_SOURCE_SYSTEM;
    return `${this.sessionGeneration}|${egress}|${type}|${name}`;
  }

  // 命中只返回未过期且代次一致的条目；过期条目顺手清除。
  lookup(name: string, type: number, decision: DnsRouteDecision, now: number): DnsCacheEntry | undefined {
    const key: string = this.cacheKey(name, type, decision);
    const entry: DnsCacheEntry | undefined = this.cache.get(key);
    if (entry === undefined) {
      return undefined;
    }
    if (entry.generation !== this.sessionGeneration || entry.expiresAt <= now) {
      this.cache.delete(key);
      return undefined;
    }
    return entry;
  }

  // TTL 被截断到 [1s, 24h]，0 或负值视为不可缓存。
  store(name: string, type: number, decision: DnsRouteDecision, ttlSeconds: number,
    addresses: string[], rcode: string, now: number): void {
    if (!Number.isFinite(ttlSeconds) || ttlSeconds <= 0) {
      return;
    }
    const bounded: number = Math.min(ttlSeconds * 1000, DNS_CACHE_MAX_TTL_MS);
    if (this.cache.size >= DNS_CACHE_MAX_ENTRIES) {
      this.sweep(now);
      if (this.cache.size >= DNS_CACHE_MAX_ENTRIES) {
        // 仍然满则丢弃最早插入的一条，保证有界。
        const oldest: string | undefined = this.cache.keys().next().value;
        if (oldest !== undefined) {
          this.cache.delete(oldest);
        }
      }
    }
    const entry: DnsCacheEntry = new DnsCacheEntry();
    entry.key = this.cacheKey(name, type, decision);
    entry.generation = this.sessionGeneration;
    entry.expiresAt = now + bounded;
    entry.addresses = addresses.slice();
    entry.rcode = rcode;
    this.cache.set(entry.key, entry);
  }

  // 周期性清理过期条目，避免长会话内存无界增长。
  sweep(now: number): number {
    let removed: number = 0;
    const keys: string[] = Array.from(this.cache.keys());
    for (let index: number = 0; index < keys.length; index++) {
      const entry: DnsCacheEntry | undefined = this.cache.get(keys[index]);
      if (entry === undefined || entry.expiresAt <= now || entry.generation !== this.sessionGeneration) {
        this.cache.delete(keys[index]);
        removed++;
      }
    }
    this.cacheSweep++;
    return removed;
  }

  size(): number {
    return this.cache.size;
  }

  sweepCount(): number {
    return this.cacheSweep;
  }
}
