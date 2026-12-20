import { AppErrorReporter } from '../../services/AppErrorReporter';
import { Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeBridge from '../../native/WireGuardNativeBridge';
import { VpnRuntimeService } from '../../network/VpnRuntimeService';
import { isWireGuardIPv4, isWireGuardIPv6, WireGuardConfig } from '../../wireguard/WireGuardConfig';
import { WireGuardNativeStatusError } from '../../wireguard/WireGuardNativeStatusError';
import { runLegacyMigration } from '../../wireguard/WireGuardConfigMigration';
import { WireGuardRepository, WIREGUARD_DATABASE_NAME, WireGuardSelection, WireGuardTunnel } from '../../wireguard/WireGuardRepository';
import { DnsRouter, parseDnsSuffixList, TunnelDnsConfig } from '../../wireguard/WireGuardDnsRouter';
import { WG_STATE_CONFIG_ERROR, WG_STATE_READY, WireGuardTunnelSupervisor } from '../../wireguard/WireGuardTunnelSupervisor';

const DOMAIN = 0x0000;
const TAG = 'WireGuardVpn';
const RESULT_FILE = 'vpn-recovery-result.txt';
const HANDSHAKE_TIMEOUT_MS = 15000;
const HANDSHAKE_POLL_MS = 250;
const DEFAULT_MTU = 1420;
const MIN_MTU = 576;
const MIN_IPV6_MTU = 1280;

interface WireGuardCidr {
  address: string;
  prefixLength: number;
  family: number;
}

// 与 Go 会话 ABI 的白名单输入一致，不序列化产品其他字段。
interface SessionTunnelInput {
  id: string;
  address: string;
  privateKey: string;
  peerPublicKey: string;
  presharedKey: string;
  endpoint: string;
  allowedIps: string;
  metric: number;
  createdOrder: number;
  keepalive: number;
  adaptSources: boolean;
  // G4：该隧道承担解析的域名后缀（逗号分隔），供核心 DNS 转发器使用。
  dnsDomains: string;
}

// 启动进度只携带首页隧道行所需的脱敏字段。
interface SessionTunnelProgress {
  id: string;
  phase: string;
  lastHandshakeAt: number;
  lastError: string;
}

interface SessionStartupProgress {
  tunnels: SessionTunnelProgress[];
}

// 产品多隧道会话：一个系统 TUN 承载 G1 选中集合，由 Go 会话管理器按冻结路由分发。
export class WireGuardVpnEngine {
  private context: vpnExtension.VpnExtensionContext;
  private runtime: VpnRuntimeService;
  private resultFile: string = RESULT_FILE;
  private stopped: boolean = false;
  private supervisor: WireGuardTunnelSupervisor = new WireGuardTunnelSupervisor();
  private statusTimer: number = -1;

  constructor(context: vpnExtension.VpnExtensionContext, runtime: VpnRuntimeService) {
    this.context = context;
    this.runtime = runtime;
  }

  async start(want: Want): Promise<void> {
    this.resultFile = this.getParameter(want, 'resultFile', RESULT_FILE);
    this.runtime.beginCardStatus(this.context.filesDir, this.resultFile);
    const tunnels: WireGuardTunnel[] = [];
    let inputs: SessionTunnelInput[] = [];
    try {
      await runLegacyMigration(this.context).catch((): void => {
        hilog.error(DOMAIN, TAG, 'WIREGUARD_MIGRATION RETAINED_IN_ENGINE');
      });
      const repository: WireGuardRepository = new WireGuardRepository(this.context, WIREGUARD_DATABASE_NAME);
      const selected: WireGuardTunnel[] = await repository.listSelected();
      if (this.stopped) {
        return;
      }
      if (selected.length === 0) {
        throw new Error('WireGuard secure configuration is missing');
      }
      // 系统 TUN 采用已选隧道有效 MTU 的最小值；含 IPv6 时不得低于 1280。
      let mtu: number = Number(selected[0].config.mtu);
      let usesIPv6: boolean = false;
      for (let index: number = 0; index < selected.length; index++) {
        const config: WireGuardConfig = selected[index].config;
        tunnels.push(selected[index]);
        if (config.address.includes(':')) {
          usesIPv6 = true;
        }
        for (const cidr of config.allowedIps.split(',')) {
          if (cidr.trim().includes(':')) {
            usesIPv6 = true;
          }
        }
        const candidate: number = Number(config.mtu);
        if (Number.isSafeInteger(candidate) && candidate > 0 && candidate < mtu) {
          mtu = candidate;
        }
      }
      if (!Number.isSafeInteger(mtu) || mtu < MIN_MTU) {
        mtu = DEFAULT_MTU;
      }
      if (usesIPv6 && mtu < MIN_IPV6_MTU) {
        throw new Error('selected tunnels require MTU at least 1280 for IPv6');
      }
      // G4：默认 DNS 隧道必须属于本次已选集合，且域名规则语法合法；
      // 缺失或未勾选时明确阻止连接，不能静默降级为系统 DNS。
      await this.validateDnsPlan(selected, repository);
      // 一个系统 TUN 挂载多份地址时，系统可能用第一条隧道的地址发往其他隧道。
      const adaptSources: boolean = selected.length > 1 || want.parameters?.['wireGuardAdaptSources'] === true;
      inputs = this.sessionInputs(selected, adaptSources);
      const ids: string[] = selected.map((tunnel: WireGuardTunnel): string => tunnel.id);
      this.supervisor.attach(ids, Date.now());
      const vpnConfig: vpnExtension.VpnConfig = this.vpnConfig(selected, mtu);
      await this.runtime.prepare(this.context);
      if (this.stopped) {
        await this.runtime.destroy();
        return;
      }
      await this.runtime.create(vpnConfig);
      if (this.stopped) {
        await this.runtime.destroy();
        return;
      }
      hilog.info(DOMAIN, TAG, 'WIREGUARD_TUN_FD ACQUIRED|fd=%{public}d|tunnels=%{public}d|mtu=%{public}d',
        this.runtime.tunFd, selected.length, mtu);
      const startStatus: string = nativeBridge.wireGuardSessionStart(this.runtime.tunFd, mtu, JSON.stringify(inputs));
      this.assertSessionRunning(startStatus);
      const startupRequest: string = this.getParameter(want, 'wireGuardStartupRequest', '');
      const handshakeStatus: string = await this.waitForHandshake(startupRequest);
      if (this.stopped) {
        return;
      }
      this.startStatusTicker(selected.length);
      // PASS 表示会话已启动，各隧道是否完成握手与错误原因以快照为准。
      const configErrors: number = this.configErrorCount();
      this.writeResult(`PASS|mode=wireguard|${handshakeStatus}|tunnels=${selected.length}` +
        (configErrors > 0 ? `|configError=${configErrors}` : ''));
      hilog.info(DOMAIN, TAG, 'WIREGUARD_CONNECTION PASS|%{public}s|configError=%{public}d',
        handshakeStatus, configErrors);
    } catch (error) {
      if (this.stopped) {
        return;
      }
      // native 状态错误的堆栈只有一帧 throw 站；detail 直接用可读 message + 原始状态。
      let detail: string = error instanceof WireGuardNativeStatusError ?
        AppErrorReporter.safeDetail(`${error.message}\n${error.nativeStatus}`) : AppErrorReporter.safeDetail(error);
      if (!this.stop()) {
        detail = `${detail}; WireGuard engine closed the original TUN fd`;
      }
      await this.runtime.destroy().catch(() => {
      });
      this.writeResult(`FAIL|mode=wireguard|detail=${detail}`);
      hilog.error(DOMAIN, TAG, 'WIREGUARD_CONNECTION FAIL|detail=%{public}s', detail);
    } finally {
      for (const tunnel of tunnels) {
        tunnel.clearSecrets();
      }
      // 临时密钥缓冲离开 ArkTS 前清零。
      for (let index: number = 0; index < inputs.length; index++) {
        inputs[index].privateKey = '';
        inputs[index].presharedKey = '';
      }
      inputs = [];
    }
  }

  // 校验 native 会话启动状态；失败时抛出带可读原因的结构化错误，不再裸抛原始 JSON。
  private assertSessionRunning(startStatus: string): void {
    if (startStatus.includes('"running":true')) { return; }
    let code: number = -1;
    let codeName: string = '';
    let coreError: string = '';
    try {
      const parsed: object = JSON.parse(startStatus) as object;
      const fields = parsed as Record<string, Object>;
      if (typeof fields['code'] === 'number') { code = fields['code'] as number; }
      if (typeof fields['codeName'] === 'string') { codeName = fields['codeName'] as string; }
      if (typeof fields['error'] === 'string') { coreError = fields['error'] as string; }
    } catch (_) {
      // 非 JSON 返回按原样上报，保留旧行为。
      throw new Error(startStatus);
    }
    const header: string = codeName.length > 0 ? `（${codeName}）` : `（code=${code}）`;
    const reason: string = this.sessionStartReason(code, coreError);
    throw new WireGuardNativeStatusError(`native 会话启动失败${header}：${reason}`, startStatus);
  }

  // 核心白名单错误原因映射为可读摘要（对齐官方客户端 ErrorMessages 的做法）；
  // 未登记原因原样透出分类码，供开发者对照核心源码定位。
  private sessionStartReason(code: number, coreError: string): string {
    if (code === 16) { return '核心会话已在运行，请先断开连接后重试'; }
    if (coreError.length > 0) {
      const mapped: Record<string, string> = {
        'invalid tunnel count': '隧道数量超出核心限制',
        'invalid session input': '隧道配置格式非法',
        'invalid tunnel id': '隧道 ID 非法',
        'duplicate tunnel id': '隧道 ID 重复',
        'invalid tunnel address': '隧道地址非法',
        'invalid-session-json': '隧道配置 JSON 语法错误',
        'invalid-session-config': '隧道配置字段未通过核心校验',
        'session input too large': '隧道配置超过核心输入上限',
        'missing session input': '隧道配置缺失',
        'endpoint resolve failed': 'Endpoint 域名解析失败，请检查域名与当前网络 DNS'
      };
      if (typeof mapped[coreError] === 'string') { return mapped[coreError]; }
      return `核心拒绝原因 ${coreError}`;
    }
    return code === 22 ? '隧道配置未通过核心校验，或会话启动阶段失败' : '核心会话启动被拒绝';
  }

  // G4 DNS 归属预检：默认隧道属于已选集合、域名规则语法合法且不与 DNS 脱节。
  private async validateDnsPlan(selected: WireGuardTunnel[], repository: WireGuardRepository): Promise<void> {
    const selection: WireGuardSelection = await repository.selection();
    const selectedIds: string[] = selected.map((tunnel: WireGuardTunnel): string => tunnel.id);
    if (selection.defaultDnsTunnelId.length > 0 && !selectedIds.includes(selection.defaultDnsTunnelId)) {
      throw new Error('default DNS tunnel must be one of the selected tunnels');
    }
    const router: DnsRouter = new DnsRouter();
    const plan: TunnelDnsConfig[] = [];
    for (let index: number = 0; index < selected.length; index++) {
      const config: WireGuardConfig = selected[index].config;
      const entry: TunnelDnsConfig = new TunnelDnsConfig();
      entry.tunnelId = selected[index].id;
      entry.metric = selected[index].metric;
      entry.createdOrder = selected[index].createdOrder;
      entry.servers = config.dns.split(',')
        .map((item: string): string => item.trim())
        .filter((item: string): boolean => item.length > 0);
      try {
        entry.domains = parseDnsSuffixList(config.dnsDomains);
      } catch (_) {
        throw new Error('WireGuard DNS domain rule is invalid');
      }
      if (entry.domains.length > 0 && entry.servers.length === 0) {
        throw new Error('DNS domain rules require a DNS server on the same tunnel');
      }
      plan.push(entry);
    }
    // attach 会校验 ID 唯一性；这里顺带冻结本轮 DNS 决策依据。
    router.attach(plan, 1);
    hilog.info(DOMAIN, TAG, 'WIREGUARD_DNS_PLAN tunnels=%{public}d|default=%{public}s',
      plan.length, selection.defaultDnsTunnelId.length > 0 ? 'tunnel' : 'system');
  }

  // 只序列化 Go 白名单字段；metric 与创建顺序决定同一目标网段的唯一赢家。
  private sessionInputs(tunnels: WireGuardTunnel[], adaptSources: boolean): SessionTunnelInput[] {
    const inputs: SessionTunnelInput[] = [];
    for (let index: number = 0; index < tunnels.length; index++) {
      const tunnel: WireGuardTunnel = tunnels[index];
      inputs.push({
        id: tunnel.id,
        address: tunnel.config.address,
        privateKey: tunnel.config.privateKey,
        peerPublicKey: tunnel.config.peerPublicKey,
        presharedKey: tunnel.config.presharedKey,
        endpoint: tunnel.config.endpoint,
        allowedIps: tunnel.config.allowedIps,
        metric: tunnel.metric,
        createdOrder: tunnel.createdOrder,
        keepalive: Number(tunnel.config.persistentKeepalive),
        adaptSources: adaptSources,
        dnsDomains: tunnel.config.dnsDomains
      });
    }
    return inputs;
  }

  // 会话可见时每秒输出脱敏快照；握手时间只取核心上报，不用轮询时间伪造。
  // 会话持续可用期间同步重写结果文件，UI 侧据此回填各隧道最新握手时间。
  private startStatusTicker(tunnelCount: number): void {
    this.stopStatusTicker();
    this.statusTimer = setInterval((): void => {
      if (this.stopped) {
        return;
      }
      const status: string = nativeBridge.wireGuardSessionStatus();
      this.applySessionStatus(status);
      if (status.includes('"running":true') && !status.includes('"failed":true')) {
        const configErrors: number = this.configErrorCount();
        this.writeResult(`PASS|mode=wireguard|${status}|tunnels=${tunnelCount}` +
          (configErrors > 0 ? `|configError=${configErrors}` : ''));
      }
      hilog.info(DOMAIN, TAG, 'WIREGUARD_CONNECTION STATUS|%{public}s', status);
    }, 1000);
  }

  private stopStatusTicker(): void {
    if (this.statusTimer >= 0) {
      clearInterval(this.statusTimer);
      this.statusTimer = -1;
    }
  }

  stop(): boolean {
    this.stopped = true;
    this.stopStatusTicker();
    this.supervisor.stopAll();
    nativeBridge.wireGuardSessionStop();
    if (this.runtime.tunFd < 0) {
      return true;
    }
    const probe: number = nativeBridge.probeFd(this.runtime.tunFd);
    if (probe < 0) {
      hilog.error(DOMAIN, TAG, 'WIREGUARD_TUN_FD OWNERSHIP_FAIL|fd=%{public}d', this.runtime.tunFd);
      return false;
    }
    hilog.info(DOMAIN, TAG, 'WIREGUARD_TUN_FD OWNERSHIP_PASS|fd=%{public}d|probe=%{public}d',
      this.runtime.tunFd, probe);
    return true;
  }

  private getParameter(want: Want, name: string, fallback: string): string {
    if (want.parameters === undefined) {
      return fallback;
    }
    const value: Object | undefined = want.parameters[name];
    return typeof value === 'string' ? value : fallback;
  }

  // 多隧道共用单 TUN：地址与路由是已选隧道的并集，重复目标只保留一次。
  private vpnConfig(tunnels: WireGuardTunnel[], mtu: number): vpnExtension.VpnConfig {
    const addresses: vpnExtension.LinkAddress[] = [];
    const routes: vpnExtension.RouteInfo[] = [];
    const seenRoutes: Set<string> = new Set<string>();
    const dnsAddresses: string[] = [];
    let acceptsIPv4: boolean = false;
    let acceptsIPv6: boolean = false;
    for (let index: number = 0; index < tunnels.length; index++) {
      const config: WireGuardConfig = tunnels[index].config;
      const link: WireGuardCidr = this.ipCidr(config.address, false);
      addresses.push({
        address: { address: link.address, family: link.family },
        prefixLength: link.prefixLength
      });
      acceptsIPv4 = acceptsIPv4 || link.family === 1;
      acceptsIPv6 = acceptsIPv6 || link.family === 2;
      for (const allowed of this.normalizeCsv(config.allowedIps).split(',')) {
        if (allowed.length === 0) {
          continue;
        }
        const route: WireGuardCidr = this.ipCidr(allowed, true);
        const key: string = `${route.address}/${route.prefixLength}`;
        if (seenRoutes.has(key)) {
          continue;
        }
        seenRoutes.add(key);
        routes.push({
          interface: 'vpn-tun',
          destination: { address: { address: route.address, family: route.family },
            prefixLength: route.prefixLength },
          gateway: { address: '', family: route.family },
          hasGateway: false,
          isDefaultRoute: route.prefixLength === 0,
          isExcludedRoute: false
        });
        acceptsIPv4 = acceptsIPv4 || route.family === 1;
        acceptsIPv6 = acceptsIPv6 || route.family === 2;
      }
      for (const dns of this.normalizeCsv(config.dns).split(',')) {
        if (dns.length === 0) {
          continue;
        }
        if (!isWireGuardIPv4(dns) && !isWireGuardIPv6(dns)) {
          throw new Error('WireGuard DNS must contain IP addresses');
        }
        if (!dnsAddresses.includes(dns)) {
          dnsAddresses.push(dns);
        }
      }
    }
    return {
      addresses: addresses,
      routes: routes,
      mtu: mtu,
      dnsAddresses: dnsAddresses,
      isIPv4Accepted: acceptsIPv4,
      isIPv6Accepted: acceptsIPv6,
      isBlocking: false
    };
  }

  private normalizeCsv(value: string): string {
    const normalized: string[] = [];
    const values: string[] = value.split(',');
    for (let index: number = 0; index < values.length; index++) {
      const item: string = values[index].trim();
      if (item.length > 0 && !normalized.includes(item)) {
        normalized.push(item);
      }
    }
    normalized.sort();
    return normalized.join(',');
  }

  private ipCidr(value: string, allowDefault: boolean): WireGuardCidr {
    const cidr: string = value.trim();
    const separator: number = cidr.lastIndexOf('/');
    if (separator <= 0 || separator + 1 >= cidr.length) {
      throw new Error('WireGuard CIDR is invalid');
    }
    const address: string = cidr.substring(0, separator);
    const prefixLength: number = Number.parseInt(cidr.substring(separator + 1));
    const family: number = isWireGuardIPv4(address) ? 1 : (isWireGuardIPv6(address) ? 2 : 0);
    const maxPrefix: number = family === 1 ? 32 : (family === 2 ? 128 : -1);
    if (maxPrefix < 0 || prefixLength < 0 || prefixLength > maxPrefix ||
        (!allowDefault && prefixLength === 0)) {
      throw new Error('WireGuard CIDR is invalid');
    }
    return { address: address, prefixLength: prefixLength, family: family };
  }

  // 等待启动握手窗口收敛。单隧道超时后保留仍健康的会话，由核心上报
  // start-timeout 并继续处理迟到的握手；多隧道仍要求至少一条就绪。
  private async waitForHandshake(startupRequest: string): Promise<string> {
    const startedAt: number = Date.now();
    let previousProgress: string = '';
    while (!this.stopped) {
      const lastStatus: string = nativeBridge.wireGuardSessionStatus();
      if (!lastStatus.includes('"running":true') || lastStatus.includes('"failed":true')) {
        throw new Error('WireGuard session stopped before handshake');
      }
      const progress: SessionStartupProgress = this.applySessionStatus(lastStatus);
      if (this.supervisorSettledReady()) {
        return lastStatus;
      }
      if (this.settledWithoutReady()) {
        throw new Error('WireGuard tunnel configuration failed');
      }
      // 到期时再取一次核心快照，使首个结果包含超时状态或刚完成的握手。
      if (Date.now() - startedAt >= HANDSHAKE_TIMEOUT_MS) {
        if (this.supervisor.ids().length === 1 || this.readyTunnelCount() > 0) {
          return lastStatus;
        }
        throw new Error('WireGuard handshake timed out');
      }
      // 只发布变化的隧道快照，避免数据面计数变化反复触发首页更新。
      if (startupRequest.length > 0) {
        const snapshot: string = JSON.stringify(progress);
        if (snapshot !== previousProgress) {
          previousProgress = snapshot;
          this.writeResult(`PROGRESS|mode=wireguard|${snapshot}|tunnels=${progress.tunnels.length}` +
            `|request=${startupRequest}`);
        }
      }
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, HANDSHAKE_POLL_MS);
      });
    }
    return '';
  }

  // 已就绪隧道计数（监督器在会话状态轮询中按握手>0 标记 ready）。
  private readyTunnelCount(): number {
    let ready: number = 0;
    for (const id of this.supervisor.ids()) {
      const runtime = this.supervisor.get(id);
      if (runtime !== undefined && runtime.state === WG_STATE_READY) { ready++; }
    }
    return ready;
  }

  // configError 隧道计数（域名解析失败等确定性配置错误，不自动重试）。
  private configErrorCount(): number {
    let count: number = 0;
    for (const id of this.supervisor.ids()) {
      const runtime = this.supervisor.get(id);
      if (runtime !== undefined && runtime.state === WG_STATE_CONFIG_ERROR) { count++; }
    }
    return count;
  }

  // 部分成功提前通过：configError 是终态不算未就绪；剩余隧道必须全部
  // ready 且至少一条可用。全部就绪的快速路径与既有语义一致。
  private supervisorSettledReady(): boolean {
    let ready: number = 0;
    for (const id of this.supervisor.ids()) {
      const runtime = this.supervisor.get(id);
      if (runtime === undefined || runtime.state === WG_STATE_CONFIG_ERROR) {
        continue;
      }
      if (runtime.state !== WG_STATE_READY) {
        return false;
      }
      ready++;
    }
    return ready > 0;
  }

  // 全部隧道都进入 configError 且没有任何 ready：等待无意义，立即失败，
  // 具体原因由各行错误与核心透传承载。
  private settledWithoutReady(): boolean {
    return this.readyTunnelCount() === 0 &&
      this.configErrorCount() === this.supervisor.ids().length;
  }

  // 同一份核心快照推进监督器，并投影出首页启动进度。
  private applySessionStatus(status: string): SessionStartupProgress {
    const tunnels: Object[] = JSON.parse(status)['tunnels'] as Object[];
    const progress: SessionStartupProgress = { tunnels: [] };
    for (let index: number = 0; index < tunnels.length; index++) {
      const entry: Record<string, Object> = tunnels[index] as Record<string, Object>;
      const id: string = entry['id'] as string;
      const handshakeAt: number = Number(entry['lastHandshakeAt']);
      const phase: Object | undefined = entry['phase'];
      const detail: Object | undefined = entry['lastError'];
      const lastError: string = typeof detail === 'string' ? detail : '';
      if (Number.isSafeInteger(handshakeAt) && handshakeAt > 0) {
        this.supervisor.markReady(id, handshakeAt);
      }
      if (phase === 'configError') {
        this.supervisor.markConfigError(id, lastError.length > 0 ? lastError : 'config-error');
      }
      progress.tunnels.push({
        id: id,
        phase: typeof phase === 'string' ? phase : '',
        lastHandshakeAt: Number.isSafeInteger(handshakeAt) && handshakeAt > 0 ? handshakeAt : 0,
        lastError: lastError
      });
    }
    return progress;
  }

  private writeResult(result: string): void {
    this.runtime.writeResult(this.context, this.resultFile, result, TAG);
  }
}
