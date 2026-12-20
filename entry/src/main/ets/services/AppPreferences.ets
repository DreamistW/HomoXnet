import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { AppearanceMode, AppState, ConnectionMode } from '../models/AppState';
import { OperationLog } from './OperationLog';
import { AppErrorReporter } from './AppErrorReporter';
import { TailnetRecoveryStore } from '../recovery/TailnetRecoveryStore';
import { AppLocalization, LanguageMode } from '../localization/AppLocalization';
import { TailscaleState } from '../models/TailscaleState';

const PREFERENCES_NAME = 'homoxnet-product-settings';
const APPEARANCE_MODE_KEY = 'appearanceMode';
const LANGUAGE_MODE_KEY = 'languageMode';
const BACKGROUND_KEEP_ALIVE_KEY = 'backgroundKeepAlive';
const TAILSCALE_DEVICE_NAME_KEY = 'tailscaleDeviceName';
const ALLOW_LOCAL_LAN_ACCESS_KEY = 'allowLocalLanAccess';
const ACCEPT_SUBNET_ROUTES_KEY = 'acceptSubnetRoutes';
const USE_TAILNET_DNS_KEY = 'useTailnetDns';
const CUSTOM_DNS_KEY = 'customDns';
const CONNECTION_MODE_KEY = 'connectionMode';
// 独立于收件通知偏好：用户拒绝后不在后续启动重复请求。
const STARTUP_NOTIFICATION_PROMPT_KEY = 'startupNotificationPromptHandled';

// 三个网络开关和自定义 DNS 作为一份配置保存及比较。
export interface TailnetNetworkSettings {
  allowLocalLanAccess: boolean;
  acceptSubnetRoutes: boolean;
  useTailnetDns: boolean;
  customDns: string;
}

export class AppPreferences {
  private context: common.UIAbilityContext | undefined = undefined;
  private store: preferences.Preferences | undefined = undefined;

  // 弹窗发出前先占位；用户拒绝或弹窗失败时释放，已开启后不再重复请求。
  static claimStartupNotificationPrompt(context: common.UIAbilityContext): boolean {
    const store: preferences.Preferences = preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
    if (store.getSync(STARTUP_NOTIFICATION_PROMPT_KEY, false) === true) { return false; }
    store.putSync(STARTUP_NOTIFICATION_PROMPT_KEY, true);
    store.flushSync();
    return true;
  }

  attach(context: common.UIAbilityContext, state: AppState): void {
    this.context = context;
    try {
      this.store = preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
      const language = this.store.getSync(LANGUAGE_MODE_KEY, LanguageMode.SYSTEM);
      state.languageMode = typeof language === 'string' && AppLocalization.validMode(language) ?
        language : LanguageMode.SYSTEM;
      const recovery = TailnetRecoveryStore.load(context.filesDir);
      state.tailscale.allowLocalLanAccess = AppPreferences.readAllowLocalLanAccess(context,
        recovery?.allowLocalLanAccess ?? false);
      state.tailscale.acceptSubnetRoutes = AppPreferences.readAcceptSubnetRoutes(context,
        recovery?.acceptSubnetRoutes ?? true);
      state.tailscale.useTailnetDns = AppPreferences.readUseTailnetDns(context,
        recovery?.useTailnetDns ?? true);
      state.tailscale.customDns = AppPreferences.readCustomDns(context);
      const deviceName: preferences.ValueType = this.store.getSync(TAILSCALE_DEVICE_NAME_KEY, '');
      if (typeof deviceName === 'string' && deviceName.trim().length > 0) {
        state.tailscale.deviceName = deviceName.trim();
      }
      // OpenHarmony 默认开启；已保存的开关值保持用户选择。
      const keepAlive: preferences.ValueType = this.store.getSync(BACKGROUND_KEEP_ALIVE_KEY, true);
      state.backgroundKeepAliveEnabled = typeof keepAlive !== 'boolean' || keepAlive;
      const stored: preferences.ValueType =
        this.store.getSync(APPEARANCE_MODE_KEY, AppearanceMode.SYSTEM);
      if (typeof stored === 'string' && (stored === AppearanceMode.SYSTEM ||
          stored === AppearanceMode.LIGHT || stored === AppearanceMode.DARK)) {
        state.appearanceMode = stored;
      }
      // 启动恢复上次使用的协议页；activeMode 只选择页面，不持有 VPN 运行归属。
      const mode: preferences.ValueType = this.store.getSync(CONNECTION_MODE_KEY, ConnectionMode.TAILSCALE);
      if (typeof mode === 'string' && (mode === ConnectionMode.TAILSCALE ||
          mode === ConnectionMode.WIREGUARD)) {
        state.activeMode = mode;
      }
    } catch (_) {
      this.store = undefined;
    }
    this.applyAppearance(state.appearanceMode);
    AppLocalization.attach(context, state.languageMode);
  }

