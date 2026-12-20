import { pasteboard } from '@kit.BasicServicesKit';
import { AppLocalization } from '../localization/AppLocalization';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { DialogScaffold } from './DialogScaffold';

// 账号信息弹窗：展示已连接账号的公开身份信息，不读取密钥、认证链接或节点私钥。
// 系统 showDialog 自 API 20 起正文强制居中，因此这里用同一套系统材质弹窗保证内容左对齐。
@CustomDialog
export struct TailnetAccountInfoDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  controller: CustomDialogController;
  // 由首页在打开瞬间捕获快照，弹窗存活期间不随账号列表刷新改变目标。
  @Prop accountId: string = '';
  @Prop deviceName: string = '';
  @Prop ipv4: string = '';
  @Prop ipv6: string = '';
  @Prop domain: string = '';

  private valueOrDash(value: string): string {
    return value.length > 0 ? value : '—';
  }

  private copyValue(value: string, message: string): void {
    if (value.length === 0) { return; }
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.getUIContext().getPromptAction().showToast({ message: this.t(message) });
    }).catch((error: Error): void => {
      AppErrorReporter.report('复制失败', error, '操作失败', false);
    });
  }

  // 每行标签在上、值在下，统一左对齐，长地址按字符换行而不是省略。
  @Builder
  private infoRow(label: string, value: string, controlId: string) {
    Column({ space: 4 }) {
      Text(this.t(label))
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Start)
        .width('100%')
      Text(value)
        .id(controlId)
        .fontSize(15)
        .fontColor($r('app.color.text_primary'))
        .textAlign(TextAlign.Start)
        .width('100%')
        .copyOption(CopyOptions.LocalDevice)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // 动作按钮一行一个上下排列；复制按钮在无对应地址时置灰，避免复制空内容。
  @Builder
  private actionButton(label: string, controlId: string, enabled: boolean, primary: boolean,
    action: () => void) {
    Button(this.t(label))
      .id(controlId)
      .width('100%')
      .height(44)
      .enabled(enabled)
      .fontColor(primary ? Color.White : $r('app.color.text_primary'))
      .backgroundColor(primary ? $r('app.color.brand_primary') : $r('app.color.surface_subtle'))
      .onClick(action)
  }

  @Builder
  private dialogContent() {
    Column({ space: 14 }) {
      this.infoRow('账号 ID', this.valueOrDash(this.accountId), 'tailnet-info-account')
      this.infoRow('设备名称', this.valueOrDash(this.deviceName), 'tailnet-info-device')
      this.infoRow('IPv4 地址', this.valueOrDash(this.ipv4), 'tailnet-info-ipv4')
      this.infoRow('IPv6 地址', this.valueOrDash(this.ipv6), 'tailnet-info-ipv6')
      this.infoRow('域名', this.valueOrDash(this.domain), 'tailnet-info-domain')
      Column({ space: 10 }) {
        this.actionButton('复制 IPv4 地址', 'tailnet-info-copy-ipv4', this.ipv4.length > 0, false,
          (): void => this.copyValue(this.ipv4, 'IPv4 地址已复制'))
        this.actionButton('复制 IPv6 地址', 'tailnet-info-copy-ipv6', this.ipv6.length > 0, false,
          (): void => this.copyValue(this.ipv6, 'IPv6 地址已复制'))
        this.actionButton('复制域名', 'tailnet-info-copy-domain', this.domain.length > 0, false,
          (): void => this.copyValue(this.domain, '域名已复制'))
        this.actionButton('关闭', 'tailnet-info-close', true, true,
          (): void => this.controller.close())
      }
      .width('100%')
    }
    .id('tailnet-account-info-content')
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    DialogScaffold({
      title: this.t('账号信息'),
      content: (): void => this.dialogContent()
    })
    .id('tailnet-account-info-dialog')
  }
}
