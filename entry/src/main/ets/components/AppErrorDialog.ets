import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { AppLocalization } from '../localization/AppLocalization';
import { AppErrorNotice } from '../services/AppErrorReporter';
import { DialogScaffold } from './DialogScaffold';

// 原始异常独立滚动且可选择，关闭操作始终留在正文之外。
@CustomDialog
export struct AppErrorDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  notice: AppErrorNotice = { id: 0, title: '操作失败', message: '', detail: '', showStack: true };
  controller: CustomDialogController;
  @State private bodyMaxHeight: number = 360;
  private visible: boolean = false;
  private hostWindow: window.Window | undefined = undefined;
  private readonly sizeListener: (size: window.Size) => void = (size: window.Size): void => {
    this.resizeBody(size.height);
  };

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  aboutToAppear(): void {
    this.visible = true;
    void this.observeWindow();
  }

  aboutToDisappear(): void {
    this.visible = false;
    try { this.hostWindow?.off('windowSizeChange', this.sizeListener); } catch (_) {}
    this.hostWindow = undefined;
  }

  // 低高度窗口为标题、内边距和关闭按钮预留空间。
  private resizeBody(heightPx: number): void {
    if (!this.visible) { return; }
    this.bodyMaxHeight = Math.max(64, Math.min(460, this.getUIContext().px2vp(heightPx) - 240));
  }

  private async observeWindow(): Promise<void> {
    try {
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const current: window.Window = await window.getLastWindow(context);
      if (!this.visible) { return; }
      this.hostWindow = current;
      this.resizeBody(current.getWindowProperties().windowRect.height);
      current.on('windowSizeChange', this.sizeListener);
    } catch (_) {
      // 查询失败时沿用初始滚动约束，不再创建错误弹框。
    }
  }

  @Builder
  private dialogContent() {
    Scroll() {
      Column({ space: 16 }) {
        Text(this.t(this.notice.message))
          .id('app-error-message')
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        if (this.notice.showStack) {
          Text(this.t('异常信息：'))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
          TextArea({ text: this.notice.detail })
            .id('app-error-detail')
            .fontSize(13)
            .fontFamily('monospace')
            .fontColor($r('app.color.text_primary'))
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .height(Math.max(80, Math.min(180, this.bodyMaxHeight * 0.5)))
            .backgroundColor($r('app.color.surface_subtle'))
            .borderRadius(10)
            .enableKeyboardOnFocus(false)
            .onWillInsert((): boolean => false)
            .onWillDelete((): boolean => false)
          Text(this.t('可前往设置-开发者诊断-导出日志，将日志导出后附加到 GitHub Issues。提交前请检查并移除敏感信息。'))
            .id('app-error-guidance')
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .id('app-error-scroll')
    .width('100%')
    .constraintSize({ maxHeight: this.bodyMaxHeight })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    Button(this.t('知道了'))
      .id('app-error-close')
      .width('100%')
      .height(44)
      .fontColor(Color.White)
      .backgroundColor($r('app.color.brand_primary'))
      .onClick((): void => this.controller.close())
  }

  build() {
    DialogScaffold({ title: this.t(this.notice.title), content: (): void => this.dialogContent() })
      .id('app-error-dialog')
  }
}
