import { AppLocalization } from '../localization/AppLocalization';
import { deviceInfo } from '@kit.BasicServicesKit';
import { getDroppedWireGuardFile } from '../wireguard/WireGuardConfigFile';
import { AppState, ConnectionMode, TailnetPeerState } from '../models/AppState';
import { TailscaleState } from '../models/TailscaleState';
import { TailnetSessionState, TailnetSessionPolicy, TailnetRouteChoice } from '../models/TailnetSessionState';
import { TailnetSessionRow } from '../components/TailnetSessionRow';
import { WireGuardState, WireGuardTunnelState } from '../models/WireGuardState';
import {
  ConnectionCard,
  formatPeerLabel,
  ModeSwitcher,
  NAVIGATION_ROW_HEIGHT,
  ProductSelectModifier,
  StatusRow,
  WireGuardAllowedIpsRow,
  WireGuardTunnelRow,
  NavigationRow
} from '../components/ProductControls';
import { PageScaffold } from '../components/PageScaffold';
import { AppRoutes, TaildropSendRouteParam } from '../navigation/AppRoutes';
import { OperationLog } from '../services/OperationLog';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { TailnetAccountInfoDialog } from '../components/TailnetAccountInfoDialog';
import { MessageDialogHost } from '../components/MessageDialogHost';
import { MessageDialogButton, MessageDialogState } from '../models/MessageDialogState';
import { TailnetAddDialog } from './TailscaleSettingsPage';

class TailnetNodeListRouteParam {
  profileId: string = '';
}

