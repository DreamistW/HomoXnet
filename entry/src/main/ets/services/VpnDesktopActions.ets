import { common } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppSessionStore, ConnectionMode } from '../models/AppState';
import { WireGuardTunnelState } from '../models/WireGuardState';
import { TailnetSessionPolicy, TailnetSessionState } from '../models/TailnetSessionState';
import { CARD_START_BUDGET_MS, VpnCardStatus } from '../vpncard/VpnCardStatus';
import { TailnetProfileStore } from '../recovery/TailnetProfileStore';
import { TailnetRecoveryStore } from '../recovery/TailnetRecoveryStore';
import { OperationLog } from './OperationLog';

export const VPN_CARD_CONNECT: string = 'connectVpnFromCard';
export const VPN_CARD_DISCONNECT: string = 'disconnectVpnFromCard';
export const VPN_CARD_SETUP: string = 'showRecentConnectionSetup';
export const VPN_CARD_OPEN_HOME: string = 'openVpnHomeFromCard';

// 系统入口与首页共用连接操作。仅在运行会话未装配时走独立停止流程。
export class VpnDesktopActions {
  static connectionAction: ((mode: string, enabled: boolean) => void) | undefined = undefined;
  static cardStartAction: ((mode: string, rejected: () => void, isCurrent: () => boolean) => void) | undefined = undefined;
  static showMissingChannel: ((reason: string) => void) | undefined = undefined;
  static showHome: (() => void) | undefined = undefined;
  static foreground: boolean = false;
  private static pendingUntil: number = 0;
  private static waitForForeground: boolean = false;
  private static setupNoticeUntil: number = 0;
  private static openHomeUntil: number = 0;
  private static cardGeneration: number = 0;
  private static cardMode: string = '';
  private static cardUntil: number = 0;
  private static cardDispatched: boolean = false;
  private static cardFailedMode: string = '';
  private static onCardStart: (() => void) | undefined = undefined;
  private static stopping: boolean = false;
  private static lastSnapshot: string = '';

  static sync(context: common.UIAbilityContext): void {
    const state = AppSessionStore.state;
    const snapshot = VpnCardStatus.readUi(context.filesDir);
    const live = VpnCardStatus.liveVpn(context.filesDir);
    const pid = live?.pid ?? -1;
    const previousPhase: string = snapshot.phase;
    const previousMode: string = snapshot.mode;
    const attached = VpnDesktopActions.connectionAction !== undefined;
    if (attached) {
      const wireGuardConnected = state.wireGuard.connectionPhase === 'connected';
      const tailnetConnected = state.tailscale.connectionPhase === 'connected';
      const wireGuardBusy = state.wireGuard.connectionPhase === 'connecting' || state.wireGuard.stopInProgress;
      const tailnetBusy = state.tailscale.connectionPhase === 'connecting';
      const tailnetStopping = tailnetBusy && (previousPhase === 'disconnecting' ||
        (previousPhase === 'connected' && !state.tailscale.connectionEnabled));
      snapshot.mode = wireGuardConnected || wireGuardBusy ? ConnectionMode.WIREGUARD :
        tailnetConnected || tailnetBusy ? ConnectionMode.TAILSCALE : state.activeMode;
      snapshot.phase = VpnDesktopActions.stopping || state.wireGuard.stopInProgress || tailnetStopping ? 'disconnecting' :
        (wireGuardConnected || tailnetConnected) && pid > 0 ? 'connected' :
        wireGuardBusy || tailnetBusy || state.connectionBusy || state.protocolSwitchBusy ? 'connecting' : 'disconnected';
      // 新进程尚未恢复时保留已确认的活隧道；真正成功还需控制器状态和进程锁同时成立。
      if (snapshot.phase === 'disconnected' && previousPhase === 'connected' && pid > 0 && snapshot.pid === pid) {
        snapshot.phase = 'connected';
      }
      if (snapshot.phase === 'connected' && (live?.mode === ConnectionMode.TAILSCALE ||
        live?.mode === ConnectionMode.WIREGUARD)) { snapshot.mode = live.mode; }
      if (snapshot.phase === 'connected') { VpnDesktopActions.cardFailedMode = ''; }
      snapshot.hasConnected = snapshot.hasConnected || snapshot.phase === 'connected';
      snapshot.count = snapshot.phase !== 'connected' ? 0 : wireGuardConnected ?
        state.wireGuard.tunnels.filter(tunnel => tunnel.connected).length :
        state.tailscale.sessions.filter(session => session.phase === 'connected').length;
      if (VpnDesktopActions.selectionReady(state.activeMode)) {
        snapshot.setupRequired = VpnDesktopActions.selectionIssue(state.activeMode).length > 0;
      }
      if (VpnDesktopActions.cardMode.length > 0 && snapshot.phase === 'disconnected') {
        snapshot.mode = VpnDesktopActions.cardMode;
        snapshot.phase = 'connecting';
      }
      if (snapshot.phase === 'disconnected') {
        const phase = snapshot.mode === ConnectionMode.WIREGUARD ? state.wireGuard.connectionPhase :
          state.tailscale.connectionPhase;
        if (phase === 'error' || VpnDesktopActions.cardFailedMode === snapshot.mode ||
          (previousMode === snapshot.mode && previousPhase === 'failed' && !snapshot.setupRequired)) {
          snapshot.phase = 'failed';
        }
      }
    } else if (previousPhase === 'disconnecting' && !VpnDesktopActions.stopping) {
      // 独立停止失败时恢复断开按钮；进程已退出则收口为未连接。
      snapshot.phase = pid > 0 ? 'connected' : 'disconnected';
    }
    snapshot.pid = pid;
    if (VpnDesktopActions.stopping) { snapshot.phase = 'disconnecting'; }
    if (snapshot.phase !== previousPhase) { snapshot.phaseSince = Date.now(); }
    const serialized = JSON.stringify(snapshot);
    if (serialized !== VpnDesktopActions.lastSnapshot && VpnCardStatus.saveUi(context.filesDir, serialized)) {
      VpnDesktopActions.lastSnapshot = serialized;
    }
    VpnCardStatus.publish(context.filesDir);
  }

