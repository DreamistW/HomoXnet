import { AppErrorReporter } from '../services/AppErrorReporter';
import { fileIo } from '@kit.CoreFileKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { process } from '@kit.ArkTS';
import { VpnLivenessStore } from './VpnLivenessStore';
import { AppScopeState, applyScope, loadScope } from './VpnAppScope';
import { VpnCardExtensionStatus, VpnCardStatus } from '../vpncard/VpnCardStatus';

const DOMAIN = 0x0000;

export class VpnRuntimeService {
  // Extension 将实际运行的协议随心跳公布给桌面入口。
  mode: string = '';
  private connection: vpnExtension.VpnConnection | undefined;
  private ownedTunFd: number = -1;
  // 同一 Extension 会话的路由重建和回滚沿用连接时的名单。
  private appScope: AppScopeState | undefined;
  private livenessFilesDir: string = '';
  private livenessTimer: number = -1;
  private cardFilesDir: string = '';
  private cardStatus: VpnCardExtensionStatus | undefined;
  private cardStatusDirty: boolean = false;

  // 生产 VPN 请求发布独立于主应用进程的卡片状态；探针及授权空壳不参与。
  beginCardStatus(filesDir: string, resultFile: string): void {
    if (resultFile !== 'homoxnet-vpn-result.txt') { return; }
    const now = Date.now();
    this.cardFilesDir = filesDir;
    this.cardStatus = { mode: this.mode, phase: 'connecting', pid: process.pid, count: 0,
      startedAt: now, updatedAt: now, hasConnected: false };
    this.cardStatusDirty = true;
    this.publishCardStatus();
  }

  failCardStatus(): void { this.updateCardStatus('failed', 0); }

  // 只有 Ability 销毁时结束卡片会话，重建 TUN 不会误发一次断开。
  endCardStatus(): void {
    if (this.cardStatus?.phase === 'failed') { this.publishCardStatus(); }
    else { this.updateCardStatus('disconnected', 0); }
    this.cardStatus = undefined;
  }

  private updateCardStatus(phase: string, count: number): void {
    const status = this.cardStatus;
    if (status === undefined) { return; }
    if (status.phase !== phase || status.count !== count) {
      status.phase = phase;
      status.count = count;
      status.updatedAt = Date.now();
      status.hasConnected = status.hasConnected || phase === 'connected';
      this.cardStatusDirty = true;
    }
    this.publishCardStatus();
  }

  private publishCardStatus(): void {
    if (this.cardStatus === undefined) { return; }
    if (this.cardStatusDirty) {
      this.cardStatusDirty = !VpnCardStatus.saveExtension(this.cardFilesDir, this.cardStatus);
    } else {
      VpnCardStatus.publish(this.cardFilesDir);
    }
  }

  get tunFd(): number {
    return this.ownedTunFd;
  }

  get active(): boolean {
    return this.connection !== undefined;
  }

  async prepare(context: vpnExtension.VpnExtensionContext): Promise<void> {
    if (this.connection !== undefined) {
      throw new Error('VPN runtime is already prepared');
    }
    this.livenessFilesDir = context.filesDir;
    this.stopLiveness();
    const connection: vpnExtension.VpnConnection = vpnExtension.createVpnConnection(context);
    this.connection = connection;
    await connection.protectProcessNet();
  }

  async create(config: vpnExtension.VpnConfig): Promise<number> {
    if (this.connection === undefined) {
      throw new Error('VPN runtime is not prepared');
    }
    if (this.ownedTunFd >= 0) {
      throw new Error('VPN runtime already owns a TUN fd');
    }
    let fd: number = -1;
    try {
      if (this.appScope === undefined) { this.appScope = loadScope(this.livenessFilesDir); }
      // 引擎保留原始配置用于路由差异比较，名单只应用于交给系统的副本。
      const systemConfig: vpnExtension.VpnConfig = {
        addresses: config.addresses, routes: config.routes, dnsAddresses: config.dnsAddresses,
        searchDomains: config.searchDomains, mtu: config.mtu, isIPv4Accepted: config.isIPv4Accepted,
        isIPv6Accepted: config.isIPv6Accepted, isInternal: config.isInternal, isBlocking: config.isBlocking
      };
      applyScope(systemConfig, this.appScope);
      fd = await this.connection.create(systemConfig);
      hilog.info(DOMAIN, 'VpnRuntime', 'scope mode=%{public}d count=%{public}d', this.appScope.mode,
        this.appScope.mode === 0 ? 0 : this.appScope.selected.length);
    } catch (error) {
      const detail: string = AppErrorReporter.safeDetail(error);
      throw new Error(`VPN network create failed: ${detail}`);
    }
    if (fd < 0) {
      throw new Error('VPN connection returned an invalid TUN fd');
    }
    this.ownedTunFd = fd;
    VpnLivenessStore.save(this.livenessFilesDir, true, this.mode);
    this.livenessTimer = setInterval((): void => {
      VpnLivenessStore.save(this.livenessFilesDir, this.ownedTunFd >= 0, this.mode);
      this.publishCardStatus();
    }, 5000);
    return fd;
  }

  stopLiveness(): void {
    if (this.livenessTimer >= 0) {
      clearInterval(this.livenessTimer);
      this.livenessTimer = -1;
    }
    if (this.livenessFilesDir.length > 0) {
      VpnLivenessStore.save(this.livenessFilesDir, false);
    }
  }

  async destroy(): Promise<number> {
    const connection: vpnExtension.VpnConnection | undefined = this.connection;
    const releasedFd: number = this.ownedTunFd;
    this.connection = undefined;
    this.ownedTunFd = -1;
    this.stopLiveness();
    if (connection !== undefined) {
      try {
        await connection.destroy();
      } catch (error) {
        const detail: string = AppErrorReporter.safeDetail(error);
        throw new Error(`VPN network destroy failed: ${detail}`);
      }
    }
    return releasedFd;
  }

  writeResult(context: vpnExtension.VpnExtensionContext, resultFile: string,
    result: string, logTag: string): void {
    const resultPath: string = `${context.filesDir}/${resultFile}`;
    try {
      const file = fileIo.openSync(resultPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, result);
      fileIo.closeSync(file);
    } catch (_) {
      hilog.error(DOMAIN, logTag, 'VPN_RESULT_WRITE_FAILED');
    }
    if (this.cardStatus === undefined) { return; }
    if (result.startsWith('PASS|')) {
      // WireGuard 的快照沿用核心相位；卡片只发布就绪条数，不带任何隧道信息。
      const count = this.mode === 'wireguard' ? result.match(/"phase"\s*:\s*"ready"/g)?.length ?? 0 : 0;
      this.updateCardStatus('connected', count);
    } else if (result.startsWith('FAIL|')) {
      this.failCardStatus();
    }
  }
}
