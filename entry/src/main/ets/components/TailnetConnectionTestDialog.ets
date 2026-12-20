import { AppLocalization } from '../localization/AppLocalization';
import { TailscaleState } from '../models/TailscaleState';
import { dialogSurfaceColor } from './DialogMaterial';

// 延迟分档上限，单位毫秒；只影响颜色，不影响探测结果。
const GOOD_LATENCY_MS = 100;
const MODERATE_LATENCY_MS = 300;

// 节点连接测试弹窗：左上为设备名与地址，右上为轮次进度与其下方的最新结果，
// 底部关闭按钮随时结束并取消后续轮次。
//
// 弹窗与节点页共享同一个 @Observed 状态，进度按每轮结果刷新。
@CustomDialog
export struct TailnetConnectionTestDialog {
  controller: CustomDialogController;
  // 由页面在打开时传入，存活期间不随列表刷新改变目标。
  deviceName: string = '';
  address: string = '';
  @ObjectLink state: TailscaleState;
  onCancel: () => void = (): void => {
  };

  build() {
    // 复用弹窗玻璃面/圆角语言，但不显示额外标题，避免正文上方出现解释性文案。
    TailnetConnectionTestPanel({
      deviceName: this.deviceName,
      address: this.address,
      tailscaleState: this.state,
      onClose: (): void => {
        // 先取消序列，再关闭窗口；重复关闭保持幂等。
        this.onCancel();
        this.controller.close();
      }
    })
  }
}

// 弹窗主体单独成组件，才能用 @ObjectLink 订阅会话状态并按轮刷新。
@Component
struct TailnetConnectionTestPanel {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop deviceName: string = '';
  @Prop address: string = '';
  @ObjectLink tailscaleState: TailscaleState;
  onClose: () => void = (): void => {
  };

  private total(): number {
    return Math.max(1, this.tailscaleState.testRoundsTotal);
  }

  // 已完成与进行中分开表达：完成显示完成进度，进行中显示当前轮。
  private progressText(): string {
    const total: number = this.total();
    if (this.tailscaleState.testCancelled) { return this.t('已取消'); }
    if (this.tailscaleState.testFinished || !this.tailscaleState.testBusy) {
      return this.t('已完成 %s/%s').replace('%s', `${this.tailscaleState.testRoundsCompleted}`)
        .replace('%s', `${total}`);
    }
    return this.t('测试中(%s/%s)').replace('%s', `${this.tailscaleState.currentRound()}`)
      .replace('%s', `${total}`);
  }

  // 路径文案：直连、中转(地区码或节点名)、节点中转（协议没有名称时）。
  // DERP 地区码由核心统一大写；节点名保持原样，不做大小写变换。
  private pathText(): string {
    const via: string = this.tailscaleState.testVia;
    const relayCode: string = this.tailscaleState.testRelayCode;
    if (via === 'direct') { return this.t('直连'); }
    if (via === 'derp' || via === 'peer-relay') {
      return relayCode.length > 0 ? this.t('中转(%s)').replace('%s', relayCode) : this.t('节点中转');
    }
    return '';
  }

  // 最新一轮结果；失败只显示原因，成功显示「延迟 · 路径」。
  private resultText(): string {
    const error: string = this.tailscaleState.testError;
    if (error.length > 0) {
      return this.t('失败：%s').replace('%s', this.t(error));
    }
    if (this.tailscaleState.testLatencyMs <= 0 && this.tailscaleState.testVia.length === 0) {
      return this.t('等待结果');
    }
    const path: string = this.pathText();
    const latency: string = `${this.tailscaleState.testLatencyMs}ms`;
    return path.length > 0 ? `${latency} · ${path}` : latency;
  }

  // 失败为红色；尚未收到结果时保持默认文本色（有效的 0ms 结果仍为绿色）。
  private resultColor(): ResourceColor {
    if (this.tailscaleState.testError.length > 0) { return $r('app.color.status_danger'); }
    if (this.tailscaleState.testVia.length === 0) { return $r('app.color.text_primary'); }
    const latencyMs: number = this.tailscaleState.testLatencyMs;
    if (latencyMs <= GOOD_LATENCY_MS) { return $r('app.color.status_success'); }
    if (latencyMs <= MODERATE_LATENCY_MS) { return $r('app.color.status_warning'); }
    return $r('app.color.status_danger');
  }

  build() {
    Column({ space: 16 }) {
      Row() {
        // 左：设备名 + 地址。
        Column({ space: 4 }) {
          Text(this.deviceName)
            .id('tailnet-test-dialog-name')
            .fontSize(18)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.address)
            .id('tailnet-test-dialog-address')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        // 右：进度与结果同一个右下对齐列，结果固定在进度下方，不另起整行。
        Column({ space: 4 }) {
          Text(this.progressText())
            .id('tailnet-test-dialog-progress')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.End)
          Row({ space: 6 }) {
            if (this.tailscaleState.testBusy && !this.tailscaleState.testCancelled) {
              LoadingProgress()
                .width(14)
                .height(14)
                .color($r('app.color.brand_primary'))
            }
            Text(this.resultText())
              .id('tailnet-test-dialog-result')
              .fontSize(16)
              .flexShrink(1)
              .fontColor(this.resultColor())
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.End)
        }
        .flexShrink(0)
        .alignItems(HorizontalAlign.End)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Button(this.t('关闭'))
        .id('tailnet-test-dialog-close')
        .width('100%')
        .constraintSize({ minHeight: 44 })
        .fontSize(16)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.brand_primary'))
        .onClick((): void => this.onClose())
    }
    .id('tailnet-test-dialog-content')
    .width('calc(100% - 64vp)')
    .constraintSize({ maxWidth: 480 })
    .padding(24)
    .backgroundColor(dialogSurfaceColor())
    .borderRadius(24)
    .alignItems(HorizontalAlign.Start)
  }
}
