import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { AppLocalization } from '../localization/AppLocalization';
import { SECURITY_PATCH_GROUPS, SecurityPatchGroup } from '../models/SecurityPatchCatalog';
import { DialogScaffold } from './DialogScaffold';

// 安全清单只读展示，保持 CVE 与上游公告编号的原始类型。
@CustomDialog
export struct SecurityPatchesDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @State private bodyMaxHeight: number = 360;
  controller: CustomDialogController;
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
    try {
      this.hostWindow?.off('windowSizeChange', this.sizeListener);
    } catch (_) {
    }
    this.hostWindow = undefined;
  }

  // 为标题和关闭按钮保留空间，窄窗或低高度时仅滚动清单。
  private resizeBody(heightPx: number): void {
    if (!this.visible) { return; }
    const heightVp: number = this.getUIContext().px2vp(heightPx);
    this.bodyMaxHeight = Math.max(96, Math.min(420, heightVp - 200));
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
      // 初始约束仍能展示清单，窗口查询失败不影响关闭。
    }
  }

  @Builder
  private dialogContent() {
    Scroll() {
      Column() {
        ForEach(SECURITY_PATCH_GROUPS, (group: SecurityPatchGroup, index: number): void => {
          Column({ space: 6 }) {
            Text(this.t(group.name))
              .id(`security-patches-${group.id}-title`)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            if (group.version.length > 0) {
              Text(group.version)
                .id(`security-patches-${group.id}-version`)
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
            }
            ForEach(group.cves, (cve: string): void => {
              Text(cve)
                .id(`security-patches-${group.id}-${cve}`)
                .fontSize(14)
                .fontFamily('monospace')
                .fontColor($r('app.color.text_primary'))
                .width('100%')
            }, (cve: string): string => cve)
            if (group.advisories.length > 0) {
              ForEach(group.advisories, (advisory: string): void => {
                Text(advisory)
                  .id(`security-patches-${group.id}-${advisory}`)
                  .fontSize(14)
                  .fontFamily('monospace')
                  .fontColor($r('app.color.text_primary'))
                  .width('100%')
              }, (advisory: string): string => advisory)
            }
          }
          .id(`security-patches-module-${group.id}`)
          .width('100%')
          .padding({ top: 12, bottom: 12 })
          if (index < SECURITY_PATCH_GROUPS.length - 1) {
            Divider().color($r('app.color.border_subtle'))
          }
        }, (group: SecurityPatchGroup): string => group.id)
      }
      .width('100%')
    }
    .id('security-patches-scroll')
    .width('100%')
    .constraintSize({ maxHeight: this.bodyMaxHeight })
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)

    Button(this.t('关闭'))
      .id('security-patches-close')
      .width('100%')
      .height(44)
      .fontColor(Color.White)
      .backgroundColor($r('app.color.brand_primary'))
      .onClick((): void => this.controller.close())
  }

  build() {
    DialogScaffold({
      title: this.t('安全补丁列表'),
      content: (): void => this.dialogContent()
    })
    .id('security-patches-dialog')
  }
}