  static isConnected(filesDir: string): boolean {
    return VpnCardStatus.read(filesDir).phase === 'connected' && !VpnDesktopActions.stopping;
  }

  // 只传达打开设置的意图，外部路由不能借此发起 VPN 连接。
  static requestSetupNotice(): void { VpnDesktopActions.setupNoticeUntil = Date.now() + 15000; }

  // 主体点击仅恢复首页；等待冷启动挂载页面后再清空导航栈。
  static requestOpenHome(): void {
    VpnDesktopActions.openHomeUntil = Date.now() + 15000;
    VpnDesktopActions.setupNoticeUntil = 0;
  }

  // call 冷启动时先等待共享运行会话恢复；此入口不依赖首页。
  static requestCardConnect(context: common.UIAbilityContext, onStarting?: () => void): void {
    const state = AppSessionStore.state;
    if (VpnDesktopActions.isConnected(context.filesDir)) { onStarting?.(); return; }
    if (VpnDesktopActions.cardMode.length > 0 || VpnDesktopActions.stopping || state.connectionBusy ||
      state.protocolSwitchBusy || VpnCardStatus.liveVpn(context.filesDir) !== undefined) { return; }
    VpnDesktopActions.cardGeneration++;
    VpnDesktopActions.cardMode = state.activeMode;
    VpnDesktopActions.cardUntil = Date.now() + CARD_START_BUDGET_MS;
    VpnDesktopActions.cardDispatched = false;
    VpnDesktopActions.cardFailedMode = '';
    VpnDesktopActions.onCardStart = onStarting;
    VpnDesktopActions.consumeCardConnect(context);
    VpnDesktopActions.sync(context);
  }

  private static consumeCardConnect(context: common.UIAbilityContext): void {
    const mode = VpnDesktopActions.cardMode;
    if (mode.length === 0) { return; }
    const state = AppSessionStore.state;
    const current = mode === ConnectionMode.WIREGUARD ? state.wireGuard.connectionPhase : state.tailscale.connectionPhase;
    const generation = VpnDesktopActions.cardGeneration;
    if (current === 'connected' && VpnCardStatus.liveVpn(context.filesDir) !== undefined) {
      VpnDesktopActions.finishCard(generation, false);
      return;
    }
    if (Date.now() >= VpnDesktopActions.cardUntil || (VpnDesktopActions.cardDispatched && current === 'error')) {
      VpnDesktopActions.finishCard(generation, true);
      return;
    }
    if (VpnDesktopActions.cardDispatched || VpnDesktopActions.cardStartAction === undefined ||
      state.connectionBusy || state.protocolSwitchBusy || !VpnDesktopActions.selectionReady(mode)) { return; }
    const issue = VpnDesktopActions.selectionIssue(mode);
    if (issue.length > 0) {
      VpnDesktopActions.finishCard(generation, false);
      VpnDesktopActions.requestSetupNotice();
      // 过期卡片已发出 call 时尝试打开首页；若系统限制后台跳转，刷新卡片后下次点击走 router。
      void context.startAbility({ bundleName: context.applicationInfo.name, moduleName: 'entry',
        abilityName: 'EntryAbility' }).catch((error: Error): void => {
        OperationLog.error('Open app for missing VPN selection failed', error);
      });
      return;
    }
    // 清除上一次终态，防止新请求还在校验权益时被旧错误截断。
    if (mode === ConnectionMode.WIREGUARD) { state.wireGuard.connectionPhase = 'disconnected'; }
    else { state.tailscale.connectionPhase = 'disconnected'; }
    VpnDesktopActions.cardDispatched = true;
    VpnDesktopActions.onCardStart?.();
    VpnDesktopActions.onCardStart = undefined;
    hilog.info(0, 'VpnDesktop', 'CARD_CONNECT_REQUEST|mode=%{public}s', mode);
    VpnDesktopActions.cardStartAction(mode, (): void => {
      VpnDesktopActions.finishCard(generation, true);
      VpnDesktopActions.sync(context);
    }, (): boolean => generation === VpnDesktopActions.cardGeneration && VpnDesktopActions.cardMode === mode &&
      Date.now() < VpnDesktopActions.cardUntil);
  }

