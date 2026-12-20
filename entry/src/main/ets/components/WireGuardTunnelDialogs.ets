import { AppLocalization } from '../localization/AppLocalization';
import { AppState } from '../models/AppState';
import {
  LogoutConfirmDialog,
  TailnetAuthKeyDialog,
  WireGuardConfigDialog,
  WireGuardImportNameDialog
} from './ConnectionDialogs';
import { WireGuardController } from '../services/WireGuardController';
import { TailnetController } from '../services/TailnetController';
import { WireGuardConfig, WireGuardConfigError } from '../wireguard/WireGuardConfig';
import { WireGuardTunnelState } from '../models/WireGuardState';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { MessageDialogHost } from './MessageDialogHost';
import { MessageDialogState } from '../models/MessageDialogState';

// 隧道弹窗意图命令：页面只转发意图，Index 通过递增 seq 触发宿主执行。
// command 为当轮命令；editTunnelId 携带 edit/remove 的目标隧道。
@Observed
export class WireGuardTunnelIntents {
  seq: number = 0;
  command: string = '';
  editTunnelId: string = '';
}

// WireGuard 隧道弹窗宿主：持有配置编辑、导入命名、方式选择、删除确认、
// AuthKey 登录与注销确认六个对话框。ArkUI 要求 CustomDialogController
// 在组件成员上创建，故集中于此处；业务动作仍全部委托控制器完成。
// 对话框统一在 aboutToAppear 创建：此时父组件传入的 appState 已就绪，
// 避免字段初始化阶段读取到未装配的状态对象。
@Component
export struct WireGuardTunnelDialogs {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink @Watch('onIntents') intents: WireGuardTunnelIntents;
  @ObjectLink appState: AppState;
  private wireGuardController: WireGuardController | undefined = undefined;
  private tailnetController: TailnetController | undefined = undefined;
  private lastSeq: number = 0;
  private active: boolean = false;
  private opening: boolean = false;
  private tailnetAuthKeyDialog: CustomDialogController | undefined = undefined;
  private wireGuardConfigDialog: CustomDialogController | undefined = undefined;
  private logoutDialog: CustomDialogController | undefined = undefined;
  private wireGuardImportDialog: CustomDialogController | undefined = undefined;
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  aboutToAppear(): void {
    this.active = true;
    this.tailnetAuthKeyDialog = new CustomDialogController({
      builder: TailnetAuthKeyDialog({
        onAuthKeyLogin: (authKey: string): void => {
          this.tailnetController?.startWithAuthKey(authKey);
        }
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.wireGuardConfigDialog = new CustomDialogController({
      builder: WireGuardConfigDialog({
        tunnelId: '',
        tunnelRevision: 0,
        initialName: '',
        initialAddress: this.appState.wireGuard.address,
        initialPeerPublicKey: this.appState.wireGuard.peerPublicKey,
        initialEndpoint: this.appState.wireGuard.endpoint,
        initialAllowedIps: this.appState.wireGuard.allowedIps,
        initialDns: this.appState.wireGuard.dns,
        initialPersistentKeepalive: this.appState.wireGuard.persistentKeepalive,
        initialMtu: this.appState.wireGuard.mtu,
        onSave: (draft: WireGuardConfig, name: string, metric: number): Promise<void> =>
          this.wireGuardController!.saveConfig(draft, name, metric)
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.logoutDialog = new CustomDialogController({
      builder: LogoutConfirmDialog({
        onConfirm: (): void => this.tailnetController?.logout()
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
  }

  // 宿主退出时关闭其持有的全部窗口，导入草稿由弹窗的既有回调清理。
  aboutToDisappear(): void {
    this.active = false;
    this.lastSeq++;
    this.opening = false;
    this.wireGuardController?.cancelImport();
    this.tailnetAuthKeyDialog?.close();
    this.wireGuardConfigDialog?.close();
    this.logoutDialog?.close();
    this.wireGuardImportDialog?.close();
  }

  // 意图分发：同代次只执行一次，防止重复赋值触发重入。
  onIntents(): void {
    if (this.intents.seq === this.lastSeq) { return; }
    this.lastSeq = this.intents.seq;
    this.opening = false;
    const command: string = this.intents.command;
    const tunnelId: string = this.intents.editTunnelId;
    if (command === 'auth-key') {
      this.tailnetAuthKeyDialog?.open();
    } else if (command === 'config') {
      void this.openManualConfig();
    } else if (command === 'add') {
      this.showAddTunnelChoice();
    } else if (command === 'import') {
      void this.importWireGuardConfig();
    } else if (command === 'import-drop') {
      void this.importWireGuardConfig(tunnelId);
    } else if (command === 'edit') {
      this.editWireGuardTunnel(tunnelId);
    } else if (command === 'remove') {
      this.confirmRemoveTunnel(tunnelId);
    } else if (command === 'logout') {
      this.logoutDialog?.open();
    }
  }

  // 方式选择弹窗：手动填写走 addTunnel 新建记录，导入走两步导入流程。
  private showAddTunnelChoice(): void {
    const sequence: number = this.lastSeq;
    this.messageDialogs.show({
      id: 'wireguard-add-method-dialog',
      title: this.t('添加 WireGuard 隧道'),
      message: this.t('手动填写连接信息，或导入 .conf 配置文件。'),
      buttons: [{ text: this.t('手动填写'), color: $r('app.color.brand_primary') },
        { text: this.t('导入配置文件'), color: $r('app.color.brand_primary') },
        { text: this.t('取消'), color: $r('app.color.text_primary') }]
    }).then((result): void => {
      if (!this.active || sequence !== this.lastSeq) { return; }
      if (result.index === 0) {
        void this.addWireGuardTunnel();
      } else if (result.index === 1) {
        void this.importWireGuardConfig();
      }
    });
  }

  // 打开指定隧道编辑器：先释放旧对话框，再用该记录初始化新实例。
  private editWireGuardTunnel(id: string): void {
    this.wireGuardConfigDialog = new CustomDialogController({
      builder: WireGuardConfigDialog({
        tunnelId: id,
        tunnelRevision: 0,
        initialName: '',
        onSave: (draft: WireGuardConfig, name: string, metric: number): Promise<void> =>
          this.wireGuardController!.updateTunnel(id, this.wireGuardTunnelRevision(id), draft, name, metric)
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.wireGuardConfigDialog.open();
  }

  // 设置页新增隧道：走 addTunnel 新建记录；upsertSingle 只服务旧单配置入口，
  // 已有隧道时会就地覆盖或明确拒绝，不能当作“添加”。
  private async addWireGuardTunnel(): Promise<void> {
    if (!await this.allowManualEditor()) { return; }
    this.wireGuardConfigDialog = new CustomDialogController({
      builder: WireGuardConfigDialog({
        tunnelId: '',
        tunnelRevision: 0,
        initialName: '',
        initialLoad: false,
        onSave: async (draft: WireGuardConfig, name: string, metric: number): Promise<void> => {
          await this.wireGuardController!.addTunnel(draft, name, metric, true);
        }
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.wireGuardConfigDialog.open();
  }

  // 首次手动配置也先检查仓储额度，购买取消不打开编辑器。
  private async openManualConfig(): Promise<void> {
    if (await this.allowManualEditor()) { this.wireGuardConfigDialog?.open(); }
  }

  // 弹窗请求绑定宿主与意图代次；支付期间切换操作不补开旧编辑器。
  private async allowManualEditor(): Promise<boolean> {
    if (this.opening || !this.active || this.wireGuardController === undefined) { return false; }
    const sequence: number = this.lastSeq;
    this.opening = true;
    try {
      return await this.wireGuardController.ensureCanAddChannel() && this.active && sequence === this.lastSeq;
    } catch (error) {
      if (this.active && sequence === this.lastSeq) {
        AppErrorReporter.report('操作失败', error, '操作失败', false);
      }
      return false;
    } finally {
      if (sequence === this.lastSeq) { this.opening = false; }
    }
  }

  private wireGuardTunnelRevision(id: string): number {
    const tunnel: WireGuardTunnelState | undefined = this.appState.wireGuard.tunnels
      .find((item: WireGuardTunnelState): boolean => item.id === id);
    return tunnel !== undefined ? tunnel.revision : 0;
  }

  // 导入第一步：选择并解析配置文件，草稿由控制器托管；解析成功后
  // 必须先填写必填名称，再由 confirmImport 落库。
  private async importWireGuardConfig(uri: string = ''): Promise<void> {
    const sequence: number = this.lastSeq;
    try {
      const draft: WireGuardConfig | undefined = await this.wireGuardController!.importConfigDraft(uri);
      if (draft === undefined) {
        return;
      }
      if (!this.active || sequence !== this.lastSeq) {
        this.wireGuardController?.cancelImport();
        return;
      }
      this.openWireGuardImportNameDialog();
    } catch (error) {
      AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message :
        '导入失败，请先断开 WireGuard 并重试', error, '操作失败', !(error instanceof WireGuardConfigError));
    }
  }

  // 导入第二步：名称必填弹窗。保存走 confirmImport，取消走 cancelImport；
  // 草稿密钥的清理与窗口关闭兜底都在 WireGuardController 内完成。
  private openWireGuardImportNameDialog(): void {
    this.wireGuardImportDialog = new CustomDialogController({
      builder: WireGuardImportNameDialog({
        onSave: (name: string): Promise<void> => this.wireGuardController!.confirmImport(name),
        // 宿主销毁后控制器可能已被清空，清理草稿不能因非空断言抛出。
        onDismiss: (): void => {
          this.wireGuardController?.cancelImport();
        }
      }),
      autoCancel: false,
      alignment: DialogAlignment.Center,
      customStyle: true,

    });
    this.wireGuardImportDialog.open();
  }

  // 删除确认：确认弹窗携带目标隧道名；失败仅上报，不影响其他隧道。
  private confirmRemoveTunnel(id: string): void {
    const tunnel: WireGuardTunnelState | undefined = this.appState.wireGuard.tunnels
      .find((item: WireGuardTunnelState): boolean => item.id === id);
    this.messageDialogs.show({
      id: 'wireguard-delete-dialog',
      title: this.t('删除 WireGuard 隧道'),
      message: this.t(`将删除隧道“${tunnel !== undefined ? tunnel.name : ''}”，确定删除吗？`),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('删除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index === 1) {
        this.wireGuardController!.removeTunnel(id).catch((error: Error): void => {
          AppErrorReporter.report('删除失败，请先断开 WireGuard 并重试', error, '操作失败',
            !(error instanceof WireGuardConfigError));
        });
      }
    });
  }

  build() {
    // 零尺寸宿主：不参与布局与命中，仅提供对话框的组件上下文。
    Stack() {
      MessageDialogHost({ state: this.messageDialogs })
    }
    .width(0)
    .height(0)
  }
}
