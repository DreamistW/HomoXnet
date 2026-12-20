import { fileIo } from '@kit.CoreFileKit';
import { TailnetProfileStore, TailnetProfileRecovery, TailnetProfileRecord, TailnetProfileDocument } from './TailnetProfileStore';

const RECOVERY_FILE = 'tailnet-recovery.json';
const STOPPED_FILE = 'tailnet-recovery.stopped';
const PRODUCT_STATUS_FILE = 'tailnet-product-status.json';
const PROFILE_PRODUCT_STATUS_PREFIX = 'tailnet-profile-status-';
const PROFILE_AUTHENTICATED_PREFIX = 'tailnet-profile-authenticated-';
const PING_REQUEST_FILE = 'tailnet-ping-request.json';
const PING_REQUEST_CLAIM_FILE = 'tailnet-ping-request.claim';
const PING_RESULT_FILE = 'tailnet-ping-result.json';
const PING_CANCEL_FILE = 'tailnet-ping-cancel.json';
const AUTHENTICATED_FILE = 'tailnet-authenticated';
const LOGOUT_REQUEST_FILE = 'tailnet-logout-request';
const LOGOUT_RESULT_FILE = 'tailnet-logout-result.json';
const WEB_AUTH_PENDING_FILE = 'tailnet-web-auth-pending';

export interface TailnetProductPeer {
  accessIp?: string;
  name: string;
  dnsName: string;
  ip: string;
  online: boolean;
  exitNodeOption: boolean;
  tags?: string[];
}

export interface TailnetProductStatus {
  authorizationState?: string;
  keyExpiresAt?: number;
  traceId?: string;
  dnsName: string;
  account: string;
  peers: TailnetProductPeer[];
  updatedAt?: number;
}

export interface TailnetPingRequest {
  address: string;
  profileId: string;
  // UUID 与组内轮次共同标识一次请求，与系统时钟无关。
  session: string;
  round: number;
}

export interface TailnetPingResult {
  // 会话实例已更换时，UI 结束整组，不在新实例上继续旧轮次。
  terminal?: boolean;
  session: string;
  round: number;
  success: boolean;
  // normalized：{"via":"direct|derp|peer-relay|unknown","latencyMs":n,"relayCode":".."}
  result: string;
  error: string;
}

// 取消标记按会话号记录：Extension 只丢弃同会话的请求与迟到结果。
export interface TailnetPingCancel {
  session: string;
}

export interface TailnetLogoutResult {
  success: boolean;
  error: string;
}

export interface TailnetRecoveryConfig extends TailnetProfileRecovery {}

export class TailnetRecoveryStore {
  static markWebAuthorizationPending(filesDir: string): void {
    TailnetRecoveryStore.writeMarker(`${filesDir}/${WEB_AUTH_PENDING_FILE}`);
  }

  static isWebAuthorizationPending(filesDir: string): boolean {
    return TailnetRecoveryStore.fileExists(`${filesDir}/${WEB_AUTH_PENDING_FILE}`);
  }

  static clearWebAuthorizationPending(filesDir: string): void {
    TailnetRecoveryStore.removeFile(`${filesDir}/${WEB_AUTH_PENDING_FILE}`);
  }

  static clearUnauthenticatedState(filesDir: string): void {
    TailnetRecoveryStore.removeTree(`${filesDir}/tsnet-state`);
  }

  static load(filesDir: string): TailnetRecoveryConfig | undefined {
    const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(filesDir);
    if (document !== undefined) {
      const profile: TailnetProfileRecovery | undefined = TailnetProfileStore.loadDefaultRecovery(document);
      if (profile === undefined) {
        return undefined;
      }
      if (TailnetProfileStore.isProfileStopped(filesDir, 'legacy-default')) {
        profile.desired = false;
      }
      return profile as TailnetRecoveryConfig;
    }
    // 数据库尚未加载时旧文件是唯一可用来源；加载完成后不再读取。
    return TailnetRecoveryStore.loadLegacy(filesDir);
  }

  // 仅 UI attach 阶段调用；数据库迁移在 initialize 内完成，此处保留旧文件兜底。
  static migrateLegacyProfile(filesDir: string): boolean {
    if (TailnetProfileStore.hasDocument(filesDir)) {
      return false;
    }
    const legacy: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.loadLegacy(filesDir);
    if (legacy === undefined) {
      return false;
    }
    try {
      void TailnetProfileStore.importLegacyRecovery(filesDir, legacy);
      return true;
    } catch (_) {
      return false;
    }
  }