  private static finishCard(generation: number, failed: boolean): void {
    if (generation !== VpnDesktopActions.cardGeneration || VpnDesktopActions.cardMode.length === 0) { return; }
    VpnDesktopActions.cardFailedMode = failed ? VpnDesktopActions.cardMode : '';
    VpnDesktopActions.cardMode = '';
    VpnDesktopActions.onCardStart = undefined;
  }

  static detach(): void {
    VpnDesktopActions.connectionAction = undefined;
    VpnDesktopActions.cardStartAction = undefined;
    VpnDesktopActions.cardMode = '';
    VpnDesktopActions.onCardStart = undefined;
    VpnDesktopActions.cardGeneration++;
  }

  // 两个桌面入口都从首页恢复用户最后选中的协议及配置，快照仅用于显示。
  static async requestConnect(context: common.UIAbilityContext): Promise<void> {
    if (VpnDesktopActions.stopping || VpnCardStatus.liveVpn(context.filesDir) !== undefined ||
      Date.now() < VpnDesktopActions.pendingUntil) { return; }
    const state = AppSessionStore.state;
    if (state.connectionBusy || state.protocolSwitchBusy) { return; }
    // 后台没有活动页面时，交给首页完成授权与配置恢复。
    VpnDesktopActions.pendingUntil = Date.now() + 15000;
    VpnDesktopActions.waitForForeground = !(VpnDesktopActions.connectionAction !== undefined &&
      VpnDesktopActions.selectionReady() &&
      VpnDesktopActions.hasSelection() &&
      (VpnDesktopActions.foreground || VpnDesktopActions.showHome !== undefined ||
        VpnCardStatus.read(context.filesDir).hasConnected));
    if (!VpnDesktopActions.waitForForeground) {
      VpnDesktopActions.consumeConnect(context);
      return;
    }
    // 已有前台窗口时等通道投影就绪，由当前首页处理连接或提示。
    if (VpnDesktopActions.foreground) { return; }
    try {
      await context.startAbility({ bundleName: context.applicationInfo.name, moduleName: 'entry',
        abilityName: 'EntryAbility' });
    } catch (error) {
      VpnDesktopActions.pendingUntil = 0;
      OperationLog.error('Open app for recent VPN connection failed', error);
    }
  }

  static consumeConnect(context: common.UIAbilityContext): void {
    VpnDesktopActions.consumeCardConnect(context);
    if (VpnDesktopActions.foreground && Date.now() < VpnDesktopActions.openHomeUntil &&
      VpnDesktopActions.showHome !== undefined) {
      VpnDesktopActions.openHomeUntil = 0;
      VpnDesktopActions.showHome();
    }
    if (VpnDesktopActions.foreground && Date.now() < VpnDesktopActions.setupNoticeUntil &&
      VpnDesktopActions.showMissingChannel !== undefined && VpnDesktopActions.selectionReady()) {
      VpnDesktopActions.setupNoticeUntil = 0;
      const issue = VpnDesktopActions.selectionIssue(AppSessionStore.state.activeMode);
      if (issue.length > 0) { VpnDesktopActions.showMissingChannel(issue); }
    }
    if (Date.now() >= VpnDesktopActions.pendingUntil || VpnDesktopActions.connectionAction === undefined ||
      (VpnDesktopActions.waitForForeground && !VpnDesktopActions.foreground) ||
      VpnDesktopActions.stopping || !VpnDesktopActions.selectionReady()) { return; }
    const state = AppSessionStore.state;
    if (state.connectionBusy || state.protocolSwitchBusy) { return; }
    if (!VpnDesktopActions.hasSelection()) {
      if (!VpnDesktopActions.foreground || VpnDesktopActions.showMissingChannel === undefined) { return; }
      VpnDesktopActions.pendingUntil = 0;
      VpnDesktopActions.showMissingChannel(VpnDesktopActions.selectionIssue(state.activeMode));
      hilog.info(0, 'VpnDesktop', 'RECENT_CONNECT_NO_CHANNEL|mode=%{public}s', state.activeMode);
      return;
    }
    VpnDesktopActions.pendingUntil = 0;
    if (VpnCardStatus.liveVpn(context.filesDir) !== undefined) { return; }
    hilog.info(0, 'VpnDesktop', 'RECENT_CONNECT_REQUEST|mode=%{public}s', state.activeMode);
    VpnDesktopActions.connectionAction(state.activeMode, true);
  }

