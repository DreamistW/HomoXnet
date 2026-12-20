import nativeModule, { TailnetStatus as NativeTailnetStatus } from 'libentry.so';

export interface TailnetStatus {
  started: boolean;
  running: boolean;
  needsLogin: boolean;
  ips: string;
  routes: string;
  exitNodeStatus: string;
  authUrl: string;
  error: string;
  profile: string;
}

class TailscaleNativeBridge {
  private statusRead: Promise<TailnetStatus> | undefined = undefined;
  private productRead: Promise<string> | undefined = undefined;
  private dnsRead: Promise<string> | undefined = undefined;

  private invalidateReads(): void {
    this.statusRead = undefined;
    this.productRead = undefined;
    this.dnsRead = undefined;
  }
  probeLibTailscale(): number { return nativeModule.probeLibTailscale(); }
  tailnetClientIdentity(): string { return nativeModule.tailnetClientIdentity(); }

  tailnetStart(stateDir: string, hostname: string, authKey: string, controlUrl: string,
    ephemeral: boolean, timeoutMs: number, traceId: string = '0', allowInteractiveLogin: boolean = false): Promise<TailnetStatus> {
    this.invalidateReads();
    return nativeModule.tailnetStart(stateDir, hostname, authKey, controlUrl, ephemeral, timeoutMs, traceId, allowInteractiveLogin)
      .then((status: NativeTailnetStatus): TailnetStatus => status);
  }

  tailnetMuxCounters(): string { return nativeModule.tailnetMuxCounters(); }
  // 按账号读取节点快照，避免默认 server 的 peers 混入其他账号。
  tailnetMuxProductStatus(profileId: string): Promise<string> { return nativeModule.tailnetMuxProductStatus(profileId); }
  tailnetMuxBackendStatus(profileId: string): Promise<string> { return nativeModule.tailnetMuxBackendStatus(profileId); }
  tailnetMuxSetExit(profileId: string, address: string): Promise<boolean> {
    return nativeModule.tailnetMuxSetExit(profileId, address);
  }
  // -1 暂停旧设备，正 fd 恢复到新设备；由 Extension 路由事务调用。
  tailnetMuxUpdateTun(fd: number): Promise<boolean> { return nativeModule.tailnetMuxUpdateTun(fd); }
  tailnetMuxRouteCounters(prefix: string): string { return nativeModule.tailnetMuxRouteCounters(prefix); }
  tailnetTunProbe(fd: number): string { return nativeModule.tailnetTunProbe(fd); }

  tailnetMuxAttach(profileId: string, stateDir: string, hostname: string, authKey: string, timeoutMs: number,
    traceId: string = '0'): Promise<TailnetStatus> {
    this.invalidateReads();
    return nativeModule.tailnetMuxAttach(profileId, stateDir, hostname, authKey, timeoutMs, traceId)
      .then((status: NativeTailnetStatus): TailnetStatus => status);
  }

  tailnetMuxDetach(profile: string): Promise<boolean> {
    this.invalidateReads();
    return nativeModule.tailnetMuxDetach(profile);
  }

  tailnetMuxEffective(profile: string, canonical: string): string {
    return nativeModule.tailnetMuxEffective(profile, canonical);
  }

  tailnetMuxEchoListen(profileId: string): string {
    return nativeModule.tailnetMuxEchoListen(profileId);
  }

  tailnetMuxSetRoutes(routes: string, choices: string, exitProfile: string, exitReady: boolean): string {
    return nativeModule.tailnetMuxSetRoutes(routes, choices, exitProfile, exitReady);
  }

  tailnetMuxConflicts(): string {
    return nativeModule.tailnetMuxConflicts();
  }

