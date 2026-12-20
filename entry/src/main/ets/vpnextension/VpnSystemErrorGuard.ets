import { errorManager } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';

// The system's API wrapper probes modules forbidden in a VPN Extension and
// leaves a pending exception. Only this independently identified native stack
// can continue; application errors retain the previous fatal error policy.
export class VpnSystemErrorGuard {
  private installed: boolean = false;
  private previous: errorManager.ErrorHandler | undefined = undefined;
  private handled: number = 0;
  private filesDir: string = '';
  private handler: errorManager.ErrorHandler = (error: Error): void => {
    const stack: string = typeof error.stack === 'string' ? error.stack : '';
    if (error.name === 'Error' && error.message === 'ArkNativeEngine:NapiLoadModule failed.' &&
        stack.includes('/system/lib64/nativestartuptask/liboh_wrapper.z.so') &&
        stack.includes('VirusProtectionService::OhWrapper::LoadTargetModule') &&
        stack.includes('VirusProtectionService::WrapperLoader::ApplyWrapper')) {
      this.handled++;
      this.record('handled');
      // Never log arbitrary exception messages/stacks: they may contain secrets.
      hilog.warn(0, 'VpnSystemErrorGuard',
        'VPN_SYSTEM_ERROR_GUARD HANDLED|kind=system-wrapper-module-probe|count=%{public}d', this.handled);
      return;
    }
    hilog.error(0, 'VpnSystemErrorGuard', 'VPN_SYSTEM_ERROR_GUARD DELEGATED');
    this.record('delegated');
    if (this.previous !== undefined) {
      this.previous(error);
      return;
    }
    // The API may return an empty previous handler; fail closed in that case.
    new process.ProcessManager().exit(1);
  };

  install(filesDir: string): void {
    if (this.installed) { return; }
    this.filesDir = filesDir;
    try {
      this.previous = errorManager.setDefaultErrorHandler(this.handler);
      this.installed = true;
      this.record('installed');
      hilog.info(0, 'VpnSystemErrorGuard', 'VPN_SYSTEM_ERROR_GUARD INSTALLED');
    } catch (_) {
      // Keep the platform's default policy when registration is unavailable.
      hilog.error(0, 'VpnSystemErrorGuard', 'VPN_SYSTEM_ERROR_GUARD INSTALL_FAILED');
    }
  }

  uninstall(): void {
    if (!this.installed) { return; }
    try {
      errorManager.setDefaultErrorHandler(this.previous);
      this.installed = false;
      this.record('uninstalled');
      this.previous = undefined;
    } catch (_) {
      hilog.error(0, 'VpnSystemErrorGuard', 'VPN_SYSTEM_ERROR_GUARD UNINSTALL_FAILED');
    }
  }

  private record(decision: string): void {
    if (this.filesDir.length === 0) { return; }
    const path: string = `${this.filesDir}/homoxnet-vpn-system-error.json`;
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(`${path}.tmp`, fileIo.OpenMode.CREATE |
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify({ pid: process.pid, installed: this.installed,
        handled: this.handled, decision: decision, updatedAt: Date.now() }));
      fileIo.closeSync(file);
      file = undefined;
      fileIo.renameSync(`${path}.tmp`, path);
    } catch (_) {
      if (file !== undefined) { try { fileIo.closeSync(file); } catch (_) {} }
    }
  }
}
