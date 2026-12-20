import { AppLocalization, LanguageMode } from '../localization/AppLocalization';
import { common } from '@kit.AbilityKit';
import { AppearanceMode, AppState } from '../models/AppState';
import { PageScaffold } from '../components/PageScaffold';
import { ProductSelectModifier } from '../components/ProductControls';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { AppScopeState, loadScope, saveScope } from '../network/VpnAppScope';

const SCOPE_MODE_GLOBAL: number = 0;

@Component
export struct GeneralSettingsPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink appState: AppState;
  @Prop desktopCardAdded: boolean = false;
  @Prop taildropNotificationsEnabled: boolean = false;
  @Prop taildropNotificationsPending: boolean = false;
  onKeepAliveChange: (enabled: boolean) => void = (): void => {};
  onRetryKeepAlive: () => void = (): void => {};
  onTaildropNotificationsChange: (enabled: boolean) => void = (): void => {};
  onAppearanceChange: (mode: string) => void = (): void => {};
  onLanguageChange: (mode: string) => void = (): void => {};
  onAddDesktopCard: () => void = (): void => {};
  onDesktopCardPageShow: () => void = (): void => {};
  onDesktopCardPageHide: () => void = (): void => {};
  onOpenScope: () => void = (): void => {};

  @State private scopeMode: number = 0;
  @State private scopeSelectedCount: number = 0;
  @State private scopeReady: boolean = false;
  private scopeLoadFailureReported: boolean = false;

  private filesDir(): string {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return context.filesDir;
  }

  aboutToAppear(): void {
    this.reloadScope();
  }

  private reloadScope(): void {
    const state: AppScopeState | undefined = this.readScope();
    if (state === undefined) { return; }
    this.scopeMode = state.mode;
    this.scopeSelectedCount = state.selected.length;
    this.scopeReady = true;
    this.scopeLoadFailureReported = false;
  }

  private readScope(): AppScopeState | undefined {
    try {
      return loadScope(this.filesDir());
    } catch (error) {
      this.scopeReady = false;
      if (!this.scopeLoadFailureReported) {
        this.scopeLoadFailureReported = true;
        AppErrorReporter.report('读取应用范围失败，请重试', error, '操作失败', false);
      }
      return undefined;
    }
  }

  private changeScopeMode(index: number): void {
    if (!this.scopeReady || index < 0 || index > 2 || index === this.scopeMode) { return; }
    const previous: number = this.scopeMode;
    const loaded: AppScopeState | undefined = this.readScope();
    if (loaded === undefined) { return; }
    const state: AppScopeState = loaded;
    state.mode = index;
    this.scopeMode = index;
    try {
      saveScope(this.filesDir(), state);
    } catch (error) {
      this.scopeMode = previous;
      AppErrorReporter.report('应用范围设置保存失败，请重试', error, '操作失败', false);
      return;
    }
    this.scopeSelectedCount = state.selected.length;
  }

  private scopeModes(): number[] { return [0, 1, 2]; }

  private scopeOptions(): SelectOption[] {
    return [{ value: this.t('全局') }, { value: this.t('仅选定应用') }, { value: this.t('排除选定应用') }];
  }

  private selectedCountText(): string {
    return this.t('已选 %s 个应用'.replace('%s', `${this.scopeSelectedCount}`));
  }

  private appearanceModes(): string[] {
    return [AppearanceMode.SYSTEM, AppearanceMode.LIGHT, AppearanceMode.DARK];
  }

  private languageModes(): string[] {
    return [LanguageMode.SYSTEM, LanguageMode.CHINESE, LanguageMode.ENGLISH];
  }

  private colorOptions(): SelectOption[] {
    return [{ value: this.t('跟随系统') }, { value: this.t('浅色') }, { value: this.t('深色') }];
  }

  private languageOptions(): SelectOption[] {
    return [{ value: this.t('跟随系统') }, { value: this.t('简体中文') }, { value: this.t('英文') }];
  }

  @Builder
  private colorGroup() {
    Column({ space: 8 }) {
      Text(this.t('界面颜色'))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      Select(this.colorOptions())
        .id('appearance-color-select')
        .selected(this.appearanceModes().indexOf(this.appState.appearanceMode))
        .value(this.colorOptions()[this.appearanceModes().indexOf(this.appState.appearanceMode)].value)
        .attributeModifier(new ProductSelectModifier($r('app.color.text_primary'),
          $r('app.color.brand_primary'), $r('app.color.surface_subtle')))
        .optionWidth(OptionWidthMode.FIT_TRIGGER)
        .onSelect((index: number): void => {
          const mode: string | undefined = this.appearanceModes()[index];
          if (mode !== undefined) { this.onAppearanceChange(mode); }
        })
    }
    .width('100%')
  }

  @Builder
  private languageGroup() {
    Column({ space: 8 }) {
      Text(this.t('界面语言'))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      Select(this.languageOptions())
        .id('appearance-language-select')
        .selected(this.languageModes().indexOf(this.appState.languageMode))
        .value(this.languageOptions()[this.languageModes().indexOf(this.appState.languageMode)].value)
        .attributeModifier(new ProductSelectModifier($r('app.color.text_primary'),
          $r('app.color.brand_primary'), $r('app.color.surface_subtle')))
        .optionWidth(OptionWidthMode.FIT_TRIGGER)
        .onSelect((index: number): void => {
          const mode: string | undefined = this.languageModes()[index];
          if (mode !== undefined) { this.onLanguageChange(mode); }
        })
    }
    .width('100%')
  }

  @Builder
  private appScopeGroup() {
    Column({ space: 8 }) {
      Text(this.t('生效范围'))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      Select(this.scopeOptions())
        .id('app-scope-mode-select')
        .selected(this.scopeModes().indexOf(this.scopeMode))
        .value(this.scopeOptions()[this.scopeModes().indexOf(this.scopeMode)].value)
        .enabled(this.scopeReady)
        .attributeModifier(new ProductSelectModifier($r('app.color.text_primary'),
          $r('app.color.brand_primary'), $r('app.color.surface_subtle')))
        .optionWidth(OptionWidthMode.FIT_TRIGGER)
        .onSelect((index: number): void => this.changeScopeMode(index))
      if (this.scopeMode !== SCOPE_MODE_GLOBAL) {
        Row({ space: 12 }) {
          Text(this.t('选择应用'))
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Text(this.selectedCountText())
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
          Text('›')
            .fontSize(24)
            .fontColor($r('app.color.text_tertiary'))
            .accessibilityLevel('no')
        }
        .id('app-scope-select-apps')
        .width('100%')
        .height(48)
        .padding({ left: 12, right: 12 })
        .backgroundColor($r('app.color.surface_subtle'))
        .borderRadius(12)
        .enabled(this.scopeReady)
        .onClick(this.onOpenScope)
      }
    }
    .width('100%')
  }

  @Builder
  // 已加到桌面后置灰，避免重复打开系统卡片管理页。
  private desktopCardGroup() {
    Row({ space: 12 }) {
      Text(this.t('添加桌面卡片'))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      if (this.desktopCardAdded) {
        Button(this.t('已添加'))
          .id('desktop-card-add')
          .enabled(false)
      } else {
        Button(this.t('添加'))
          .id('desktop-card-add')
          .onClick(this.onAddDesktopCard)
      }
    }
    .width('100%')
  }

  @Builder
  private content() {
    Column({ space: 16 }) {
      Column({ space: 12 }) {
        Row({ space: 16 }) {
          Column({ space: 8 }) {
            Text(this.t('后台保活')).fontSize(16).fontColor($r('app.color.text_primary'))
            Text(this.t('通过连接计时通知保持后台运行，删除通知或系统负载过高时连接可能断开'))
              .id('background-keep-alive-description')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.appState.backgroundKeepAliveEnabled })
            .id('background-keep-alive-switch')
            .enabled(!this.appState.backgroundKeepAliveSaving)
            .selectedColor($r('app.color.brand_primary'))
            .onChange(this.onKeepAliveChange)
        }
        .width('100%')
        if (this.appState.backgroundKeepAliveEnabled &&
          (this.appState.backgroundKeepAlivePhase === 'cancelled' ||
            this.appState.backgroundKeepAlivePhase === 'error')) {
          Button(this.t('重新申请'))
            .id('background-keep-alive-retry')
            .onClick(this.onRetryKeepAlive)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      Divider().color($r('app.color.border_subtle'))
      Row({ space: 16 }) {
        Column({ space: 8 }) {
          Text(this.t('接收通知')).fontSize(16).fontColor($r('app.color.text_primary'))
          Text(this.t('在收到来自Tailnet的新文件时发送通知'))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.taildropNotificationsEnabled })
          .id('taildrop-notifications-switch')
          .enabled(!this.taildropNotificationsPending)
          .accessibilityText(this.t('接收通知'))
          .selectedColor($r('app.color.brand_primary'))
          .onChange(this.onTaildropNotificationsChange)
      }
      .width('100%')
      Divider().color($r('app.color.border_subtle'))
      this.desktopCardGroup()
      Divider().color($r('app.color.border_subtle'))
      this.colorGroup()
      Divider().color($r('app.color.border_subtle'))
      this.languageGroup()
      Divider().color($r('app.color.border_subtle'))
      this.appScopeGroup()
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(20)
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  build() {
    NavDestination() {
      PageScaffold({
        maxWidth: 840,
        content: (): void => { this.content() }
      })
    }
    .title(this.t('通用'))
    .onShown((): void => {
      this.onDesktopCardPageShow();
      this.reloadScope();
    })
    .onHidden((): void => this.onDesktopCardPageHide())
  }
}
