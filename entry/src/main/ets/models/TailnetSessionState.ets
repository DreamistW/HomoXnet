import { TailnetPeerState } from './TailscaleState';

// 单个账号的展示快照；凭据由授权流程直接交给 Native，不进入列表状态。
export class TailnetSessionState {
  profileId: string = '';
  accountId: string = '';
  displayName: string = '';
  selected: boolean = false;
  phase: string = 'disconnected';
  error: string = '';
  errorDetail: string = '';
  authenticated: boolean = false;
  authorizationState: string = 'unknown';
  keyExpiresAt: number = 0;
  currentIp: string = '';
  // 本机 Tailnet 地址按族分别投影，供信息弹窗分行展示与复制。
  currentIpv4: string = '';
  currentIpv6: string = '';
  dnsName: string = '';
  // 账号配置的主机名；MagicDNS 名称缺失时作为设备名兜底。
  deviceName: string = '';
  peers: TailnetPeerState[] = [];
  routes: string[] = [];
}

// 冲突选择绑定候选集合；新增或移除候选后必须重新征求用户意见。
export interface TailnetRouteChoice {
  prefix: string;
  candidates: string[];
  owner: string;
}

// 账号增减只操作差集，出口的显式关闭与暂时故障必须保留不同语义。
export class TailnetSelectionDelta {
  start: string[] = [];
  stop: string[] = [];
  requiresExitConfirmation: boolean = false;
}

// 集中管理首页需要的无平台策略，避免全选绕过出口断开确认。
export class TailnetSessionPolicy {
  // 优先显示 Tailnet machine name；旧快照缺少 DNSName 时保留可用的 hostname。
  static deviceDisplayName(dnsName: string, hostname: string): string {
    const qualifiedName: string = dnsName.trim();
    const separator: number = qualifiedName.indexOf('.');
    const machineName: string = separator < 0 ? qualifiedName : qualifiedName.substring(0, separator);
    return machineName || hostname.trim();
  }

  // 网络失败退避以秒为单位递增，最多每分钟一次；授权失败由调用方直接阻断。
  static retryDelay(attempt: number): number {
    return Math.min(60000, 5000 * Math.pow(2, Math.min(Math.max(0, attempt), 4)));
  }

  // 只有仍被选中且授权未失效的账号可以自动重试，错误文案不参与授权判定。
  static canRetry(session: TailnetSessionState, now: number): boolean {
    return session.selected && session.authenticated && session.phase !== 'expired' &&
      session.phase !== 'loginRequired' && session.authorizationState !== 'expired' &&
      session.authorizationState !== 'loginRequired' &&
      (session.keyExpiresAt <= 0 || session.keyExpiresAt > now);
  }

  // 出口切换确认前旧快照不代表新出口失败；最多等待十秒，真实离线立即反映。
  static exitUnavailable(owner: TailnetSessionState | undefined, address: string, selectedAt: number,
    confirmedAt: number, status: string, now: number): boolean {
    if (owner === undefined || owner.phase !== 'connected' || !owner.peers.some(
      (peer: TailnetPeerState): boolean => peer.ip === address && peer.online && peer.exitNodeOption)) { return true; }
    if (confirmedAt !== selectedAt) { return now - selectedAt >= 10000; }
    return !TailnetSessionPolicy.exitAvailable(status, address);
  }

