import { AppLocalization } from '../localization/AppLocalization';
import { TailnetRouteChoice } from '../models/TailnetSessionState';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { AppSessionStore, AppState, ConnectionMode } from '../models/AppState';
import { AppRoutes, TaildropInboxRoute, TaildropSendRouteParam } from '../navigation/AppRoutes';
import { HomePage } from './HomePage';
import { TaildropSendPage } from './TaildropSendPage';
import { TaildropInboxPage } from './TaildropInboxPage';
import { SettingsPage } from './SettingsPage';
import { GeneralSettingsPage } from './GeneralSettingsPage';
import { VpnAppScopePage } from './VpnAppScopePage';
import { TailscaleSettingsPage } from './TailscaleSettingsPage';
import { WireGuardSettingsPage } from './WireGuardSettingsPage';
import { ConnectionTestPage, ConnectionTestRouteParam } from './ConnectionTestPage';
import { DiagnosticsPage } from './DiagnosticsPage';
import { AboutPage } from './AboutPage';
import { TailnetController } from '../services/TailnetController';
import { AppPreferences, TailnetNetworkSettings } from '../services/AppPreferences';
import { KEEP_ALIVE_REFRESH_EVENT } from '../services/VpnBackgroundKeeper';
import { WireGuardTunnelDialogs, WireGuardTunnelIntents } from '../components/WireGuardTunnelDialogs';
import { WireGuardController } from '../services/WireGuardController';
import { VpnModeCoordinator } from '../services/VpnModeCoordinator';
import { VpnDesktopActions } from '../services/VpnDesktopActions';
import { VpnConnectionSession } from '../services/VpnConnectionSession';
import { WireGuardConfigError } from '../wireguard/WireGuardConfig';
import { WireGuardState } from '../models/WireGuardState';
import { AppErrorDialog } from '../components/AppErrorDialog';
import { AppErrorHost, AppErrorNotice, AppErrorReporter } from '../services/AppErrorReporter';
import { OperationLog } from '../services/OperationLog';
import { VpnCardManager } from '../vpncard/VpnCardManager';
import { TAILDROP_NOTIFICATION_PREFERENCE_CHANGED, TaildropNotification } from '../services/TaildropNotification';
import { loadScope, scopeKey } from '../network/VpnAppScope';
import { reconnectForScope, scopeReconnectBusy } from '../services/ScopeReconnect';

const APP_FOREGROUND_EVENT = 'homoxnet-app-foreground';

