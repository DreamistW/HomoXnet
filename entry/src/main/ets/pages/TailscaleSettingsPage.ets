import { AppLocalization } from '../localization/AppLocalization';
import { AppState } from '../models/AppState';
import { TailscaleState } from '../models/TailscaleState';
import { TailnetSessionState, TailnetSessionPolicy } from '../models/TailnetSessionState';
import { ActionRow, LabeledTextInput, OptionRow, WarningIconButton } from '../components/ProductControls';
import { PageScaffold } from '../components/PageScaffold';
import { OperationLog } from '../services/OperationLog';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { DialogScaffold } from '../components/DialogScaffold';
import { MessageDialogHost } from '../components/MessageDialogHost';
import { MessageDialogButton, MessageDialogState } from '../models/MessageDialogState';
import { TailnetNetworkSettings } from '../services/AppPreferences';
import { validTailnetCustomDns } from '../network/TailnetDns';

const OFFICIAL_CONTROL_URL: string = 'https://controlplane.tailscale.com';

@Component
export struct TailscaleSettingsPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink appState: AppState;
  @ObjectLink tailscaleState: TailscaleState;
  onSaveNetworkSettings: (settings: TailnetNetworkSettings) => boolean = (): boolean => false;
  onLogout: () => void = (): void => {
  };
  onSaveDeviceName: (name: string) => Promise<boolean> = async (): Promise<boolean> => false;
  @State private allowLocalLanAccess: boolean = false;
  @State private acceptSubnetRoutes: boolean = true;
  @State private useTailnetDns: boolean = true;
  @State private customDns: string = '';
  @State private deviceNameDraft: string = '';
  @State private deviceNameSaving: boolean = false;
  private addProfileDialog: CustomDialogController | undefined = undefined;
  private addDialogGeneration: number = 0;
  private reauthorizeProfileDialog: CustomDialogController | undefined = undefined;
  private reauthorizeDialogGeneration: number = 0;
  onAddProfile: (key: string, web: boolean) => Promise<void> = async (): Promise<void> => {};
  onCancelAddProfile: () => void = (): void => {};
  onRemoveProfile: (profileId: string) => void = (): void => {};
  onRemoveProfiles: (profileIds: string[]) => void = (): void => {};
  @State private managementMode: boolean = false;
  @State private managementIds: string[] = [];

  private handleBackPressed(): boolean {
    if (!this.managementMode) { return !this.saveNetworkSettings(true); }
    this.managementMode = false;
    this.managementIds = [];
    return true;
  }

  // 批量确认只使用打开时捕获的管理选择，不读取首页连接勾选。
  private removeManagedProfiles(): void {
    const ids: string[] = this.managementIds.slice();
    this.messageDialogs.show({
      id: 'tailnet-batch-delete-dialog',
      title: this.t('删除 tailnet'),
      message: this.t('将删除选中 tailnet，确定删除吗？'),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('删除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index !== 1) { return; }
      try { this.onRemoveProfiles(ids); this.managementIds = []; this.managementMode = false; }
      catch (error) { AppErrorReporter.report(this.t('删除失败'), error, this.t('操作失败'), false); }
    });
  }
  onAuthorizeProfile: (profileId: string, authKey: string, useWeb: boolean) => Promise<void> =
    async (): Promise<void> => {};
  onPrepareProfileAuthorization: (profileId: string, closeExit: boolean) => Promise<void> = async (): Promise<void> => {};
  onCancelProfileAuthorization: (profileId: string) => void = (): void => {};
  @State private authorizationProfileId: string = '';
  @State private profileAuthorizationBusy: boolean = false;
  private authorizationViewGeneration: number = 0;
  private authorizationViewActive: boolean = true;

  // 打开授权输入前释放目标账号的目录；出口账号沿用相同断开确认语义。
  private requestProfileAuthorization(session: TailnetSessionState): void {
    if (this.profileAuthorizationBusy) { return; }
    // 切换目标前收尾上一个尚未提交的授权准备，不能遗留其临时取消勾选。
    if (this.authorizationProfileId.length > 0 && this.authorizationProfileId !== session.profileId) {
      this.onCancelProfileAuthorization(this.authorizationProfileId);
      this.authorizationProfileId = '';
    }
    if (session.profileId === this.tailscaleState.selectedExitProfileId) {
      this.messageDialogs.show({ id: 'tailnet-reauthorize-disconnect-dialog', title: this.t('断开'),
        message: this.t('断开该 tailnet 会同时关闭出口，默认公网恢复直连'),
        buttons: [{ text: this.t('取消') }, { text: this.t('断开'), primary: true }]
      }).then((result): void => {
        if (result.index === 1) { this.chooseProfileAuthorizationMethod(session.profileId, true); }
      });
    } else { this.chooseProfileAuthorizationMethod(session.profileId, false); }
  }

  private async prepareProfileAuthorization(id: string, closeExit: boolean, useWeb: boolean): Promise<void> {
    if (this.profileAuthorizationBusy) { return; }
    this.profileAuthorizationBusy = true;
    const generation: number = ++this.authorizationViewGeneration;
    let startWebAuthorization: boolean = false;
    try {
      await this.onPrepareProfileAuthorization(id, closeExit);
      if (!this.authorizationViewActive || generation !== this.authorizationViewGeneration) {
        this.onCancelProfileAuthorization(id);
        return;
      }
      this.authorizationProfileId = id;
      startWebAuthorization = true;
    } catch (error) {
      if (this.authorizationViewActive && generation === this.authorizationViewGeneration) {
        this.authorizationProfileId = '';
        this.onCancelProfileAuthorization(id);
        AppErrorReporter.report(this.t('授权准备失败'), error, this.t('操作失败'), false);
      }
    }
    finally {
      this.profileAuthorizationBusy = false;
      if (startWebAuthorization) { this.openReauthorizeProfileDialog(id, useWeb ? 'web' : 'key'); }
    }
  }

  // 设置列表沿用首页的临期与过期说明，并保持到期时可直接进入重新授权。
  private showProfileWarning(session: TailnetSessionState): void {
    const expired: boolean = session.phase === 'expired' ||
      (session.keyExpiresAt > 0 && session.keyExpiresAt <= Date.now());
    const expiry: string = session.keyExpiresAt > 0 ? new Date(session.keyExpiresAt).toString() : '';
    const buttons: MessageDialogButton[] = [{ text: this.t('确定'), primary: true }];
    // 设置页与首页共用同一续期入口条件，避免临期只能看到提示却无法续期。
    const expiring: boolean = !expired && session.keyExpiresAt > Date.now() &&
      session.keyExpiresAt - Date.now() < 7 * 24 * 60 * 60 * 1000;
    if (expired || expiring || session.phase === 'loginRequired') {
      buttons.push({ text: this.t('重新授权'), color: $r('app.color.brand_primary') });
    }
    this.messageDialogs.show({
      id: 'tailnet-settings-warning-dialog',
      title: this.t('账号异常'),
      message: `${this.t(TailnetSessionPolicy.authorizationReason(session, Date.now()))}\n${this.t('账号 ID')}: ${session.accountId.length > 0 ? session.accountId : this.t('授权状态未知')}` +
        (expiry.length > 0 ? `\n${expiry}` : ''),
      buttons
    }).then((result): void => {
      if (result.index === 1) { this.requestProfileAuthorization(session); }
    });
  }

  // 授权方式在触碰连接前确认；取消直接收尾，避免先断开再撤销。
  private chooseProfileAuthorizationMethod(id: string, closeExit: boolean): void {
    this.authorizationProfileId = id;
    const session: TailnetSessionState | undefined = this.tailscaleState.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === id);
    const identity: string = session !== undefined && session.accountId.length > 0 ? session.accountId : id;
    this.messageDialogs.show({
      id: 'tailnet-reauthorize-method-dialog',
      title: this.t('重新授权'),
      message: `${this.t('账号 ID')}: ${identity}\n${this.t('选择授权方式')}`,
      buttons: [{ text: this.t('网页登录'), color: $r('app.color.brand_primary') },
        { text: this.t('使用授权码'), color: $r('app.color.brand_primary') },
        { text: this.t('取消'), color: $r('app.color.text_primary') }]
    }).then((result): void => {
      if (this.authorizationProfileId !== id) { return; }
      if (result.index === 0) {
        void this.prepareProfileAuthorization(id, closeExit, true);
      } else if (result.index === 1) {
        void this.prepareProfileAuthorization(id, closeExit, false);
      } else {
        this.authorizationProfileId = '';
      }
    });
  }

  // 授权码和网页登录都在独立弹窗中完成，不把输入表单插入账号列表。
  private openReauthorizeProfileDialog(id: string, mode: string): void {
    const previousId: string = this.authorizationProfileId;
    const generation: number = ++this.reauthorizeDialogGeneration;
    if (this.reauthorizeProfileDialog !== undefined && previousId.length > 0) {
      this.onCancelProfileAuthorization(previousId);
    }
    this.reauthorizeProfileDialog?.close();
    const session: TailnetSessionState | undefined = this.tailscaleState.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === id);
    this.reauthorizeProfileDialog = new CustomDialogController({
      builder: TailnetAddDialog({
        mode: mode,
        profileId: id,
        accountId: session !== undefined && session.accountId.length > 0 ? session.accountId : this.t('授权状态未知'),
        onAuthorize: async (profileId: string, key: string, web: boolean): Promise<void> =>
          this.onAuthorizeProfile(profileId, key, web),
        onCancel: (): void => {
          if (generation !== this.reauthorizeDialogGeneration) { return; }
          if (this.authorizationProfileId === id) { this.authorizationProfileId = ''; }
          this.onCancelProfileAuthorization(id);
        }
      }),
      autoCancel: false, alignment: DialogAlignment.Center, customStyle: true
    });
    this.reauthorizeProfileDialog.open();
  }

  aboutToDisappear(): void {
    const profileId: string = this.authorizationProfileId;
    ++this.addDialogGeneration;
    ++this.reauthorizeDialogGeneration;
    this.addProfileDialog?.close();
    this.reauthorizeProfileDialog?.close();
    this.authorizationViewActive = false;
    ++this.authorizationViewGeneration;
    this.onCancelAddProfile();
    if (profileId.length > 0) { this.onCancelProfileAuthorization(profileId); }
    this.authorizationProfileId = '';
  }

  // 确认框捕获稳定账号 ID，列表刷新不会把删除目标移到另一账号。
  private confirmRemoveProfile(session: TailnetSessionState): void {
    const id: string = session.profileId;
    this.messageDialogs.show({
      id: 'tailnet-delete-dialog',
      title: this.t('删除 tailnet'),
      message: this.t('将删除 tailnet“%s”，确定删除吗？').replace('%s', session.displayName),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('删除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index !== 1) { return; }
      try { this.onRemoveProfile(id); } catch (error) {
        AppErrorReporter.report(this.t('删除失败'), error, this.t('操作失败'), false);
      }
    });
  }

  // 授权方式选择沿用统一材质弹窗；完全关闭后再进入对应流程。
  private chooseAddProfileMethod(): void {
    this.messageDialogs.show({
      id: 'tailnet-add-method-dialog',
      title: this.t('添加 tailnet'),
      message: this.t('选择授权方式'),
      buttons: [{ text: this.t('网页登录'), color: $r('app.color.brand_primary') },
        { text: this.t('使用授权码'), color: $r('app.color.brand_primary') },
        { text: this.t('取消'), color: $r('app.color.text_primary') }]
    }).then((result): void => {
      if (result.index === 0) { this.openAddProfileDialog('web'); }
      else if (result.index === 1) { this.openAddProfileDialog('key'); }
    });
  }

  private openAddProfileDialog(mode: string): void {
    const generation: number = ++this.addDialogGeneration;
    if (this.addProfileDialog !== undefined) { this.onCancelAddProfile(); }
    this.addProfileDialog?.close();
    this.addProfileDialog = new CustomDialogController({
      builder: TailnetAddDialog({ mode, profileId: '',
        onAuthorize: async (_profileId: string, key: string, web: boolean): Promise<void> => this.onAddProfile(key, web),
        onCancel: (): void => {
          if (generation === this.addDialogGeneration) { this.onCancelAddProfile(); }
        } }),
      autoCancel: false, alignment: DialogAlignment.Center, customStyle: true
    });
    this.addProfileDialog.open();
  }

  @Builder
  private profileList() {
    Column({ space: 14 }) {
      ActionRow({
        label: this.t('添加 tailnet'), controlId: 'tailnet-profile-add',
        onAction: (): void => this.chooseAddProfileMethod()
      })
      if (this.tailscaleState.sessions.length > 0) {
      Column() {
      Row({ space: 8 }) {
        Text(this.t('已添加 tailnet'))
          .id('tailnet-added-title')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        Button(this.t(this.managementMode ? '取消' : '多选'))
          .id('tailnet-management-toggle')
          .height(32)
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontSize(13)
          .fontColor($r('app.color.brand_primary'))
          .onClick((): void => { this.managementMode = !this.managementMode; this.managementIds = []; })
      }
      .width('100%')
      .padding({ left: 20, right: 12, top: 10, bottom: 10 })
      ForEach(this.tailscaleState.sessions, (session: TailnetSessionState, index: number): void => {
        Row({ space: 12 }) {
          if (this.managementMode) {
            Toggle({ type: ToggleType.Checkbox, isOn: this.managementIds.includes(session.profileId) })
              .id(`tailnet-management-${session.profileId}`)
              .selectedColor($r('app.color.brand_primary'))
              .enabled(session.phase !== 'connected' && session.phase !== 'connecting')
              .onChange((checked: boolean): void => {
                this.managementIds = checked ? this.managementIds.concat(session.profileId) :
                  this.managementIds.filter((id: string): boolean => id !== session.profileId);
              })
          }
          Text(session.displayName)
            .id(`tailnet-settings-name-${session.profileId}`)
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (TailnetSessionPolicy.warning(session, Date.now()).length > 0) {
            WarningIconButton({
              controlId: `tailnet-settings-warning-${session.profileId}`,
              isError: TailnetSessionPolicy.warning(session, Date.now()) === 'error',
              label: '查看账号提醒',
              onAction: (): void => this.showProfileWarning(session)
            })
          }
          Button(this.t('重新授权'))
            .id(`tailnet-profile-reauthorize-${session.profileId}`)
            .height(32)
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontSize(13)
            .fontColor($r('app.color.brand_primary'))
            .enabled(!this.profileAuthorizationBusy)
            .onClick((): void => this.requestProfileAuthorization(session))
          Button(this.t('删除'))
            .id(`tailnet-profile-delete-${session.profileId}`)
            .height(32)
            .buttonStyle(ButtonStyleMode.TEXTUAL)
            .fontSize(13)
            .fontColor($r('app.color.status_danger'))
            .enabled(session.phase !== 'connecting' && session.phase !== 'connected')
            .onClick((): void => this.confirmRemoveProfile(session))
        }
        .id(`tailnet-settings-row-${session.profileId}`)
        .width('100%')
        .height(64)
        .padding({ left: 20, right: 12 })
        if (index < this.tailscaleState.sessions.length - 1) {
          Divider().color($r('app.color.border_subtle')).margin({ left: 20, right: 12 })
        }
      }, (session: TailnetSessionState): string =>
        `${session.profileId}:${session.displayName}:${session.selected}:${session.phase}:${session.error}:` +
          `${session.errorDetail}:${session.keyExpiresAt}:${TailnetSessionPolicy.warning(session, Date.now())}`)
      }
      .width('100%')
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(16)
      .border({ width: 1, color: $r('app.color.border_subtle') })
      }
    }
    .width('100%')
  }
  private controlUrlEditLogged: boolean = false;

  aboutToAppear(): void {
    this.authorizationViewActive = true;
    const requested: string = this.tailscaleState.requestedAuthorizationProfileId;
    this.tailscaleState.requestedAuthorizationProfileId = '';
    const session: TailnetSessionState | undefined = this.tailscaleState.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === requested);
    if (session !== undefined) { this.requestProfileAuthorization(session); }
    this.deviceNameDraft = this.tailscaleState.deviceName;
    this.allowLocalLanAccess = this.tailscaleState.allowLocalLanAccess;
    this.acceptSubnetRoutes = this.tailscaleState.acceptSubnetRoutes;
    this.useTailnetDns = this.tailscaleState.useTailnetDns;
    this.customDns = this.tailscaleState.customDns;
  }

  private async saveDeviceName(): Promise<void> {
    const name: string = this.deviceNameDraft.trim();
    if (this.deviceNameSaving || name.length === 0) { return; }
    this.deviceNameSaving = true;
    try {
      if (!await this.onSaveDeviceName(name)) {
        return;
      }
      this.deviceNameDraft = name;
      await this.messageDialogs.show({
        id: 'tailnet-device-name-saved-dialog',
        title: this.t('已保存'),
        message: this.t('新的名称将在下次连接时生效'),
        buttons: [{ text: this.t('确定'), primary: true }]
      });
    } catch (error) {
      AppErrorReporter.report('设备名称保存失败，请重试', error, '操作失败', false);
    } finally {
      this.deviceNameSaving = false;
    }
  }

  // 返回时验证整份草稿；无效地址留在当前页供用户修正。
  private saveNetworkSettings(showError: boolean): boolean {
    // Tailnet DNS 开启时保留草稿，仅在实际使用自定义 DNS 前校验。
    const dns: string = this.customDns.trim();
    if (!this.useTailnetDns && !validTailnetCustomDns(dns)) {
      if (showError) {
        AppErrorReporter.report('请输入有效的 DNS IP 地址或域名', new Error('Invalid custom DNS address'),
          '操作失败', false);
      }
      return false;
    }
    return this.onSaveNetworkSettings({ allowLocalLanAccess: this.allowLocalLanAccess,
      acceptSubnetRoutes: this.acceptSubnetRoutes, useTailnetDns: this.useTailnetDns, customDns: dns });
  }

  // 启停切换期间不编辑网络参数，已连接时允许修改草稿。
  private networkFieldsEnabled(): boolean {
    return !this.appState.networkPreferencesSaving && !this.appState.connectionBusy &&
      !this.appState.protocolSwitchBusy && this.tailscaleState.connectionPhase !== 'connecting';
  }

  private officialControlServer(): boolean {
    return this.tailscaleState.controlUrl === OFFICIAL_CONTROL_URL;
  }

  private setCustomControlServer(custom: boolean): void {
    OperationLog.info(`Control server setting changed to ${custom ? 'custom' : 'official'}`);
    if (custom) {
      this.tailscaleState.controlUrl = this.tailscaleState.customControlUrl;
      return;
    }
    if (!this.officialControlServer()) {
      this.tailscaleState.customControlUrl = this.tailscaleState.controlUrl;
    }
    this.tailscaleState.controlUrl = OFFICIAL_CONTROL_URL;
  }

  @Builder
  private controlServerSwitch() {
    Row({ space: 16 }) {
      Text(this.t('控制服务器'))
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      Text(this.officialControlServer() ? this.t('官方') : this.t('自定义'))
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
      Toggle({ type: ToggleType.Switch, isOn: !this.officialControlServer() })
        .id('custom-control-server-switch')
        .selectedColor($r('app.color.brand_primary'))
        .onChange((isOn: boolean): void => this.setCustomControlServer(isOn))
    }
    .width('100%')
    .height(56)
  }

  @Builder
  private content(showLogout: boolean) {
    Column({ space: 14 }) {
      // 弹窗宿主保留生命周期，但不占首项前的列间距。
      MessageDialogHost({ state: this.messageDialogs })
        .visibility(Visibility.None)
      this.profileList()
      Column({ space: 16 }) {
        LabeledTextInput({
          label: this.t('设备名称'),
          inputId: 'device-name-input',
          value: this.deviceNameDraft,
          placeholder: this.t('设备名称'),
          onValueChange: (value: string): void => {
            this.deviceNameDraft = value;
          }
        })
        .enabled(!this.deviceNameSaving)
        Button(this.deviceNameSaving ? this.t('保存中…') : this.t('保存'))
          .id('device-name-save')
          .width('100%')
          .height(44)
          .backgroundColor($r('app.color.brand_primary'))
          .fontColor(Color.White)
          .enabled(!this.deviceNameSaving && this.deviceNameDraft.trim().length > 0)
          .onClick((): void => { void this.saveDeviceName(); })
        // Headscale 适配完成后再恢复控制服务器切换入口。
        // this.controlServerSwitch()
        /* Headscale 适配完成后恢复自定义控制服务器地址输入。
        if (!this.officialControlServer()) {
          LabeledTextInput({
            label: this.t('服务器地址'),
            inputId: 'custom-control-url-input',
            value: this.tailscaleState.controlUrl,
            placeholder: 'https://control.example.com',
            onValueChange: (value: string): void => {
              this.tailscaleState.controlUrl = value;
              this.tailscaleState.customControlUrl = value;
              if (!this.controlUrlEditLogged) {
                OperationLog.info('Custom control server address changed');
                this.controlUrlEditLogged = true;
              }
            }
          })
        }
        */
      }
      .width('100%')
      .padding(20)
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(20)
      .border({ width: 1, color: $r('app.color.border_subtle') })
      Column() {
        OptionRow({
          label: this.t('出口节点允许访问本地局域网'),
          controlId: 'exit-node-lan-access-switch',
          value: this.allowLocalLanAccess,
          isEnabled: this.networkFieldsEnabled(),
          onToggle: (isOn: boolean): void => { this.allowLocalLanAccess = isOn; }
        })
        Divider().color($r('app.color.border_subtle'))
        OptionRow({
          label: this.t('接受子网路由'), controlId: 'subnet-route-switch', value: this.acceptSubnetRoutes,
          isEnabled: this.networkFieldsEnabled(),
          onToggle: (isOn: boolean): void => { this.acceptSubnetRoutes = isOn; }
        })
        Divider().color($r('app.color.border_subtle'))
        OptionRow({
          label: this.t('使用 Tailnet DNS'), controlId: 'tailnet-dns-switch', value: this.useTailnetDns,
          isEnabled: this.networkFieldsEnabled(),
          onToggle: (isOn: boolean): void => { this.useTailnetDns = isOn; }
        })
        LabeledTextInput({
          label: this.t('自定义 DNS'), inputId: 'tailnet-custom-dns-input', value: this.customDns,
          placeholder: this.useTailnetDns ? '' : this.t('IP 地址或域名'),
          inputEnabled: !this.useTailnetDns && this.networkFieldsEnabled(),
          onValueChange: (value: string): void => {
            if (!this.useTailnetDns) { this.customDns = value; }
          }
        })
        .padding({ bottom: 12 })
        .opacity(this.useTailnetDns ? 0.5 : 1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 4, bottom: 4 })
      .backgroundColor($r('app.color.surface_card'))
      .borderRadius(20)
      .border({ width: 1, color: $r('app.color.border_subtle') })
      if (this.tailscaleState.sessions.length === 0 && showLogout) {
        ActionRow({
          label: this.t('注销 Tailscale'),
          controlId: 'tailscale-logout-navigation',
          danger: true,
          onAction: this.onLogout
        })
      }
    }
    .width('100%')
  }

  build() {
    NavDestination() {
      if (this.tailscaleState.authenticated) {
        PageScaffold({
          maxWidth: 840,
          content: (): void => {
            this.content(true)
          }
        })
      } else {
        PageScaffold({
          maxWidth: 840,
          content: (): void => {
            this.content(false)
          }
        })
      }
    }
    .title(this.t('Tailscale 设置'))
    .menus(this.managementMode ? [{ value: this.t('删除'),
      isEnabled: this.managementIds.length > 0, action: (): void => this.removeManagedProfiles() }] : [])
    .onBackPressed((): boolean => this.handleBackPressed())
    // 导航栈被桌面入口直接清理时，也保留可用的草稿。
    .onWillDisappear((): void => { this.saveNetworkSettings(false); })
  }
}

