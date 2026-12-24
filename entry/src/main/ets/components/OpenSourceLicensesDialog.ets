import { AppLocalization } from '../localization/AppLocalization';
import { common } from '@kit.AbilityKit';
import { DialogScaffold } from './DialogScaffold';

interface OpenSourceComponent {
  name: string;
  license: string;
  licenseUrl: string;
}

// 许可链接固定到 vpn-cores.lock.json 的实际构建版本；依赖升级时同步核对。
const OPEN_SOURCE_COMPONENTS: OpenSourceComponent[] = [
  {
    name: "libtailscale", license: "BSD-3-Clause",
    licenseUrl: "https://github.com/tailscale/libtailscale/blob/ac7ed43af14e19e1c1810ee9f8319872c6beb412/LICENSE"
  },
  {
    name: "Tailscale (tailscale.com)", license: "BSD-3-Clause",
    licenseUrl: "https://github.com/tailscale/tailscale/blob/v1.106.8/LICENSE"
  },
  {
    name: "wireguard-go", license: "MIT",
    licenseUrl: "https://github.com/tailscale/wireguard-go/blob/037db92a21ff/LICENSE"
  },
  {
    name: "Go \u6807\u51c6\u5e93", license: "BSD-3-Clause",
    licenseUrl: "https://github.com/golang/go/blob/go1.27.5/LICENSE"
  },
  {
    name: "gVisor (netstack)", license: "Apache-2.0 / BSD-3-Clause",
    licenseUrl: "https://github.com/google/gvisor/blob/0303b2605d5e/LICENSE"
  },
  {
    name: "golang.org/x/net", license: "BSD-3-Clause",
    licenseUrl: "https://go.googlesource.com/net/+/refs/tags/v0.62.0/LICENSE"
  },
  {
    name: "golang.org/x/crypto", license: "BSD-3-Clause",
    licenseUrl: "https://go.googlesource.com/crypto/+/refs/tags/v0.59.0/LICENSE"
  },
  {
    name: "golang.org/x/sys", license: "BSD-3-Clause",
    licenseUrl: "https://go.googlesource.com/sys/+/refs/tags/v0.50.0/LICENSE"
  }
];

@CustomDialog
export struct OpenSourceLicensesDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  controller: CustomDialogController;

  private openLicense(url: string): void {
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    context.openLink(url, { appLinkingOnly: false }).catch((): void => {
      this.getUIContext().getPromptAction().showToast({ message: this.t('无法打开许可协议') });
    });
  }

  @Builder
  private dialogContent() {
    Scroll() {
      Column() {
        ForEach(OPEN_SOURCE_COMPONENTS, (component: OpenSourceComponent, index: number): void => {
          Column({ space: 6 }) {
            Text(this.t(component.name))
              .fontSize(16)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            Text(component.license)
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
            Text(this.t('查看许可原文 ›'))
              .fontSize(14)
              .fontColor($r('app.color.brand_primary'))
              .width('100%')
              .onClick((): void => this.openLicense(component.licenseUrl))
          }
          .id(`open-source-license-${index}`)
          .width('100%')
          .padding({ top: 12, bottom: 12 })
          if (index < OPEN_SOURCE_COMPONENTS.length - 1) {
            Divider().color($r('app.color.border_subtle'))
          }
        }, (component: OpenSourceComponent): string => component.name)
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ maxHeight: 420 })

    Button(this.t('关闭'))
      .id('open-source-licenses-close')
      .width('100%')
      .height(44)
      .fontColor(Color.White)
      .backgroundColor($r('app.color.brand_primary'))
      .onClick((): void => this.controller.close())
  }

  build() {
    DialogScaffold({
      title: this.t('开放源代码许可'),
      description: this.t('以下为应用使用的主要开源组件及其许可协议。点击可查看原文。'),
      content: (): void => this.dialogContent()
    })
  }
}
