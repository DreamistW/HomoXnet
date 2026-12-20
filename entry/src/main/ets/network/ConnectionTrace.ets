import { hilog } from '@kit.PerformanceAnalysisKit';

// Only fixed stage names and numeric counters: never pass network payloads,
// account names, credentials, auth URLs or peer identities to this logger.
export class ConnectionTrace {
  private id: string = '0';
  private started: number = Date.now();
  private previous: number = this.started;
  private owner: string;

  constructor(owner: string) {
    this.owner = owner;
  }

  begin(id: string = `${Date.now()}`): void {
    this.id = /^[0-9-]{1,40}$/.test(id) ? id : `${Date.now()}`;
    this.started = Date.now();
    this.previous = this.started;
    this.mark('begin');
  }

  getId(): string { return this.id; }

  mark(stage: string, count: number = -1): void {
    const now: number = Date.now();
    hilog.info(0, 'ConnectionTrace',
      'CONNECT_TRACE id=%{public}s|owner=%{public}s|stage=%{public}s|at_ms=%{public}d' +
      '|elapsed_ms=%{public}d|delta_ms=%{public}d|count=%{public}d',
      this.id, this.owner, stage, now, Math.max(0, now - this.started),
      Math.max(0, now - this.previous), count);
    this.previous = now;
  }
}
