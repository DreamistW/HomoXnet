/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 */

import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { AppLocalization } from '../localization/AppLocalization';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { rpc } from '@kit.IPCKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { notificationManager } from '@kit.NotificationKit';
import { window } from '@kit.ArkUI';
import { VPN_CARD_CONNECT, VPN_CARD_DISCONNECT, VPN_CARD_OPEN_HOME, VPN_CARD_SETUP, VpnDesktopActions } from '../services/VpnDesktopActions';
import { VpnConnectionSession } from '../services/VpnConnectionSession';
import { VpnCardStatus } from '../vpncard/VpnCardStatus';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { OperationLog } from '../services/OperationLog';
import { AppSessionStore } from '../models/AppState';
import { AppPreferences } from '../services/AppPreferences';
import { VpnBackgroundKeeper } from '../services/VpnBackgroundKeeper';
import { VpnRecoveryMonitor } from '../recovery/VpnRecoveryMonitor';
import { TaildropInboxRoute } from '../navigation/AppRoutes';
import {
  TAILDROP_INBOX_ACTION, TAILDROP_NOTIFICATION_PREFERENCE_CHANGED, TaildropNotification
} from '../services/TaildropNotification';

const DOMAIN = 0x0000;
const TAG = 'HomoXnetAbility';
const APP_FOREGROUND_EVENT = 'homoxnet-app-foreground';
// 与主分支 PC 窗口一致的默认宽屏尺寸；用户调整后由系统窗口记忆保留。
const PC_DEFAULT_WINDOW_WIDTH = 2090;
const PC_DEFAULT_WINDOW_HEIGHT = 1394;
const PC_MIN_WINDOW_WIDTH = 840;
const PC_MIN_WINDOW_HEIGHT = 640;
const NOTIFICATION_DIALOG_ALREADY_OPEN = 1600013;
export default class EntryAbility extends UIAbility {
  // 应用主入口：装配后台保活与恢复监视；窗口事件转发
  // 为 APP_FOREGROUND_EVENT，供 Index 等订阅方感知前后台切换。
  private backgroundKeeper: VpnBackgroundKeeper = new VpnBackgroundKeeper();
  private recoveryMonitor: VpnRecoveryMonitor = new VpnRecoveryMonitor();
  private mainWindow: window.Window | undefined = undefined;
  private mainWindowStage: window.WindowStage | undefined = undefined;
  private mainContentReady: boolean = false;
  private foreground: boolean = false;
  private startupNotificationChecked: boolean = false;
  private desktopTimer: number = -1;
  private destroyed: boolean = false;
  private windowEventListener: (event: window.WindowEventType) => void =
    (event: window.WindowEventType): void => {
      if (event === window.WindowEventType.WINDOW_ACTIVE) {
        this.context.eventHub.emit(APP_FOREGROUND_EVENT);
      }
    };
  // PC 标题栏关闭改为最小化；返回 true 阻止系统继续销毁窗口和 Ability。
  private windowCloseListener: () => boolean = (): boolean => {
    this.mainWindow?.minimize().catch((error: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'Failed to minimize main window: %{public}d', error.code ?? -1);
    });
    return true;
  };

  // 冷启动装配：初始化日志、偏好、保活与恢复监视。
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    OperationLog.initialize(this.context.filesDir);
    this.registerDesktopActions();
    this.handleCardRoute(want);
    this.handleTaildropInboxRoute(want);
    // 预加载沉浸光感材质模块（动态导入，API<26 运行时静默失败）。
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Failed to set color mode: %{public}s', JSON.stringify(error));
    }
    new AppPreferences().attach(this.context, AppSessionStore.state);
    this.backgroundKeeper.attach(this.context, AppSessionStore.state);
    this.recoveryMonitor.attach(this.context, AppSessionStore.state);
  }

  // 卡片通过系统 call 通道发出固定动作，结果由连接状态投影异步回传。
  private registerDesktopActions(): void {
    // 同一 Ability 重建时先释放旧定时器，避免重复轮询与重复回调。
    if (this.desktopTimer >= 0) {
      clearInterval(this.desktopTimer);
      this.desktopTimer = -1;
    }
    try { this.callee.off(VPN_CARD_CONNECT); } catch (_) {}
    try { this.callee.off(VPN_CARD_DISCONNECT); } catch (_) {}
    try {
      this.callee.on(VPN_CARD_CONNECT, (_: rpc.MessageSequence): rpc.Parcelable => {
        this.connectFromCard();
        return new DesktopActionReply();
      });
      this.callee.on(VPN_CARD_DISCONNECT, (_: rpc.MessageSequence): rpc.Parcelable => {
        void VpnDesktopActions.disconnect(this.context);
        return new DesktopActionReply();
      });
    } catch (error) {
      OperationLog.error('VPN card actions registration failed', error);
    }
    this.desktopTimer = setInterval((): void => {
      VpnDesktopActions.consumeConnect(this.context);
      VpnDesktopActions.sync(this.context);
    }, 1000);
  }

  // call 只保证创建 Ability；即使没有 WindowStage，也要装配同一运行会话。
  private connectFromCard(): void {
    if (this.destroyed) { return; }
    VpnConnectionSession.shared.attach(this.context);
    VpnDesktopActions.requestCardConnect(this.context);
  }

  // router 仅负责打开首页和可选的配置提示，不能通过公开 Want 启动隧道。
  private handleCardRoute(want: Want): void {
    const raw = want.parameters?.['params'];
    if (typeof raw !== 'string') { return; }
    try {
      const params = JSON.parse(raw) as Record<string, Object>;
      if (params['action'] === VPN_CARD_SETUP) { VpnDesktopActions.requestSetupNotice(); }
      else if (params['action'] === VPN_CARD_OPEN_HOME) { VpnDesktopActions.requestOpenHome(); }
    } catch (_) {}
  }

  // 同进程二次拉起时刷新固定卡片路由。
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleCardRoute(want);
    this.handleTaildropInboxRoute(want);
  }

  // 通知的 Want 只打开收件箱，不携带文件路径或执行收件操作。
  private handleTaildropInboxRoute(want: Want): void {
    if (want.action === TAILDROP_INBOX_ACTION) { TaildropInboxRoute.request(); }
  }

  // 创建主窗口：监听窗口激活事件并加载首页。
  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.mainWindowStage = windowStage;
    this.mainContentReady = false;
    hilog.info(DOMAIN, TAG, 'PC_WINDOW_STAGE CREATED');
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      this.mainWindow.on('windowEvent', this.windowEventListener);
      if (deviceInfo.deviceType === '2in1') {
        windowStage.on('windowStageClose', this.windowCloseListener);
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Failed to observe main window: %{public}s', JSON.stringify(error));
    }
    void this.loadMainContent(windowStage);
  }

  private async loadMainContent(windowStage: window.WindowStage): Promise<void> {
    if (this.destroyed || this.mainWindowStage !== windowStage) { return; }
    VpnConnectionSession.shared.attach(this.context);
    // PC 首次显示前启用系统窗口记忆，避免首页出现后再跳变尺寸。
    if (deviceInfo.deviceType === '2in1' && canIUse('SystemCapability.Window.SessionManager')) {
      try {
        await windowStage.setWindowRectAutoSave(true);
        windowStage.setDefaultDensityEnabled(true);
        await this.applyPcWindowLayout();
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'Failed to enable PC window memory: %{public}s', JSON.stringify(error));
      }
    }
    if (this.destroyed || this.mainWindowStage !== windowStage) { return; }
    windowStage.loadContent('pages/Index', (error): void => {
      if (this.destroyed || this.mainWindowStage !== windowStage) { return; }
      if (error.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load content: %{public}s', JSON.stringify(error));
      } else {
        this.mainContentReady = true;
        void this.requestStartupNotification();
      }
    });
  }

  // 允许自由调整大小。没有系统记忆时使用主分支的宽屏尺寸，已有记忆则保持用户尺寸。
  private async applyPcWindowLayout(): Promise<void> {
    const current = this.mainWindow;
    if (current === undefined) { return; }
    await current.setWindowLimits({ minWidth: PC_MIN_WINDOW_WIDTH, minHeight: PC_MIN_WINDOW_HEIGHT });
    const rect = current.getWindowProperties().windowRect;
    if (rect.width < rect.height) {
      await current.resize(PC_DEFAULT_WINDOW_WIDTH, PC_DEFAULT_WINDOW_HEIGHT);
    }
  }

  // Notification Kit 要求 UI 已加载；首启时无论首页加载和进入前台哪个先到，都只发起一次请求。
  private async requestStartupNotification(): Promise<void> {
    if (this.destroyed || !this.mainContentReady || !this.foreground || this.startupNotificationChecked) { return; }
    this.startupNotificationChecked = true;
    try {
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      if (this.destroyed || !this.mainContentReady || !this.foreground) {
        // 查询期间退到后台时还没请求，留给下一次进入前台。
        this.startupNotificationChecked = false;
        return;
      }
      if (!AppPreferences.claimStartupNotificationPrompt(this.context) || enabled) { return; }
      // 系统授权框绑定当前 Ability；允许后才开启收件通知。
      await new Promise<void>((resolve, reject): void => {
        notificationManager.requestEnableNotification(this.context, (error: BusinessError): void => {
          if (error) { reject(error); } else { resolve(); }
        });
      });
      if (!await notificationManager.isNotificationEnabled()) { return; }
      TaildropNotification.setEnabled(this.context.filesDir, true);
      this.context.eventHub.emit(TAILDROP_NOTIFICATION_PREFERENCE_CHANGED);
    } catch (error) {
      const code: number = (error as BusinessError).code ?? -1;
      hilog.warn(DOMAIN, TAG, 'Startup notification authorization failed: %{public}d', code);
    }
  }

  // 窗口即将销毁：先解除监听再析构，防止迟到事件访问已关闭的窗口。
  onWindowStageWillDestroy(): void {
    this.mainContentReady = false;
    try {
      this.mainWindow?.off('windowEvent', this.windowEventListener);
      this.mainWindowStage?.off('windowStageClose', this.windowCloseListener);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'Failed to remove main window observer: %{public}s', JSON.stringify(error));
    }
    this.mainWindowStage = undefined;
  }

  // 主窗口销毁：清空引用。
  onWindowStageDestroy(): void {
    this.mainWindow = undefined;
    hilog.info(DOMAIN, TAG, 'PC_WINDOW_STAGE DESTROYED');
  }

  // 回前台：刷新语言与保活状态，恢复监视按前台语义调整节奏。
  onForeground(): void {
    this.foreground = true;
    AppLocalization.refreshSystemLanguage();
    this.recoveryMonitor.setForeground(true);
    VpnDesktopActions.foreground = true;
    this.backgroundKeeper.refresh();
    this.context.eventHub.emit(APP_FOREGROUND_EVENT);
    void this.requestStartupNotification();
  }

  // 入后台：恢复监视切换到后台模式；是否保活由用户设置决定。
  onBackground(): void {
    this.foreground = false;
    this.recoveryMonitor.setForeground(false);
    VpnDesktopActions.foreground = false;
    this.backgroundKeeper.refresh();
    hilog.info(DOMAIN, TAG, 'APP_BACKGROUND|keep_alive=%{public}s',
      AppSessionStore.state.backgroundKeepAlivePhase);
  }

  // 系统配置变化（如语言切换）时同步刷新本地化。
  onConfigurationUpdate(newConfig: Configuration): void {
    AppLocalization.refreshSystemLanguage();
  }

  // 能力销毁：解除恢复监视与后台保活的注册，避免孤儿任务。
  onDestroy(): void {
    this.destroyed = true;
    if (this.desktopTimer >= 0) { clearInterval(this.desktopTimer); }
    VpnDesktopActions.foreground = false;
    try { this.callee.off(VPN_CARD_CONNECT); } catch (_) {}
    try { this.callee.off(VPN_CARD_DISCONNECT); } catch (_) {}
    VpnCardStatus.onUiExit(this.context.filesDir);
    VpnConnectionSession.shared.detach(this.context);
    this.recoveryMonitor.detach();
    void this.backgroundKeeper.detach();
  }

}

// 回执只确认已收到请求，卡片以实际 VPN 状态判断操作结果。
class DesktopActionReply implements rpc.Parcelable {
  marshalling(sequence: rpc.MessageSequence): boolean {
    sequence.writeInt(0);
    return true;
  }

  unmarshalling(sequence: rpc.MessageSequence): boolean {
    return sequence.readInt() === 0;
  }
}
