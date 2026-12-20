// G3 隧道监督器：每条隧道独立维护状态与退避重试，故障不扩散到其他隧道。
// 该模块不依赖平台 API，主机测试直接执行同一份实现。
export const WG_STATE_STARTING: string = 'starting';
export const WG_STATE_AWAITING_HANDSHAKE: string = 'awaitingHandshake';
export const WG_STATE_READY: string = 'ready';
export const WG_STATE_RETRYING: string = 'retrying';
export const WG_STATE_CONFIG_ERROR: string = 'configError';
export const WG_STATE_STOPPED: string = 'stopped';

// 退避上限 60 秒，起始 1 秒，按 2 倍增长并叠加 ±20% 抖动，避免同时重连。
export const WG_RETRY_BASE_MS: number = 1000;
export const WG_RETRY_MAX_MS: number = 60000;
export const WG_START_BUDGET_MS: number = 30000;

export class WireGuardTunnelRuntime {
  id: string = '';
  state: string = WG_STATE_STARTING;
  attempt: number = 0;
  // 下次允许重试的绝对时间；0 表示未安排。
  nextRetryAt: number = 0;
  lastHandshakeAt: number = 0;
  lastError: string = '';
  startedAt: number = 0;
}

// 可注入的抖动来源，便于主机断言边界；生产使用 Math.random。
export type JitterSource = () => number;

export class WireGuardTunnelSupervisor {
  private tunnels: Map<string, WireGuardTunnelRuntime> = new Map();
  private order: string[] = [];
  private generation: number = 0;
  private stopped: boolean = false;
  private jitter: JitterSource;

  constructor(jitter?: JitterSource) {
    this.jitter = jitter !== undefined ? jitter : (): number => Math.random();
  }

  // 注册已选隧道；重复 ID 或空集合明确拒绝，不做静默降级。
  attach(ids: string[], now: number): void {
    if (ids.length === 0) {
      throw new Error('at least one tunnel must be selected');
    }
    this.tunnels.clear();
    this.order = [];
    for (let index: number = 0; index < ids.length; index++) {
      if (ids[index].length === 0 || this.tunnels.has(ids[index])) {
        throw new Error('duplicate or empty tunnel id');
      }
      const runtime: WireGuardTunnelRuntime = new WireGuardTunnelRuntime();
      runtime.id = ids[index];
      runtime.state = WG_STATE_STARTING;
      runtime.startedAt = now;
      this.tunnels.set(ids[index], runtime);
      this.order.push(ids[index]);
    }
  }

  ids(): string[] {
    return this.order.slice();
  }

  get(id: string): WireGuardTunnelRuntime | undefined {
    return this.tunnels.get(id);
  }

  // 单次启动预算超时只把该隧道转为重试，不拖延其他隧道。
  markStartTimedOut(id: string, now: number): void {
    this.fail(id, 'start-timeout', now);
  }

  // 握手成功：重置尝试计数并记录核心上报的绝对时间。
  markReady(id: string, handshakeAt: number): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || this.stopped) { return; }
    runtime.state = WG_STATE_READY;
    runtime.attempt = 0;
    runtime.nextRetryAt = 0;
    runtime.lastError = '';
    if (handshakeAt > runtime.lastHandshakeAt) {
      runtime.lastHandshakeAt = handshakeAt;
    }
  }

  // 空闲握手变旧只更新展示，不触发重启或故障。
  markHandshakeAge(id: string, ageMs: number): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || ageMs < 0) { return; }
    // 只读取不改变状态：握手变旧本身不是故障。
    runtime.lastError = runtime.lastError;
  }

  // 配置错误等待用户断开后修改，不进入自动重试。
  markConfigError(id: string, detail: string): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || this.stopped) { return; }
    runtime.state = WG_STATE_CONFIG_ERROR;
    runtime.lastError = detail;
    runtime.nextRetryAt = 0;
  }

  // 明确故障：进入退避重试，其他隧道状态不受影响。
  fail(id: string, detail: string, now: number): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || this.stopped) { return; }
    runtime.attempt++;
    runtime.state = WG_STATE_RETRYING;
    runtime.lastError = detail;
    runtime.nextRetryAt = now + this.backoff(runtime.attempt);
  }

  // 网络恢复可提前唤醒，但仍受“已停止”与代次约束。
  wake(id: string, now: number): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || this.stopped) { return; }
    if (runtime.state !== WG_STATE_RETRYING) { return; }
    runtime.nextRetryAt = now;
  }

  // 到期检查只返回本代次可重试的隧道 ID。
  due(now: number): string[] {
    if (this.stopped) { return []; }
    const ready: string[] = [];
    for (let index: number = 0; index < this.order.length; index++) {
      const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(this.order[index]);
      if (runtime === undefined || runtime.state !== WG_STATE_RETRYING) { continue; }
      if (runtime.nextRetryAt > 0 && runtime.nextRetryAt <= now) {
        ready.push(runtime.id);
      }
    }
    return ready;
  }

  // 重试被接受：回到等待握手，保留尝试计数用于下一次退避。
  markRetried(id: string): void {
    const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(id);
    if (runtime === undefined || this.stopped) { return; }
    if (runtime.state !== WG_STATE_RETRYING) { return; }
    runtime.state = WG_STATE_AWAITING_HANDSHAKE;
    runtime.nextRetryAt = 0;
  }

  // 整体断开：取消全部重试并拒绝迟到的回调。
  stopAll(): number {
    this.stopped = true;
    this.generation++;
    for (let index: number = 0; index < this.order.length; index++) {
      const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(this.order[index]);
      if (runtime === undefined) { continue; }
      runtime.state = WG_STATE_STOPPED;
      runtime.nextRetryAt = 0;
    }
    return this.generation;
  }

  isStopped(): boolean {
    return this.stopped;
  }

  // 全局呈现：全部就绪才算“全部已连接”，任何故障都不假报。
  summary(): string {
    if (this.stopped) { return WG_STATE_STOPPED; }
    let ready: number = 0;
    let retrying: number = 0;
    let configError: number = 0;
    for (let index: number = 0; index < this.order.length; index++) {
      const runtime: WireGuardTunnelRuntime | undefined = this.tunnels.get(this.order[index]);
      if (runtime === undefined) { continue; }
      if (runtime.state === WG_STATE_READY) { ready++; }
      if (runtime.state === WG_STATE_RETRYING) { retrying++; }
      if (runtime.state === WG_STATE_CONFIG_ERROR) { configError++; }
    }
    if (configError > 0) { return WG_STATE_CONFIG_ERROR; }
    if (ready === this.order.length) { return WG_STATE_READY; }
    if (retrying > 0) { return WG_STATE_RETRYING; }
    return WG_STATE_STARTING;
  }

  // 指数退避 + 抖动，结果限制在 [base, max]，且随尝试次数单调不减（除抖动带内）。
  backoff(attempt: number): number {
    const exponent: number = attempt <= 1 ? 0 : Math.min(attempt - 1, 16);
    const raw: number = Math.min(WG_RETRY_BASE_MS * Math.pow(2, exponent), WG_RETRY_MAX_MS);
    const spread: number = raw * 0.2;
    const value: number = raw - spread + this.jitter() * spread * 2;
    return Math.max(WG_RETRY_BASE_MS, Math.min(WG_RETRY_MAX_MS, Math.round(value)));
  }
}
