import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { AppLocalization } from '../localization/AppLocalization';
import { MessageDialogButton, MessageDialogOptions, MessageDialogRequest, MessageDialogState } from '../models/MessageDialogState';
import { OperationLog } from '../services/OperationLog';
import { DialogScaffold } from './DialogScaffold';

// 每个页面持有独立的零尺寸宿主；控制器必须在组件成员赋值以获得 ArkUI 注入。
@Component
export struct MessageDialogHost {
  @ObjectLink @Watch('presentNext') state: MessageDialogState;
  private dialog: CustomDialogController | undefined = undefined;
  private active: boolean = false;
  private sequence: number = 0;
  private selectedIndex: number = -1;
  private closing: boolean = false;

  aboutToAppear(): void {
    this.active = true;
    this.state.attach();
    this.presentNext();
  }

  aboutToDisappear(): void {
    this.active = false;
    const sequence: number = this.sequence;
    const index: number = this.selectedIndex;
    this.sequence = 0;
    this.dialog?.close();
    this.dialog = undefined;
    // 用户已点确认、关闭动画结束前离页时，按已选操作收尾；不能退化成取消丢弃操作。
    if (this.closing && sequence > 0 && index >= 0) {
      this.state.complete(sequence, index);
    }
    this.state.detach();
  }

  // 串行打开；下一步授权、文件选择或路由决策须等上一弹窗退出动画结束。
  private presentNext(): void {
    if (!this.active) { return; }
    const request: MessageDialogRequest | undefined = this.state.current();
    if (this.dialog !== undefined) {
      // 外部取消队列（如 debug 预览收尾）也须关闭正在显示的窗口。
      if (request === undefined && !this.closing) {
        this.closing = true;
        this.selectedIndex = -1;
        this.dialog.close();
      }
      return;
    }
    if (request === undefined) { return; }
    const sequence: number = request.sequence;
    this.sequence = sequence;
    this.selectedIndex = -1;
    this.closing = false;
    try {
      this.dialog = new CustomDialogController({
        builder: MessageDialog({ options: request.options, onSelect: (index: number): void => {
          if (!this.active || this.sequence !== sequence || this.closing) { return; }
          this.closing = true;
          this.selectedIndex = index;
          this.dialog?.close();
        } }),
        autoCancel: request.options.waitingMessage === undefined,
        alignment: DialogAlignment.Center,
        customStyle: true,

        onDidDisappear: (): void => {
          if (!this.active || this.sequence !== sequence) { return; }
          const index: number = this.selectedIndex;
          this.dialog = undefined;
          this.sequence = 0;
          this.state.complete(sequence, index);
          this.presentNext();
        }
      });
      this.dialog.open();
    } catch (_) {
      this.dialog = undefined;
      this.state.complete(sequence, -1);
      OperationLog.warn('Message dialog host unavailable');
    }
  }

  build() { Stack() {}.width(0).height(0) }
}

// 提示、确认和多项选择共用现有脚手架；长正文/多候选可滚动，按钮不被正文挤出。
@CustomDialog
struct MessageDialog {
  controller: CustomDialogController;
  options: MessageDialogOptions = { id: '', title: '', message: '', buttons: [] };
  onSelect: (index: number) => void = (): void => {};
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @State private contentMaxHeight: number = 360;
  @State private waiting: boolean = false;
  private active: boolean = false;
  private hostWindow: window.Window | undefined = undefined;
  private readonly sizeListener: (size: window.Size) => void = (size: window.Size): void => {
    this.resizeContent(size.height);
  };

  aboutToAppear(): void { this.active = true; void this.observeWindow(); }

  aboutToDisappear(): void {
    this.active = false;
    try { this.hostWindow?.off('windowSizeChange', this.sizeListener); } catch (_) {}
    this.hostWindow = undefined;
  }

  // 预留标题、内边距和一排按钮，低高度窗口中正文仍可访问。
  private resizeContent(heightPx: number): void {
    if (!this.active) { return; }
    this.contentMaxHeight = Math.max(64, Math.min(460, this.getUIContext().px2vp(heightPx) - 240));
  }

  private async observeWindow(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const current: window.Window = await window.getLastWindow(context);
      if (!this.active) { return; }
      this.hostWindow = current;
      this.resizeContent(current.getWindowProperties().windowRect.height);
      current.on('windowSizeChange', this.sizeListener);
    } catch (_) { /* 查询失败时保留初始滚动约束，不递归报告弹窗错误。 */ }
  }

  // 等待期间保留同一个弹窗，并阻止重复提交或取消。
  private async select(button: MessageDialogButton, index: number): Promise<void> {
    if (this.waiting) { return; }
    if (button.run === undefined) { this.onSelect(index); return; }
    this.waiting = true;
    let accepted = false;
    try { accepted = await button.run(); } catch (_) {
      OperationLog.warn('Message dialog action failed');
    }
    if (this.active) { this.onSelect(accepted ? index : -1); }
  }

  @Builder
  private actionButton(button: MessageDialogButton, index: number) {
    Button(AppLocalization.text(button.text, this.appLocale))
      .id(`${this.options.id}-button-${index}`)
      .width('100%')
      .constraintSize({ minHeight: 44 })
      .padding({ top: 10, bottom: 10, left: 12, right: 12 })
      .fontSize(16)
      .fontColor(button.primary ? Color.White : (button.color ?? $r('app.color.text_primary')))
      .backgroundColor(button.primary ? (button.color ?? $r('app.color.brand_primary')) : $r('app.color.surface_subtle'))
      .enabled(!this.waiting)
      .onClick((): void => { void this.select(button, index); })
  }

  @Builder
  private content() {
    Scroll() {
      Column({ space: 16 }) {
        if (this.options.message.length > 0) {
          Text(AppLocalization.text(this.options.message, this.appLocale))
            .id(`${this.options.id}-message`)
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .textAlign(TextAlign.Start)
            .width('100%')
            .wordBreak(WordBreak.BREAK_WORD)
        }
        if (this.waiting && this.options.waitingMessage !== undefined) {
          Row({ space: 8 }) {
            LoadingProgress().width(20).height(20)
            Text(AppLocalization.text(this.options.waitingMessage, this.appLocale))
              .id(`${this.options.id}-waiting`)
              .layoutWeight(1)
          }
          .width('100%')
        }
        if (this.options.buttons.length > 2) {
          Column({ space: 10 }) {
            ForEach(this.options.buttons, (button: MessageDialogButton, index: number): void => {
              this.actionButton(button, index)
            }, (_button: MessageDialogButton, index: number): string => index.toString())
          }.width('100%')
        }
      }.width('100%').alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .constraintSize({ maxHeight: this.contentMaxHeight })
    .scrollBar(BarState.Auto)
    if (this.options.buttons.length <= 2) {
      Row({ space: 12 }) {
        ForEach(this.options.buttons, (button: MessageDialogButton, index: number): void => {
          Column() { this.actionButton(button, index) }.layoutWeight(1)
        }, (_button: MessageDialogButton, index: number): string => index.toString())
      }.width('100%')
    }
  }

  build() {
    DialogScaffold({ title: this.options.title, content: (): void => this.content() })
      .id(this.options.id)
  }
}
