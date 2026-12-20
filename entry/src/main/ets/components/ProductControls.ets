import { AppLocalization } from '../localization/AppLocalization';
import { SegmentButton, SegmentButtonOptions } from '@kit.ArkUI';
import { AppState, ConnectionMode, TailnetPeerState } from '../models/AppState';
import { TailscaleState } from '../models/TailscaleState';
import { TailnetSessionPolicy } from '../models/TailnetSessionState';
import { WireGuardState } from '../models/WireGuardState';
import { AppErrorReporter } from '../services/AppErrorReporter';

// 两协议共用同一比例，状态图标保持 56vp，卡片高度为其 150%。
const CONNECTION_INDICATOR_SIZE: number = 56;
const CONNECTION_CARD_HEIGHT: number = CONNECTION_INDICATOR_SIZE * 1.5;

// 首页的普通导航卡片和出口节点选择卡片使用相同的外部高度。
export const NAVIGATION_ROW_HEIGHT: number = 56;

// 统一账号与隧道的感叹号按钮，让提示和朗读使用同一个操作名称。
@Component
export struct WarningIconButton {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @Prop isError: boolean = false;
  @Prop label: string = '';
  controlId: string = '';
  onAction: () => void = (): void => {};

  private actionLabel(): string {
    return AppLocalization.text(this.label, this.appLocale);
  }

  build() {
    Button('!', { type: ButtonType.Circle })
      .id(this.controlId)
      .fontSize(13)
      .fontWeight(FontWeight.Bold)
      .fontColor(Color.White)
      .width(20).height(20)
      .padding(0)
      .backgroundColor(this.isError ? $r('app.color.status_danger') : '#B77900')
      .bindTips(this.actionLabel())
      .accessibilityText(this.actionLabel())
      .onClick(this.onAction)
  }
}

export function formatPeerLabel(peer: TailnetPeerState): string {
  return `${peer.name}(${peer.ip})`;
}

