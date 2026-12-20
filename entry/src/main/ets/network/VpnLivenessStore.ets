import { fileIo } from '@kit.CoreFileKit';
import { process } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const FILE_NAME = 'homoxnet-vpn-liveness.json';
const MAX_AGE_MS = 20000;

interface VpnLiveness {
  active: boolean;
  updatedAt: number;
  connectedAt?: number;
  pid?: number;
  mode?: string;
}

export interface VpnLivenessObservation {
  state: string;
  ageMs: number;
  pid: number;
  connectedAt?: number;
  mode?: string;
}

// A result file can outlive a killed VPN process. Freshness is required to
// acquire a task; delayed samples do not prove an existing VPN has terminated.
export class VpnLivenessStore {
  private static connectedAt: number = 0;
  private static ownerFile: fileIo.File | undefined = undefined;
  private static lastOwnerQueryErrorAt: number = 0;

  static save(filesDir: string, active: boolean, mode: string = ''): void {
    if (active && VpnLivenessStore.ownerFile === undefined) {
      let owner: fileIo.File | undefined = undefined;
      try {
        owner = fileIo.openSync(VpnLivenessStore.ownerPath(filesDir, process.pid),
          fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE);
        owner.tryLock(true);
        VpnLivenessStore.ownerFile = owner;
      } catch (error) {
        if (owner !== undefined) { try { fileIo.closeSync(owner); } catch (_) {} }
        hilog.warn(0, 'VpnLivenessStore', 'VPN_OWNER_LOCK_FAILED|code=%{public}d',
          (error as BusinessError).code ?? -1);
      }
    }
    // 隧道真正开始时记录会话起点，后续心跳和 UI 重挂载不重置计时。
    if (active && VpnLivenessStore.connectedAt === 0) { VpnLivenessStore.connectedAt = Date.now(); }
    const value: VpnLiveness = { active: active, updatedAt: Date.now(), pid: process.pid,
      connectedAt: VpnLivenessStore.connectedAt, mode: mode };
    if (!active) { VpnLivenessStore.connectedAt = 0; }
    const path: string = `${filesDir}/${FILE_NAME}`;
    const temporary: string = `${path}.tmp`;
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(temporary, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(value));
      fileIo.closeSync(file);
      file = undefined;
      fileIo.renameSync(temporary, path);
    } catch (_) {
      if (file !== undefined) {
        try { fileIo.closeSync(file); } catch (_) {}
      }
    } finally {
      if (!active && VpnLivenessStore.ownerFile !== undefined) {
        const owner: fileIo.File = VpnLivenessStore.ownerFile;
        VpnLivenessStore.ownerFile = undefined;
        try { fileIo.closeSync(owner); } catch (_) {}
        try { fileIo.unlinkSync(VpnLivenessStore.ownerPath(filesDir, process.pid)); } catch (_) {}
      }
    }
  }

  private static ownerPath(filesDir: string, pid: number): string {
    return `${filesDir}/homoxnet-vpn-owner-${pid}.lock`;
  }

  // A kernel file lock survives suspended ArkTS timers and is released on
  // process exit. UI process enumeration cannot observe all VPN extensions.
  // Only the documented lock-contention error proves an owner still holds it.
  static queryOwner(filesDir: string, pid: number): string {
    if (!Number.isInteger(pid) || pid <= 0) { return 'missing'; }
    // VPN Extension 自己也读卡片投影；直接用持有的句柄，不再打开并探测同一把锁。
    if (pid === process.pid && VpnLivenessStore.ownerFile !== undefined) { return 'present'; }
    let owner: fileIo.File | undefined = undefined;
    try {
      owner = fileIo.openSync(VpnLivenessStore.ownerPath(filesDir, pid), fileIo.OpenMode.READ_WRITE);
      owner.tryLock(true);
      return 'missing';
    } catch (error) {
      const code: number = (error as BusinessError).code ?? -1;
      // EAGAIN is 13900010 on this phone; SDKs also document EWOULDBLOCK
      // (13900034). Both mean contention only after open succeeded.
      if (owner !== undefined && (code === 13900010 || code === 13900034)) { return 'present'; }
      if (owner === undefined && code === 13900002) { return 'missing'; }
      if (Date.now() - VpnLivenessStore.lastOwnerQueryErrorAt >= 30000) {
        VpnLivenessStore.lastOwnerQueryErrorAt = Date.now();
        hilog.warn(0, 'VpnLivenessStore',
          'VPN_OWNER_QUERY_UNCERTAIN|vpn_pid=%{public}d|opened=%{public}s|code=%{public}d|detail=%{public}s',
          pid, String(owner !== undefined), code, (error as BusinessError).message ?? 'unknown');
      }
      return 'unknown';
    } finally {
      if (owner !== undefined) { try { fileIo.closeSync(owner); } catch (_) {} }
    }
  }

  static isActive(filesDir: string): boolean {
    return VpnLivenessStore.read(filesDir).state === 'fresh';
  }

  static read(filesDir: string): VpnLivenessObservation {
    try {
      const value: VpnLiveness = JSON.parse(fileIo.readTextSync(`${filesDir}/${FILE_NAME}`)) as VpnLiveness;
      const age: number = Date.now() - value.updatedAt;
      const candidate: number = value.pid ?? -1;
      const pid: number = Number.isInteger(candidate) && candidate > 0 ? candidate : -1;
      if (!Number.isFinite(value.updatedAt) || typeof value.active !== 'boolean') {
        return { state: 'unreadable', ageMs: -1, pid: -1 };
      }
      if (!value.active) { return { state: 'stopped', ageMs: age, pid: pid, connectedAt: value.connectedAt }; }
      return { state: age >= 0 && age <= MAX_AGE_MS ? 'fresh' : 'delayed', ageMs: age, pid: pid,
        connectedAt: value.connectedAt, mode: value.mode };
    } catch (_) {
      return { state: 'unreadable', ageMs: -1, pid: -1 };
    }
  }
}
