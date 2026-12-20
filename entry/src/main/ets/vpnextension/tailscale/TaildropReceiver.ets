import { hilog } from '@kit.PerformanceAnalysisKit';

// 核心确认完成的文件；接收 ID 与展示名分离，允许不同来源发送同名文件。
export interface TaildropIncoming {
  id: string;
  name: string;
  storedName: string;
  size: number;
  sender: string;
  receivedAt: number;
}

// 持久化完成后才确认核心收件；重复回调由收件历史去重。
export interface TaildropReceivePort {
  list: (profileId: string) => Promise<TaildropIncoming[]>;
  reconcile: (profileId: string, waiting: TaildropIncoming[]) => Promise<void>;
  importFile: (profileId: string, item: TaildropIncoming) => Promise<void>;
  acknowledge: (profileId: string, item: TaildropIncoming) => Promise<void>;
}

const INBOX_SCAN_INTERVAL_MS = 3000;
// 一轮只处理有限文件，避免某个账号积压时其他账号长时间没有扫描机会。
const FILES_PER_PROFILE_SCAN = 8;
const RECEIVER_ERROR_LOG_INTERVAL_MS = 60000;

// VPN Extension 而非 UI 页面负责收件；打开收件箱不会启动第二个收件任务。
export class TaildropReceiver {
  private readonly port: TaildropReceivePort;
  private readonly profiles: () => string[];
  private running: boolean = false;
  private generation: number = 0;
  private busy: boolean = false;
  private nextScan: number = 0;
  private nextErrorLog: number = 0;

  constructor(port: TaildropReceivePort, profiles: () => string[]) {
    this.port = port;
    this.profiles = profiles;
  }

  start(): void {
    this.running = true;
    this.tick();
  }

  stop(): void {
    this.running = false;
    this.generation++;
    this.nextScan = 0;
  }

  // 单飞扫描，不占用现有命令和路由调度，也不会重复导入大文件。
  tick(): void {
    if (!this.running || this.busy || Date.now() < this.nextScan) { return; }
    const generation: number = this.generation;
    this.busy = true;
    void this.scan(generation).finally((): void => {
      this.busy = false;
      if (this.generation === generation) { this.nextScan = Date.now() + INBOX_SCAN_INTERVAL_MS; }
    }).catch((): void => { this.logFailure(); });
  }

  private async scan(generation: number): Promise<void> {
    for (const profileId of this.profiles()) {
      if (!this.current(generation, profileId)) { continue; }
      try {
        const waiting: TaildropIncoming[] = await this.port.list(profileId);
        if (!this.current(generation, profileId)) { continue; }
        try { await this.port.reconcile(profileId, waiting); } catch (_) { this.logFailure(); }
        await this.importWaiting(profileId, waiting, generation);
      } catch (_) {
        this.logFailure();
      }
    }
  }

  private async importWaiting(profileId: string, waiting: TaildropIncoming[], generation: number): Promise<void> {
    let imported: number = 0;
    for (const item of waiting) {
      if (imported >= FILES_PER_PROFILE_SCAN || !this.current(generation, profileId)) { return; }
      try {
        await this.port.importFile(profileId, item);
        // 停机时保留核心副本，后续同一收件 ID 可安全重试与确认。
        if (!this.current(generation, profileId)) { return; }
        await this.port.acknowledge(profileId, item);
        imported++;
      } catch (_) {
        this.logFailure();
      }
    }
  }

  private current(generation: number, profileId: string): boolean {
    return this.running && this.generation === generation && this.profiles().includes(profileId);
  }

  private logFailure(): void {
    const now: number = Date.now();
    if (now < this.nextErrorLog) { return; }
    this.nextErrorLog = now + RECEIVER_ERROR_LOG_INTERVAL_MS;
    hilog.warn(0x0000, 'TaildropReceiver', 'Taildrop inbox scan or import failed; pending files will be retried');
  }
}
