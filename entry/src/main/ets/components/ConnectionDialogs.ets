import { AppLocalization } from '../localization/AppLocalization';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, picker } from '@kit.CoreFileKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { DialogScaffold } from './DialogScaffold';
import { MessageDialogHost } from './MessageDialogHost';
import { MessageDialogState } from '../models/MessageDialogState';
import { WireGuardConfig, WireGuardConfigError, allowedIpsForEditor, allowedIpsFromEditor,
  validateWireGuardConfig } from '../wireguard/WireGuardConfig';
import { WireGuardRepository, WireGuardTunnel } from '../wireguard/WireGuardRepository';
import wireGuardNativeBridge, { WireGuardKeyPair } from '../native/WireGuardNativeBridge';


interface WireGuardFieldOptions {
  label: string;
  controlId: string;
  value: string;
  placeholder: string;
  initialFocus?: boolean;
  password: boolean;
  importControlId: string;
  onImport: () => void;
  onChange: (next: string) => void;
}

interface WireGuardPublicKeyState {
  value: string;
}

@CustomDialog
// Tailscale AuthKey 登录弹窗：收集 auth key 并回调宿主发起登录；
// 密钥只在内存中传递，弹窗自身不做持久化。
export struct TailnetAuthKeyDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  controller: CustomDialogController;
  onAuthKeyLogin: (authKey: string) => void = (): void => {
  };
  @State private authKey: string = '';

  private submitAuthKey(): void {
    const value: string = this.authKey.trim();
    if (value.length === 0) {
      return;
    }
    this.onAuthKeyLogin(value);
    this.authKey = '';
    this.controller.close();
  }

  @Builder
  private dialogContent() {
    Column({ space: 16 }) {
      TextInput({ text: this.authKey, placeholder: this.t('请输入授权码') })
          .id('tailscale-auth-key-dialog-input')
          .defaultFocus(true)
          .type(InputType.Password)
          .height(48)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_tertiary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .borderRadius(12)
          .onChange((value: string): void => {
            this.authKey = value;
          })
      Row({ space: 12 }) {
          Button(this.t('取消'))
            .id('tailscale-auth-key-cancel')
            .layoutWeight(1)
            .height(44)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.surface_subtle'))
            .onClick((): void => {
              this.authKey = '';
              this.controller.close();
            })
          Button(this.t('登录'))
            .id('tailscale-auth-key-submit')
            .layoutWeight(1)
            .height(44)
            .enabled(this.authKey.trim().length > 0)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.brand_primary'))
            .onClick((): void => this.submitAuthKey())
      }
    }
    .width('100%')
  }

  build() {
    DialogScaffold({
      title: this.t('使用授权码'),
      description: this.t('输入一次性授权码或可复用 Auth key。提交后不会在应用中单独持久化。'),
      content: (): void => this.dialogContent()
    })
  }
}

