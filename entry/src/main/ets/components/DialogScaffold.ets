import { AppLocalization } from '../localization/AppLocalization';
import { dialogSurfaceColor } from './DialogMaterial';

@Component
export struct DialogScaffold {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop title: string = '';
  @Prop description: string = '';
  @BuilderParam content: () => void = this.emptyContent;

  @Builder
  private emptyContent() {
  }

  build() {
    Column({ space: 16 }) {
      Text(this.t(this.title))
        .fontSize(20)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      if (this.description.length > 0) {
        Text(this.t(this.description))
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      this.content()
    }
    .id('dialog-scaffold')
    .width('calc(100% - 64vp)')
    .constraintSize({ maxWidth: 560 })
    .padding(24)
    // 沉浸光感可用时半透明玻璃面，配合 systemMaterial 弹窗材质；否则不透明。
    .backgroundColor(dialogSurfaceColor())
    .borderRadius(24)
  }
}
