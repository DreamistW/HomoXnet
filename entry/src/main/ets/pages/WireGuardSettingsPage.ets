import { AppLocalization } from '../localization/AppLocalization';
import { deviceInfo } from '@kit.BasicServicesKit';
import { getDroppedWireGuardFile } from '../wireguard/WireGuardConfigFile';
import { WireGuardState, WireGuardTunnelState } from '../models/WireGuardState';
import { ActionRow, WireGuardTunnelSettingsRow } from '../components/ProductControls';
import { PageScaffold } from '../components/PageScaffold';
import { MessageDialogHost } from '../components/MessageDialogHost';
import { MessageDialogState } from '../models/MessageDialogState';

const TEXT_ADD_TUNNEL: string = '添加隧道';

@Component
export struct WireGuardSettingsPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink wireGuardState: WireGuardState;
  onOpenWireGuardConfig: () => void = (): void => {
  };
  onAddWireGuardTunnel: () => void = (): void => {};
  onDropWireGuardConfig: (uri: string) => void = (): void => {};
  onEditWireGuardConfig: (id: string) => void = (): void => {};
  onRemoveWireGuardConfig: (id: string) => void = (): void => {};
  // 批量删除入口：多选模式确认后由 Index 委托控制器逐条删除并刷新。
  onRemoveWireGuardTunnels: (ids: string[]) => void = (): void => {};

  // 多选模式只服务于批量删除；勾选集合与连接选择相互独立。
  @State private multiSelectMode: boolean = false;
  @State private checkedIds: string[] = [];
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  private locked(): boolean {
    // 连接中允许添加隧道，仅锁定编辑与删除既有隧道。
    return this.wireGuardState.configLoading;
  }

  private tunnelLocked(tunnel: WireGuardTunnelState): boolean {
    // 连接期间只保护实际参与会话的隧道；配置操作忙碌时仍统一锁定。
    return this.wireGuardState.configLoading ||
      (this.wireGuardState.connectionEnabled && tunnel.selected);
  }

  private toggleMultiSelect(): void {
    if (this.locked()) { return; }
    this.multiSelectMode = !this.multiSelectMode;
    this.checkedIds = [];
  }

  private handleBackPressed(): boolean {
    if (!this.multiSelectMode) { return false; }
    this.multiSelectMode = false;
    this.checkedIds = [];
    return true;
  }

  private toggleChecked(id: string, checked: boolean): void {
    this.checkedIds = checked ? this.checkedIds.concat(id) :
      this.checkedIds.filter((item: string): boolean => item !== id);
  }

  private canRemoveSelected(): boolean {
    return this.canRemoveIds(this.checkedIds);
  }

  private canRemoveIds(ids: string[]): boolean {
    return !this.wireGuardState.configLoading && ids.length > 0 &&
      ids.every((id: string): boolean => {
        const tunnel: WireGuardTunnelState | undefined =
          this.wireGuardState.tunnels.find((item: WireGuardTunnelState): boolean => item.id === id);
        return tunnel !== undefined && !this.tunnelLocked(tunnel);
      });
  }

  // 批量删除确认：取消留在多选模式，确认后退出并清空勾选集合。
  private confirmRemoveSelected(): void {
    if (!this.canRemoveSelected()) { return; }
    const ids: string[] = this.checkedIds.slice();
    this.messageDialogs.show({
      id: 'wireguard-batch-delete-dialog',
      title: this.t('删除 WireGuard 隧道'),
      message: this.t('将删除选中隧道，确定删除吗？'),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('删除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index !== 1) { return; }
      if (!this.canRemoveIds(ids)) { return; }
      this.multiSelectMode = false;
      this.checkedIds = [];
      this.onRemoveWireGuardTunnels(ids);
    });
  }

  @Builder
  private content() {
    Column({ space: 14 }) {
      // 弹窗宿主保留生命周期，但不占首项前的列间距。
      MessageDialogHost({ state: this.messageDialogs })
        .visibility(Visibility.None)
      // 添加隧道置顶：统一入口，弹窗内再选择手动填写或导入配置文件。
      ActionRow({
        label: TEXT_ADD_TUNNEL,
        controlId: 'wireguard-config-add',
        onAction: this.onAddWireGuardTunnel
      })
      .enabled(!this.locked())
      if (this.wireGuardState.tunnels.length > 0) {
        Column() {
          Row({ space: 8 }) {
            Text(this.t('已添加隧道'))
              .id('wireguard-added-tunnels-title')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            Button(this.t(this.multiSelectMode ? '取消' : '多选'))
              .id('wireguard-settings-multiselect')
              .height(32)
              .buttonStyle(ButtonStyleMode.TEXTUAL)
              .fontSize(13)
              .fontColor($r('app.color.brand_primary'))
              .enabled(!this.locked())
              .onClick((): void => this.toggleMultiSelect())
          }
          .width('100%')
          .padding({ left: 20, right: 12, top: 10, bottom: 10 })
          ForEach(this.wireGuardState.tunnels,
            (tunnel: WireGuardTunnelState, index: number): void => {
              WireGuardTunnelSettingsRow({
                name: tunnel.name,
                selectable: this.multiSelectMode,
                checked: this.checkedIds.includes(tunnel.id),
                checkEnabled: !this.tunnelLocked(tunnel),
                controlId: `wireguard-settings-tunnel-${tunnel.id}`,
                checkControlId: `wireguard-settings-check-${tunnel.id}`,
                editControlId: `wireguard-tunnel-edit-${tunnel.id}`,
                deleteControlId: `wireguard-tunnel-remove-${tunnel.id}`,
                actionsEnabled: !this.tunnelLocked(tunnel),
                onToggleCheck: (checked: boolean): void => this.toggleChecked(tunnel.id, checked),
                onEdit: (): void => this.onEditWireGuardConfig(tunnel.id),
                onDelete: (): void => this.onRemoveWireGuardConfig(tunnel.id)
              })
              if (index < this.wireGuardState.tunnels.length - 1) {
                Divider()
                  .color($r('app.color.border_subtle'))
                  .margin({ left: 20, right: 12 })
              }
            }, (tunnel: WireGuardTunnelState): string => `${tunnel.id}:${tunnel.revision}`)
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(16)
        .border({ width: 1, color: $r('app.color.border_subtle') })
      }
    }
    .width('100%')
  }

  build() {
    NavDestination() {
      PageScaffold({
        maxWidth: 840,
        content: (): void => {
          this.content()
        }
      })
      .allowDrop(deviceInfo.deviceType === '2in1' ? ['general.file', 'general.file-uri'] : [])
      .onDrop((event?: DragEvent): void => {
        const uri: string = getDroppedWireGuardFile(event);
        const accepted = deviceInfo.deviceType === '2in1' && !this.locked() && !this.multiSelectMode && uri !== '';
        event?.setResult(accepted ? DragResult.DRAG_SUCCESSFUL : DragResult.DRAG_FAILED);
        if (accepted) { this.onDropWireGuardConfig(uri); }
      })
    }
    .title(this.t('WireGuard 设置'))
    .menus(this.multiSelectMode ? [{ value: this.t('删除'),
      isEnabled: this.canRemoveSelected(), action: (): void => this.confirmRemoveSelected() }] : [])
    .onBackPressed((): boolean => this.handleBackPressed())
  }
}
