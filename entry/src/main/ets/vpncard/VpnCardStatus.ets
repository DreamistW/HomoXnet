import { fileIo } from '@kit.CoreFileKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnLivenessObservation, VpnLivenessStore } from '../network/VpnLivenessStore';
import { VpnCardManager } from './VpnCardManager';

const UI_FILE: string = 'vpn-card-status.json';
const EXTENSION_FILE: string = 'vpn-card-extension.json';
// 另一进程可在任意时刻更新卡片，本进程的投递记录只能用于短期去重。
const CARD_RECONCILE_MS: number = 15000;
export const CARD_START_BUDGET_MS: number = 120000;

// UI 写入连接意图和配置提示；Extension 单独保存实际运行结果。
export class VpnCardSnapshot {
  mode: string = 'tailscale';
  phase: string = 'disconnected';
  count: number = 0;
  pid: number = -1;
  phaseSince: number = 0;
  hasConnected: boolean = false;
  setupRequired: boolean = false;
}

export interface VpnCardExtensionStatus {
  mode: string;
  phase: string;
  count: number;
  pid: number;
  startedAt: number;
  updatedAt: number;
  hasConnected: boolean;
}

// 两个进程分别写各自的文件，卡片读取合并后的脱敏投影。
export class VpnCardStatus {
  private static delivered: string = '';
  private static deliveredAt: number = 0;
  private static delivering: boolean = false;
  private static publishPending: boolean = false;
  private static retryAt: number = 0;

  static liveVpn(filesDir: string): VpnLivenessObservation | undefined {
    const heartbeat = VpnLivenessStore.read(filesDir);
    return (heartbeat.state === 'fresh' || heartbeat.state === 'delayed') &&
      VpnLivenessStore.queryOwner(filesDir, heartbeat.pid) === 'present' ? heartbeat : undefined;
  }

  static readUi(filesDir: string): VpnCardSnapshot {
    const snapshot = new VpnCardSnapshot();
    try {
      const cached = JSON.parse(fileIo.readTextSync(`${filesDir}/${UI_FILE}`)) as VpnCardSnapshot;
      snapshot.mode = cached.mode;
      snapshot.phase = cached.phase;
      snapshot.count = cached.count;
      snapshot.pid = cached.pid;
      snapshot.phaseSince = cached.phaseSince;
      snapshot.hasConnected = cached.hasConnected === true;
      snapshot.setupRequired = cached.setupRequired === true;
    } catch (_) {}
    return snapshot;
  }

  private static readExtension(filesDir: string): VpnCardExtensionStatus | undefined {
    try {
      const status = JSON.parse(fileIo.readTextSync(`${filesDir}/${EXTENSION_FILE}`)) as VpnCardExtensionStatus;
      return status.startedAt > 0 && status.pid > 0 ? status : undefined;
    } catch (_) { return undefined; }
  }

  static read(filesDir: string): VpnCardSnapshot {
    const snapshot = VpnCardStatus.readUi(filesDir);
    const live = VpnCardStatus.liveVpn(filesDir);
    const extension = VpnCardStatus.readExtension(filesDir);
    if (extension !== undefined) {
      snapshot.hasConnected = snapshot.hasConnected || extension.hasConnected === true;
      const liveSession = live?.pid === extension.pid && live?.mode === extension.mode;
      const ownsUiSession = snapshot.pid === extension.pid && snapshot.mode === extension.mode;
      const newResult = extension.updatedAt >= snapshot.phaseSince;
      const stopping = snapshot.phase === 'disconnecting' && ownsUiSession && Date.now() - snapshot.phaseSince < 15000;
      if (extension.phase === 'connected' && liveSession && !stopping) {
        snapshot.mode = extension.mode;
        snapshot.phase = 'connected';
        snapshot.count = extension.count;
        snapshot.pid = extension.pid;
        snapshot.hasConnected = true;
      } else if (newResult && extension.phase !== 'connected' && (!live || liveSession)) {
        snapshot.mode = extension.mode;
        snapshot.phase = extension.phase;
        snapshot.phaseSince = extension.updatedAt;
        snapshot.count = 0;
      }
    }
    const pid = live?.pid ?? -1;
    if (snapshot.phase === 'connected' && (pid <= 0 || pid !== snapshot.pid)) {
      snapshot.phase = 'disconnected';
      snapshot.count = 0;
    }
    if (snapshot.phase === 'disconnecting' && pid <= 0) { snapshot.phase = 'disconnected'; }
    if (snapshot.phase === 'connecting' && Date.now() - snapshot.phaseSince >= CARD_START_BUDGET_MS) {
      snapshot.phase = 'failed';
    }
    return snapshot;
  }