@CustomDialog
// WireGuard 隧道编辑器：手动新建/编辑共用；必填字段校验与密钥格式
// 约束在保存回调前完成，落库交给宿主传入的 onSave。
export struct WireGuardConfigDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  private static readonly MAX_KEY_FILE_BYTES: number = 4096;
  private static readonly PUBLIC_KEY_PLACEHOLDER: string = '';
  controller: CustomDialogController;
  tunnelId: string = '';
  tunnelRevision: number = 0;
  initialName: string = '';
  initialMetric: number = 100;  initialPrivateKey: string = '';
  initialAddress: string = '';
  initialPeerPublicKey: string = '';
  initialPresharedKey: string = '';
  initialEndpoint: string = '';
  initialAllowedIps: string = '';
  initialDns: string = '';
  initialDnsDomains: string = '';
  initialPersistentKeepalive: string = '25';
  initialMtu: string = '1420';
  // “添加”入口必须跳过 loadSaved 的单记录预填，否则会沿用既有隧道的私钥草稿。
  initialLoad: boolean = true;
  onSave: (draft: WireGuardConfig, name: string, metric: number) => Promise<void> = async (): Promise<void> => {
  };
  @State private name: string = this.initialName;
  @State private metric: string = this.initialMetric.toString();
  @State private privateKey: string = this.initialPrivateKey;
  @State private publicKeyState: WireGuardPublicKeyState = {
    value: WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER
  };
  @State private address: string = this.initialAddress;
  @State private peerPublicKey: string = this.initialPeerPublicKey;
  @State private presharedKey: string = this.initialPresharedKey;
  @State private endpoint: string = this.initialEndpoint;
  @State private allowedIps: string = allowedIpsForEditor(this.initialAllowedIps);
  @State private dns: string = this.initialDns;
  @State private dnsDomains: string = this.initialDnsDomains;
  @State private persistentKeepalive: string = this.initialPersistentKeepalive;
  @State private mtu: string = this.initialMtu;
  @State private busy: boolean = true;
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  aboutToAppear(): void {
    if (this.initialLoad) {
      void this.loadSaved();
    } else {
      this.busy = false;
    }
  }

  aboutToDisappear(): void {
    this.clearSecrets();
  }

  private clearSecrets(): void {
    this.privateKey = '';
    this.publicKeyState = { value: WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER };
    this.presharedKey = '';
  }

  private generateKeyPair(): void {
    try {
      const pair: WireGuardKeyPair = wireGuardNativeBridge.wireGuardGenerateKeyPair();
      this.privateKey = pair.privateKey;
      this.publicKeyState = { value: pair.publicKey };
      this.showToast(this.t('密钥对已生成'));
    } catch (error) {
      AppErrorReporter.report('密钥对生成失败', error);
    }
  }

  private requestGenerateKeyPair(): void {
    if (this.privateKey.trim().length === 0) {
      this.generateKeyPair();
      return;
    }
    this.messageDialogs.show({
      id: 'wireguard-regenerate-key-dialog',
      title: this.t('重新生成密钥对'),
      message: this.t('将替换当前私钥。已配置到服务端的公钥也需要同步更新。'),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('重新生成'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index === 1) {
        this.generateKeyPair();
      }
    }).catch((): void => {});
  }

  private copyInterfacePublicKey(): void {
    if (this.publicKeyState.value === WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER) {
      return;
    }
    const data: pasteboard.PasteData = pasteboard.createData(
      pasteboard.MIMETYPE_TEXT_PLAIN, this.publicKeyState.value);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      this.showToast(this.t('公钥已复制'));
    }).catch((error: Error): void => {
      AppErrorReporter.report('复制失败', error, '操作失败', false);
    });
  }

  private applyDraft(config: WireGuardConfig): void {
    this.privateKey = config.privateKey;
    this.address = config.address;
    this.peerPublicKey = config.peerPublicKey;
    this.presharedKey = config.presharedKey;
    this.endpoint = config.endpoint;
    this.allowedIps = allowedIpsForEditor(config.allowedIps);
    this.dns = config.dns;
    this.dnsDomains = config.dnsDomains;
    this.persistentKeepalive = config.persistentKeepalive;
    this.mtu = config.mtu;
  }

  // 编辑器优先按 tunnelId 读取指定记录；否则仅有一条时沿用旧入口。
  private async loadSaved(): Promise<void> {
    let config: WireGuardConfig | undefined;
    try {
      const context: common.Context = this.getUIContext().getHostContext() as common.Context;
        const repository: WireGuardRepository = new WireGuardRepository(context);
      const tunnels: WireGuardTunnel[] = await repository.list();
      const found: WireGuardTunnel | undefined = this.findTunnel(tunnels);
      if (found !== undefined) {
        config = found.config;
        this.name = found.name;
        this.metric = found.metric.toString();
        this.tunnelRevision = found.revision;
        this.tunnelId = found.id;
        this.applyDraft(config);
      } else if (this.tunnelId.length > 0) {
        throw new WireGuardConfigError('隧道不存在，可能已被删除');
      }
    } catch (error) {
      AppErrorReporter.report('安全配置读取失败，请解锁后重试', error);
      this.controller.close();
    } finally {
      config?.clearSecrets();
      this.busy = false;
    }
  }

  // 无固定 ID 时只有唯一记录可被编辑；多条必须由设置页指定 ID。
  private findTunnel(tunnels: WireGuardTunnel[]): WireGuardTunnel | undefined {
    const wanted: string = this.tunnelId;
    let match: WireGuardTunnel | undefined = undefined;
    for (let index: number = 0; index < tunnels.length; index++) {
      if (wanted.length > 0 ? tunnels[index].id === wanted : tunnels.length === 1) {
        match = tunnels[index];
      }
    }
    return match;
  }


  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: this.t(message) });
    } catch (_) {
    }
  }


  private async importKey(target: string): Promise<void> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.selectMode = picker.DocumentSelectMode.FILE;
    options.fileSuffixFilters = [this.t('所有文件 (*.*)|.*')];
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let uris: string[] = [];
    try {
      uris = await new picker.DocumentViewPicker(context).select(options);
    } catch (_) {
      return;
    }
    if (uris.length === 0) {
      return;
    }
    let content: string = '';
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(uris[0], fileIo.OpenMode.READ_ONLY);
      const size: number = fileIo.statSync(file.fd).size;
      if (size <= 0 || size > WireGuardConfigDialog.MAX_KEY_FILE_BYTES) {
        throw new WireGuardConfigError('读取密钥文件失败');
      }
      const decoder = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true });
      let total: number = 0;
      while (total < size) {
        const buffer = new ArrayBuffer(Math.min(1024, size - total));
        try {
          const read: number = fileIo.readSync(file.fd, buffer);
          if (read <= 0) {
            break;
          }
          total += read;
          content += decoder.decodeToString(new Uint8Array(buffer, 0, read), { stream: total < size });
        } finally {
          new Uint8Array(buffer).fill(0);
        }
      }
      if (total !== size || content.trim().length === 0) {
        throw new Error('key file read was incomplete');
      }
      if (target === 'private') {
        this.privateKey = content.trim();
        this.publicKeyState = { value: WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER };
      } else {
        this.peerPublicKey = content.trim();
      }
    } catch (error) {
      AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message : '读取密钥文件失败',
        error, '操作失败', !(error instanceof WireGuardConfigError));
    } finally {
      content = '';
      if (file !== undefined) {
        try {
          fileIo.closeSync(file.fd);
        } catch (_) {
        }
      }
    }
  }

  private async save(): Promise<void> {
    if (this.busy) {
      return;
    }
    const draft: WireGuardConfig = new WireGuardConfig();
    draft.privateKey = this.privateKey.trim();
    draft.address = this.address.trim();
    draft.peerPublicKey = this.peerPublicKey.trim();
    draft.presharedKey = this.presharedKey.trim();
    draft.endpoint = this.endpoint.trim();
    draft.allowedIps = allowedIpsFromEditor(this.allowedIps);
    draft.dns = this.dns.trim();
    draft.dnsDomains = allowedIpsFromEditor(this.dnsDomains);
    draft.persistentKeepalive = this.persistentKeepalive.trim() || '25';
    draft.mtu = this.mtu.trim() || '1420';
    const metric: number = Number.parseInt(this.metric.trim().length === 0 ? '100' : this.metric.trim());
    this.busy = true;
    try {
      // 隧道名称是必填项：为空时直接拒绝保存，不再回退到 Endpoint 主机名。
      if (this.name.trim().length === 0) {
        throw new WireGuardConfigError('隧道名称不能为空');
      }
      validateWireGuardConfig(draft);
      if (!Number.isSafeInteger(metric) || metric < 0 || metric > 65535) {
        throw new WireGuardConfigError('metric 必须是 0 到 65535 之间的整数');
      }
      await this.onSave(draft, this.name.trim(), metric);
      this.clearSecrets();
      this.controller.close();
    } catch (error) {
      AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message :
        '保存失败，请先断开 WireGuard 并重试', error, '操作失败', !(error instanceof WireGuardConfigError));
    } finally {
      draft.clearSecrets();
      this.busy = false;
    }
  }


  @Builder
  private field(options: WireGuardFieldOptions) {
    Column({ space: 6 }) {
      Row() {
        Text(options.label)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
        if (options.importControlId.length > 0) {
          Button(this.t('从文件导入'))
            .id(options.importControlId)
            .height(30)
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontSize(13)
            .fontColor($r('app.color.brand_primary'))
            .onClick(options.onImport)
        }
      }
      .width('100%')
      TextInput({ text: options.value, placeholder: options.placeholder })
        .defaultFocus(options.initialFocus ?? false)
        .id(options.controlId)
        .type(options.password ? InputType.Password : InputType.Normal)
        .cancelButton({ style: CancelButtonStyle.INPUT })
        .height(44)
        .fontColor($r('app.color.text_primary'))
        .placeholderColor($r('app.color.text_tertiary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .borderRadius(10)
        .onChange(options.onChange)
    }
    .width('100%')
  }

  @Builder
  private privateKeyField() {
    Column({ space: 6 }) {
      Row() {
        Text(this.t('私钥'))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
        Button(this.t('生成密钥对'))
          .id('wireguard-generate-keypair')
          .height(30)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .fontColor($r('app.color.brand_primary'))
          .onClick((): void => this.requestGenerateKeyPair())
        Button(this.t('从文件导入'))
          .id('wireguard-private-key-import')
          .height(30)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .fontColor($r('app.color.brand_primary'))
          .onClick((): void => { void this.importKey('private'); })
      }
      .width('100%')
      TextInput({ text: this.privateKey, placeholder: this.t('必填，Base64') })
        .id('wireguard-private-key-input')
        .type(InputType.Password)
        .cancelButton({ style: CancelButtonStyle.INPUT })
        .height(44)
        .fontColor($r('app.color.text_primary'))
        .placeholderColor($r('app.color.text_tertiary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .borderRadius(10)
        .onChange((value: string): void => {
          if (value !== this.privateKey) {
            this.publicKeyState = { value: WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER };
          }
          this.privateKey = value;
        })
      if (this.publicKeyState.value !== WireGuardConfigDialog.PUBLIC_KEY_PLACEHOLDER) {
        Row({ space: 8 }) {
          Text(this.t(`本机公钥: ${this.publicKeyState.value}`))
            .id('wireguard-interface-public-key')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Button(this.t('复制'))
            .id('wireguard-interface-public-key-copy')
            .height(30)
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontSize(13)
            .fontColor($r('app.color.brand_primary'))
            .onClick((): void => this.copyInterfacePublicKey())
        }
        .width('100%')
      }
    }
    .width('100%')
  }

  @Builder
  private dialogContent() {
    Column({ space: 14 }) {
      MessageDialogHost({ state: this.messageDialogs })
      Scroll() {
        Column({ space: 12 }) {
           this.field({ label: this.t('名称'), controlId: 'wireguard-name-input', value: this.name, initialFocus: true,
            placeholder: this.t('必填'), password: false, importControlId: '',
            onImport: (): void => {},
            onChange: (value: string): void => { this.name = value; } })
          this.field({ label: 'Metric', controlId: 'wireguard-metric-input', value: this.metric,
            placeholder: this.t('选填，0–65535'), password: false, importControlId: '', onImport: (): void => {},
            onChange: (value: string): void => { this.metric = value; } })
          this.privateKeyField()
          this.field({ label: this.t('IP 地址'), controlId: 'wireguard-address-input', value: this.address,
            placeholder: this.t('必填，例如 10.0.0.2/32'), password: false, importControlId: '', onImport: (): void => {},
            onChange: (value: string): void => { this.address = value; } })
          this.field({ label: this.t('Peer 公钥'), controlId: 'wireguard-peer-public-key-input', value: this.peerPublicKey,
            placeholder: this.t('必填，Base64'), password: false, importControlId: 'wireguard-peer-public-key-import',
            onImport: (): void => { this.importKey('public'); },
            onChange: (value: string): void => { this.peerPublicKey = value; } })
          this.field({ label: this.t('预共享密钥'), controlId: 'wireguard-preshared-key-input', value: this.presharedKey,
            placeholder: this.t('选填，Base64'), password: true, importControlId: '', onImport: (): void => {},
            onChange: (value: string): void => { this.presharedKey = value; } })
          this.field({ label: 'Endpoint', controlId: 'wireguard-endpoint-input', value: this.endpoint,
            placeholder: this.t('必填，例如 192.0.2.1:51820'), password: false, importControlId: '', onImport: (): void => {},
            onChange: (value: string): void => { this.endpoint = value; } })
          Column({ space: 6 }) {
            Text(this.t('AllowedIPs（每行一个 CIDR）'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
            TextArea({ text: this.allowedIps, placeholder: this.t('必填，每行一个 CIDR') })
              .id('wireguard-allowed-ips-input')
              .width('100%')
              .height(88)
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .backgroundColor($r('app.color.surface_subtle'))
              .borderRadius(10)
              .onChange((value: string): void => { this.allowedIps = value; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          this.field({ label: 'DNS', controlId: 'wireguard-dns-input', value: this.dns,
            placeholder: this.t('选填，例如 1.1.1.1'), password: false, importControlId: '', onImport: (): void => {},
            onChange: (value: string): void => { this.dns = value; } })
          Column({ space: 6 }) {
            Text(this.t('DNS 域名规则（每行一个后缀）'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
            TextArea({ text: this.dnsDomains,
              placeholder: this.t('选填，每行一个后缀') })
              .id('wireguard-dns-domains-input')
              .width('100%')
              .height(88)
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .backgroundColor($r('app.color.surface_subtle'))
              .borderRadius(10)
              .onChange((value: string): void => { this.dnsDomains = value; })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          this.field({ label: 'PersistentKeepalive', controlId: 'wireguard-keepalive-input',
            value: this.persistentKeepalive, placeholder: this.t('选填，秒'), password: false, importControlId: '',
            onImport: (): void => {},
            onChange: (value: string): void => { this.persistentKeepalive = value; } })
          this.field({ label: 'MTU', controlId: 'wireguard-mtu-input', value: this.mtu,
            placeholder: this.t('选填，576–1500'), password: false, importControlId: '',
            onImport: (): void => {},
            onChange: (value: string): void => { this.mtu = value; } })
        }
        .width('100%')
        .padding({ right: 12 })
      }
      .height(430)
      .enabled(!this.busy)
      Row({ space: 12 }) {
        Button(this.t('取消'))
          .id('wireguard-config-cancel')
          .enabled(!this.busy)
          .layoutWeight(1)
          .height(44)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .onClick((): void => { this.clearSecrets(); this.controller.close(); })
        Button(this.t('保存'))
          .id('wireguard-config-save')
          .enabled(!this.busy)
          .layoutWeight(1)
          .height(44)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand_primary'))
          .onClick((): void => { void this.save(); })
      }
    }
    .width('100%')
  }

  build() {
    DialogScaffold({
      title: this.t('WireGuard 连接信息'),
      content: (): void => this.dialogContent()
    })
  }
}

@CustomDialog
// 导入配置的命名弹窗：解析成功后必填名称；保存走宿主 confirmImport，
// 关闭（取消或完成）触发 onDismiss，密钥清理由控制器托管。
export struct WireGuardImportNameDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  controller: CustomDialogController;
  // 名称必填：导入解析成功后由此弹窗收集，保存时才落库。
  onSave: (name: string) => Promise<void> = async (): Promise<void> => {
  };
  // 弹窗关闭（取消或保存完成）后通知宿主清理导入草稿中的密钥。
  onDismiss: () => void = (): void => {
  };
  @State private name: string = '';
  @State private busy: boolean = false;

  aboutToDisappear(): void {
    this.onDismiss();
  }

  private async save(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const trimmed: string = this.name.trim();
      if (trimmed.length === 0) {
        throw new WireGuardConfigError('隧道名称不能为空');
      }
      await this.onSave(trimmed);
      this.controller.close();
    } catch (error) {
      AppErrorReporter.report(error instanceof WireGuardConfigError ? error.message :
        '保存失败，请先断开 WireGuard 并重试', error, '操作失败', !(error instanceof WireGuardConfigError));
    } finally {
      this.busy = false;
    }
  }

  @Builder
  private dialogContent() {
    Column({ space: 14 }) {
      Column({ space: 6 }) {
        Text(this.t('名称'))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
        TextInput({ text: this.name, placeholder: this.t('必填') })
          .id('wireguard-import-name-input')
          .defaultFocus(true)
          .height(48)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_tertiary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .borderRadius(12)
          .enabled(!this.busy)
          .onChange((value: string): void => { this.name = value; })
      }
      .width('100%')
      Row({ space: 12 }) {
        Button(this.t('取消'))
          .id('wireguard-import-name-cancel')
          .enabled(!this.busy)
          .layoutWeight(1)
          .height(44)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .onClick((): void => { this.controller.close(); })
        Button(this.t('保存'))
          .id('wireguard-import-name-save')
          .enabled(!this.busy)
          .layoutWeight(1)
          .height(44)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand_primary'))
          .onClick((): void => { void this.save(); })
      }
      .width('100%')
    }
    .width('100%')
  }

  build() {
    DialogScaffold({
      title: this.t('导入配置文件'),
      description: this.t('配置解析成功，请填写隧道名称。'),
      content: (): void => this.dialogContent()
    })
  }
}

@CustomDialog
// Tailscale 注销确认弹窗：仅转发确认意图，不执行任何清理逻辑。
export struct LogoutConfirmDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  controller: CustomDialogController;
  onConfirm: () => void = (): void => {
  };

  @Builder
  private dialogContent() {
    Column({ space: 16 }) {
      Row({ space: 12 }) {
        Button(this.t('取消'))
          .layoutWeight(1)
          .height(44)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .onClick((): void => this.controller.close())
        Button(this.t('注销'))
          .id('tailscale-logout-confirm')
          .layoutWeight(1)
          .height(44)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.status_danger'))
          .onClick((): void => {
            this.onConfirm();
            this.controller.close();
          })
      }
    }
    .width('100%')
  }

  build() {
    DialogScaffold({
      title: this.t('注销 Tailscale'),
      description: this.t('注销后需要重新完成认证才能连接 Tailnet。'),
      content: (): void => this.dialogContent()
    })
  }
}