@Entry
@Component
struct Index {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  private pathStack: NavPathStack = new NavPathStack();
  @State appState: AppState = AppSessionStore.state;
  @State wireGuardState: WireGuardState = AppSessionStore.state.wireGuard;
  @State wireGuardAddress: string = AppSessionStore.state.wireGuard.address;
  @State wireGuardEndpoint: string = AppSessionStore.state.wireGuard.endpoint;
  @State wireGuardAllowedIps: string = AppSessionStore.state.wireGuard.allowedIps;
  @State wireGuardDns: string = AppSessionStore.state.wireGuard.dns;
  private vpnSession: VpnConnectionSession = VpnConnectionSession.shared;
  private tailnetController: TailnetController = this.vpnSession.tailnet;
  private wireGuardController: WireGuardController = this.vpnSession.wireGuard;
  private wireGuardRefreshTimer: number = -1;
  private modeCoordinator: VpnModeCoordinator = this.vpnSession.coordinator;
  private desktopOpenHome = (): void => { this.pathStack.clear(); };
  // 通知复用导航栈中的收件箱，避免重复点击将页面反复入栈。
  private openTaildropInbox = (): void => {
    const routes: string[] = this.pathStack.getAllPathName();
    if (routes[routes.length - 1] === AppRoutes.TAILDROP_INBOX) { return; }
    if (routes.includes(AppRoutes.TAILDROP_INBOX)) {
      this.pathStack.moveToTop(AppRoutes.TAILDROP_INBOX);
    } else {
      this.pathStack.pushPath({ name: AppRoutes.TAILDROP_INBOX });
    }
  };
  private desktopMissingChannel = (reason: string): void => {
    this.desktopOpenHome();
    const message = reason === 'unselected' ?
      AppLocalization.keyText('vpn_card_select_channel_first', '请先选择通道再连接', this.appLocale) :
      reason === 'unavailable' ?
        AppLocalization.text('所选账号需要重新授权', this.appLocale) :
        AppLocalization.keyText('vpn_card_add_channel_first', '请先添加通道再连接', this.appLocale);
    void this.getUIContext().getPromptAction().openToast({
      message: message,
      duration: 3000, showMode: promptAction.ToastShowMode.TOP_MOST
    }).then((): void => OperationLog.info('Recent VPN missing channel toast shown'))
      .catch((error: Error): void => OperationLog.error('Recent VPN missing channel toast failed', error));
  };
  private appPreferences: AppPreferences = new AppPreferences();
  private preEditTailnetNetworkSettings: TailnetNetworkSettings | undefined = undefined;
  private preEditScopeKey: string | undefined = undefined;
  @State private taildropNotificationsEnabled: boolean = false;
  @State private openingNotificationSettings: boolean = false;
  private notificationPreferenceRevision: number = 0;
  // 首启授权或返回前台时核对实际可用状态；慢查询不能覆盖新的开关操作。
  private refreshTaildropNotificationPreference = async (): Promise<void> => {
    if (this.openingNotificationSettings) { return; }
    const revision: number = ++this.notificationPreferenceRevision;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const enabled: boolean = TaildropNotification.enabled(context.filesDir) &&
        await TaildropNotification.isSystemEnabled();
      if (this.errorHostActive && revision === this.notificationPreferenceRevision) {
        this.taildropNotificationsEnabled = enabled;
      }
    } catch (_) {
      // 查询失败保留上次确认的状态，待下次进入设置时再查。
    }
  };
  private taildropNotificationPreferenceListener = (): void => {
    void this.refreshTaildropNotificationPreference();
  };
  // 隧道弹窗意图通道：页面回调只发命令，对话框宿主组件执行弹窗编排。
  @State private tunnelIntents: WireGuardTunnelIntents = new WireGuardTunnelIntents();
  private errorDialog: CustomDialogController | undefined = undefined;
  private errorDialogGeneration: number = 0;
  private errorHostActive: boolean = false;
  @State private desktopCardAdded: boolean = false;
  private desktopCardSettingsVisible: boolean = false;
  private desktopCardSettingsQueryPending: boolean = false;
  private desktopCardSettingsGeneration: number = 0;
  private desktopCardSettingsRefreshTimer: number = -1;
  private readonly errorHost: AppErrorHost = (notice: AppErrorNotice): void => this.presentError(notice);
  private appForegroundListener: () => void = (): void => {
    void this.refreshTaildropNotificationPreference();
    this.tailnetController.onPageShow();
    void this.refreshDesktopCardStatus();
  };
  // 后台可能先完成配置读取；绑定时同步一次当前投影。
  private showWireGuardConfig = (current: WireGuardState): void => {
    this.wireGuardState = current;
    this.wireGuardAddress = current.address;
    this.wireGuardEndpoint = current.endpoint;
    this.wireGuardAllowedIps = current.allowedIps;
    this.wireGuardDns = current.dns;
  };

  // 转发隧道弹窗意图；seq 递增驱动弹窗宿主执行对应命令。
  private sendIntent(command: string, tunnelId: string = ''): void {
    this.tunnelIntents.editTunnelId = tunnelId;
    this.tunnelIntents.command = command;
    this.tunnelIntents.seq++;
  }

  aboutToAppear(): void {
    this.errorHostActive = true;
    this.pathStack.setInterception({ didShow: (): void => this.applySettingsOnHome() });
    AppErrorReporter.attach(this.errorHost);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.appPreferences.attach(context, this.appState);
    void this.refreshTaildropNotificationPreference();
    context.eventHub.off(TAILDROP_NOTIFICATION_PREFERENCE_CHANGED, this.taildropNotificationPreferenceListener);
    context.eventHub.on(TAILDROP_NOTIFICATION_PREFERENCE_CHANGED, this.taildropNotificationPreferenceListener);
    this.vpnSession.showTailnetTip = (message: string): void => {
      this.getUIContext().getPromptAction().showToast({ message: this.t(message) });
    };
    this.vpnSession.showWireGuardConfig = this.showWireGuardConfig;
    this.vpnSession.showWireGuardTip = (message: string): void => { this.showWireGuardResult(message); };
    this.showWireGuardConfig(this.appState.wireGuard);
    context.eventHub.off(APP_FOREGROUND_EVENT, this.appForegroundListener);
    context.eventHub.on(APP_FOREGROUND_EVENT, this.appForegroundListener);
    VpnDesktopActions.showMissingChannel = this.desktopMissingChannel;
    VpnDesktopActions.showHome = this.desktopOpenHome;
    this.startWireGuardStateRefresh();
  }

  // 窗口关闭等展示异常不应把已成功保存的操作报成失败。
  private showWireGuardResult(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: this.t(message) });
    } catch (_) {
      // Toast 依赖活动窗口。
    }
  }

  // 首页可见时每 2 秒拉取脱敏状态；离页立即停止，不伪造握手时间。
  private startWireGuardStateRefresh(): void {
    this.stopWireGuardStateRefresh();
    this.wireGuardRefreshTimer = setInterval((): void => {
      if (this.appState.activeMode !== ConnectionMode.WIREGUARD) { return; }
      if (!this.wireGuardState.connectionEnabled && !this.appState.connectionBusy) { return; }
      void this.wireGuardController.refresh();
    }, 2000);
  }

  private stopWireGuardStateRefresh(): void {
    if (this.wireGuardRefreshTimer >= 0) {
      clearInterval(this.wireGuardRefreshTimer);
      this.wireGuardRefreshTimer = -1;
    }
  }

  onPageShow(): void {
    void this.refreshDesktopCardStatus();
    if (this.appState.activeMode === ConnectionMode.WIREGUARD) {
      void this.wireGuardController.refresh();
    }
    this.tailnetController.onPageShow();
  }

  // 通用设置可见时立即刷新，并每两秒核对系统卡片管理页的变更。
  private startDesktopCardSettingsRefresh(): void {
    this.stopDesktopCardSettingsRefresh();
    this.desktopCardSettingsVisible = true;
    void this.refreshDesktopCardStatus();
    this.desktopCardSettingsRefreshTimer = setInterval((): void => {
      void this.refreshDesktopCardStatus();
    }, 2000);
  }

  // 离开通用设置后停止轮询并使在途查询结果失效。
  private stopDesktopCardSettingsRefresh(): void {
    this.desktopCardSettingsVisible = false;
    this.desktopCardSettingsGeneration++;
    this.desktopCardSettingsQueryPending = false;
    if (this.desktopCardSettingsRefreshTimer >= 0) {
      clearInterval(this.desktopCardSettingsRefreshTimer);
      this.desktopCardSettingsRefreshTimer = -1;
    }
  }

  // 仅提交当前设置页面、当前前台时段的成功查询，失败时保留上次状态。
  private async refreshDesktopCardStatus(): Promise<void> {
    if (!this.desktopCardSettingsVisible || !VpnDesktopActions.foreground ||
      this.desktopCardSettingsQueryPending) { return; }
    this.desktopCardSettingsQueryPending = true;
    const generation: number = this.desktopCardSettingsGeneration;
    try {
      const added: boolean = await VpnCardManager.hasDesktopCard();
      if (this.desktopCardSettingsVisible && VpnDesktopActions.foreground &&
        generation === this.desktopCardSettingsGeneration) {
        this.desktopCardAdded = added;
      }
    } catch (error) {
      OperationLog.error('Could not refresh VPN desktop card state', error as Error);
    } finally {
      if (generation === this.desktopCardSettingsGeneration) { this.desktopCardSettingsQueryPending = false; }
    }
  }

  // 自动引导确认和设置入口共用系统卡片管理页调用及错误反馈。
  private openDesktopCardManager(): void {
    if (!VpnCardManager.open()) {
      this.getUIContext().getPromptAction().showToast({ message: this.t('无法打开桌面卡片管理页面') });
    }
  }

  aboutToDisappear(): void {
    TaildropInboxRoute.detach(this.openTaildropInbox);
    this.errorHostActive = false;
    this.errorDialogGeneration++;
    this.stopWireGuardStateRefresh();
    AppErrorReporter.detach(this.errorHost);
    this.errorDialog?.close();
    this.errorDialog = undefined;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.eventHub.off(APP_FOREGROUND_EVENT, this.appForegroundListener);
    context.eventHub.off(TAILDROP_NOTIFICATION_PREFERENCE_CHANGED, this.taildropNotificationPreferenceListener);
    this.notificationPreferenceRevision++;
    this.tailnetController.cancelProfileAuthorization();
    this.wireGuardController.cancelImport();
    if (VpnDesktopActions.showMissingChannel === this.desktopMissingChannel) {
      VpnDesktopActions.showMissingChannel = undefined;
      VpnDesktopActions.showHome = undefined;
      this.vpnSession.showTailnetTip = undefined;
      this.vpnSession.showWireGuardTip = undefined;
      this.vpnSession.showWireGuardConfig = undefined;
    }
  }

  // 每个快照绑定独立控制器；旧窗口关闭回调不能确认新宿主的错误。
  private presentError(notice: AppErrorNotice): void {
    const generation: number = ++this.errorDialogGeneration;
    // ArkUI 编译器只会为成员赋值注入正确的 controller，不能使用方法内局部变量。
    this.errorDialog = new CustomDialogController({
      builder: AppErrorDialog({ notice: notice }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

      onDidDisappear: (): void => {
        if (!this.errorHostActive || this.errorDialogGeneration !== generation) { return; }
        this.errorDialog = undefined;
        AppErrorReporter.dismiss(notice.id, this.errorHost);
      }
    });
    this.errorDialog.open();
  }

  @Builder
  private destinationBuilder(name: string, param: Object) {
    if (name === AppRoutes.SETTINGS) {
      SettingsPage({
        pathStack: this.pathStack
      })
    } else if (name === AppRoutes.GENERAL) {
      GeneralSettingsPage({
        appState: this.appState,
        desktopCardAdded: this.desktopCardAdded,
        onDesktopCardPageShow: (): void => {
          this.startDesktopCardSettingsRefresh();
          void this.refreshTaildropNotificationPreference();
        },
        onDesktopCardPageHide: (): void => this.stopDesktopCardSettingsRefresh(),
        onKeepAliveChange: (enabled: boolean): void => {
          void this.setBackgroundKeepAlive(enabled);
        },
        onRetryKeepAlive: (): void => {
          const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
          context.eventHub.emit(KEEP_ALIVE_REFRESH_EVENT);
        },
        taildropNotificationsEnabled: this.taildropNotificationsEnabled,
        taildropNotificationsPending: this.openingNotificationSettings,
        onTaildropNotificationsChange: (enabled: boolean): void => { void this.setTaildropNotifications(enabled); },
        onAppearanceChange: (mode: string): void => {
          this.appPreferences.setAppearance(mode, this.appState);
        },
        onLanguageChange: (mode: string): void => {
          this.appPreferences.setLanguage(mode, this.appState);
        },
        onAddDesktopCard: (): void => this.openDesktopCardManager(),
        onOpenScope: (): void => { this.pathStack.pushPath({ name: AppRoutes.APP_SCOPE }); }
      })
    } else if (name === AppRoutes.APP_SCOPE) {
      VpnAppScopePage()
    } else if (name === AppRoutes.TAILSCALE_SETTINGS) {
      TailscaleSettingsPage({
        appState: this.appState,
        tailscaleState: this.appState.tailscale,
        onAddProfile: (key: string, web: boolean): Promise<void> =>
          this.tailnetController.addProfileWithAuthorization(key, web),
        onCancelAddProfile: (): void => this.tailnetController.cancelAddProfileAuthorization(),
        onRemoveProfile: (id: string): void => { this.tailnetController.removeProfile(id); },
        onRemoveProfiles: (ids: string[]): void => this.tailnetController.removeProfiles(ids),
        onAuthorizeProfile: async (id: string, key: string, useWeb: boolean): Promise<void> => {
          await this.tailnetController.authorizeProfileWithKey(id, key, undefined, useWeb);
        },
        onPrepareProfileAuthorization: (id: string, closeExit: boolean): Promise<void> =>
          this.tailnetController.prepareProfileAuthorization(id, closeExit),
        onCancelProfileAuthorization: (id: string): void => this.tailnetController.cancelProfileAuthorization(id),
        onSaveDeviceName: (name: string): Promise<boolean> => {
          return this.appPreferences.setDeviceName(name, this.appState);
        },
        onSaveNetworkSettings: (settings: TailnetNetworkSettings): boolean => this.saveTailnetNetworkSettings(settings),
        onLogout: (): void => this.sendIntent('logout')
      })
    } else if (name === AppRoutes.WIREGUARD_SETTINGS) {
      WireGuardSettingsPage({
        wireGuardState: this.wireGuardState,
        onOpenWireGuardConfig: (): void => this.sendIntent('config'),
        onAddWireGuardTunnel: (): void => this.sendIntent('add'),
        onDropWireGuardConfig: (uri: string): void => this.sendIntent('import-drop', uri),
        onEditWireGuardConfig: (id: string): void => {
          this.sendIntent('edit', id);
        },
        onRemoveWireGuardConfig: (id: string): void => {
          this.sendIntent('remove', id);
        },
        onRemoveWireGuardTunnels: (ids: string[]): void => {
          this.wireGuardController.removeTunnels(ids).catch((error: Error): void => {
            AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message :
              '删除失败，请先断开 WireGuard 并重试', error, '操作失败', !(error instanceof WireGuardConfigError));
          });
        }
      })
    } else if (name === AppRoutes.CONNECTION_TEST) {
      ConnectionTestPage({
        tailscaleState: this.appState.tailscale,
        profileId: (param as ConnectionTestRouteParam)?.profileId ?? '',
        onPing: (address: string, profileId: string): string => {
          return this.tailnetController.ping(address, profileId);
        },
        // 关闭弹窗或离开页面时结束轮次序列，丢弃迟到响应。
        onCancelPing: (sessionId: string): void => this.tailnetController.cancelPing(sessionId)
      })
    } else if (name === AppRoutes.DIAGNOSTICS) {
      DiagnosticsPage({
        tailscaleState: this.appState.tailscale,
        wireGuardState: this.wireGuardState,
        wireGuardAddress: this.wireGuardAddress
      })
    } else if (name === AppRoutes.ABOUT) {
      AboutPage()
    } else if (name === AppRoutes.TAILDROP_SEND) {
      // 发送页只接收账号主键；接收方列表与传输由 TaildropClient 提供。
      TaildropSendPage({
        profileId: (param as TaildropSendRouteParam)?.profileId ?? '',
        pathStack: this.pathStack
      })
    } else if (name === AppRoutes.TAILDROP_INBOX) {
      // 收件箱只负责本地记录与缓存浏览，切换账号不清空已有收件。
      TaildropInboxPage()
    }
  }

  private changeMode(mode: string): void {
    this.modeCoordinator.changeMode(mode);
    // 协议页切换成功后记忆；协调器拒绝（忙碌/非法值）时不写入。
    if (this.appState.activeMode === mode) {
      this.appPreferences.setActiveMode(mode, this.appState);
    }
  }

  private async setBackgroundKeepAlive(enabled: boolean): Promise<void> {
    if (await this.appPreferences.setBackgroundKeepAlive(enabled, this.appState)) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      context.eventHub.emit(KEEP_ALIVE_REFRESH_EVENT);
    }
  }

  // 只保存有效变更，并记录第一笔修改前的配置，避免改回原值后仍重连。
  private saveTailnetNetworkSettings(settings: TailnetNetworkSettings): boolean {
    const current: TailnetNetworkSettings = AppPreferences.tailnetNetworkSettings(this.appState.tailscale);
    if (AppPreferences.sameTailnetNetworkSettings(current, settings)) { return true; }
    if (!this.appPreferences.setTailnetNetworkSettings(settings, this.appState)) { return false; }
    if (this.appState.tailscale.connectionEnabled && this.preEditTailnetNetworkSettings === undefined) {
      this.preEditTailnetNetworkSettings = current;
    }
    return true;
  }

  private filesDir(): string {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return context.filesDir;
  }

  private openSettings(): void {
    try {
      if (this.preEditScopeKey === undefined) { this.preEditScopeKey = scopeKey(loadScope(this.filesDir())); }
    } catch (error) {
      this.preEditScopeKey = undefined;
      OperationLog.error('Could not read VPN application scope when opening settings', error as Error);
    }
    this.pathStack.pushPath({ name: AppRoutes.SETTINGS });
  }

  private applySettingsOnHome(): void {
    const wasBusy: boolean = scopeReconnectBusy(this.appState);
    this.applyNetworkSettingsOnHome();
    if (!wasBusy && this.appState.connectionBusy) { this.preEditScopeKey = undefined; }
    this.applyScopeOnHome();
  }

  private applyScopeOnHome(): void {
    if (this.pathStack.size() !== 0 || scopeReconnectBusy(this.appState)) { return; }
    const previous: string | undefined = this.preEditScopeKey;
    this.preEditScopeKey = undefined;
    if (previous === undefined) { return; }
    const current: string | undefined = this.readScopeKey();
    if (current === undefined || current === previous) { return; }
    void reconnectForScope(this.tailnetController, this.wireGuardController).catch((error: Error): void => {
      AppErrorReporter.report('应用范围设置生效失败，请重试', error, '操作失败', false);
    });
  }

  private readScopeKey(): string | undefined {
    try {
      return scopeKey(loadScope(this.filesDir()));
    } catch (error) {
      AppErrorReporter.report('读取应用范围失败，请重试', error, '操作失败', false);
      return undefined;
    }
  }

  // 退出设置子页不会立即重连，等导航栈回到首页才统一应用。
  private applyNetworkSettingsOnHome(): void {
    if (this.pathStack.size() !== 0 || this.preEditTailnetNetworkSettings === undefined) { return; }
    const previous: TailnetNetworkSettings = this.preEditTailnetNetworkSettings;
    this.preEditTailnetNetworkSettings = undefined;
    const current: TailnetNetworkSettings = AppPreferences.tailnetNetworkSettings(this.appState.tailscale);
    if (!AppPreferences.sameEffectiveTailnetNetworkSettings(previous, current)) {
      this.tailnetController.applyNetworkPreferences();
    }
  }

  // 等系统确认授权再保存开启；取消或失败时恢复开关，关闭不需要系统确认。
  private async setTaildropNotifications(enabled: boolean): Promise<void> {
    if (this.openingNotificationSettings || enabled === this.taildropNotificationsEnabled) { return; }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const previous: boolean = this.taildropNotificationsEnabled;
    const revision: number = ++this.notificationPreferenceRevision;
    this.taildropNotificationsEnabled = enabled;
    this.openingNotificationSettings = enabled;
    let saved: boolean = false;
    try {
      if (enabled) {
        try {
          if (!await TaildropNotification.confirmSystemPermission(context)) { return; }
        } catch (error) {
          if (this.errorHostActive && revision === this.notificationPreferenceRevision) {
            AppErrorReporter.report('无法打开系统通知设置', error, '操作失败', false);
          }
          return;
        }
        if (!this.errorHostActive || revision !== this.notificationPreferenceRevision) { return; }
      }
      TaildropNotification.setEnabled(context.filesDir, enabled);
      saved = true;
    } catch (error) {
      AppErrorReporter.report('接收通知设置保存失败，请重试', error, '操作失败', false);
    } finally {
      this.openingNotificationSettings = false;
      if (!saved) { this.taildropNotificationsEnabled = previous; }
    }
  }

  private setWireGuardConnectionEnabled(enabled: boolean): void {
    this.modeCoordinator.setConnectionEnabled(ConnectionMode.WIREGUARD, enabled);
  }

  private startTailnetWebLogin(): void {
    this.tailnetController.startWebLogin();
  }

  build() {
    // Stack 双子层：导航承载页面，零尺寸宿主承载隧道弹窗。
    Stack() {
      Navigation(this.pathStack) {
        HomePage({
        onAddProfile: (key: string, web: boolean): Promise<void> =>
          this.tailnetController.addProfileWithAuthorization(key, web),
        onCancelAddProfile: (): void => this.tailnetController.cancelAddProfileAuthorization(),
        appState: this.appState,
        routeConflictKey: JSON.stringify(this.appState.tailscale.routeConflicts),
        onRouteChoice: (choice: TailnetRouteChoice): void => this.tailnetController.chooseRoute(choice),
        tailscaleState: this.appState.tailscale,
        wireGuardState: this.wireGuardState,
        wireGuardAddress: this.wireGuardAddress,
        wireGuardEndpoint: this.wireGuardEndpoint,
        wireGuardAllowedIps: this.wireGuardAllowedIps,
        wireGuardDns: this.wireGuardDns,
        pathStack: this.pathStack,
        onConnectionToggle: (isOn: boolean): void => {
          this.modeCoordinator.setConnectionEnabled(ConnectionMode.TAILSCALE, isOn);
        },
        onModeChange: (mode: string): void => this.changeMode(mode),
        onTailnetWebLogin: (): void => this.startTailnetWebLogin(),
        tailnetSelectionEnabled: !this.appState.protocolSwitchBusy &&
          ((!this.appState.connectionBusy && !this.appState.tailscale.connectionEnabled) ||
            this.appState.tailscale.multiSessionActive),
        onExitSelection: (id: string, address: string): void => {
          try { this.tailnetController.selectExit(id, address); } catch (error) {
            AppErrorReporter.report('出口设置失败', error, '操作失败', false);
          }
        },
        onTailnetSelectionChange: (ids: string[], closeExit?: boolean): void => {
          this.tailnetController.setSelectedProfileIds(ids, closeExit ?? false).catch((error: Error): void => {
            AppErrorReporter.report('选择保存失败，请重试', error, '操作失败', false);
          });
        },
        onOpenWireGuardConfig: (): void => this.sendIntent('config'),
        onImportWireGuardConfig: (): void => this.sendIntent('import'),
        onDropWireGuardConfig: (uri: string): void => this.sendIntent('import-drop', uri),
        onWireGuardConnectionToggle: (isOn: boolean): void => this.setWireGuardConnectionEnabled(isOn),
        onWireGuardSelectionChange: (ids: string[]): void => {
          this.wireGuardController.setSelectedIds(ids).catch((error: Error): void => {
            AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message :
              '选择保存失败，请重试', error, '操作失败', !(error instanceof WireGuardConfigError));
          });
        }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
    .title('HomoXnet')
    // API 23 标题栏菜单只显示图标；名称由无障碍文本提供。
    .menus([{
      value: this.t('设置'),
      icon: $r('app.media.icon_settings'),
      action: (): void => this.openSettings()
    }])
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .mode(NavigationMode.Stack)
    .navBarWidth(440)
    .minContentWidth(420)
    .enableModeChangeAnimation(true)
    .navDestination(this.destinationBuilder)
    .onAppear((): void => TaildropInboxRoute.attach(this.openTaildropInbox))
    WireGuardTunnelDialogs({
      intents: this.tunnelIntents,
      appState: this.appState,
      wireGuardController: this.wireGuardController,
      tailnetController: this.tailnetController
    })
    }
    .width('100%')
    .height('100%')
  }
}
