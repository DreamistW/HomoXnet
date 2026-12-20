import { Want } from '@kit.AbilityKit';
import { VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnRuntimeService } from '../network/VpnRuntimeService';
import { TailscaleVpnEngine } from './tailscale/TailscaleVpnEngine';
import { WireGuardVpnEngine } from './wireguard/WireGuardVpnEngine';
import { VpnSystemErrorGuard } from './VpnSystemErrorGuard';

const DOMAIN = 0x0000;
const TAG = 'HomoXnetVpn';

export default class HomoXnetVpnExtension extends VpnExtensionAbility {
  private runtime: VpnRuntimeService = new VpnRuntimeService();
  private tailscaleEngine: TailscaleVpnEngine | undefined = undefined;
  private wireGuardEngine: WireGuardVpnEngine | undefined = undefined;
  private tunnelMode: string = 'tailscale';
  private systemErrorGuard: VpnSystemErrorGuard = new VpnSystemErrorGuard();

  onCreate(want: Want): void {
    this.systemErrorGuard.install(this.context.filesDir);
    this.tunnelMode = this.getParameter(want, 'tunnelMode', 'tailscale');
    this.runtime.mode = this.tunnelMode;
    // 仅获取系统 VPN 授权，不创建 TUN、不启动协议，也不读取账号状态。
    if (this.tunnelMode === 'authorization-only') { return; }
    hilog.info(DOMAIN, TAG, 'VPN_EXTENSION_CREATED|mode=%{public}s', this.tunnelMode);
    if (this.tunnelMode === 'wireguard') {
      this.wireGuardEngine = new WireGuardVpnEngine(this.context, this.runtime);
      this.wireGuardEngine.start(want).catch((error: Error): void => {
        this.runtime.failCardStatus();
        hilog.error(DOMAIN, TAG, 'VPN_ENGINE_START_FAILED|mode=wireguard|detail=%{public}s', error.message);
      });
      return;
    }
    this.tailscaleEngine = new TailscaleVpnEngine(this.context, this.runtime);
    this.tailscaleEngine.start(want).catch((error: Error): void => {
      this.runtime.failCardStatus();
      hilog.error(DOMAIN, TAG, 'VPN_ENGINE_START_FAILED|mode=tailscale|detail=%{public}s', error.message);
    });
  }

  onDestroy(): void {
    this.systemErrorGuard.uninstall();
    this.runtime.stopLiveness();
    this.runtime.endCardStatus();
    hilog.info(DOMAIN, TAG, 'VPN_EXTENSION_DESTROYED|mode=%{public}s|fd=%{public}d',
      this.tunnelMode, this.runtime.tunFd);
    if (this.tunnelMode === 'wireguard') {
      this.wireGuardEngine?.stop();
      this.wireGuardEngine = undefined;
      this.runtime.destroy().catch(() => {
      });
      return;
    }
    this.tailscaleEngine?.stop();
    this.tailscaleEngine = undefined;
  }

  private getParameter(want: Want, name: string, fallback: string): string {
    if (want.parameters === undefined) {
      return fallback;
    }
    const value: Object | undefined = want.parameters[name];
    return typeof value === 'string' ? value : fallback;
  }
}