  private static loadLegacy(filesDir: string): TailnetRecoveryConfig | undefined {
    const path: string = TailnetRecoveryStore.path(filesDir);
    try {
      const raw: string = fileIo.readTextSync(path);
      const parsed: TailnetRecoveryConfig = JSON.parse(raw) as TailnetRecoveryConfig;
      if (!TailnetRecoveryStore.isValid(parsed)) {
        return undefined;
      }
      const config: TailnetRecoveryConfig =
        TailnetProfileStore.projectRecovery(parsed) as TailnetRecoveryConfig;
      if (TailnetRecoveryStore.fileExists(`${filesDir}/${STOPPED_FILE}`)) {
        config.desired = false;
      }
      return config;
    } catch (_) {
      return undefined;
    }
  }

  static save(filesDir: string, config: TailnetRecoveryConfig): void {
    if (!TailnetRecoveryStore.isValid(config)) {
      throw new Error('Invalid Tailnet recovery configuration');
    }
    const projected: TailnetRecoveryConfig =
      TailnetProfileStore.projectRecovery(config) as TailnetRecoveryConfig;
    const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(filesDir);
    const existing = document?.profiles.find((item: TailnetProfileRecord): boolean =>
      item.profileId === 'legacy-default');
    const profile: TailnetProfileRecord = {
      profileId: 'legacy-default',
      displayName: existing?.displayName ?? 'Tailnet',
      recovery: projected
    };
    TailnetProfileStore.saveProfile(filesDir, profile);
  }

  static loadProfileRecovery(filesDir: string, profileId: string): TailnetRecoveryConfig | undefined {
    if (!TailnetProfileStore.isValidProfileId(profileId)) {
      return undefined;
    }
    if (profileId === 'legacy-default') {
      return TailnetRecoveryStore.load(filesDir);
    }
    const document = TailnetProfileStore.loadDocument(filesDir);
    const profile = document?.profiles.find((item: TailnetProfileRecord): boolean =>
      item.profileId === profileId);
    if (profile === undefined) {
      return undefined;
    }
    const recovery: TailnetRecoveryConfig =
      TailnetProfileStore.projectRecovery(profile.recovery) as TailnetRecoveryConfig;
    if (TailnetProfileStore.isProfileStopped(filesDir, profileId)) {
      recovery.desired = false;
    }
    return recovery;
  }

