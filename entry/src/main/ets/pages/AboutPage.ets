import { AppLocalization } from '../localization/AppLocalization';
import { bundleManager, common } from '@kit.AbilityKit';
import { PageScaffold } from '../components/PageScaffold';
import { StatusRow } from '../components/ProductControls';
import { OpenSourceLicensesDialog } from '../components/OpenSourceLicensesDialog';
import { SecurityPatchesDialog } from '../components/SecurityPatchesDialog';
import { AppErrorReporter } from '../services/AppErrorReporter';

const PROJECT_URL: string = 'https://github.com/DreamistW/HomoXnet';
const ISSUES_URL: string = `${PROJECT_URL}/issues`;

@Component
export struct AboutPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @State private versionName: string = '—';
  private licensesDialog: CustomDialogController = new CustomDialogController({
    builder: OpenSourceLicensesDialog(),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    customStyle: true,

  });
  // 弹框由关于页持有，关闭后把键盘焦点交回入口。
  private securityPatchesDialog: CustomDialogController = new CustomDialogController({
    builder: SecurityPatchesDialog(),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    customStyle: true,

    onDidDisappear: (): void => this.restoreSecurityPatchesFocus()
  });

  aboutToAppear(): void {
    void this.loadVersion();
  }

  aboutToDisappear(): void {
    this.securityPatchesDialog.close();
    this.licensesDialog.close();
  }

  private restoreSecurityPatchesFocus(): void {
    try {
      this.getUIContext().getFocusController().requestFocus('about-security-patches');
    } catch (_) {
    }
  }

  private async loadVersion(): Promise<void> {
    try {
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.versionName = info.versionName || '—';
    } catch (_) {
      this.versionName = '—';
    }
  }

  private openPublicLink(url: string): void {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.openLink(url, { appLinkingOnly: false }).catch((error: Error): void => {
      AppErrorReporter.report('无法打开 GitHub', error, '操作失败', false);
    });
  }

  @Builder
  private actionRow(label: string, value: string, controlId: string, action: () => void) {
    Row({ space: 12 }) {
      Text(label)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text(value)
        .fontSize(14)
        .fontColor($r('app.color.brand_primary'))
      Text('›')
        .fontSize(24)
        .fontColor($r('app.color.text_tertiary'))
    }
    .id(controlId)
    .height(56)
    .width('100%')
    .focusable(true)
    .onClick(action)
  }

  @Builder
  private content() {
    Column() {
      StatusRow({ label: this.t('应用版本号'), value: this.versionName })
      Divider().color($r('app.color.border_subtle'))
      this.actionRow(this.t('安全补丁列表'), '', 'about-security-patches',
        (): void => this.securityPatchesDialog.open())
      Divider().color($r('app.color.border_subtle'))
      this.actionRow(this.t('开放源代码许可'), '', 'about-open-source-licenses',
        (): void => this.licensesDialog.open())
      Divider().color($r('app.color.border_subtle'))
      this.actionRow(this.t('GitHub 项目'), PROJECT_URL, 'about-github-project',
        (): void => this.openPublicLink(PROJECT_URL))
      Divider().color($r('app.color.border_subtle'))
      this.actionRow(this.t('问题反馈'), ISSUES_URL, 'about-github-issues',
        (): void => this.openPublicLink(ISSUES_URL))
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 4, bottom: 4 })
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  build() {
    NavDestination() {
      PageScaffold({
        maxWidth: 840,
        content: (): void => {
          this.content()
        }
      })
    }
    .title(this.t('关于'))
  }
}
