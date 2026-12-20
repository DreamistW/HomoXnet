// 保留原有卡片渐变，在其上绘制矢量品牌图和操作按钮。
// API 23 卡片编译器拒绝点击测试属性，主体与按钮改为不重叠的兄弟区域。
const cardStorage: LocalStorage = new LocalStorage();

@Entry(cardStorage)
@Component
struct VpnStatusCard {
  @LocalStorageProp('mode') private mode: string = 'tailscale';
  @LocalStorageProp('phase') private phase: string = 'disconnected';
  @LocalStorageProp('count') private count: number = 0;
  @LocalStorageProp('setupRequired') private setupRequired: boolean = false;

  private statusLabel(): Resource {
    if (this.phase === 'connected') { return $r('app.string.vpn_card_connected'); }
    if (this.phase === 'connecting') { return $r('app.string.vpn_card_connecting'); }
    if (this.phase === 'disconnecting') { return $r('app.string.vpn_card_disconnecting'); }
    if (this.phase === 'failed') { return $r('app.string.vpn_card_failed'); }
    return $r('app.string.vpn_card_disconnected');
  }

  private connectIcon(): Resource {
    return this.phase === 'failed' ? $r('app.media.vpn_card_retry_icon') : $r('app.media.vpn_card_connect_icon');
  }

  private connectLabel(): Resource {
    return this.phase === 'failed' ? $r('app.string.vpn_card_retry') : $r('app.string.vpn_card_connect_recent');
  }

  // 卡片不支持 bindTips 或 onHover；操作名称由 FormLink 的无障碍标签提供。
  @Builder
  private actionIcon(icon: Resource) {
    Stack({ alignContent: Alignment.Center }) {
      // 用矢量高光和外晕勾勒圆框，避免给按钮中心铺底色。
      Image($r('app.media.vpn_card_action_ring'))
        .width(44)
        .height(44)
        .accessibilityLevel('no')
      Image(icon)
        .width(22)
        .height(22)
        .objectFit(ImageFit.Contain)
        .accessibilityLevel('no')
    }
    .width(44)
    .height(44)
    .backgroundColor(Color.Transparent)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 主体只覆盖按钮以外的区域，点击打开首页。
      FormLink({ action: 'router', abilityName: 'EntryAbility', params: { action: 'openVpnHomeFromCard' } }) {
        Stack({ alignContent: Alignment.TopEnd }) {
          Image($r('app.media.vpn_card_brand'))
            .width('76%')
            .height('76%')
            .objectFit(ImageFit.Contain)
            .margin({ top: 26, right: 3 })
            .accessibilityLevel('no')
          Column({ space: 3 }) {
            Text(this.statusLabel())
              .fontSize(21)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.vpn_card_text'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.phase !== 'disconnected') {
              Text(this.mode === 'wireguard' ? 'WireGuard' : 'Tailscale')
                .fontSize(13)
                .fontColor($r('app.color.vpn_card_text'))
                .maxLines(1)
            }
            if (this.phase === 'connected' && this.mode === 'wireguard' && this.count > 1) {
              Text($r('app.string.vpn_card_tunnel_count', this.count))
                .fontSize(12)
                .fontColor($r('app.color.vpn_card_text'))
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding(14)
        }
        .width('100%')
        .height('100%')
      }
      .width('100%')
      .height('100%')

      Stack() {
        if (this.phase === 'connecting' || this.phase === 'disconnecting') {
          this.actionIcon($r('app.media.vpn_card_pending_icon'))
        } else if (this.phase === 'connected') {
          FormLink({ action: 'call', abilityName: 'EntryAbility', params: { method: 'disconnectVpnFromCard' } }) {
            this.actionIcon($r('app.media.vpn_card_disconnect_icon'))
          }
          .accessibilityText($r('app.string.vpn_card_disconnect'))
        } else if (this.setupRequired) {
          FormLink({ action: 'router', abilityName: 'EntryAbility', params: { action: 'showRecentConnectionSetup' } }) {
            this.actionIcon(this.connectIcon())
          }
          .accessibilityText(this.connectLabel())
        } else {
          FormLink({ action: 'call', abilityName: 'EntryAbility', params: { method: 'connectVpnFromCard' } }) {
            this.actionIcon(this.connectIcon())
          }
          .accessibilityText(this.connectLabel())
        }
      }
      .width(44)
      .height(44)
      // 2×2 卡片内容区约 158 vp；按钮贴左下，不覆盖右上品牌图。
      .position({ left: 14, bottom: 14 })
    }
    .width('100%')
    .height('100%')
    .linearGradient({ angle: 145, colors: [[$r('app.color.vpn_card_start'), 0],
      [$r('app.color.vpn_card_end'), 1]] })
    .clip(true)
  }
}