  static saveProfileRecovery(filesDir: string, profileId: string, config: TailnetRecoveryConfig): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId) || !TailnetRecoveryStore.isValid(config)) {
      return false;
    }
    if (profileId === 'legacy-default') {
      TailnetRecoveryStore.save(filesDir, config);
      return true;
    }
    const document = TailnetProfileStore.loadDocument(filesDir);
    const existing = document?.profiles.find((item: TailnetProfileRecord): boolean =>
      item.profileId === profileId);
    if (existing === undefined) {
      return false;
    }
    const profile: TailnetProfileRecord = {
      profileId,
      displayName: existing.displayName,
      recovery: TailnetProfileStore.projectRecovery(config)
    };
    return TailnetProfileStore.saveProfile(filesDir, profile);
  }

  static markProfileStopped(filesDir: string, profileId: string): TailnetRecoveryConfig | undefined {
    if (!TailnetProfileStore.isValidProfileId(profileId)) {
      return undefined;
    }
    if (profileId === 'legacy-default') {
      return TailnetRecoveryStore.markStopped(filesDir);
    }
    const config: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.loadProfileRecovery(filesDir, profileId);
    if (config === undefined) {
      return undefined;
    }
    TailnetProfileStore.setProfileStopped(filesDir, profileId, true);
    config.desired = false;
    config.pendingConnectionTraceId = undefined;
    config.updatedAt = Date.now();
    TailnetRecoveryStore.saveProfileRecovery(filesDir, profileId, config);
    return config;
  }

  static markProfileStartRequested(filesDir: string, profileId: string): void {
    if (!TailnetProfileStore.isValidProfileId(profileId)) {
      return;
    }
    if (profileId === 'legacy-default') {
      TailnetRecoveryStore.markStartRequested(filesDir);
      return;
    }
    TailnetProfileStore.setProfileStopped(filesDir, profileId, false);
  }

  private static saveLegacy(filesDir: string, config: TailnetRecoveryConfig): void {
    const path: string = TailnetRecoveryStore.path(filesDir);
    const temporaryPath: string = `${path}.tmp`;
    try {
      fileIo.unlinkSync(temporaryPath);
    } catch (_) {
    }
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(temporaryPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(config));
      fileIo.fsyncSync(file.fd);
      fileIo.closeSync(file);
      file = undefined;
      fileIo.renameSync(temporaryPath, path);
    } catch (error) {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_) {
        }
      }
      try {
        fileIo.unlinkSync(temporaryPath);
      } catch (_) {
      }
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      throw new Error(`Tailnet recovery configuration write failed: ${detail}`);
    }
  }

  static markStopped(filesDir: string): TailnetRecoveryConfig | undefined {
    TailnetRecoveryStore.clearPingSession(filesDir);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PING_CANCEL_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_REQUEST_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_RESULT_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PRODUCT_STATUS_FILE}`);
    const config: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(filesDir);
    if (config === undefined) {
      return undefined;
    }
    TailnetProfileStore.setProfileStopped(filesDir, 'legacy-default', true);
    config.desired = false;
    config.pendingConnectionTraceId = undefined;
    config.updatedAt = Date.now();
    TailnetRecoveryStore.save(filesDir, config);
    return config;
  }

  static markStartRequested(filesDir: string): void {
    TailnetProfileStore.setProfileStopped(filesDir, 'legacy-default', false);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PRODUCT_STATUS_FILE}`);
    TailnetRecoveryStore.clearPingSession(filesDir);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PING_CANCEL_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_REQUEST_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_RESULT_FILE}`);
  }

  static saveProductStatus(filesDir: string, statusJson: string): void {
    const projected: string = TailnetRecoveryStore.projectProductStatus(statusJson);
    TailnetRecoveryStore.saveProfileProductStatus(filesDir, 'legacy-default', projected);
  }

  static loadProductStatus(filesDir: string): TailnetProductStatus | undefined {
    return TailnetRecoveryStore.loadProfileProductStatus(filesDir, 'legacy-default');
  }

  // 到期时间单独成列，同时保留脱敏状态 JSON；写入失败不改变已有快照。
  static saveProfileProductStatus(filesDir: string, profileId: string, statusJson: string): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId)) {
      return false;
    }
    const projected: string = TailnetRecoveryStore.projectProductStatus(statusJson);
    const status: TailnetProductStatus = JSON.parse(projected) as TailnetProductStatus;
    const base: number = typeof status.updatedAt === 'number' && status.updatedAt > 0 ? status.updatedAt : Date.now();
    return TailnetProfileStore.saveProfileStatus(filesDir, profileId,
      status.keyExpiresAt ?? 0, projected, base);
  }

  static loadProfileProductStatus(filesDir: string, profileId: string): TailnetProductStatus | undefined {
    if (!TailnetProfileStore.isValidProfileId(profileId)) {
      return undefined;
    }
    const row = TailnetProfileStore.loadProfileStatus(filesDir, profileId);
    if (row === undefined) {
      return undefined;
    }
    // 到期列独立存在：即使脱敏快照为空（例如刚注入到期时间），也要让界面拿到到期值。
    if (row.status.length === 0) {
      return { dnsName: '', account: '', peers: [], keyExpiresAt: row.keyExpiresAt,
        authorizationState: TailnetProfileStore.authorizationStateForStatus(row), updatedAt: row.updatedAt };
    }
    try {
      const status: TailnetProductStatus =
        JSON.parse(TailnetRecoveryStore.projectProductStatus(row.status)) as TailnetProductStatus;
      status.keyExpiresAt = row.keyExpiresAt;
      status.authorizationState = TailnetProfileStore.authorizationStateForStatus(row);
      return status;
    } catch (_) {
      return undefined;
    }
  }

  static markProfileAuthenticated(filesDir: string, profileId: string): boolean {
    return TailnetProfileStore.markProfileAuthenticated(filesDir, profileId);
  }

  static isProfileAuthenticated(filesDir: string, profileId: string): boolean {
    return TailnetProfileStore.isProfileAuthenticated(filesDir, profileId);
  }

  static clearProfileAuthentication(filesDir: string, profileId: string): boolean {
    return TailnetProfileStore.clearProfileAuthentication(filesDir, profileId);
  }

  // 发起一轮探测：只发布请求，保留结果文件供 Controller 按身份匹配。
  static requestPing(filesDir: string, request: TailnetPingRequest): void {
    TailnetRecoveryStore.writeTextAtomically(`${filesDir}/${PING_REQUEST_FILE}`, JSON.stringify(request));
  }

  // 每个进程内领取者使用唯一 claim 名，避免并发领取互相删除对方的 claim。
  private static pingClaimSequence: number = 0;
  private static nextClaimPath(filesDir: string): string {
    TailnetRecoveryStore.pingClaimSequence++;
    return `${filesDir}/${PING_REQUEST_CLAIM_FILE}.${Date.now()}.${TailnetRecoveryStore.pingClaimSequence}`;
  }

  // 领取请求用“先改名再读取”：改名原子化，保证同一请求只会被消费一次。
  // 领取后 UI 可继续在原路径发布新请求，互不影响。
  // 只允许领取者清理自己的 claim，UI 与其它消费者不得删除。
  static consumePingRequest(filesDir: string): TailnetPingRequest | undefined {
    const path: string = `${filesDir}/${PING_REQUEST_FILE}`;
    const claimPath: string = TailnetRecoveryStore.nextClaimPath(filesDir);
    try {
      fileIo.renameSync(path, claimPath);
    } catch (_) {
      // 没有请求，或已被另一个消费者领走。
      return undefined;
    }
    try {
      const request: TailnetPingRequest = JSON.parse(fileIo.readTextSync(claimPath)) as TailnetPingRequest;
      if (typeof request.session !== 'string' || request.session.length === 0 ||
          !Number.isSafeInteger(request.round) || request.round <= 0 ||
          typeof request.address !== 'string' || request.address.length === 0) {
        return undefined;
      }
      return {
        address: request.address,
        profileId: typeof request.profileId === 'string' ? request.profileId : '',
        session: request.session,
        round: request.round
      };
    } catch (_) {
      return undefined;
    } finally {
      // 领取者自行清理自己的 claim；失败或成功都只影响本文件。
      TailnetRecoveryStore.removeFile(claimPath);
    }
  }

  // 只写取消标记；Extension 领取后按身份丢弃，避免先读后删误删后来发布的请求。
  static cancelPing(filesDir: string, session: string): void {
    const cancel: TailnetPingCancel = { session: session };
    TailnetRecoveryStore.writeTextAtomically(`${filesDir}/${PING_CANCEL_FILE}`, JSON.stringify(cancel));
  }

  // Extension 仅跳过当前标记指向的会话；旧版本的数字标记不参与比较。
  static isPingCancelled(filesDir: string, session: string): boolean {
    const path: string = `${filesDir}/${PING_CANCEL_FILE}`;
    try {
      const cancel: TailnetPingCancel = JSON.parse(fileIo.readTextSync(path)) as TailnetPingCancel;
      return cancel.session === session;
    } catch (_) {
      return false;
    }
  }

  static savePingResult(filesDir: string, result: TailnetPingResult): void {
    TailnetRecoveryStore.writeTextAtomically(`${filesDir}/${PING_RESULT_FILE}`, JSON.stringify(result));
  }

  // 同一会话的旧轮次不得覆盖已发布的新轮次；会话 UUID 不参与排序。
  static savePingResultUnlessNewer(filesDir: string, result: TailnetPingResult): void {
    const existing: TailnetPingResult | undefined =
      TailnetRecoveryStore.readPingResult(filesDir);
    if (existing?.session === result.session && existing.round > result.round) { return; }
    TailnetRecoveryStore.savePingResult(filesDir, result);
  }

  // 结果消费只读不删：Extension 可能仍在回写，删除会吞掉最新响应。
  private static readPingResult(filesDir: string): TailnetPingResult | undefined {
    const path: string = `${filesDir}/${PING_RESULT_FILE}`;
    try {
      const result: TailnetPingResult = JSON.parse(fileIo.readTextSync(path)) as TailnetPingResult;
      if (typeof result.session !== 'string' || !Number.isSafeInteger(result.round) || result.round <= 0) {
        return undefined;
      }
      return result;
    } catch (_) {
      return undefined;
    }
  }

  // 只返回同一会话、同一轮的响应，进程重启后的首轮不会读到前一次首轮结果。
  static consumePingResult(filesDir: string, session: string, round: number): TailnetPingResult | undefined {
    const result: TailnetPingResult | undefined = TailnetRecoveryStore.readPingResult(filesDir);
    if (result?.session !== session || result.round !== round) { return undefined; }
    return result;
  }

  // 会话结束时清掉结果与请求；不碰 claim（只允许领取者自行清理），
  // 取消标记也保留，由 UI 作为唯一写者管理。
  static clearPingSession(filesDir: string): void {
    TailnetRecoveryStore.removeFile(`${filesDir}/${PING_REQUEST_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PING_RESULT_FILE}`);
  }

  static isAuthenticated(filesDir: string): boolean {
    return TailnetProfileStore.isProfileAuthenticated(filesDir, 'legacy-default');
  }

  // 注销只移除默认账号记录，镜像与数据库同步清理授权与状态行。
  static clearAuthenticated(filesDir: string): void {
    let profileCleared = false;
    try {
      profileCleared = TailnetProfileStore.clearDefaultProfile(filesDir);
    } catch (_) {
    }
    TailnetRecoveryStore.removeFile(`${filesDir}/${AUTHENTICATED_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PRODUCT_STATUS_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PROFILE_AUTHENTICATED_PREFIX}legacy-default`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${PROFILE_PRODUCT_STATUS_PREFIX}legacy-default.json`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_REQUEST_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_RESULT_FILE}`);
    TailnetRecoveryStore.removeFile(`${filesDir}/${RECOVERY_FILE}`);
    if (profileCleared) {
      TailnetRecoveryStore.removeFile(`${filesDir}/${STOPPED_FILE}`);
    } else {
      try { TailnetRecoveryStore.writeMarker(`${filesDir}/${STOPPED_FILE}`); } catch (_) {}
    }
    TailnetRecoveryStore.clearWebAuthorizationPending(filesDir);
  }

  static requestLogout(filesDir: string): void {
    TailnetRecoveryStore.removeFile(`${filesDir}/${LOGOUT_RESULT_FILE}`);
    TailnetRecoveryStore.writeMarker(`${filesDir}/${LOGOUT_REQUEST_FILE}`);
  }

  static consumeLogoutRequest(filesDir: string): boolean {
    const path: string = `${filesDir}/${LOGOUT_REQUEST_FILE}`;
    if (!TailnetRecoveryStore.fileExists(path)) {
      return false;
    }
    TailnetRecoveryStore.removeFile(path);
    return true;
  }

  static saveLogoutResult(filesDir: string, result: TailnetLogoutResult): void {
    TailnetRecoveryStore.writeTextAtomically(`${filesDir}/${LOGOUT_RESULT_FILE}`, JSON.stringify(result));
  }

  static consumeLogoutResult(filesDir: string): TailnetLogoutResult | undefined {
    const path: string = `${filesDir}/${LOGOUT_RESULT_FILE}`;
    try {
      const result: TailnetLogoutResult = JSON.parse(fileIo.readTextSync(path)) as TailnetLogoutResult;
      fileIo.unlinkSync(path);
      if (typeof result.success !== 'boolean' || typeof result.error !== 'string') {
        return undefined;
      }
      return result;
    } catch (_) {
      return undefined;
    }
  }

  private static writeMarker(path: string): void {
    TailnetRecoveryStore.writeMarkerContent(path, `${Date.now()}`);
  }

  private static writeMarkerContent(path: string, content: string): void {
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(path,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, content);
      fileIo.fsyncSync(file.fd);
      fileIo.closeSync(file);
      file = undefined;
    } catch (error) {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_) {
        }
      }
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      throw new Error(`Tailnet recovery marker write failed: ${detail}`);
    }
  }

  private static writeTextAtomically(path: string, content: string): void {
    const temporaryPath: string = `${path}.tmp`;
    TailnetRecoveryStore.removeFile(temporaryPath);
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(temporaryPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, content);
      fileIo.fsyncSync(file.fd);
      fileIo.closeSync(file);
      file = undefined;
      fileIo.renameSync(temporaryPath, path);
    } catch (error) {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_) {
        }
      }
      TailnetRecoveryStore.removeFile(temporaryPath);
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      throw new Error(`Tailnet product data write failed: ${detail}`);
    }
  }

  private static path(filesDir: string): string {
    return `${filesDir}/${RECOVERY_FILE}`;
  }

  private static fileExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_) {
      return false;
    }
  }

  private static removeFile(path: string): void {
    try {
      fileIo.unlinkSync(path);
    } catch (_) {
    }
  }

  private static removeTree(path: string): void {
    try {
      const stat: fileIo.Stat = fileIo.statSync(path);
      if (!stat.isDirectory()) {
        fileIo.unlinkSync(path);
        return;
      }
      const names: string[] = fileIo.listFileSync(path);
      for (const name of names) {
        TailnetRecoveryStore.removeTree(`${path}/${name}`);
      }
      fileIo.rmdirSync(path);
    } catch (_) {
    }
  }

  private static removeFileRequired(path: string): void {
    if (!TailnetRecoveryStore.fileExists(path)) {
      return;
    }
    try {
      fileIo.unlinkSync(path);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      throw new Error(`Tailnet recovery marker removal failed: ${detail}`);
    }
  }

  private static isValid(config: TailnetRecoveryConfig): boolean {
    return TailnetProfileStore.isValidRecovery(config);
  }

  private static projectProductStatus(statusJson: string): string {
    const status: TailnetProductStatus = JSON.parse(statusJson) as TailnetProductStatus;
    if (status === undefined || status === null || typeof status.dnsName !== 'string' ||
        typeof status.account !== 'string' || !Array.isArray(status.peers) ||
        (status.traceId !== undefined && typeof status.traceId !== 'string') ||
        (status.updatedAt !== undefined && (!Number.isInteger(status.updatedAt) || status.updatedAt <= 0))) {
      throw new Error('Invalid Tailnet product status');
    }
    const peers: TailnetProductPeer[] = [];
    for (const peer of status.peers) {
      if (peer === undefined || peer === null || typeof peer.name !== 'string' ||
          typeof peer.dnsName !== 'string' || typeof peer.ip !== 'string' ||
          typeof peer.online !== 'boolean' || typeof peer.exitNodeOption !== 'boolean' ||
          (peer.tags !== undefined && (!Array.isArray(peer.tags) ||
            !peer.tags.every((tag: string): boolean => typeof tag === 'string')))) {
        throw new Error('Invalid Tailnet product peer');
      }
      const projectedPeer: TailnetProductPeer = {
        name: peer.name,
        dnsName: peer.dnsName,
        ip: peer.ip,
        online: peer.online,
        exitNodeOption: peer.exitNodeOption
      };
      if (peer.tags !== undefined) {
        projectedPeer.tags = peer.tags.slice();
      }
      if (peer.accessIp !== undefined) {
        if (typeof peer.accessIp !== 'string' || !/^[0-9a-fA-F:.]*$/.test(peer.accessIp)) {
          throw new Error('Invalid Tailnet access address');
        }
        projectedPeer.accessIp = peer.accessIp;
      }
      peers.push(projectedPeer);
    }
    const projectedStatus: TailnetProductStatus = {
      dnsName: status.dnsName,
      account: status.account,
      peers
    };
    if (status.traceId !== undefined) { projectedStatus.traceId = status.traceId; }
    if (status.updatedAt !== undefined) { projectedStatus.updatedAt = status.updatedAt; }
    // 设备节点密钥绝对到期时间（毫秒）；无数据时保留未知，不能推算授权码寿命。
    if (status.keyExpiresAt !== undefined) {
      if (typeof status.keyExpiresAt !== 'number' || !Number.isFinite(status.keyExpiresAt) || status.keyExpiresAt < 0) {
        throw new Error('Invalid Tailnet key expiry');
      }
      projectedStatus.keyExpiresAt = status.keyExpiresAt;
    }
    // 授权状态是独立白名单字段，普通产品快照没有提供时由数据库合并旧标记。
    if (status.authorizationState !== undefined) {
      const allowedStates: string[] = ['valid', 'expiring', 'expired', 'loginRequired', 'unknown'];
      if (typeof status.authorizationState !== 'string' || !allowedStates.includes(status.authorizationState)) {
        throw new Error('Invalid Tailnet authorization state');
      }
      projectedStatus.authorizationState = status.authorizationState;
    }
    return JSON.stringify(projectedStatus);
  }
}