  // 所选账号全部终止且没有成功会话时生成短摘要；部分成功保留整体连接。
  static authorizationFailureSummary(sessions: TailnetSessionState[], requireRuntimeTerminal: boolean = true): string {
    const selected: TailnetSessionState[] = sessions.filter((session: TailnetSessionState): boolean => session.selected);
    if (selected.length === 0 || selected.some((session: TailnetSessionState): boolean => {
      if (requireRuntimeTerminal && !['error', 'expired', 'loginRequired'].includes(session.phase)) { return true; }
      if (!requireRuntimeTerminal && session.authorizationState !== 'expired' &&
        session.authorizationState !== 'loginRequired') { return true; }
      return session.phase === 'connected' || session.phase === 'connecting';
    })) { return ''; }
    if (selected.every((session: TailnetSessionState): boolean =>
      session.phase === 'expired' || session.authorizationState === 'expired')) {
      return '所有选中账号的节点密钥均已到期，请重新授权';
    }
    return selected.every((session: TailnetSessionState): boolean =>
      session.phase === 'loginRequired' || session.authorizationState === 'loginRequired') ? '所选账号登录失败' : '所选账号连接失败';
  }

  // 多账号异常详情逐行归属到具体账号；errorDetail 已由运行态脱敏。
  static authorizationFailureDetails(sessions: TailnetSessionState[]): string {
    const selected: TailnetSessionState[] = sessions.filter((session: TailnetSessionState): boolean => session.selected);
    const details: string[] = selected.map((session: TailnetSessionState): string => {
      const accountId: string = session.accountId.length > 0 ? session.accountId : session.profileId;
      const reason: string = session.errorDetail.length > 0 ? session.errorDetail :
        session.phase === 'expired' || session.authorizationState === 'expired' ? '节点密钥已到期' :
          session.phase === 'loginRequired' || session.authorizationState === 'loginRequired' ?
            '需要重新登录，具体失效原因未知' : TailnetSessionPolicy.runtimeFailureReason(session.error);
      return `${accountId}：${reason}`;
    });
    return `所选账号连接失败：\n${details.join('\n')}`;
  }

  static hasPartialSuccess(sessions: TailnetSessionState[], connectionPhase: string): boolean {
    if (connectionPhase !== 'connected') { return false; }
    const selected: TailnetSessionState[] = sessions.filter((session: TailnetSessionState): boolean => session.selected);
    return selected.some((session: TailnetSessionState): boolean => session.phase === 'connected') &&
      selected.some((session: TailnetSessionState): boolean =>
        ['error', 'expired', 'loginRequired'].includes(session.phase));
  }

  static showAuthorizationExpiryDate(session: TailnetSessionState, now: number): boolean {
    const expired: boolean = session.phase === 'expired' || session.authorizationState === 'expired' ||
      (session.keyExpiresAt > 0 && session.keyExpiresAt <= now);
    const expiring: boolean = !expired && session.phase !== 'error' && session.keyExpiresAt > now &&
      session.keyExpiresAt - now < 7 * 24 * 60 * 60 * 1000;
    return expired || expiring;
  }

  // 运行错误只映射到有限的已识别类别，避免把原始 Native 文本直接展示给用户。
  private static runtimeFailureReason(error: string): string {
    if (/tunnel configuration|configuration failed|配置.*(?:错误|失败)|配置校验/i.test(error)) {
      return '隧道配置校验失败';
    }
    if (/refused|ECONNREFUSED|拒绝连接/i.test(error)) { return '服务端拒绝连接'; }
    if (/resolve|no such host|DNS|解析/i.test(error)) { return '无法解析控制服务器地址'; }
    if (/timeout|timed out|超时/i.test(error)) { return '连接超时'; }
    return '连接失败';
  }

  // 根据可核实的密钥到期时间区分到期原因；其他失效状态不猜测凭据类型。
  static authorizationReason(session: TailnetSessionState, now: number): string {
    if (session.phase === 'expired' || session.authorizationState === 'expired' ||
      (session.keyExpiresAt > 0 && session.keyExpiresAt <= now)) {
      return '节点密钥已到期';
    }
    if (session.phase === 'loginRequired' || session.authorizationState === 'loginRequired') {
      return '该设备需要重新登录，无法确认是否因撤销或失效';
    }
    return session.authenticated ? '授权状态未知' : '需要重新授权';
  }

