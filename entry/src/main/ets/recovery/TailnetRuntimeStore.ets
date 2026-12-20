import { fileIo } from '@kit.CoreFileKit';
import { TailnetProfileStore } from './TailnetProfileStore';

// 跨进程运行快照只允许脱敏字段，不能序列化包含 authUrl 的 Native 状态。
export interface TailnetRuntimeSnapshot {
  profileId: string;
  phase: string;
  error: string;
  errorDetail?: string;
  ips: string;
  routes: string;
  updatedAt: number;
  generation: string;
  exitNodeStatus?: string;
  // Extension 首次确认就绪的出口选择时间戳，用于隔离切换前的心跳。
  exitSelectionUpdatedAt?: number;
}

// Extension 单写、UI 只读；原子替换避免首页看到半条状态。
export class TailnetRuntimeStore {
  // 新授权完成后旧请求的失效快照不能继续覆盖新的授权标记。
  static clear(filesDir: string, profileId: string): void {
    if (!TailnetProfileStore.isValidProfileId(profileId)) { return; }
    const path: string = `${filesDir}/tailnet-runtime-${profileId}.json`;
    if (fileIo.accessSync(path)) { fileIo.unlinkSync(path); }
  }
  static save(filesDir: string, snapshot: TailnetRuntimeSnapshot): void {
    if (!TailnetProfileStore.isValidProfileId(snapshot.profileId)) { throw new Error('Invalid profile ID'); }
    const path: string = `${filesDir}/tailnet-runtime-${snapshot.profileId}.json`;
    const temporary: string = `${path}.tmp`;
    const projected: TailnetRuntimeSnapshot = {
      profileId: snapshot.profileId, phase: snapshot.phase, error: snapshot.error,
      ips: snapshot.ips, routes: snapshot.routes, updatedAt: snapshot.updatedAt, generation: snapshot.generation
    };
    if (typeof snapshot.exitNodeStatus === 'string') { projected.exitNodeStatus = snapshot.exitNodeStatus; }
    if (typeof snapshot.exitSelectionUpdatedAt === 'number') {
      projected.exitSelectionUpdatedAt = snapshot.exitSelectionUpdatedAt;
    }
    if (typeof snapshot.errorDetail === 'string') { projected.errorDetail = snapshot.errorDetail; }
    const file: fileIo.File = fileIo.openSync(temporary,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, JSON.stringify(projected));
      fileIo.fsyncSync(file.fd);
    } finally { fileIo.closeSync(file); }
    fileIo.renameSync(temporary, path);
  }

  // 过期记录不代表在线，且必须绑定当前启动请求，避免进程重启复用旧结果。
  static load(filesDir: string, profileId: string, generation: string): TailnetRuntimeSnapshot | undefined {
    if (!TailnetProfileStore.isValidProfileId(profileId) || generation.length === 0) { return undefined; }
    try {
      const snapshot: TailnetRuntimeSnapshot = JSON.parse(fileIo.readTextSync(
        `${filesDir}/tailnet-runtime-${profileId}.json`)) as TailnetRuntimeSnapshot;
      if (snapshot.profileId !== profileId || snapshot.generation !== generation ||
        typeof snapshot.updatedAt !== 'number' || !Number.isFinite(snapshot.updatedAt) ||
        (snapshot.phase === 'connected' && Date.now() - snapshot.updatedAt > 10000) ||
        (snapshot.phase === 'connecting' && Date.now() - snapshot.updatedAt > 40000) ||
        snapshot.updatedAt > Date.now() + 1000 ||
        !['connecting', 'connected', 'disconnected', 'error', 'expired', 'loginRequired'].includes(snapshot.phase) ||
        typeof snapshot.error !== 'string' || typeof snapshot.ips !== 'string' ||
        typeof snapshot.routes !== 'string' ||
        (snapshot.exitNodeStatus !== undefined && typeof snapshot.exitNodeStatus !== 'string') ||
        (snapshot.exitSelectionUpdatedAt !== undefined &&
          (typeof snapshot.exitSelectionUpdatedAt !== 'number' || !Number.isFinite(snapshot.exitSelectionUpdatedAt))) ||
        (snapshot.errorDetail !== undefined && typeof snapshot.errorDetail !== 'string')) { return undefined; }
      return snapshot;
    } catch (_) { return undefined; }
  }
}