@Component
export struct HomePage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink appState: AppState;
  @ObjectLink tailscaleState: TailscaleState;
  @Prop @Watch('showRouteConflict') routeConflictKey: string = '';
  onRouteChoice: (choice: TailnetRouteChoice) => void = (): void => {};
  private routeDialogOpen: boolean = false;
  private routeChoiceSubmitted: boolean = false;
  private accountInfoDialog: CustomDialogController | undefined = undefined;
  private addProfileDialog: CustomDialogController | undefined = undefined;
  private addDialogGeneration: number = 0;
  onAddProfile: (key: string, web: boolean) => Promise<void> = async (): Promise<void> => {};
  onCancelAddProfile: () => void = (): void => {};

  // 首页和设置页使用同一授权弹窗与多账号接口，取消时仅清理当前弹窗的会话。
  private openAddProfileDialog(mode: string): void {
    const generation: number = ++this.addDialogGeneration;
    if (this.addProfileDialog !== undefined) { this.onCancelAddProfile(); }
    this.addProfileDialog?.close();
    this.addProfileDialog = new CustomDialogController({
      builder: TailnetAddDialog({ mode, profileId: '',
        onAuthorize: async (_profileId: string, key: string, web: boolean): Promise<void> =>
          this.onAddProfile(key, web),
        onCancel: (): void => {
          if (generation === this.addDialogGeneration) { this.onCancelAddProfile(); }
        } }),
      autoCancel: false, alignment: DialogAlignment.Center, customStyle: true
    });
    this.addProfileDialog.open();
  }
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  // 账号信息弹窗按打开瞬间的快照构造；IPv4/IPv6 与到期格式在模型层统一处理。
  private showAccountInfo(session: TailnetSessionState): void {
    const ipv4: string = session.currentIpv4.length > 0 ? session.currentIpv4 :
      TailnetSessionPolicy.firstAddress(session.currentIp, false);
    const ipv6: string = session.currentIpv6.length > 0 ? session.currentIpv6 :
      TailnetSessionPolicy.firstAddress(session.currentIp, true);
    this.accountInfoDialog?.close();
    this.accountInfoDialog = new CustomDialogController({
      builder: TailnetAccountInfoDialog({
        accountId: session.accountId,
        deviceName: TailnetSessionPolicy.deviceDisplayName(session.dnsName, session.deviceName),
        ipv4,
        ipv6,
        domain: session.dnsName
      }),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.accountInfoDialog.open();
  }

  // 发送入口直接压入发送页；不再经过账号信息弹窗。
  private openTaildropSend(profileId: string): void {
    if (profileId.length === 0) { return; }
    const route: TaildropSendRouteParam = new TaildropSendRouteParam();
    route.profileId = profileId;
    this.pathStack.pushPath({ name: AppRoutes.TAILDROP_SEND, param: route });
  }

  // 离开首页时关闭弹窗，避免控制器持有已销毁页面的回调。
  aboutToDisappear(): void {
    ++this.addDialogGeneration;
    this.addProfileDialog?.close();
    this.addProfileDialog = undefined;
    this.onCancelAddProfile();
    this.accountInfoDialog?.close();
    this.accountInfoDialog = undefined;
  }

  // 每次只展示一个网段，退出动画结束后再呈现剩余冲突。
  private showRouteConflict(): void {
    if (this.routeDialogOpen || this.tailscaleState.routeConflicts.length === 0) { return; }
    const conflict: TailnetRouteChoice = this.tailscaleState.routeConflicts[0];
    const buttons: MessageDialogButton[] = conflict.candidates.map((id: string): MessageDialogButton => ({
      text: this.tailscaleState.sessions.find((session: TailnetSessionState): boolean => session.profileId === id)?.displayName || id,
      color: $r('app.color.brand_primary')
    }));
    buttons.push({ text: this.t('不路由') });
    this.routeDialogOpen = true;
    this.routeChoiceSubmitted = false;
    this.messageDialogs.show({
      id: 'tailnet-route-conflict-dialog', title: conflict.prefix, message: '', buttons
    }).then((result): void => {
      if (result.index >= 0) {
        this.submitRouteChoice(conflict, conflict.candidates[result.index] ?? '');
      }
      this.routeDialogOpen = false;
      if (this.routeChoiceSubmitted) { this.showRouteConflict(); }
    });
  }

  private submitRouteChoice(conflict: TailnetRouteChoice, owner: string): void {
    try {
      this.onRouteChoice({ prefix: conflict.prefix, candidates: conflict.candidates.slice(), owner });
      this.routeChoiceSubmitted = true;
    } catch (error) { AppErrorReporter.report('路由选择失败', error, '操作失败', false); }
  }
  @ObjectLink wireGuardState: WireGuardState;
  @Prop wireGuardAddress: string = '';
  @Prop wireGuardEndpoint: string = '';
  @Prop wireGuardAllowedIps: string = '';
  @Prop wireGuardDns: string = '';
  pathStack: NavPathStack = new NavPathStack();
  onConnectionToggle: (isOn: boolean) => void = (): void => {
  };
  onTailnetSelectionChange: (ids: string[], closeExit?: boolean) => void = (): void => {};
  onExitSelection: (profileId: string, address: string) => void = (): void => {};

  // 逐行与全不选共用确认；点取消不提交任何选择或出口变更。
  private requestTailnetSelection(ids: string[]): void {
    const exit: string = this.tailscaleState.selectedExitProfileId;
    if (exit.length === 0 || ids.includes(exit)) { this.onTailnetSelectionChange(ids); return; }
    const next: string[] = ids.slice();
    this.messageDialogs.show({
      id: 'tailnet-exit-disconnect-dialog',
      title: this.t('断开'),
      message: this.t('断开该 tailnet 会同时关闭出口，默认公网恢复直连'),
      buttons: [{ text: this.t('取消') }, { text: this.t('断开'), primary: true }]
    }).then((result): void => {
      if (result.index === 1) { this.onTailnetSelectionChange(next, true); }
    });
  }

  // “关闭”在这里表示不路由出口（英文 Off），与弹窗的 Close 区分。
  private exitOffText(): string {
    return AppLocalization.keyText('ui_exit_off', '关闭', this.appLocale);
  }

  private connectedExitSessions(): TailnetSessionState[] {
    if (!this.tailscaleState.connectionEnabled || this.tailscaleState.connectionPhase !== 'connected') { return []; }
    return this.tailscaleState.sessions.filter((session: TailnetSessionState): boolean =>
      session.selected && session.phase === 'connected' &&
      session.peers.some((peer: TailnetPeerState): boolean => peer.exitNodeOption && peer.online));
  }

  private exitOffSelected(): boolean {
    return this.tailscaleState.selectedExitProfileId.length === 0 &&
      this.tailscaleState.selectedExitNodeAddress.length === 0;
  }

  private isExitPeerSelected(session: TailnetSessionState, peer: TailnetPeerState): boolean {
    return this.tailscaleState.selectedExitProfileId === session.profileId &&
      this.tailscaleState.selectedExitNodeAddress === peer.ip;
  }

  // 系统级联菜单锚定出口设置行，第一层账号、第二层节点，不创建模态弹窗。
  @Builder
  private exitMenu() {
    Menu() {
      MenuItem({ content: this.exitOffText(),
        endIcon: this.exitOffSelected() ? $r('app.media.tailnet_menu_check') : undefined })
        .id('tailnet-exit-off')
        .onClick((): void => this.onExitSelection('', ''))
      ForEach(this.connectedExitSessions(),
        (session: TailnetSessionState): void => {
          MenuItem({ content: session.displayName, endIcon: $r('app.media.tailnet_submenu_arrow'),
            builder: (): void => this.exitPeerMenu(session) })
            .id(`tailnet-exit-account-${session.profileId}`)
        }, (session: TailnetSessionState): string => `${session.profileId}:${session.selected}:${session.phase}:` +
          `${this.tailscaleState.connectionEnabled}:${this.tailscaleState.connectionPhase}:` +
          `${this.tailscaleState.selectedExitProfileId}:${this.tailscaleState.selectedExitNodeAddress}:` +
          `${JSON.stringify(session.peers)}`)
    }
  }

  @Builder
  private exitPeerMenu(session: TailnetSessionState) {
    Menu() {
      ForEach(session.peers.filter((peer: TailnetPeerState): boolean => peer.exitNodeOption && peer.online),
        (peer: TailnetPeerState): void => {
          MenuItem({ content: formatPeerLabel(peer),
            endIcon: this.isExitPeerSelected(session, peer) ? $r('app.media.tailnet_menu_check') : undefined })
            .id(`tailnet-exit-peer-${session.profileId}-${peer.ip}`)
            .onClick((): void => this.onExitSelection(session.profileId, peer.ip))
        }, (peer: TailnetPeerState): string => `${session.profileId}:${peer.ip}:${peer.online}:` +
          `${peer.exitNodeOption}:${this.tailscaleState.selectedExitProfileId}:` +
          `${this.tailscaleState.selectedExitNodeAddress}:${session.phase}:${session.selected}`)
      if (!session.peers.some((peer: TailnetPeerState): boolean => peer.exitNodeOption && peer.online)) {
        MenuItem({ content: this.t('出口节点不可用') }).enabled(false)
      }
    }
  }
  @Prop tailnetSelectionEnabled: boolean = false;

  // 详情使用捕获的账号快照，不把其他账号的节点列表混入当前行。
  private showTailnetDetails(session: TailnetSessionState): void {
    const peers: string = session.peers.map((peer: TailnetPeerState): string =>
      `${peer.name} (${peer.accessIp || peer.ip})`).join('\n');
    void this.messageDialogs.show({
      id: 'tailnet-details-dialog',
      title: session.displayName,
      message: [session.currentIp, session.dnsName, peers].filter((part: string): boolean => part.length > 0).join('\n'),
      buttons: [{ text: this.t('确定'), primary: true }]
    });
  }

  // Date.toString 使用设备本地日期、时间和 GMT 偏移，不将 UTC 时间误标为当地时间。
  private showTailnetWarning(session: TailnetSessionState): void {
    const showExpiry: boolean = TailnetSessionPolicy.showAuthorizationExpiryDate(session, Date.now());
    const expiry: string = showExpiry && session.keyExpiresAt > 0 ?
      new Date(session.keyExpiresAt).toString() : '';
    const buttons: MessageDialogButton[] = [{ text: this.t('确定'), primary: true }];
    if (this.warningRequiresLogin(session)) {
      buttons.push({ text: this.t('重新登录'), color: $r('app.color.brand_primary') });
    }
    const failureDetail: string = session.errorDetail.length > 0 ? session.errorDetail : session.error;
    const detail: string = failureDetail.length > 0 ? `\n\n${this.t('异常信息：')}\n${failureDetail}` : '';
    const reason: string = session.phase === 'error' ? '连接失败' :
      TailnetSessionPolicy.authorizationReason(session, Date.now());
    const accountId: string = session.accountId.length > 0 ? session.accountId :
      session.profileId.length > 0 ? session.profileId : this.t('授权状态未知');
    this.messageDialogs.show({ id: 'tailnet-home-warning-dialog', title: this.t('账号异常'),
      message: `${this.t(reason)}\n${this.t('账号 ID')}: ${accountId}` +
        detail + (expiry.length > 0 ? `\n${expiry}` : ''),
      buttons }).then((result): void => {
        if (result.index !== 1) { return; }
        this.tailscaleState.requestedAuthorizationProfileId = session.profileId;
        this.pathStack.pushPath({ name: AppRoutes.TAILSCALE_SETTINGS });
      });
  }

  private warningRequiresLogin(session: TailnetSessionState): boolean {
    return this.warningForSession(session).length > 0;
  }

  private warningForSession(session: TailnetSessionState): string {
    return TailnetSessionPolicy.warning(session, Date.now());
  }

  // 所有选择入口统一构造集合，出口确认由所属控制器统一处理。
  private selectTailnet(profileId: string, selected: boolean): void {
    if (!this.tailnetSelectionEnabled) { return; }
    this.requestTailnetSelection(this.tailscaleState.sessions
      .filter((session: TailnetSessionState): boolean => session.profileId === profileId ? selected : session.selected)
      .map((session: TailnetSessionState): string => session.profileId));
  }

  private allTailnetSessionsSelected(): boolean {
    return this.tailscaleState.sessions.every((session: TailnetSessionState): boolean => session.selected);
  }

  @Builder
  private tailnetSessions() {
    Column() {
      Row({ space: 8 }) {
        Button(this.t(this.allTailnetSessionsSelected() ? '全不选' : '全选'))
          .id('tailnet-bulk-select')
          .height(32)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .fontColor($r('app.color.brand_primary'))
          .enabled(this.tailnetSelectionEnabled)
          .onClick((): void => {
            const all: boolean = this.allTailnetSessionsSelected();
            this.requestTailnetSelection(all ? [] : this.tailscaleState.sessions
              .map((session: TailnetSessionState): string => session.profileId));
          })
        Button(this.t('管理 tailnet'))
          .id('tailnet-manage')
          .height(32)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .fontColor($r('app.color.brand_primary'))
          .onClick((): void => this.pathStack.pushPath({ name: AppRoutes.TAILSCALE_SETTINGS }))
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceBetween)
      .padding({ left: 20, right: 12, top: 12, bottom: 12 })
      ForEach(this.tailscaleState.sessions, (session: TailnetSessionState): void => {
        TailnetSessionRow({
          session,
          selectionEnabled: this.tailnetSelectionEnabled,
          warning: TailnetSessionPolicy.warning(session, Date.now()),
          onSelect: (selected: boolean): void => this.selectTailnet(session.profileId, selected),
          onAccountInfo: (): void => this.showAccountInfo(session),
          onSendFiles: (): void => this.openTaildropSend(session.profileId),
          onNodeList: (): void => {
            const route: TailnetNodeListRouteParam = new TailnetNodeListRouteParam();
            route.profileId = session.profileId;
            this.pathStack.pushPath({ name: AppRoutes.CONNECTION_TEST, param: route });
          },
          onWarning: (): void => this.showTailnetWarning(session)
        })
      }, (session: TailnetSessionState): string => `${session.profileId}:${session.selected}:${session.phase}:` +
        `${session.error}:${session.errorDetail}:${session.accountId}:${session.keyExpiresAt}:${session.currentIp}:` +
        `${session.dnsName}:${session.deviceName}:` +
        `${TailnetSessionPolicy.warning(session, Date.now())}:${JSON.stringify(session.peers)}`)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  onModeChange: (mode: string) => void = (): void => {
  };
  onTailnetWebLogin: () => void = (): void => {
  };
  onOpenWireGuardConfig: () => void = (): void => {
  };
  onImportWireGuardConfig: () => void = (): void => {};
  onDropWireGuardConfig: (uri: string) => void = (): void => {};
  onWireGuardConnectionToggle: (isOn: boolean) => void = (): void => {
  };
  onWireGuardSelectionChange: (ids: string[]) => void = (): void => {
  };
  // 首页隧道勾选锁：协议切换、断开收尾与配置加载期锁定；启动中改选由控制器
  // 取消当次启动并按新选择重启。
  private selectionLocked(): boolean {
    return this.appState.protocolSwitchBusy || this.wireGuardState.configLoading ||
      this.wireGuardState.stopInProgress;
  }

  private toggleTunnel(tunnel: WireGuardTunnelState, selected: boolean): void {
    if (this.selectionLocked()) { return; }
    // 允许全不选：0 选择时连接开关自动禁用，不额外限制勾选。
    const ids: string[] = this.wireGuardState.tunnels
      .filter((item: WireGuardTunnelState): boolean => item.id === tunnel.id ? selected : item.selected)
      .map((item: WireGuardTunnelState): string => item.id);
    this.onWireGuardSelectionChange(ids);
  }

  private allTunnelsSelected(): boolean {
    return this.wireGuardState.tunnels.length > 1 &&
      this.wireGuardState.selectedCount() === this.wireGuardState.tunnels.length;
  }

  // 全不选仍可保存空选择并停止连接。
  private selectAllEnabled(): boolean {
    return !this.selectionLocked() && this.wireGuardState.tunnels.length >= 2;
  }

  private toggleAllTunnels(): void {
    if (!this.selectAllEnabled()) { return; }
    const ids: string[] = this.allTunnelsSelected() ? [] :
      this.wireGuardState.tunnels.map((item: WireGuardTunnelState): string => item.id);
    this.onWireGuardSelectionChange(ids);
  }

  private handleConnectionToggle(isOn: boolean): void {
    if (!isOn) {
      if (this.appState.activeMode === ConnectionMode.TAILSCALE) {
        this.onConnectionToggle(false);
      } else {
        this.onWireGuardConnectionToggle(false);
      }
      return;
    }
    if (this.appState.activeMode === ConnectionMode.TAILSCALE) {
      if (!this.tailscaleState.hasSelectedProfiles()) {
        this.tailscaleState.connectionEnabled = false;
        return;
      }
      this.onConnectionToggle(true);
      return;
    }
    if (!this.wireGuardState.configured) {
      this.wireGuardState.connectionEnabled = false;
      this.onOpenWireGuardConfig();
      return;
    }
    if (this.wireGuardState.selectedCount() === 0) {
      this.wireGuardState.connectionEnabled = false;
      AppErrorReporter.report('请至少选择一条 WireGuard 隧道', new Error('empty selection'), '操作失败', false);
      return;
    }
    this.onWireGuardConnectionToggle(true);
  }

  private exitNodePeers(): TailnetPeerState[] {
    return this.tailscaleState.peers.filter((peer: TailnetPeerState): boolean =>
      peer.online && peer.exitNodeOption);
  }

  private exitNodeOptions(): SelectOption[] {
    const options: SelectOption[] = [{ value: this.exitOffText() }];
    const peers: TailnetPeerState[] = this.exitNodePeers();
    for (let index: number = 0; index < peers.length; index++) {
      options.push({ value: formatPeerLabel(peers[index]) });
    }
    return options;
  }

  private selectedExitNodeIndex(): number {
    const peers: TailnetPeerState[] = this.exitNodePeers();
    for (let index: number = 0; index < peers.length; index++) {
      if (peers[index].ip === this.tailscaleState.selectedExitNodeAddress) {
        return index + 1;
      }
    }
    return 0;
  }

  private selectedExitNodeText(): string {
    const index: number = this.selectedExitNodeIndex();
    return this.exitNodeOptions()[index].value.toString();
  }

  // 按账号和地址找到出口名称，避免不同 tailnet 中相同 IP 串用名称。
  private selectedExitLabel(): string {
    const address: string = this.tailscaleState.selectedExitNodeAddress;
    if (address.length === 0) { return this.exitOffText(); }
    const owner: TailnetSessionState | undefined = this.tailscaleState.sessions.find(
      (session: TailnetSessionState): boolean => session.profileId === this.tailscaleState.selectedExitProfileId);
    const peer: TailnetPeerState | undefined = owner?.peers.find(
      (item: TailnetPeerState): boolean => item.ip === address);
    return peer !== undefined && peer.name.length > 0 ? `${peer.name}(${address})` : address;
  }

  @Builder
  private tailnetLoginActions() {
    Row({ space: 12 }) {
      Button(this.tailscaleState.webLoginOpening ? this.t('正在打开…') : this.t('网页登录'))
        .id('tailscale-web-login-entry')
        .layoutWeight(1)
        .height(44)
        .enabled(!this.appState.connectionBusy && !this.tailscaleState.webLoginOpening)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.brand_primary'))
        .onClick((): void => this.openAddProfileDialog('web'))
      Button(this.t('使用授权码'))
        .id('tailscale-auth-key-entry')
        .layoutWeight(1)
        .height(44)
        .enabled(!this.appState.connectionBusy)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .onClick((): void => this.openAddProfileDialog('key'))
    }
    .width('100%')
  }

  @Builder
  private setupCardCopy(tailscale: boolean, visible: boolean) {
    Column({ space: 14 }) {
      Text(this.t(tailscale ? '登录以使用Tailscale' : '配置 WireGuard'))
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
      Text(this.t(tailscale ? '选择网页登录，或使用授权码完成设备认证。' : '手动填写连接信息，或导入 .conf 配置文件。'))
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
    }
    .width('100%')
    .visibility(visible ? Visibility.Visible : Visibility.Hidden)
  }

  @Builder
  private wireGuardSetupActions() {
    Row({ space: 12 }) {
      Button(this.t('手动填写'))
        .id('wireguard-manual-entry')
        .layoutWeight(1)
        .height(44)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.brand_primary'))
        .onClick(this.onOpenWireGuardConfig)
      Button(this.t('导入配置文件'))
        .id('wireguard-import-entry')
        .layoutWeight(1)
        .height(44)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .onClick(this.onImportWireGuardConfig)
    }
    .width('100%')
    .enabled(!this.appState.connectionBusy && !this.wireGuardState.configLoading)
  }

  // 两种引导共用布局，按较高的文案预留空间，窄窗口换行时也保持等高。
  @Builder
  private setupCard(tailscale: boolean) {
    Column({ space: 14 }) {
      Stack({ alignContent: Alignment.TopStart }) {
        this.setupCardCopy(true, tailscale)
        this.setupCardCopy(false, !tailscale)
      }
      .width('100%')
      if (tailscale) {
        this.tailnetLoginActions()
      } else {
        this.wireGuardSetupActions()
      }
    }
    .id(tailscale ? 'tailscale-login-card' : 'wireguard-setup-card')
    .width('100%')
    .padding(18)
    .backgroundColor($r('app.color.message_background'))
    .borderRadius(16)
    .border({ width: 1, color: $r('app.color.message_border') })
  }

  @Builder
  private content() {
    Column({ space: 16 }) {
      MessageDialogHost({ state: this.messageDialogs })
      ModeSwitcher({
        appState: this.appState,
        onModeChange: this.onModeChange
      })
      // 恢复记录可能早于运行态授权失效；断开或失败时保留可见认证入口。
      if (this.appState.activeMode === ConnectionMode.TAILSCALE &&
          this.tailscaleState.sessions.length === 0 &&
          (this.tailscaleState.connectionPhase === 'disconnected' ||
          this.tailscaleState.connectionPhase === 'error')) {
        this.setupCard(true)
      } else if (this.appState.activeMode === ConnectionMode.WIREGUARD &&
          !this.wireGuardState.configured && this.wireGuardState.loaded) {
        this.setupCard(false)
      }
      ConnectionCard({
        appState: this.appState,
        tailscaleState: this.tailscaleState,
        wireGuardState: this.wireGuardState,
        wireGuardAddress: this.wireGuardAddress,
        onConnectionToggle: (isOn: boolean): void => this.handleConnectionToggle(isOn)
      })
      // 与 WireGuard 隧道列表一致，只有存在账号时才显示列表。
      if (this.appState.activeMode === ConnectionMode.TAILSCALE && this.tailscaleState.sessions.length > 0) {
        this.tailnetSessions()
      }
      if (this.appState.activeMode === ConnectionMode.TAILSCALE) {
        Row({ space: 12 }) {
          Text(this.t('出口节点'))
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
          Text(this.tailscaleState.exitUnavailable ? this.t('出口不可用') : this.selectedExitLabel())
            .id('tailnet-exit-menu-value')
            .fontSize(14)
            .fontColor(this.tailscaleState.exitUnavailable ? $r('app.color.status_danger') :
              $r('app.color.text_secondary'))
          Image($r('app.media.tailnet_submenu_arrow'))
            .id('tailnet-exit-menu-chevron')
            .width(16)
            .height(16)
            .accessibilityLevel('no')
        }
        .id('tailnet-exit-menu')
        .width('100%')
        .height(NAVIGATION_ROW_HEIGHT)
        .alignItems(VerticalAlign.Center)
        .padding({ left: 20, right: 20 })
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(20)
        .border({ width: 1, color: $r('app.color.border_subtle') })
        .bindMenu(this.exitMenu, { placement: Placement.BottomRight })
        // 收件箱固定在出口节点下方，断网时仍可浏览已接收记录。
        NavigationRow({
          label: '收件箱',
          controlId: 'taildrop-inbox-entry',
          onNavigate: (): void => {
            this.pathStack.pushPath({ name: AppRoutes.TAILDROP_INBOX });
          }
        })
      } else if (this.wireGuardState.configured) {
        Column() {
          // 头部行：左侧全选/全不选，右侧管理隧道入口；均为文本按钮不占满整行。
          Row({ space: 8 }) {
            Button(this.t(this.allTunnelsSelected() ? '全不选' : '全选'))
              .id('wireguard-tunnel-bulk-select')
              .height(32)
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontSize(13)
              .fontColor($r('app.color.brand_primary'))
              .enabled(this.selectAllEnabled())
              .onClick((): void => this.toggleAllTunnels())
            Button(this.t('管理隧道'))
              .id('wireguard-settings-navigation')
              .height(32)
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontSize(13)
              .fontColor($r('app.color.brand_primary'))
              .onClick((): void => {
                this.pathStack.pushPath({ name: AppRoutes.WIREGUARD_SETTINGS });
              })
          }
          .width('100%')
          .justifyContent(FlexAlign.SpaceBetween)
          .padding({ left: 20, right: 12, top: 12, bottom: 12 })
          ForEach(this.wireGuardState.tunnels, (tunnel: WireGuardTunnelState): void => {
            WireGuardTunnelRow({
              name: tunnel.name,
              selected: tunnel.selected,
              locked: this.selectionLocked(),
              phase: tunnel.connectionPhase,
              lastHandshakeAt: tunnel.lastHandshakeAt,
              stale: tunnel.statusStale,
              hasError: tunnel.connectionError.length > 0,
              errorText: tunnel.connectionError,
              controlId: `wireguard-tunnel-select-${tunnel.id}`,
              errorControlId: `wireguard-tunnel-error-${tunnel.id}`,
              onToggle: (selected: boolean): void => this.toggleTunnel(tunnel, selected),
              onShowError: (): void => AppErrorReporter.reopen(tunnel)
            })
          }, (tunnel: WireGuardTunnelState): string => `${tunnel.id}:${tunnel.selected}:${tunnel.revision}:` +
            `${tunnel.connectionPhase}:${tunnel.lastHandshakeAt}:${tunnel.statusStale}:` +
            `${tunnel.connectionError}`)
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(20)
        .border({ width: 1, color: $r('app.color.border_subtle') })
      }
    }
    .width('100%')
  }

  build() {
    PageScaffold({
      maxWidth: 720,
      content: (): void => {
        this.content()
      }
    })
    .allowDrop(deviceInfo.deviceType === '2in1' && this.appState.activeMode === ConnectionMode.WIREGUARD ?
      ['general.file', 'general.file-uri'] : [])
    .onDrop((event?: DragEvent): void => {
      const uri: string = getDroppedWireGuardFile(event);
      const accepted = deviceInfo.deviceType === '2in1' && this.appState.activeMode === ConnectionMode.WIREGUARD &&
        !this.wireGuardState.configLoading && uri !== '';
      event?.setResult(accepted ? DragResult.DRAG_SUCCESSFUL : DragResult.DRAG_FAILED);
      if (accepted) { this.onDropWireGuardConfig(uri); }
    })
  }
}
