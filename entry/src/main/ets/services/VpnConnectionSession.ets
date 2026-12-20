import { common } from '@kit.AbilityKit';
import { TailnetProfileStore } from '../recovery/TailnetProfileStore';
import { AppSessionStore, ConnectionMode } from '../models/AppState';
import { WireGuardState } from '../models/WireGuardState';
import { VPN_RECOVERY_EVENT } from '../recovery/VpnRecoveryMonitor';
import { WIREGUARD_CONFIG_RESTORED_EVENT } from '../wireguard/WireGuardStateSync';
import { TailnetController } from './TailnetController';
import { VpnDesktopActions } from './VpnDesktopActions';
import { VpnModeCoordinator } from './VpnModeCoordinator';
import { WireGuardController } from './WireGuardController';

// EntryAbility 持有运行会话；首页只绑定展示回调，关闭窗口不取消卡片发起的连接。
export class VpnConnectionSession {
  static readonly shared: VpnConnectionSession = new VpnConnectionSession();
  readonly tailnet: TailnetController = new TailnetController();
  readonly wireGuard: WireGuardController = new WireGuardController();
  readonly coordinator: VpnModeCoordinator = new VpnModeCoordinator(this.tailnet, this.wireGuard);
  showTailnetTip?: (message: string) => void;
  showWireGuardTip?: (message: string) => void;
  showWireGuardConfig?: (state: WireGuardState) => void;
  private context?: common.UIAbilityContext;
  private readonly onRecovery = (result: string): void => { this.tailnet.onVpnRecovery(result); };
  private readonly onProfilesChanged = (): void => { this.tailnet.onProfilesChanged(); };
  private readonly onConfigRestored = (): void => { void this.wireGuard.refresh(); };

  attach(context: common.UIAbilityContext): void {
    if (this.context === context) { return; }
    if (this.context !== undefined) { this.detach(this.context); }
    this.context = context;
    const state = AppSessionStore.state;
    this.tailnet.attach(context, state, (message: string): void => { this.showTailnetTip?.(message); });
    this.wireGuard.attach(context, state,
      (current: WireGuardState): void => { this.showWireGuardConfig?.(current); },
      (message: string): void => { this.showWireGuardTip?.(message); });
    this.coordinator.attach(state);
    VpnDesktopActions.connectionAction = (mode: string, enabled: boolean): void => {
      this.coordinator.setConnectionEnabled(mode, enabled);
    };
    VpnDesktopActions.cardStartAction = (mode: string, rejected: () => void, isCurrent: () => boolean): void => {
      if (mode === ConnectionMode.WIREGUARD) {
        this.wireGuard.startFromDesktop(rejected, isCurrent);
      } else {
        this.tailnet.startFromDesktop(rejected, isCurrent);
      }
    };
    context.eventHub.on(VPN_RECOVERY_EVENT, this.onRecovery);
    context.eventHub.on(TailnetProfileStore.PROFILES_CHANGED_EVENT, this.onProfilesChanged);
    context.eventHub.on(WIREGUARD_CONFIG_RESTORED_EVENT, this.onConfigRestored);
  }

  detach(context: common.UIAbilityContext): void {
    if (this.context !== context) { return; }
    this.context = undefined;
    context.eventHub.off(VPN_RECOVERY_EVENT, this.onRecovery);
    context.eventHub.off(TailnetProfileStore.PROFILES_CHANGED_EVENT, this.onProfilesChanged);
    context.eventHub.off(WIREGUARD_CONFIG_RESTORED_EVENT, this.onConfigRestored);
    VpnDesktopActions.detach();
    this.coordinator.detach();
    this.tailnet.detach();
    this.wireGuard.detach();
  }
}