  setLanguage(mode: string, state: AppState): boolean {
    if (!AppLocalization.validMode(mode)) { return false; }
    const previous: string = state.languageMode;
    try {
      if (this.store === undefined) { throw new Error('Product preferences unavailable'); }
      this.store.putSync(LANGUAGE_MODE_KEY, mode);
      this.store.flushSync();
      state.languageMode = mode;
      AppLocalization.setMode(mode);
      OperationLog.info(`Language setting changed to ${mode}`);
      return true;
    } catch (error) {
      try {
        this.store?.putSync(LANGUAGE_MODE_KEY, previous);
        this.store?.flushSync();
      } catch (_) {}
      AppErrorReporter.report('语言设置保存失败，请重试', error, '操作失败', false);
      return false;
    }
  }

  // 持久化当前协议页（首页模式切换成功后调用）；失败仅记录，页面选择无需回滚。
  setActiveMode(mode: string, state: AppState): void {
    if (mode !== ConnectionMode.TAILSCALE && mode !== ConnectionMode.WIREGUARD) { return; }
    try {
      if (this.store === undefined) { throw new Error('Product preferences unavailable'); }
      this.store.putSync(CONNECTION_MODE_KEY, mode);
      this.store.flushSync();
      OperationLog.info(`Active mode preference saved: ${mode}`);
    } catch (error) {
      AppErrorReporter.report('协议页记忆保存失败，请重试', error, '操作失败', false);
    }
  }

  setAppearance(mode: string, state: AppState): void {
    if (mode !== AppearanceMode.SYSTEM && mode !== AppearanceMode.LIGHT && mode !== AppearanceMode.DARK) {
      return;
    }
    state.appearanceMode = mode;
    this.applyAppearance(mode);
    OperationLog.info(`Appearance setting changed to ${mode}`);
    try {
      this.store?.putSync(APPEARANCE_MODE_KEY, mode);
      this.store?.flush().catch((error: Error): void => {
        AppErrorReporter.report('外观设置保存失败，请重试', error, '操作失败', false);
      });
    } catch (error) {
      AppErrorReporter.report('外观设置保存失败，请重试', error, '操作失败', false);
    }
  }

  async setBackgroundKeepAlive(enabled: boolean, state: AppState): Promise<boolean> {
    if (state.backgroundKeepAliveSaving || enabled === state.backgroundKeepAliveEnabled) { return true; }
    const previous: boolean = state.backgroundKeepAliveEnabled;
    state.backgroundKeepAliveSaving = true;
    try {
      if (this.store === undefined) { throw new Error('Product preferences unavailable'); }
      this.store.putSync(BACKGROUND_KEEP_ALIVE_KEY, enabled);
      await this.store.flush();
      state.backgroundKeepAliveEnabled = enabled;
      OperationLog.info(`Background keep alive preference changed: ${enabled}`);
      return true;
    } catch (error) {
      try {
        this.store?.putSync(BACKGROUND_KEEP_ALIVE_KEY, previous);
        await this.store?.flush();
      } catch (_) {}
      AppErrorReporter.report('后台保活设置保存失败，请重试', error, '操作失败', false);
      return false;
    } finally {
      state.backgroundKeepAliveSaving = false;
    }
  }

  async setDeviceName(value: string, state: AppState): Promise<boolean> {
    const name: string = value.trim();
    if (name.length === 0) { return false; }
    const previous: string = state.tailscale.deviceName;
    try {
      if (this.store === undefined) { throw new Error('Product preferences unavailable'); }
      this.store.putSync(TAILSCALE_DEVICE_NAME_KEY, name);
      this.store.flushSync();
      state.tailscale.deviceName = name;
      OperationLog.info('Device name setting saved; applies on next connection');
      return true;
    } catch (error) {
      try {
        this.store?.putSync(TAILSCALE_DEVICE_NAME_KEY, previous);
        this.store?.flushSync();
      } catch (_) {}
      AppErrorReporter.report('设备名称保存失败，请重试', error, '操作失败', false);
      return false;
    }
  }

  static readAllowLocalLanAccess(context: common.Context, fallback: boolean): boolean {
    return AppPreferences.readNetworkPreference(context, ALLOW_LOCAL_LAN_ACCESS_KEY, fallback);
  }

