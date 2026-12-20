export const add: (a: number, b: number) => number;
export const coreRuntimeProbe: (sequence: number) => Promise<string>;
export const coreEchoControl: (action: string, run: number, address: string, peer: string, token: string) => Promise<string>;
export const probeLibTailscale: () => number;
export const wireGuardUdpProbe: () => string;
export const wireGuardUdpExchange: (address: string, port: number, payload: string, timeoutMs: number,
  payloadLength?: number) => string;
export const wireGuardCoreIdentity: () => string;
export const wireGuardGenerateKeyPair: () => string;
export const wireGuardStart: (tunFd: number, mtu: number, privateKey: string, peerPublicKey: string,
  presharedKey: string, endpoint: string, allowedIps: string, keepalive: number) => string;
export const wireGuardStatus: () => string;
export const wireGuardStop: () => boolean;
export const wireGuardMultiProbeStart: (tunFd: number, mtu: number, configuration: string) => string;
export const wireGuardMultiProbeStatus: () => string;
export const wireGuardMultiProbeStop: () => boolean;
export const wireGuardSessionStart: (tunFd: number, mtu: number, configuration: string) => string;
export const wireGuardSessionStatus: () => string;
export const wireGuardSessionStop: () => boolean;
export const tailnetClientIdentity: () => string;
export const probeFd: (fd: number) => number;
export const tunLoopback: (fd: number) => number;

export interface TailnetStatus {
  started: boolean;
  running: boolean;
  needsLogin: boolean;
  ips: string;
  routes: string;
  exitNodeStatus: string;
  authUrl: string;
  error: string;
  profile: string;
}

export const tailnetStart: (stateDir: string, hostname: string, authKey: string,
  controlUrl: string, ephemeral: boolean, timeoutMs: number, traceId: string,
  allowInteractiveLogin?: boolean) => Promise<TailnetStatus>;
export const tailnetVpnStart: (stateDir: string, hostname: string, controlUrl: string,
  exitNodeAddress: string, tunFd: number, tunMtu: number, timeoutMs: number, traceId: string) => Promise<TailnetStatus>;
export const tailnetMuxStart: (profileId: string, stateDir: string, hostname: string, authKey: string,
  tunFd: number, tunMtu: number, timeoutMs: number, traceId: string) => Promise<TailnetStatus>;
export const tailnetMuxAttach: (profileId: string, stateDir: string, hostname: string, authKey: string,
  timeoutMs: number, traceId: string) => Promise<TailnetStatus>;
export const tailnetMuxDetach: (profile: string) => Promise<boolean>;
export const tailnetMuxSetExit: (profile: string, address: string) => Promise<boolean>;
export const tailnetMuxUpdateTun: (fd: number) => Promise<boolean>;
export const tailnetMuxStatus: (profileId: string) => Promise<TailnetStatus>;
export const tailnetMuxProductStatus: (profileId: string) => Promise<string>;
export const tailnetMuxBackendStatus: (profileId: string) => Promise<string>;
export const tailnetMuxEffective: (profile: string, canonical: string) => string;
export const tailnetMuxEchoListen: (profileId: string) => string;
export const tailnetMuxSetRoutes: (routes: string, choices: string, exitProfile: string, exitReady: boolean) => string;
export const tailnetMuxConflicts: () => string;
export const tailnetMuxCounters: () => string;
export const tailnetMuxRouteCounters: (prefix: string) => string;
export const tailnetTunProbe: (fd: number) => string;
export const tailnetTaildrop: (target: string, name: string, fd: number, size: number) => Promise<string>;

export interface TaildropPeer {
  id: string;
  name: string;
  dnsName: string;
  ipv4: string;
  online: boolean;
  canReceive: boolean;
}

export interface TaildropFile {
  /** 稳定接收标识（侧车真实 ID 或核心合成 ID）。 */
  id: string;
  /** 收件箱内部 basename；taildropReceive / taildropAck 的 I/O 键。 */
  storedName: string;
  /** 展示名（发送方原始文件名）；来源未知时等于 storedName。 */
  name: string;
  size: number;
  originKnown: boolean;
  /** 发送方 hostname；originKnown=false 时为空。 */
  origin: string;
  /** 发送方 StableNodeID；originKnown=false 时为空。 */
  originId: string;
  /** 接收时间（毫秒）；0 表示未知。 */
  receivedAt: number;
}

export interface TaildropTargetList {
  kind: 'targets';
  peers: TaildropPeer[];
}

export interface TaildropInbox {
  kind: 'inbox';
  files: TaildropFile[];
}

export const taildropList: {
  (profileId: string, inbox: false): Promise<string>;
  (profileId: string, inbox: true): Promise<string>;
  (profileId: string, inbox: boolean): Promise<string>;
};
export const taildropSend: (profileId: string, transferId: string, target: string, name: string,
  fd: number, size: number) => Promise<void>;
export const taildropCancel: (profileId: string, transferId: string) => Promise<void>;
export const taildropReceive: (profileId: string, receiveId: string, storedName: string,
  fd: number) => Promise<void>;
export const taildropAck: (profileId: string, receiveId: string, storedName: string) => Promise<void>;
export const tailnetStatus: () => Promise<TailnetStatus>;
export const tailnetProductStatus: () => Promise<string>;
export const tailnetWatchProductStatus: (callback: () => void) => void;
export const tailnetUnwatchProductStatus: () => void;
export const tailnetPing: (address: string, profileId?: string) => Promise<string>;
// 独立 Disco 探测：返回 {"via":"direct|derp|peer-relay|unknown","latencyMs":n,"relayCode":".."}。
export const tailnetPingPath: (address: string, profileId?: string) => Promise<string>;
export const tailnetSetPhysicalInterface: (interfaceName: string) => void;
export const tailnetDnsDiagnostics: () => Promise<string>;
export const tailnetSocketCloseProbe: (iterations: number) => string;
export const tailnetQueryDnsDiagnostics: (name: string) => Promise<string>;
export const tailnetRunDnsFixture: (server: string, zone: string) => Promise<string>;
export const tailnetStop: () => Promise<boolean>;
export const tailnetLogout: () => Promise<boolean>;
export const tailnetTcpExchange: (address: string, payload: string, timeoutMs: number) => Promise<string>;
export const systemTcpExchange: (address: string, payload: string, timeoutMs: number) => Promise<string>;
export const systemHttpSocketSnapshot: (observedAddresses: string) => string;
export const systemTcpSocketState: (fd: number) => string;
export const systemEgressResolve: () => Promise<string>;
export const systemDnsQuery: (server: string, name: string, timeoutMs: number, queryType?: number) => Promise<string>;
export const systemTcpDnsQuery: (server: string, name: string, timeoutMs: number, queryType?: number) => Promise<string>;
