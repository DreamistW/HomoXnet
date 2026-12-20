import { AppLocalization } from '../localization/AppLocalization';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { TailnetPeerState } from '../models/AppState';
import { TailscaleState } from '../models/TailscaleState';
import { TailnetSessionPolicy } from '../models/TailnetSessionState';
import { PageScaffold } from '../components/PageScaffold';
import { TailnetConnectionTestDialog } from '../components/TailnetConnectionTestDialog';
import { pasteboard } from '@kit.BasicServicesKit';

// 右侧图标槽位与首页账号行一致，复制与测试图标并排放在卡片右端。
const PEER_ACTION_SIZE: number = 36;

export class ConnectionTestRouteParam {
  profileId: string = '';
}

// 节点行只订阅实际显示的数据，与弹窗的进度和探测结果分开。
interface PeerListRow {
  name: string;
  ip: string;
  online: boolean;
  tags: string[];
}

@Component
// 连接测试页：列出 tailnet 节点，右侧提供复制地址与连接测试图标；
// 按 Tailnet machine name 显示和排序，测试进度由控制器推进。
export struct ConnectionTestPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink @Watch('syncPeerList') tailscaleState: TailscaleState;
  @Prop @Watch('syncPeerList') profileId: string = '';
  @State private peerRows: PeerListRow[] = [];
  @State private profileConnected: boolean = false;
  private peerListFingerprint: string = '';
  // 只在控制器返回会话身份时打开弹窗；关闭请求必须携带同一个身份。
  onPing: (address: string, profileId: string) => string = (): string => '';
  onCancelPing: (sessionId: string) => void = (): void => {
  };
  private testDialog: CustomDialogController | undefined = undefined;
  // 弹窗打开瞬间捕获的目标，弹窗存活期间不随列表刷新改变。
  private dialogPeerName: string = '';
  private dialogPeerAddress: string = '';
  private dialogSessionId: string = '';
  // 弹窗代次：旧弹窗的消失回调不得取消随后创建的新会话。
  private dialogGeneration: number = 0;

  aboutToAppear(): void {
    this.syncPeerList();
  }

  aboutToDisappear(): void {
    // 离开页面等同关闭弹窗：结束轮次序列并丢弃迟到结果。
    this.dialogGeneration++;
    this.closeTest();
    this.testDialog?.close();
    this.testDialog = undefined;
  }

  // 弹窗关闭（含系统返回、点遮罩或关闭按钮）统一取消剩余轮次。
  private closeTest(): void {
    const sessionId: string = this.dialogSessionId;
    if (sessionId.length === 0) { return; }
    this.dialogSessionId = '';
    this.onCancelPing(sessionId);
  }

  private sessionPeers(): TailnetPeerState[] {
    if (this.profileId.length === 0) { return this.tailscaleState.peers; }
    return this.tailscaleState.sessions.find((session): boolean => session.profileId === this.profileId)?.peers ?? [];
  }

  // 心跳常送来内容相同的新对象；测试状态变化或相同快照不替换渲染数组。
  private syncPeerList(): void {
    const connected: boolean = this.tailscaleState.testProfileConnected(this.profileId);
    if (connected !== this.profileConnected) { this.profileConnected = connected; }
    const rows: PeerListRow[] = this.sessionPeers().map((peer: TailnetPeerState): PeerListRow => ({
      name: TailnetSessionPolicy.deviceDisplayName(peer.dnsName, peer.name) || peer.ip,
      ip: peer.ip,
      online: peer.online,
      tags: peer.tags.map((tag: string): string => tag.startsWith('tag:') ? tag.substring(4) : tag)
    }));
    rows.sort((left: PeerListRow, right: PeerListRow): number => {
      const nameOrder: number = left.name.toLowerCase().localeCompare(right.name.toLowerCase());
      return nameOrder !== 0 ? nameOrder : left.ip.localeCompare(right.ip);
    });
    const fingerprint: string = JSON.stringify(rows);
    if (fingerprint === this.peerListFingerprint) { return; }
    this.peerListFingerprint = fingerprint;
    this.peerRows = rows;
  }

  private copyIp(address: string): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, address);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.getUIContext().getPromptAction().showToast({ message: this.t('IP 已复制') });
    }).catch((error: Error): void => {
      AppErrorReporter.report('复制失败', error, '操作失败', false);
    });
  }

  // 模态弹窗隔离背景操作；按钮外观只由节点和账号的连接状态决定。
  private testEnabled(peer: PeerListRow): boolean {
    return this.profileConnected && peer.online && peer.ip.length > 0;
  }

  private openTest(peer: PeerListRow): void {
    if (!this.tailscaleState.canTestPeer(this.profileId, peer.ip)) { return; }
    // 先作废旧弹窗代次，再关闭它：其消失回调不得取消随后创建的新会话。
    this.dialogGeneration++;
    const previous: CustomDialogController | undefined = this.testDialog;
    this.testDialog = undefined;
    this.dialogSessionId = '';
    previous?.close();
    const sessionId: string = this.onPing(peer.ip, this.profileId);
    // 只认控制器返回的新会话号，不从旧状态推断是否已开始。
    if (sessionId.length === 0) { return; }
    this.dialogPeerName = peer.name;
    this.dialogPeerAddress = peer.ip;
    this.dialogSessionId = sessionId;
    const generation: number = ++this.dialogGeneration;
    this.testDialog = new CustomDialogController({
      builder: TailnetConnectionTestDialog({
        deviceName: this.dialogPeerName,
        address: this.dialogPeerAddress,
        state: this.tailscaleState,
        onCancel: (): void => {
          if (generation === this.dialogGeneration) { this.closeTest(); }
        }
      }),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      customStyle: true,

      // 系统拦截交互式关闭后，先取消序列再显式放行关闭动作。
      onWillDismiss: (action: DismissDialogAction): void => {
        if (generation === this.dialogGeneration) { this.closeTest(); }
        action.dismiss();
      },
      onDidDisappear: (): void => {
        // 旧弹窗消失不得取消新会话；只有当前代次才收尾。
        if (generation !== this.dialogGeneration) { return; }
        this.closeTest();
        this.testDialog = undefined;
      }
    });
    this.testDialog.open();
  }

  @Builder
  private peerCell(peer: PeerListRow, index: number) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        // 设备名与在线/离线同排。Flex + flexShrink 让名称只在过长时收缩，
        // 状态标签紧跟其后；不用 layoutWeight，避免标签被推到行尾。
        Flex({ direction: FlexDirection.Row, alignItems: ItemAlign.Center }) {
          Text(peer.name)
            .id(`tailnet-node-name-${index}`)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
          Text(peer.online ? this.t('在线') : this.t('离线'))
            .id(`tailnet-node-status-${index}`)
            .fontSize(12)
            .margin({ left: 8 })
            .flexShrink(0)
            .fontColor(peer.online ? $r('app.color.status_success') : $r('app.color.text_tertiary'))
        }
        .width('100%')
        Text(peer.ip)
          .id(`tailnet-node-ip-${index}`)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (peer.tags.length > 0) {
          Row({ space: 6 }) {
            ForEach(peer.tags, (tag: string): void => {
              Text(tag)
                .fontSize(11)
                .fontColor($r('app.color.text_secondary'))
                .height(20)
                .padding({ left: 7, right: 7 })
                .backgroundColor($r('app.color.surface_subtle'))
                .borderRadius(4)
                .maxLines(1)
            }, (tag: string): string => tag)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .clip(true)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .justifyContent(FlexAlign.Center)
      .layoutWeight(1)
      // 卡片右侧操作图标：复制地址在左、连接测试在右，与首页账号行同为 36×36 槽位。
      Row({ space: 0 }) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          Image($r('app.media.tailnet_copy'))
            .width(18).height(18)
            .fillColor($r('app.color.text_secondary'))
            .accessibilityLevel('no')
        }
        .id(`tailnet-node-copy-${index}`)
        .width(PEER_ACTION_SIZE).height(PEER_ACTION_SIZE)
        .bindTips(this.t('复制 IP'))
        .accessibilityText(this.t('复制 IP'))
        .backgroundColor(Color.Transparent)
        .onClick((): void => this.copyIp(peer.ip))
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          Image($r('app.media.tailnet_ping'))
            .width(18).height(18)
            .fillColor(peer.online ? $r('app.color.brand_primary') : $r('app.color.text_tertiary'))
            .accessibilityLevel('no')
        }
        .id(`tailnet-node-test-${index}`)
        .width(PEER_ACTION_SIZE).height(PEER_ACTION_SIZE)
        // 离线或账号未连接时禁用；禁用态同时降透明度，图标保持可见。
        .enabled(this.testEnabled(peer))
        .opacity(this.testEnabled(peer) ? 1 : 0.4)
        .bindTips(this.t('连接测试'))
        .accessibilityText(this.t('连接测试'))
        .backgroundColor(Color.Transparent)
        .onClick((): void => this.openTest(peer))
      }
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.End)
    }
    .width('100%')
    .id(`tailnet-node-row-${index}`)
    // 左侧信息组和右侧操作共享同一行中线；标签或大字号可撑高该行。
    .alignItems(VerticalAlign.Center)
    .constraintSize({ minHeight: 72 })
    .padding({ top: 14, bottom: 14 })
  }

  @Builder
  private content() {
    Column({ space: 0 }) {
      if (this.peerRows.length === 0) {
        Text(this.t('暂无节点'))
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding({ top: 14, bottom: 14 })
      } else {
        ForEach(this.peerRows, (peer: PeerListRow, index: number): void => {
          this.peerCell(peer, index)
          if (index < this.peerRows.length - 1) {
            Divider().color($r('app.color.border_subtle'))
          }
        }, (peer: PeerListRow): string => JSON.stringify(peer))
      }
    }
    .width('100%')
    // 收窄卡片边缘留白，节点之间仍由行内边距分隔。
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
    .title(this.t('节点列表'))
    .onBackPressed((): boolean => {
      // 系统返回优先关闭测试弹窗，避免离页时遗留后台序列。
      if (this.dialogSessionId.length > 0) {
        this.closeTest();
        this.testDialog?.close();
        return true;
      }
      return false;
    })
  }
}