// 隧道状态文案：未连接隧道一律不显示握手时间；失败隧道显示格式化错误文本，
// 并附带“上次握手时间: ”绝对时间（从未握手显示 NA）。等待首次握手时显示“连接中”。
// 已连接时附带“上次握手时间: ”前缀的绝对时间，随核心上报的最新握手自动刷新。
// 隧道携带错误快照时仍可在行尾感叹号弹窗查看完整详情。
export function wireGuardTunnelStatus(locale: string, phase: string, lastHandshakeAt: number,
  stale: boolean, hasError: boolean = false, errorText: string = ''): string {
  const failed: boolean = hasError && phase !== 'connected';
  let label: string;
  if (failed) {
    label = errorText.length > 0 ? AppLocalization.text(errorText, locale) :
      AppLocalization.text('错误', locale);
  } else if (stale) {
    label = AppLocalization.text('状态过期', locale);
  } else if (phase === 'connecting') {
    label = AppLocalization.text('连接中', locale);
  } else if (phase === 'connected') {
    label = AppLocalization.text('已连接', locale);
  } else if (phase === 'configError') {
    label = AppLocalization.text('配置错误', locale);
  } else if (phase === 'stopped') {
    label = AppLocalization.text('已停止', locale);
  } else {
    label = AppLocalization.text('未连接', locale);
  }
  // 已连接与失败行展示握手时间；失败行从未握手显示 NA。
  if (phase !== 'connected' && !failed) {
    return label;
  }
  if (lastHandshakeAt <= 0) {
    if (failed) {
      return `${label}, ${AppLocalization.text('上次握手时间: ', locale)}NA`;
    }
    return `${label}, ${AppLocalization.text('尚未握手', locale)}`;
  }
  const date: Date = new Date(lastHandshakeAt);
  const pad = (value: number): string => value < 10 ? `0${value}` : `${value}`;
  const handshake: string = `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ` +
    `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
  return `${label}, ${AppLocalization.text('上次握手时间: ', locale)}${handshake}`;
}

export class ProductSelectModifier implements AttributeModifier<SelectAttribute> {
  private textColor: ResourceColor;
  private selectedTextColor: ResourceColor;
  private backgroundColor: ResourceColor;

  constructor(textColor: ResourceColor, selectedTextColor: ResourceColor, backgroundColor: ResourceColor) {
    this.textColor = textColor;
    this.selectedTextColor = selectedTextColor;
    this.backgroundColor = backgroundColor;
  }

  applyNormalAttribute(instance: SelectAttribute): void {
    instance.height(48)
      .width('100%')
      .fontColor(this.textColor)
      .selectedOptionFontColor(this.selectedTextColor)
      .backgroundColor(this.backgroundColor);
  }
}

@Component
export struct ConnectionCard {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink @Watch('syncSwitchState') appState: AppState;
  @ObjectLink @Watch('syncSwitchState') tailscaleState: TailscaleState;
  @ObjectLink @Watch('syncSwitchState') wireGuardState: WireGuardState;
  @State private switchChecked: boolean = false;
  @State private switchRequestPending: boolean = false;
  @Prop wireGuardAddress: string = '';
  onConnectionToggle: (isOn: boolean) => void = (): void => {
  };

  aboutToAppear(): void {
    this.syncSwitchState();
  }

  // 外部控制器拒绝请求时，立即按业务状态回绑，避免 Toggle 保留内部勾选。
  private handleConnectionSwitchChange(isOn: boolean): void {
    // 忽略业务状态回绑触发的重复事件，避免把取消后的回弹解释为新请求。
    if (isOn === this.switchChecked || this.switchRequestPending) { return; }
    this.switchChecked = isOn;
    this.switchRequestPending = true;
    this.onConnectionToggle(isOn);
    // 让本地开关先登记用户输入，再在下一轮 UI 任务中回到权威状态。
    setTimeout((): void => {
      this.syncSwitchState();
      this.switchRequestPending = false;
    }, 0);
  }

  private syncSwitchState(): void {
    this.switchChecked = this.activeConnectionEnabled() || this.connectionPreviewActive();
  }

  // 权益检查期间只预显示开关，不把状态卡和隧道行标成已启动。
  private connectionPreviewActive(): boolean {
    return this.appState.connectionPreviewMode === this.appState.activeMode;
  }

  private titleText(): string {
    // WireGuard 开关二态展示：正常态只有“已启动/未启动”，连接中也显示已启动；
    // 全局启动失败（开关已被打回 false）显示“启动失败”，详情由错误弹窗承载。
    if (this.appState.activeMode === ConnectionMode.WIREGUARD) {
      if (this.wireGuardState.connectionEnabled ||
          (this.appState.connectionBusy && this.wireGuardState.connectionPhase === 'connecting')) {
        return this.t('已启动');
      }
      if (this.wireGuardState.connectionPhase === 'error') {
        return this.t('启动失败');
      }
      return this.t('未启动');
    }
    const phase: string = this.tailscaleState.connectionPhase;
    if (phase === 'error') {
      return this.t('连接失败');
    }
    if (phase === 'connecting') {
      return this.t('连接中');
    }
    if (phase === 'connected') {
      return this.t('已连接');
    }
    return this.t('未连接');
  }

  private connectionAvailable(): boolean {
    if (this.appState.activeMode === ConnectionMode.TAILSCALE) {
      return this.tailscaleState.hasSelectedProfiles();
    }
    // WireGuard 需要已配置且至少勾选一条隧道（全不选时开关禁用，不再用
    // 勾选锁限制用户），否则连接开关禁用。
    return this.wireGuardState.configured && !this.wireGuardState.configLoading &&
      this.wireGuardState.selectedCount() > 0;
  }

  private activeConnectionPhase(): string {
    return this.appState.activeMode === ConnectionMode.WIREGUARD ?
      this.wireGuardState.connectionPhase : this.tailscaleState.connectionPhase;
  }

  private activeConnectionEnabled(): boolean {
    return this.appState.activeMode === ConnectionMode.WIREGUARD ?
      this.wireGuardState.connectionEnabled : this.tailscaleState.connectionEnabled;
  }

  // WireGuard 的状态图标跟随总开关，开启后立即着色，各隧道握手状态由列表展示。
  private connectionIndicatorActive(): boolean {
    return this.appState.activeMode === ConnectionMode.WIREGUARD ?
      this.activeConnectionEnabled() : this.tailscaleState.connectionPhase === 'connected';
  }

  private activeIpAddress(): string {
    if (this.appState.activeMode === ConnectionMode.TAILSCALE) {
      return this.tailscaleState.currentIp;
    }
    const separator: number = this.wireGuardAddress.indexOf('/');
    return separator > 0 ? this.wireGuardAddress.substring(0, separator).trim() :
      this.wireGuardAddress.trim();
  }

  // 连接开关可用性：WireGuard 启动中保持可用，让用户可以直接关闭开关取消连接；
  // 断开收尾（stopInProgress）与断开超时等其他忙碌态禁用。Tailscale 维持
  // “连接中禁用”的既有行为。
  private switchEnabled(): boolean {
    if (this.switchRequestPending || this.connectionPreviewActive()) { return false; }
    if (!this.connectionAvailable() || this.appState.protocolSwitchBusy ||
      this.appState.networkPreferencesSaving) {
      return false;
    }
    if (this.appState.activeMode === ConnectionMode.WIREGUARD) {
      return !this.appState.connectionBusy ||
        (this.wireGuardState.connectionPhase === 'connecting' && !this.wireGuardState.stopInProgress);
    }
    return !this.appState.connectionBusy && this.tailscaleState.connectionPhase !== 'connecting';
  }

  build() {
    Row({ space: 20 }) {
      Stack() {
        // WireGuard 的加载动画由隧道行展示，状态卡图标跟随总开关。
        if (this.appState.activeMode === ConnectionMode.TAILSCALE &&
            this.activeConnectionPhase() === 'connecting') {
          LoadingProgress()
            .id('connection-loading')
            .width(44)
            .height(44)
            .color($r('app.color.brand_primary'))
        } else {
          Circle()
            .width(56)
            .height(56)
            .foregroundColor(this.connectionIndicatorActive() ?
              $r('app.color.brand_soft') : $r('app.color.surface_subtle'))
          Circle()
            .width(18)
            .height(18)
            .foregroundColor(this.connectionIndicatorActive() ?
              $r('app.color.status_success') : $r('app.color.text_tertiary'))
        }
      }
      .width(CONNECTION_INDICATOR_SIZE)
      .height(CONNECTION_INDICATOR_SIZE)
      .id('connection-status-indicator')
      Scroll() {
      Column({ space: 6 }) {
        Text(this.titleText())
          .id('connection-status-title')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if ((this.appState.activeMode === ConnectionMode.WIREGUARD &&
            this.tailscaleState.connectionPhase === 'connected') ||
            (this.appState.activeMode === ConnectionMode.TAILSCALE &&
            this.wireGuardState.connectionPhase === 'connected')) {
          Text(this.appState.activeMode === ConnectionMode.WIREGUARD ?
            this.t('已开启 Tailscale，打开开关以切换至 WireGuard') : this.t('已开启 WireGuard，打开开关以切换至 Tailscale'))
            .id('other-protocol-connected')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        if (this.activeConnectionPhase() === 'connected') {
          if (this.appState.activeMode === ConnectionMode.TAILSCALE &&
              TailnetSessionPolicy.hasPartialSuccess(this.tailscaleState.sessions, this.tailscaleState.connectionPhase)) {
            Text(this.t('部分账号连接成功'))
              .id('connection-partial-success-message')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.appState.activeMode === ConnectionMode.TAILSCALE && this.tailscaleState.sessions.length === 0) {
            // 多隧道连接下不存在单一展示地址，连接开关下方不再显示 IP。
            Text(this.activeIpAddress() || '—')
              .id('connection-ip')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.tailscaleState.dnsName || '—')
              .id('connection-dns-name')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.tailscaleState.accountEmail || '—')
              .id('connection-account')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        } else if (this.activeConnectionPhase() === 'error' &&
            this.appState.activeMode === ConnectionMode.TAILSCALE) {
          Button({ type: ButtonType.Normal }) {
            Text(this.t(this.tailscaleState.connectionError))
              .id('connection-error-message')
              .fontSize(13)
              .fontColor($r('app.color.status_danger'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
          .id('connection-error-details')
          .width('100%')
          .padding(0)
          .backgroundColor(Color.Transparent)
          .onClick((): void => AppErrorReporter.reopen(this.tailscaleState))
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      }
      .height(CONNECTION_INDICATOR_SIZE)
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      Toggle({ type: ToggleType.Switch, isOn: this.switchChecked })
        .id('connection-switch')
        .enabled(this.switchEnabled())
        .selectedColor($r('app.color.brand_primary'))
        .onChange((isOn: boolean): void => this.handleConnectionSwitchChange(isOn))
    }
    .id('connection-status-card')
    .width('100%')
    .height(CONNECTION_CARD_HEIGHT)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 20, right: 20, top: 14, bottom: 14 })
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }
}

@Component
export struct ModeSwitcher {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink @Watch('syncSelection') appState: AppState;
  onModeChange: (mode: string) => void = (): void => {
  };

  // SegmentButton 段项数组与选中索引：options 单例复用，选中索引从
  // appState.activeMode 派生，协调器拒绝切换时回弹保持一致。
  // buttonPadding 上下 13vp（整数）：段高 19.2vp 文本行 + 26vp padding
  // ≈ 45.2vp，较系统默认（31vp）提高约 45%（= 25% + 15% 两轮调整）。
  // 配色对齐应用卡片语言：未选中 brand_soft 弱蓝面 + 次级文字，选中
  // brand_primary + 白字；默认系统灰底观感差。
  @State private modeOptions: SegmentButtonOptions = SegmentButtonOptions.capsule({
    buttons: [{ text: 'Tailscale' }, { text: 'WireGuard' }],
    multiply: false,
    buttonPadding: { top: 13, right: 8, bottom: 13, left: 8 },
    backgroundColor: $r('app.color.brand_soft'),
    selectedBackgroundColor: $r('app.color.brand_primary'),
    fontColor: $r('app.color.text_secondary'),
    selectedFontColor: Color.White
  });
  @State private selectedIndexes: number[] = [0];

  aboutToAppear(): void {
    this.syncSelection();
  }

  private selectedIndex(): number {
    return this.appState.activeMode === ConnectionMode.WIREGUARD ? 1 : 0;
  }

  private syncSelection(): void {
    this.selectedIndexes = [this.selectedIndex()];
  }

  build() {
    SegmentButton({
      options: this.modeOptions,
      selectedIndexes: this.selectedIndexes,
      onItemClicked: (index: number): void => {
        if (index === this.selectedIndex()) { return; }
        // 忙碌态协调器会拒绝切换：先回弹选中态再上报，保持视觉一致。
        if (this.appState.connectionBusy || this.appState.protocolSwitchBusy) {
          this.syncSelection();
          return;
        }
        this.selectedIndexes = [index];
        this.onModeChange(index === 0 ? ConnectionMode.TAILSCALE : ConnectionMode.WIREGUARD);
      }
    })
  }
}

@Component
export struct MessageCard {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop message: string = '';
  controlId: string = '';
  onAction: () => void = (): void => {
  };

  build() {
    Row({ space: 12 }) {
      Text(this.t(this.message))
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text('›')
        .fontSize(24)
        .fontColor($r('app.color.brand_primary'))
    }
    .id(this.controlId)
    .width('100%')
    .padding(18)
    .backgroundColor($r('app.color.message_background'))
    .borderRadius(16)
    .border({ width: 1, color: $r('app.color.message_border') })
    .onClick(this.onAction)
  }
}

@Component
export struct OptionRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop label: string = '';
  @Prop value: boolean = false;
  @Prop isEnabled: boolean = true;
  controlId: string = '';
  onToggle: (isOn: boolean) => void = (): void => {
  };

  build() {
    Row({ space: 16 }) {
      Text(this.t(this.label))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.value })
        .id(this.controlId)
        .enabled(this.isEnabled)
        .selectedColor($r('app.color.brand_primary'))
        .onChange((isOn: boolean): void => {
          // Ignore callbacks caused by rebinding a saved value or disabling
          // the switch while its current write/rebuild is in progress.
          if (!this.isEnabled || isOn === this.value) { return; }
          this.onToggle(isOn);
        })
    }
    .width('100%')
    .height(56)
  }
}

@Component
export struct NavigationRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop label: string = '';
  controlId: string = '';
  onNavigate: () => void = (): void => {
  };

  build() {
    Row({ space: 12 }) {
      Text(this.t(this.label))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text('›')
        .fontSize(24)
        .fontColor($r('app.color.text_tertiary'))
        .accessibilityLevel('no')
    }
    .width('100%')
    .height(NAVIGATION_ROW_HEIGHT)
    .padding({ left: 20, right: 20 })
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(14)
    .border({ width: 1, color: $r('app.color.border_subtle') })
    .id(this.controlId)
    .onClick(this.onNavigate)
  }
}

@Component
export struct ActionRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop label: string = '';
  controlId: string = '';
  danger: boolean = false;
  onAction: () => void = (): void => {
  };

  build() {
    Row() {
      Text(this.t(this.label))
        .fontSize(16)
        .fontColor(this.danger ? $r('app.color.status_danger') : $r('app.color.text_primary'))
        .layoutWeight(1)
      Text('›')
        .fontSize(24)
        .fontColor(this.danger ? $r('app.color.status_danger') : $r('app.color.text_tertiary'))
    }
    .width('100%')
    .height(56)
    .padding({ left: 20, right: 20 })
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(14)
    .border({ width: 1, color: $r('app.color.border_subtle') })
    .id(this.controlId)
    .onClick(this.onAction)
  }
}

@Component
export struct LabeledTextInput {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop label: string = '';
  // 父组件负责草稿，刷新及提交清空必须同步到实际输入框。
  @Prop value: string = '';
  @Prop placeholder: string = '';
  password: boolean = false;
  @Prop keyboardOnFocus: boolean = true;
  // 表单提交期间禁用实际输入框，保留父组件控制的文本。
  @Prop inputEnabled: boolean = true;
  // 由表单指定初始焦点，其他输入框继续使用正常焦点顺序。
  initialFocus: boolean = false;
  inputId: string = '';
  onValueChange: (value: string) => void = (): void => {
  };

  build() {
    Column({ space: 8 }) {
      Text(this.t(this.label))
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      TextInput({ text: this.value, placeholder: this.t(this.placeholder) })
        .id(this.inputId)
        .enabled(this.inputEnabled)
        .defaultFocus(this.initialFocus)
        .enableKeyboardOnFocus(this.keyboardOnFocus)
        .type(this.password ? InputType.Password : InputType.Normal)
        .height(48)
        .fontColor($r('app.color.text_primary'))
        .placeholderColor($r('app.color.text_tertiary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .borderRadius(12)
        .onChange(this.onValueChange)
    }
    .width('100%')
  }
}

@Component
export struct StatusRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop label: string = '';
  @Prop value: string = '';

  build() {
    Row({ space: 12 }) {
      Text(this.t(this.label))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text(this.value)
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
    }
    .height(56)
    .width('100%')
  }
}

@Component
export struct WireGuardTunnelRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  @Prop name: string = '';
  @Prop selected: boolean = false;
  @Prop locked: boolean = false;
  @Prop phase: string = '';
  @Prop lastHandshakeAt: number = 0;
  @Prop stale: boolean = false;
  @Prop hasError: boolean = false;
  @Prop errorText: string = '';
  controlId: string = '';
  errorControlId: string = '';
  onToggle: (selected: boolean) => void = (): void => {
  };
  onShowError: () => void = (): void => {
  };

  build() {
    Row({ space: 12 }) {
      Toggle({ type: ToggleType.Checkbox, isOn: this.selected })
        .id(this.controlId)
        .enabled(!this.locked)
        .selectedColor($r('app.color.brand_primary'))
        .onChange((isOn: boolean): void => {
          if (this.locked || isOn === this.selected) { return; }
          this.onToggle(isOn);
        })
      Column({ space: 4 }) {
        Text(this.name)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Row({ space: 6 }) {
          // 仅为正在等待握手的选中隧道显示动画，错误与过期状态优先展示。
          if (this.selected && this.phase === 'connecting' && !this.hasError && !this.stale) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color($r('app.color.brand_primary'))
          }
          Text(wireGuardTunnelStatus(this.appLocale, this.phase, this.lastHandshakeAt, this.stale,
              this.hasError, this.errorText))
            .fontSize(13)
            .fontColor(this.hasError && this.phase !== 'connected' ? $r('app.color.status_danger') :
              (this.phase === 'connected' && !this.stale ? $r('app.color.brand_primary') :
                $r('app.color.text_secondary')))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      // 隧道异常（连接失败/握手失败等）时在行最右侧显示红色感叹号；
      // 点击弹出该隧道的错误详情（复用 AppErrorDialog 宿主与脱敏边界）。
      if (this.hasError) {
        WarningIconButton({
          controlId: this.errorControlId,
          isError: true,
          label: '查看连接错误',
          onAction: this.onShowError
        })
      }
    }
    .width('100%')
    .height(64)
    .padding({ left: 20, right: 20 })
  }
}

// 设置页隧道管理行：只展示名称，编辑/删除按钮在卡片内靠右排列；连接状态仅在首页展示。
@Component
export struct WireGuardTunnelManageRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  @Prop name: string = '';
  controlId: string = '';
  editControlId: string = '';
  deleteControlId: string = '';
  @Prop actionsEnabled: boolean = true;
  onEdit: () => void = (): void => {
  };
  onDelete: () => void = (): void => {
  };

  build() {
    Row({ space: 12 }) {
      Text(this.name)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Button(AppLocalization.text('编辑', this.appLocale))
        .id(this.editControlId)
        .height(32)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontSize(13)
        .fontColor($r('app.color.brand_primary'))
        .enabled(this.actionsEnabled)
        .onClick(this.onEdit)
      Button(AppLocalization.text('删除', this.appLocale))
        .id(this.deleteControlId)
        .height(32)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontSize(13)
        .fontColor($r('app.color.status_danger'))
        .enabled(this.actionsEnabled)
        .onClick(this.onDelete)
    }
    .id(this.controlId)
    .width('100%')
    .height(64)
    .padding({ left: 20, right: 12 })
  }
}

// 设置页隧道行：非多选模式与 WireGuardTunnelManageRow 布局一致（名称 + 编辑/删除）；
// 多选模式在左侧叠加勾选控件，勾选只作用于批量删除，不影响连接选择。
@Component
export struct WireGuardTunnelSettingsRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  @Prop name: string = '';
  @Prop selectable: boolean = false;
  @Prop checked: boolean = false;
  @Prop checkEnabled: boolean = true;
  @Prop actionsEnabled: boolean = true;
  controlId: string = '';
  checkControlId: string = '';
  editControlId: string = '';
  deleteControlId: string = '';
  onToggleCheck: (checked: boolean) => void = (): void => {
  };
  onEdit: () => void = (): void => {
  };
  onDelete: () => void = (): void => {
  };

  build() {
    Row({ space: 12 }) {
      if (this.selectable) {
        Toggle({ type: ToggleType.Checkbox, isOn: this.checked })
          .id(this.checkControlId)
          .selectedColor($r('app.color.brand_primary'))
          .enabled(this.checkEnabled)
          .onChange((isOn: boolean): void => {
            if (isOn === this.checked) { return; }
            this.onToggleCheck(isOn);
          })
      }
      Text(this.name)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Button(AppLocalization.text('编辑', this.appLocale))
        .id(this.editControlId)
        .height(32)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontSize(13)
        .fontColor($r('app.color.brand_primary'))
        .enabled(this.actionsEnabled)
        .onClick(this.onEdit)
      Button(AppLocalization.text('删除', this.appLocale))
        .id(this.deleteControlId)
        .height(32)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontSize(13)
        .fontColor($r('app.color.status_danger'))
        .enabled(this.actionsEnabled)
        .onClick(this.onDelete)
    }
    .id(this.controlId)
    .width('100%')
    .height(64)
    .padding({ left: 20, right: 12 })
  }
}

@Component
export struct WireGuardAllowedIpsRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop value: string = '';

  private lines(): string {
    return this.value.split(',').map((item: string): string => item.trim())
      .filter((item: string): boolean => item.length > 0).join('\n');
  }

  build() {
    Row({ space: 12 }) {
      Text('AllowedIPs')
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text(this.lines() || '—')
        .id('wireguard-allowedips-summary')
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.End)
    }
    .constraintSize({ minHeight: 56 })
    .padding({ top: 12, bottom: 12 })
    .width('100%')
  }
}