  tailnetMuxStart(profileId: string, stateDir: string, hostname: string, authKey: string, tunFd: number,
    tunMtu: number, timeoutMs: number, traceId: string = '0'): Promise<TailnetStatus> {
    this.invalidateReads();
    return nativeModule.tailnetMuxStart(profileId, stateDir, hostname, authKey, tunFd, tunMtu, timeoutMs, traceId)
      .then((status: NativeTailnetStatus): TailnetStatus => status);
  }

  tailnetMuxStatus(profileId: string): Promise<TailnetStatus> {
    return nativeModule.tailnetMuxStatus(profileId)
      .then((status: NativeTailnetStatus): TailnetStatus => status);
  }

  tailnetVpnStart(stateDir: string, hostname: string, controlUrl: string, exitNodeAddress: string,
    tunFd: number, tunMtu: number, timeoutMs: number, traceId: string = '0'): Promise<TailnetStatus> {
    this.invalidateReads();
    return nativeModule.tailnetVpnStart(stateDir, hostname, controlUrl, exitNodeAddress, tunFd, tunMtu, timeoutMs, traceId)
      .then((status: NativeTailnetStatus): TailnetStatus => status);
  }

  tailnetStatus(): Promise<TailnetStatus> {
    if (this.statusRead !== undefined) { return this.statusRead; }
    const request: Promise<TailnetStatus> = nativeModule.tailnetStatus();
    this.statusRead = request;
    const release: () => void = (): void => {
      if (this.statusRead === request) { this.statusRead = undefined; }
    };
    void request.then(release, release);
    return request;
  }
  tailnetProductStatus(): Promise<string> {
    if (this.productRead !== undefined) { return this.productRead; }
    const request: Promise<string> = nativeModule.tailnetProductStatus();
    this.productRead = request;
    const release: () => void = (): void => {
      if (this.productRead === request) { this.productRead = undefined; }
    };
    void request.then(release, release);
    return request;
  }
  tailnetWatchProductStatus(callback: () => void): void { nativeModule.tailnetWatchProductStatus(callback); }
  tailnetUnwatchProductStatus(): void { nativeModule.tailnetUnwatchProductStatus(); }
  // 多账号页面按 profileId 固定 ping 目标，避免落到默认账号的 server。
  tailnetPing(address: string, profileId: string = ''): Promise<string> {
    return profileId.length > 0 ? nativeModule.tailnetPing(address, profileId) : nativeModule.tailnetPing(address);
  }
  // 独立 Disco 探测：路径与延迟摘要，供节点连接测试弹窗使用。
  tailnetPingPath(address: string, profileId: string = ''): Promise<string> {
    return profileId.length > 0 ? nativeModule.tailnetPingPath(address, profileId)
      : nativeModule.tailnetPingPath(address);
  }
  tailnetSetPhysicalInterface(interfaceName: string): void {
    nativeModule.tailnetSetPhysicalInterface(interfaceName);
  }
  tailnetDnsDiagnostics(): Promise<string> {
    if (this.dnsRead !== undefined) { return this.dnsRead; }
    const request: Promise<string> = nativeModule.tailnetDnsDiagnostics();
    this.dnsRead = request;
    const release: () => void = (): void => {
      if (this.dnsRead === request) { this.dnsRead = undefined; }
    };
    void request.then(release, release);
    return request;
  }
  tailnetQueryDnsDiagnostics(name: string): Promise<string> {
    return nativeModule.tailnetQueryDnsDiagnostics(name);
  }
  // debug 专项调用真实 resolver，不修改持久 DNS 偏好。
  tailnetRunDnsFixture(server: string, zone: string): Promise<string> {
    return nativeModule.tailnetRunDnsFixture(server, zone);
  }
  tailnetStop(): Promise<boolean> {
    this.invalidateReads();
    return nativeModule.tailnetStop();
  }
  tailnetLogout(): Promise<boolean> {
    this.invalidateReads();
    return nativeModule.tailnetLogout();
  }
  probeFd(fd: number): number { return nativeModule.probeFd(fd); }
}

export default new TailscaleNativeBridge();