  static saveUi(filesDir: string, serialized: string): boolean {
    return VpnCardStatus.save(`${filesDir}/${UI_FILE}`, serialized);
  }

  // 主界面在交接前退出时收口启动状态；已有 Extension 的请求由它继续发布。
  static onUiExit(filesDir: string): void {
    const snapshot = VpnCardStatus.read(filesDir);
    if (snapshot.phase === 'connecting') {
      const extension = VpnCardStatus.readExtension(filesDir);
      const handedOff = extension !== undefined && extension.mode === snapshot.mode &&
        extension.phase === 'connecting' && Date.now() - extension.startedAt < CARD_START_BUDGET_MS;
      if (!handedOff && VpnCardStatus.liveVpn(filesDir) === undefined) {
        snapshot.phase = 'failed';
        snapshot.phaseSince = Date.now();
        VpnCardStatus.saveUi(filesDir, JSON.stringify(snapshot));
      }
    }
    VpnCardStatus.publish(filesDir);
  }

  // 忽略迟到的旧 Extension 回调，避免覆盖之后启动的隧道。
  static saveExtension(filesDir: string, status: VpnCardExtensionStatus): boolean {
    const previous = VpnCardStatus.readExtension(filesDir);
    if (previous !== undefined && previous.startedAt > status.startedAt) { return true; }
    if (!VpnCardStatus.save(`${filesDir}/${EXTENSION_FILE}`, JSON.stringify(status))) { return false; }
    VpnCardStatus.publish(filesDir);
    return true;
  }

  private static save(path: string, serialized: string): boolean {
    try {
      const file = fileIo.openSync(`${path}.tmp`, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
        fileIo.OpenMode.TRUNC);
      try { fileIo.writeSync(file.fd, serialized); } finally { fileIo.closeSync(file); }
      fileIo.renameSync(`${path}.tmp`, path);
      return true;
    } catch (_) {
      hilog.warn(0, 'VpnDesktop', 'CARD_STATUS_WRITE_FAILED');
      return false;
    }
  }

  static binding(filesDir: string): formBindingData.FormBindingData {
    return formBindingData.createFormBindingData(VpnCardStatus.payload(VpnCardStatus.read(filesDir)));
  }

  private static payload(status: VpnCardSnapshot): string {
    return JSON.stringify({ mode: status.mode, phase: status.phase, count: status.count,
      setupRequired: status.setupRequired });
  }

  // 每个进程单飞，列出卡片之后重新读取，避免推送等待期间已过期的状态。
  static publish(filesDir: string): void {
    const now = Date.now();
    if (!canIUse('SystemCapability.Ability.Form') || now < VpnCardStatus.retryAt) { return; }
    if (VpnCardStatus.delivering) { VpnCardStatus.publishPending = true; return; }
    if (VpnCardStatus.payload(VpnCardStatus.read(filesDir)) === VpnCardStatus.delivered &&
      now - VpnCardStatus.deliveredAt < CARD_RECONCILE_MS) { return; }
    VpnCardStatus.delivering = true;
    Promise.resolve().then(() => VpnCardManager.getPublishedRunningFormInfos()).then(async (forms): Promise<void> => {
      const cards = forms.filter(form => form.formName === 'VpnStatusCard');
      const status = VpnCardStatus.read(filesDir);
      const payload = VpnCardStatus.payload(status);
      const binding = formBindingData.createFormBindingData(payload);
      await Promise.all(cards.map(form => formProvider.updateForm(form.formId, binding)));
      VpnCardStatus.delivered = payload;
      VpnCardStatus.deliveredAt = Date.now();
      hilog.info(0, 'VpnDesktop', 'CARD_UPDATED|phase=%{public}s|count=%{public}d', status.phase, cards.length);
    }).catch((): void => {
      VpnCardStatus.retryAt = Date.now() + 5000;
      hilog.warn(0, 'VpnDesktop', 'CARD_UPDATE_FAILED');
    }).finally((): void => {
      VpnCardStatus.delivering = false;
      if (VpnCardStatus.publishPending) {
        VpnCardStatus.publishPending = false;
        VpnCardStatus.publish(filesDir);
      }
    });
  }
}
