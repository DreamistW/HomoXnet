import { TailnetSessionState } from '../models/TailnetSessionState';
import { AppLocalization } from '../localization/AppLocalization';
import { WarningIconButton } from './ProductControls';

// 首页账号行只转发操作；选择、授权及生命周期由控制器负责。
@Component
export struct TailnetSessionRow {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @Prop session: TailnetSessionState = new TailnetSessionState();
  @Prop selectionEnabled: boolean = true;
  @Prop warning: string = '';
  onSelect: (selected: boolean) => void = (): void => {};
  onAccountInfo: () => void = (): void => {};
  onSendFiles: () => void = (): void => {};
  onNodeList: () => void = (): void => {};
  onWarning: () => void = (): void => {};

  private isFailurePhase(): boolean {
    return ['error', 'expired', 'loginRequired'].includes(this.session.phase);
  }

  // 图标按钮使用同一个本地化名称作为悬浮提示和朗读标签。
  private actionLabel(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  // 每行进度独立，不借用全局忙碌状态掩盖其他账号的连接结果。
  private statusText(): string {
    const phase: string = this.session.phase;
    if (this.isFailurePhase()) {
      return AppLocalization.text('连接失败', this.appLocale);
    }
    // 运行态错误文本保存的是中文源文案，展示前统一走本地化。
    if (this.session.error.length > 0) { return AppLocalization.text(this.session.error, this.appLocale); }
    const text: string = phase === 'connected' ? '已连接' : phase === 'connecting' ? '连接中' :
      '未连接';
    return AppLocalization.text(text, this.appLocale);
  }

  build() {
    Row({ space: 12 }) {
      Toggle({ type: ToggleType.Checkbox, isOn: this.session.selected })
        .id(`tailnet-select-${this.session.profileId}`)
        .selectedColor($r('app.color.brand_primary'))
        .enabled(this.selectionEnabled)
        .onChange((selected: boolean): void => {
          if (this.selectionEnabled && selected !== this.session.selected) { this.onSelect(selected); }
        })
      Column({ space: 4 }) {
        Text(this.session.displayName)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row({ space: 6 }) {
          if (this.session.phase === 'connecting') {
            LoadingProgress().width(14).height(14)
              .color($r('app.color.brand_primary'))
          }
          Text(this.statusText())
            .fontSize(13)
            .fontColor(this.isFailurePhase() ? $r('app.color.status_danger') :
              this.session.phase === 'connected' ? $r('app.color.brand_primary') : $r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      if (this.warning.length > 0) {
        // 告警徽标与节点列表图标共用 36×36 操作槽位，中心落在同一条垂直轴上。
        Row() {
          WarningIconButton({
            controlId: `tailnet-warning-${this.session.profileId}`,
            isError: this.warning === 'error',
            label: '查看账号提醒',
            onAction: this.onWarning
          })
        }
        .width(36)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
      }
      if (this.session.phase === 'connected') {
        // 信息图标紧贴节点列表图标左侧，仅连接成功账号展示。
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          Image($r('app.media.tailnet_info'))
            .width(20).height(20)
            .fillColor($r('app.color.text_secondary'))
            .accessibilityLevel('no')
        }
        .id(`tailnet-account-info-${this.session.profileId}`)
        .width(36).height(36)
        .bindTips(this.actionLabel('账号信息'))
        .accessibilityText(this.actionLabel('账号信息'))
        .backgroundColor(Color.Transparent)
        .onClick(this.onAccountInfo)
        // 发送入口位于信息与节点列表之间，仅连接成功的账号展示。
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          Image($r('app.media.taildrop_send'))
            .width(20).height(20)
            .fillColor($r('app.color.text_secondary'))
            .accessibilityLevel('no')
        }
        .id(`tailnet-send-files-${this.session.profileId}`)
        .width(36).height(36)
        .bindTips(this.actionLabel('发送文件'))
        .accessibilityText(this.actionLabel('发送文件'))
        .backgroundColor(Color.Transparent)
        .onClick(this.onSendFiles)
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          Image($r('app.media.icon_list'))
            .width(20).height(20)
            .accessibilityLevel('no')
        }
        .id(`tailnet-node-list-${this.session.profileId}`)
        .width(36).height(36)
        .bindTips(this.actionLabel('节点列表'))
        .accessibilityText(this.actionLabel('节点列表'))
        .backgroundColor(Color.Transparent)
        .onClick(this.onNodeList)
      }
    }
    .id(`tailnet-row-${this.session.profileId}`)
    .width('100%')
    .height(64)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 20, right: 20 })
  }
}
