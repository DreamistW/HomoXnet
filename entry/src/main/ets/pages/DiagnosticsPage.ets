import { AppLocalization } from '../localization/AppLocalization';
import { PageScaffold } from '../components/PageScaffold';
import { DiagnosticVpnSnapshot, resolveDiagnosticVpnState } from '../models/DiagnosticVpnState';
import { TailscaleState } from '../models/TailscaleState';
import { WireGuardState } from '../models/WireGuardState';
import tailscaleNativeBridge from '../native/TailscaleNativeBridge';
import wireGuardNativeBridge from '../native/WireGuardNativeBridge';
import { deviceInfo } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { OperationLog } from '../services/OperationLog';
import { AppErrorReporter } from '../services/AppErrorReporter';

@Component
// 开发者诊断页：展示双协议 VPN 状态快照并支持导出/分享日志；
// 只读取状态与原生诊断接口，不修改隧道生命周期。
export struct DiagnosticsPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @ObjectLink tailscaleState: TailscaleState;
  @ObjectLink wireGuardState: WireGuardState;
  @Prop wireGuardAddress: string = '';
  // 通过系统选择器保存日志，只写入用户显式授权的目标。
  private async exportLog(): Promise<void> {
    try {
      OperationLog.info('Diagnostic log export requested');
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const snapshot: string = await OperationLog.exportSnapshot(context.cacheDir);
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [snapshot.substring(snapshot.lastIndexOf('/') + 1)];
      const destinations = await new picker.DocumentViewPicker(context).save(options);
      if (destinations.length === 0) { return; }
      const output = fileIo.openSync(destinations[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try { await fileIo.copyFile(snapshot, output.fd); }
      finally { fileIo.closeSync(output); }
    } catch (error) {
      AppErrorReporter.report('导出日志失败', error, '操作失败', false);
    }
  }

  private identityValue(name: string): string {
    try {
      const fields: string[] = tailscaleNativeBridge.tailnetClientIdentity().split('|');
      const prefix: string = `${name}=`;
      for (let index: number = 0; index < fields.length; index++) {
        if (fields[index].startsWith(prefix)) {
          return fields[index].substring(prefix.length);
        }
      }
    } catch (_) {
    }
    return this.t('不可用');
  }

  private tailscaleCoreStatus(): string {
    try {
      return tailscaleNativeBridge.probeLibTailscale() > 0 ? this.t('正常') : this.t('异常');
    } catch (_) {
      return this.t('异常');
    }
  }

  private wireGuardIdentityValue(name: string): string {
    try {
      const fields: string[] = wireGuardNativeBridge.wireGuardCoreIdentity().split('|');
      const prefix: string = `${name}=`;
      for (let index: number = 0; index < fields.length; index++) {
        if (fields[index].startsWith(prefix)) {
          return fields[index].substring(prefix.length);
        }
      }
    } catch (_) {
    }
    return this.t('不可用');
  }

  private wireGuardCoreVersion(): string {
    const version: string = this.wireGuardIdentityValue('version');
    return version === this.t('不可用') || version === 'unknown' ? this.t('不可用') : `wireguard-go ${version}`;
  }

  private wireGuardCoreStatus(): string {
    try {
      return wireGuardNativeBridge.wireGuardCoreIdentity().split('|').includes('engine=available') ? this.t('正常') : this.t('异常');
    } catch (_) {
      return this.t('异常');
    }
  }

  private systemVersion(): string {
    const name: string = deviceInfo.distributionOSName.trim();
    const version: string = deviceInfo.distributionOSVersion.trim();
    const display: string = `${name.length > 0 ? name : 'HarmonyOS'} ${version.length > 0 ?
      version : deviceInfo.osFullName}`.trim();
    return `${display} (API ${deviceInfo.sdkApiVersion})`;
  }

  private vpnSnapshot(): DiagnosticVpnSnapshot {
    return resolveDiagnosticVpnState(this.tailscaleState.connectionPhase, this.tailscaleState.currentIp,
      this.wireGuardState.connectionPhase, this.wireGuardAddress);
  }

  @Builder
  private diagnosticRow(label: string, value: string, controlId: string) {
    Row({ space: 12 }) {
      Text(label)
        .id(`${controlId}-label`)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(2)
        .constraintSize({ maxWidth: '40%' })
        .wordBreak(WordBreak.NORMAL)
      Text(this.t(value))
        .id(`${controlId}-value`)
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .layoutWeight(3)
        .constraintSize({ maxWidth: '60%' })
        .wordBreak(WordBreak.BREAK_ALL)
        .textAlign(TextAlign.End)
    }
    .id(controlId)
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .constraintSize({ minHeight: 56 })
    .padding({ top: 12, bottom: 12 })
  }

  @Builder
  private content() {
    Column() {
      this.diagnosticRow(this.t('Tailscale 核心版本'), this.identityValue('version'), 'diagnostics-tailscale-version')
      Divider().color($r('app.color.border_subtle'))
      this.diagnosticRow(this.t('Tailscale 核心状态'), this.tailscaleCoreStatus(), 'diagnostics-tailscale-core-status')
      Divider().color($r('app.color.border_subtle'))
      this.diagnosticRow(this.t('WireGuard 核心版本'), this.wireGuardCoreVersion(), 'diagnostics-wireguard-version')
      Divider().color($r('app.color.border_subtle'))
      this.diagnosticRow(this.t('WireGuard 核心状态'), this.wireGuardCoreStatus(), 'diagnostics-wireguard-core-status')
      Divider().color($r('app.color.border_subtle'))
      this.diagnosticRow(this.t('系统版本'), this.systemVersion(), 'diagnostics-system-version')
      Divider().color($r('app.color.border_subtle'))
      this.diagnosticRow(this.t('VPN 状态'), this.vpnSnapshot().status, 'diagnostics-vpn-status')
      Divider().color($r('app.color.border_subtle'))
      Row({ space: 12 }) {
        Text(this.t('导出日志文件'))
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .wordBreak(WordBreak.NORMAL)
        Button(this.t('导出'))
          .id('diagnostics-export-log')
          .width(64)
          .flexShrink(0)
          .height(36)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand_primary'))
          .onClick((): void => { void this.exportLog(); })
      }
      .id('diagnostics-export-row')
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .constraintSize({ minHeight: 56 })
      .padding({ top: 12, bottom: 12 })
    }
    .width('100%')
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
    .title(this.t('开发者诊断'))
  }
}