  // 出口地址按完整列表项匹配，不能把相同前缀的另一地址误认为已选节点。
  static exitAvailable(status: string, address: string): boolean {
    if (address.length === 0 || !status.startsWith('online=true|ips=')) { return false; }
    const ips: string = status.substring('online=true|ips='.length).split('|')[0];
    return ips.split(',').some((ip: string): boolean => ip.trim().split('/')[0] === address);
  }
  static selectionDelta(previous: string[], next: string[], exitProfileId: string): TailnetSelectionDelta {
    const delta: TailnetSelectionDelta = new TailnetSelectionDelta();
    delta.start = next.filter((id: string): boolean => !previous.includes(id));
    delta.stop = previous.filter((id: string): boolean => !next.includes(id));
    delta.requiresExitConfirmation = exitProfileId.length > 0 && delta.stop.includes(exitProfileId);
    return delta;
  }

  // 勾选集合里是否存在真正可运行的账号：已连接的在线快照直接算可用；
  // 其余账号要求授权有效、节点密钥未过期且运行快照不是明确失效终态。
  // 只看 authenticated 会把授权到期账号当成可用，导致开关停留在已连接。
  static hasRunnableSelection(sessions: TailnetSessionState[], now: number): boolean {
    return sessions.some((session: TailnetSessionState): boolean => {
      if (!session.selected) { return false; }
      if (session.phase === 'connected') { return true; }
      return session.authenticated && session.authorizationState !== 'expired' &&
        session.authorizationState !== 'loginRequired' &&
        session.phase !== 'expired' && session.phase !== 'loginRequired' &&
        (session.keyExpiresAt <= 0 || session.keyExpiresAt > now);
    });
  }

  // 到期边界优先于黄色预警；缺少有效到期数据时不猜测密钥寿命。
  static warning(session: TailnetSessionState, now: number): string {
    if (session.phase === 'error' || session.phase === 'expired' || session.phase === 'loginRequired' ||
      session.authorizationState === 'expired' || session.authorizationState === 'loginRequired' ||
      (session.keyExpiresAt > 0 && session.keyExpiresAt <= now)) { return 'error'; }
    if (session.authorizationState === 'expiring' ||
      (session.keyExpiresAt > now && session.keyExpiresAt - now < 7 * 24 * 60 * 60 * 1000)) {
      return 'expiring';
    }
    return '';
  }

  // 按精确前缀汇总候选，默认出口不参与子网归属竞争。
  static conflicts(sessions: TailnetSessionState[]): TailnetRouteChoice[] {
    const owners: Map<string, string[]> = new Map<string, string[]>();
    for (const session of sessions) {
      if (!session.selected || session.phase !== 'connected') { continue; }
      for (const prefix of session.routes) {
        if (prefix === '0.0.0.0/0' || prefix === '::/0') { continue; }
        const candidates: string[] = owners.get(prefix) ?? [];
        if (!candidates.includes(session.profileId)) { candidates.push(session.profileId); }
        owners.set(prefix, candidates);
      }
    }
    const result: TailnetRouteChoice[] = [];
    owners.forEach((candidates: string[], prefix: string): void => {
      if (candidates.length > 1) { result.push({ prefix, candidates: candidates.slice().sort(), owner: '' }); }
    });
    return result.sort((a: TailnetRouteChoice, b: TailnetRouteChoice): number => a.prefix.localeCompare(b.prefix));
  }

  // Tailnet 地址是逗号分隔的集合；按冒号区分 IPv6，其余视为 IPv4，忽略无效占位。
  static splitAddresses(ips: string): string[] {
    return ips.split(',').map((value: string): string => value.trim())
      .filter((value: string): boolean => value.length > 0 && value !== 'invalid IP');
  }

  static firstAddress(ips: string, ipv6: boolean): string {
    const values: string[] = TailnetSessionPolicy.splitAddresses(ips);
    for (const value of values) {
      if (value.includes(':') === ipv6) { return value; }
    }
    return '';
  }
}