  static readAcceptSubnetRoutes(context: common.Context, fallback: boolean): boolean {
    return AppPreferences.readNetworkPreference(context, ACCEPT_SUBNET_ROUTES_KEY, fallback);
  }

  static readUseTailnetDns(context: common.Context, fallback: boolean): boolean {
    return AppPreferences.readNetworkPreference(context, USE_TAILNET_DNS_KEY, fallback);
  }

  // 系统恢复时也读取同一持久值，旧数据没有此字段时沿用系统 DNS。
  static readCustomDns(context: common.Context): string {
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
      const value: preferences.ValueType = store.getSync(CUSTOM_DNS_KEY, '');
      return typeof value === 'string' ? value : '';
    } catch (_) { return ''; }
  }

  private static readNetworkPreference(context: common.Context, key: string, fallback: boolean): boolean {
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
      const value: preferences.ValueType = store.getSync(key, fallback);
      return typeof value === 'boolean' ? value : fallback;
    } catch (_) { return fallback; }
  }

  // 只复制网络配置，避免后续状态刷新覆盖设置页和首页比较用的快照。
  static tailnetNetworkSettings(state: TailscaleState): TailnetNetworkSettings {
    return { allowLocalLanAccess: state.allowLocalLanAccess, acceptSubnetRoutes: state.acceptSubnetRoutes,
      useTailnetDns: state.useTailnetDns, customDns: state.customDns };
  }

  // 比较全部保存值，当前未启用的自定义 DNS 也属于用户配置。
  static sameTailnetNetworkSettings(left: TailnetNetworkSettings, right: TailnetNetworkSettings): boolean {
    return AppPreferences.sameEffectiveTailnetNetworkSettings(left, right) && left.customDns === right.customDns;
  }

  // 使用 Tailnet DNS 时，备用 DNS 的变化不必重连。
  static sameEffectiveTailnetNetworkSettings(left: TailnetNetworkSettings, right: TailnetNetworkSettings): boolean {
    return left.allowLocalLanAccess === right.allowLocalLanAccess && left.acceptSubnetRoutes === right.acceptSubnetRoutes &&
      left.useTailnetDns === right.useTailnetDns && (left.useTailnetDns || left.customDns === right.customDns);
  }

  // 离开设置页时完整落盘，保存失败则保留原值和运行状态。
  setTailnetNetworkSettings(settings: TailnetNetworkSettings, state: AppState): boolean {
    if (state.networkPreferencesSaving) { return false; }
    const previous: TailnetNetworkSettings = AppPreferences.tailnetNetworkSettings(state.tailscale);
    if (AppPreferences.sameTailnetNetworkSettings(previous, settings)) { return true; }
    state.networkPreferencesSaving = true;
    try {
      this.writeTailnetNetworkSettings(settings);
      state.tailscale.allowLocalLanAccess = settings.allowLocalLanAccess;
      state.tailscale.acceptSubnetRoutes = settings.acceptSubnetRoutes;
      state.tailscale.useTailnetDns = settings.useTailnetDns;
      state.tailscale.customDns = settings.customDns;
      OperationLog.info('Tailscale network settings saved');
      return true;
    } catch (error) {
      try { this.writeTailnetNetworkSettings(previous); } catch (_) {}
      AppErrorReporter.report('网络设置保存失败，请重试', error, '操作失败', false);
      return false;
    } finally {
      state.networkPreferencesSaving = false;
    }
  }

  // 保留旧版偏好键，已有用户显式关闭的选项无需迁移。
  private writeTailnetNetworkSettings(settings: TailnetNetworkSettings): void {
    if (this.store === undefined) { throw new Error('Product preferences unavailable'); }
    this.store.putSync(ALLOW_LOCAL_LAN_ACCESS_KEY, settings.allowLocalLanAccess);
    this.store.putSync(ACCEPT_SUBNET_ROUTES_KEY, settings.acceptSubnetRoutes);
    this.store.putSync(USE_TAILNET_DNS_KEY, settings.useTailnetDns);
    this.store.putSync(CUSTOM_DNS_KEY, settings.customDns);
    this.store.flushSync();
  }

  private applyAppearance(mode: string): void {
    if (this.context === undefined) {
      return;
    }
    let colorMode: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
    if (mode === AppearanceMode.LIGHT) {
      colorMode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    } else if (mode === AppearanceMode.DARK) {
      colorMode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    }
    try {
      this.context.getApplicationContext().setColorMode(colorMode);
    } catch (_) {
    }
  }
}
