import { BusinessError } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

export interface PhysicalNetworkListener {
  onSelected(interfaceName: string): void;
}

// One instance per engine owner/process. Event payloads may describe an old
// network, so always query the current policy default before updating Go.
export class PhysicalNetworkMonitor {
  private watcher: connection.NetConnection | undefined = undefined;
  private timer: number = -1;
  private active: boolean = false;
  private generation: number = 0;
  private revision: number = 0;
  private pendingReason: string = '';
  private work: Promise<void> | undefined = undefined;
  private interfaceName: string = '';
  private netId: number = -1;
  private propertiesKey: string = '';
  private waiting: boolean = false;
  private localRouteCidrs: string[] = [];

  private owner: string;
  private listener: PhysicalNetworkListener | undefined;

  constructor(owner: string, listener?: PhysicalNetworkListener) {
    this.owner = owner;
    this.listener = listener;
  }

  async start(): Promise<void> {
    if (!this.active) {
      this.active = true;
      this.generation++;
      this.subscribe();
      this.timer = setInterval((): void => {
        if (this.watcher === undefined) {
          this.subscribe();
        }
        this.refresh('reconcile');
      }, 5000);
    }
    await this.refresh('startup');
  }

  stop(): void {
    this.active = false;
    this.generation++;
    this.pendingReason = '';
    this.interfaceName = '';
    this.netId = -1;
    this.propertiesKey = '';
    this.waiting = false;
    this.localRouteCidrs = [];
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    const watcher: connection.NetConnection | undefined = this.watcher;
    this.watcher = undefined;
    if (watcher !== undefined) {
      this.unregister(watcher);
    }
  }

  private subscribe(): void {
    if (!this.active || this.watcher !== undefined) {
      return;
    }
    try {
      const watcher: connection.NetConnection = connection.createNetConnection();
      this.watcher = watcher;
      watcher.on('netAvailable', (): void => { this.refresh('available'); });
      watcher.on('netLost', (): void => { this.refresh('lost'); });
      watcher.on('netUnavailable', (): void => { this.refresh('unavailable'); });
      watcher.on('netCapabilitiesChange', (): void => { this.refresh('capabilities'); });
      watcher.on('netConnectionPropertiesChange', (): void => { this.refresh('properties'); });
      watcher.register((error: BusinessError): void => {
        if (error !== undefined) {
          if (this.watcher === watcher) {
            this.watcher = undefined;
          }
          this.unregister(watcher);
          hilog.warn(0, 'TailnetNetwork', 'TAILNET_PHYSICAL_NETWORK WATCH_FAILED|owner=%{public}s|code=%{public}d',
            this.owner, error.code);
        } else if (this.watcher !== watcher || !this.active) {
          this.unregister(watcher);
        } else {
          this.refresh('registered');
        }
      });
    } catch (error) {
      const watcher: connection.NetConnection | undefined = this.watcher;
      this.watcher = undefined;
      if (watcher !== undefined) {
        this.unregister(watcher);
      }
      hilog.warn(0, 'TailnetNetwork', 'TAILNET_PHYSICAL_NETWORK WATCH_FAILED|owner=%{public}s', this.owner);
    }
  }

  private unregister(watcher: connection.NetConnection): void {
    try {
      watcher.unregister((): void => {});
    } catch (_) {
      // The retry timer remains available when registration itself failed.
    }
  }

  refresh(reason: string): Promise<void> {
    if (!this.active) {
      return Promise.resolve();
    }
    this.pendingReason = reason;
    this.revision++;
    if (this.work === undefined) {
      this.work = this.drain().finally(() => { this.work = undefined; });
    }
    return this.work;
  }

  getLocalRouteCidrs(): string[] {
    return this.localRouteCidrs.slice();
  }

  private async drain(): Promise<void> {
    while (this.active && this.pendingReason.length > 0) {
      const reason: string = this.pendingReason;
      this.pendingReason = '';
      const generation: number = this.generation;
      const revision: number = this.revision;
      try {
        const handle: connection.NetHandle = await connection.getDefaultNet();
        const capabilities: connection.NetCapabilities = await connection.getNetCapabilities(handle);
        const properties: connection.ConnectionProperties = await connection.getConnectionProperties(handle);
        const latest: connection.NetHandle = await connection.getDefaultNet();
        if (!this.active || generation !== this.generation || revision !== this.revision) {
          continue;
        }
        if (latest.netId !== handle.netId) {
          this.pendingReason = 'default-changed';
          continue;
        }
        const name: string = properties.interfaceName.trim();
        if (handle.netId <= 0 || name.length === 0 ||
            capabilities.bearerTypes.includes(connection.NetBearType.BEARER_VPN)) {
          throw new Error('No physical default network');
        }
        const localRouteCidrs: string[] = [];
        for (let index: number = 0; index < properties.routes.length; index++) {
          const route: connection.RouteInfo = properties.routes[index];
          const address: string = route.destination.address.address.trim();
          const prefixLength: number = route.destination.prefixLength;
          if (!route.isDefaultRoute && route.isExcludedRoute !== true && address.length > 0 && prefixLength > 0 &&
              (route.interface.length === 0 || route.interface === name)) {
            const cidr: string = `${address}/${prefixLength}`;
            if (!localRouteCidrs.includes(cidr)) {
              localRouteCidrs.push(cidr);
            }
          }
        }
        localRouteCidrs.sort();
        this.localRouteCidrs = localRouteCidrs;
        // Include DNS, addresses, routes and MTU, even on the same interface.
        // Keep the snapshot private: it is a change detector, never log payloads.
        const propertiesKey: string = JSON.stringify(properties);
        if (name !== this.interfaceName || handle.netId !== this.netId || this.waiting ||
            propertiesKey !== this.propertiesKey) {
          this.listener?.onSelected(name);
          hilog.info(0, 'TailnetNetwork',
            'TAILNET_PHYSICAL_NETWORK SELECTED|owner=%{public}s|reason=%{public}s|old=%{public}s|new=%{public}s|netId=%{public}d',
            this.owner, reason, this.interfaceName || 'none', name, handle.netId);
          this.interfaceName = name;
          this.netId = handle.netId;
          this.propertiesKey = propertiesKey;
        }
        this.waiting = false;
      } catch (_) {
        if (this.active && generation === this.generation && revision === this.revision && !this.waiting) {
          this.waiting = true;
          hilog.info(0, 'TailnetNetwork', 'TAILNET_PHYSICAL_NETWORK WAITING|owner=%{public}s|reason=%{public}s',
            this.owner, reason);
        }
      }
    }
  }
}