// 新增弹窗保留内存中的授权码草稿，成功或关闭时清空。
@CustomDialog
export struct TailnetAddDialog {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  controller: CustomDialogController;
  @State private keyDraft: string = '';
  @Prop mode: string = 'key';
  @Prop profileId: string = '';
  @Prop accountId: string = '';
  @State private busy: boolean = false;
  @State private statusMessage: string = '';
  private active: boolean = true;
  private completed: boolean = false;
  onAuthorize: (profileId: string, key: string, web: boolean) => Promise<void> = async (): Promise<void> => {};
  onCancel: () => void = (): void => {};

  aboutToAppear(): void {
    this.keyDraft = '';
    this.busy = false;
    this.statusMessage = '';
    this.active = true;
    this.completed = false;
    if (this.mode === 'web') { void this.authorize(true); }
  }
  aboutToDisappear(): void {
    this.active = false;
    this.keyDraft = '';
    if (!this.completed) { this.onCancel(); }
  }

  // 提交期间冻结输入，失败后在同一弹窗显示脱敏原因。
  private async authorize(web: boolean): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    this.statusMessage = '';
    try {
      await this.onAuthorize(this.profileId, this.keyDraft.trim(), web);
    } catch (error) {
      if (this.active) {
        const key: string = this.keyDraft.trim();
        const message: string = error instanceof Error ? error.message : '';
        const detail: string = message.length === 0 ? '' :
          AppErrorReporter.safeDetail(key.length > 0 ? message.split(key).join('[REDACTED]') : message);
        if (this.profileId.length > 0) {
          this.completed = true;
          this.onCancel();
          AppErrorReporter.report(AppLocalization.text(detail || '授权失败，请重试', this.appLocale),
            error, AppLocalization.text('授权失败', this.appLocale), false);
          this.controller.close();
        } else {
          this.statusMessage = detail.length > 0 ? AppLocalization.text(detail, this.appLocale) :
            AppLocalization.text(web ? '获取登录链接失败，请检查网络后重试' : '授权失败，请重试', this.appLocale);
        }
      }
      return;
    } finally {
      if (this.active) { this.busy = false; }
    }
    if (!this.active) { return; }
    this.completed = true;
    this.keyDraft = '';
    if (!web && this.profileId.length === 0) {
      const prompt = this.getUIContext().getPromptAction();
      this.controller.close();
      try { prompt.showToast({ message: AppLocalization.text('添加成功', this.appLocale) }); } catch (_) {}
    } else {
      this.controller.close();
    }
  }

  @Builder
  private content() {
    Column({ space: 16 }) {
      if (this.profileId.length > 0) {
        Text(`${AppLocalization.text('账号 ID', this.appLocale)}: ${this.accountId}`)
          .id('tailnet-reauthorize-identity')
          .fontSize(13).fontColor($r('app.color.text_secondary')).width('100%').maxLines(3)
      }
      if (this.mode === 'key') {
        LabeledTextInput({ label: AppLocalization.keyText('ui_auth_key', '授权码', this.appLocale), initialFocus: true,
          inputId: this.profileId.length > 0 ? 'tailnet-profile-auth-key' : 'tailnet-add-auth-key',
          value: this.keyDraft, placeholder: AppLocalization.text('请输入授权码', this.appLocale), password: true,
          inputEnabled: !this.busy,
          onValueChange: (value: string): void => { if (!this.busy) { this.keyDraft = value; } } })
        Text(AppLocalization.text('本应用不会保存授权码信息，如果使用的是临时授权码，断开连接后需要重新授权。', this.appLocale))
          .id('tailnet-auth-key-note')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      if (this.busy && this.mode === 'web') {
        Row({ space: 12 }) {
          LoadingProgress().width(24).height(24)
          Text(AppLocalization.text('正在获取登录链接，请稍后在浏览器中完成登录', this.appLocale))
            .fontSize(14).fontColor($r('app.color.text_secondary')).layoutWeight(1).maxLines(3)
        }.id('tailnet-add-web-loading').width('100%').alignItems(VerticalAlign.Center)
      } else if (this.statusMessage.length > 0) {
        Text(this.statusMessage).id('tailnet-add-status-error')
          .fontSize(14).fontColor($r('app.color.status_danger')).width('100%').maxLines(4)
      } else if (this.busy) {
        Row({ space: 8 }) {
          LoadingProgress().width(20).height(20)
          Text(AppLocalization.text('正在验证授权码', this.appLocale))
            .fontSize(14).fontColor($r('app.color.text_secondary'))
        }.width('100%').alignItems(VerticalAlign.Center)
      }
      Row({ space: 12 }) {
        Button(AppLocalization.text('取消', this.appLocale))
          .id(this.profileId.length > 0 ? 'tailnet-profile-auth-cancel' : 'tailnet-profile-add-cancel')
          .layoutWeight(1).height(44)
          .fontColor($r('app.color.text_primary')).backgroundColor($r('app.color.surface_subtle'))
           .onClick((): void => {
             this.active = false;
             this.keyDraft = '';
             this.completed = true;
             this.onCancel();
             this.controller.close();
           })
        if (this.mode === 'key') {
        Button(AppLocalization.text(this.profileId.length > 0 ? '登录' : '确定', this.appLocale))
          .id(this.profileId.length > 0 ? 'tailnet-profile-auth-submit' : 'tailnet-profile-add-submit')
          .layoutWeight(1).height(44)
          .fontColor(Color.White).backgroundColor($r('app.color.brand_primary'))
          .enabled(!this.busy && (this.profileId.length > 0 ? this.keyDraft.trim().startsWith('tskey-auth-') :
            this.keyDraft.trim().length > 0))
          .onClick((): void => { void this.authorize(false); })
        } else if (!this.busy && this.statusMessage.length > 0) {
          Button(AppLocalization.text('重试', this.appLocale))
            .id('tailnet-add-retry').layoutWeight(1).height(44)
            .fontColor(Color.White).backgroundColor($r('app.color.brand_primary'))
            .onClick((): void => { void this.authorize(true); })
        }
      }
    }
  }

  build() {
    DialogScaffold({ title: AppLocalization.text(this.profileId.length > 0 ? '重新授权' : '添加 tailnet', this.appLocale),
      content: (): void => this.content() })
  }
}