  private static selectionReady(mode: string = AppSessionStore.state.activeMode): boolean {
    const state = AppSessionStore.state;
    return mode === ConnectionMode.WIREGUARD ? state.wireGuard.loaded && !state.wireGuard.configLoading :
      state.tailscale.profilesLoaded;
  }

  // 复用现有账号授权判定；部分失效但仍有可用已选账号时照常连接。
  private static selectionIssue(mode: string): string {
    const state = AppSessionStore.state;
    if (mode === ConnectionMode.WIREGUARD) {
      if (!state.wireGuard.configured) { return 'empty'; }
      return state.wireGuard.selectedCount() === 0 ? 'unselected' : '';
    }
    const tailnet = state.tailscale;
    if (tailnet.sessions.length === 0) { return tailnet.authenticated ? '' : 'empty'; }
    if (!tailnet.hasSelectedProfiles()) { return 'unselected'; }
    const now = Date.now();
    return tailnet.sessions.some((session: TailnetSessionState): boolean => TailnetSessionPolicy.canRetry(session, now)) ?
      '' : 'unavailable';
  }

  private static hasSelection(): boolean {
    const state = AppSessionStore.state;
    return state.activeMode === ConnectionMode.WIREGUARD ? state.wireGuard.selectedCount() > 0 :
      state.tailscale.hasSelectedProfiles();
  }

  static async disconnect(context: common.UIAbilityContext): Promise<void> {
    if (!VpnDesktopActions.isConnected(context.filesDir)) { return; }
    const mode = VpnCardStatus.read(context.filesDir).mode;
    hilog.info(0, 'VpnDesktop', 'DISCONNECT_REQUEST|mode=%{public}s', mode);
    const state = AppSessionStore.state;
    const enabled = mode === ConnectionMode.WIREGUARD ? state.wireGuard.connectionEnabled :
      state.tailscale.connectionEnabled;
    if (VpnDesktopActions.connectionAction !== undefined && enabled) {
      VpnDesktopActions.connectionAction(mode, false);
      return;
    }
    VpnDesktopActions.stopping = true;
    try {
      if (mode === ConnectionMode.TAILSCALE) {
        await TailnetProfileStore.initialize(context.filesDir);
        TailnetRecoveryStore.markStopped(context.filesDir);
        await TailnetProfileStore.flush(context.filesDir);
      }
      await vpnExtension.stopVpnExtensionAbility({ bundleName: context.applicationInfo.name,
        abilityName: 'HomoXnetVpnExtension' });
      VpnDesktopActions.clearDetachedConnection(mode);
    } catch (error) {
      OperationLog.error('Desktop VPN disconnect failed', error);
    } finally {
      VpnDesktopActions.stopping = false;
      VpnDesktopActions.lastSnapshot = '';
      VpnDesktopActions.sync(context);
    }
  }

  // 窗口关闭后首页对象仍留在进程中。确认停止后清除其运行态，防止重开时复用旧开关。
  private static clearDetachedConnection(mode: string): void {
    const state = AppSessionStore.state;
    state.connectionBusy = false;
    if (mode === ConnectionMode.WIREGUARD) {
      const wireGuard = state.wireGuard;
      wireGuard.connectionEnabled = false;
      wireGuard.connectionPhase = 'disconnected';
      wireGuard.stopInProgress = false;
      wireGuard.tunnels.forEach((tunnel: WireGuardTunnelState): void => {
        tunnel.connectionEnabled = false;
        tunnel.connectionPhase = 'disconnected';
        tunnel.connected = false;
        tunnel.lastHandshakeAt = 0;
        tunnel.handshakeAgeMs = 0;
        tunnel.statusStale = false;
        tunnel.clearError();
      });
      return;
    }
    state.tailscale.connectionEnabled = false;
    state.tailscale.connectionPhase = 'disconnected';
    state.tailscale.multiSessionActive = false;
    state.tailscale.sessions.forEach((session: TailnetSessionState): void => {
      if (session.phase === 'connected' || session.phase === 'connecting') { session.phase = 'disconnected'; }
    });
  }
}
