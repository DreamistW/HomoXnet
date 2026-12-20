import nativeModule from 'libentry.so';
import { taskpool } from '@kit.ArkTS';

// UDP 精确回显运行于任务线程，避免设备网络超时阻塞首页 UI；
// payloadLength 超过 4096 时由进程内生成确定性大报文以触发真实 IP 分片。
@Concurrent
function wireGuardUdpTask(address: string, port: number, payload: string, timeoutMs: number,
  payloadLength: number): string {
  return nativeModule.wireGuardUdpExchange(address, port, payload, timeoutMs, payloadLength);
}

export interface WireGuardKeyPair {
  privateKey: string;
  publicKey: string;
}

class WireGuardNativeBridge {
  wireGuardUdpProbe(): string { return nativeModule.wireGuardUdpProbe(); }
  wireGuardUdpExchange(address: string, port: number, payload: string, timeoutMs: number,
    payloadLength: number = 0): string {
    return nativeModule.wireGuardUdpExchange(address, port, payload, timeoutMs, payloadLength);
  }
  async wireGuardUdpExchangeAsync(address: string, port: number, payload: string, timeoutMs: number,
    payloadLength: number = 0): Promise<string> {
    const result: Object = await taskpool.execute(wireGuardUdpTask, address, port, payload, timeoutMs, payloadLength);
    if (typeof result !== 'string') { throw new Error('invalid UDP task result'); }
    return result;
  }
  wireGuardTcpExchange(address: string, port: number, payload: string, timeoutMs: number): Promise<string> {
    const endpoint: string = address.includes(':') ? `[${address}]:${port}` : `${address}:${port}`;
    return nativeModule.systemTcpExchange(endpoint, payload, timeoutMs);
  }
  // DNS 服务器端点：已带端口（单冒号+数字）原样使用；裸 IPv6 补方括号与默认端口。
  private dnsEndpoint(address: string, defaultPort: number): string {
    const trimmed: string = address.trim();
    if (trimmed.startsWith('[')) { return trimmed; }
    const separators: number = trimmed.split(':').length - 1;
    if (separators === 0) { return `${trimmed}:${defaultPort}`; }
    if (separators === 1) { return trimmed; }
    return `[${trimmed}]:${defaultPort}`;
  }
  wireGuardDnsQuery(address: string, name: string, timeoutMs: number, queryType: number = 1): Promise<string> {
    return nativeModule.systemDnsQuery(this.dnsEndpoint(address, 53), name, timeoutMs, queryType);
  }
  wireGuardTcpDnsQuery(address: string, name: string, timeoutMs: number, queryType: number = 1): Promise<string> {
    return nativeModule.systemTcpDnsQuery(this.dnsEndpoint(address, 53), name, timeoutMs, queryType);
  }
  wireGuardCoreIdentity(): string { return nativeModule.wireGuardCoreIdentity(); }
  wireGuardGenerateKeyPair(): WireGuardKeyPair {
    const encoded: string = nativeModule.wireGuardGenerateKeyPair();
    const separator: number = encoded.indexOf('|');
    if (separator !== 44 || encoded.length !== 89) {
      throw new Error('invalid WireGuard key pair response');
    }
    return { privateKey: encoded.substring(0, separator), publicKey: encoded.substring(separator + 1) };
  }

  wireGuardStart(tunFd: number, mtu: number, privateKey: string, peerPublicKey: string,
    presharedKey: string, endpoint: string, allowedIps: string, keepalive: number): string {
    return nativeModule.wireGuardStart(tunFd, mtu, privateKey, peerPublicKey, presharedKey,
      endpoint, allowedIps, keepalive);
  }

  wireGuardStatus(): string { return nativeModule.wireGuardStatus(); }
  wireGuardStop(): boolean { return nativeModule.wireGuardStop(); }
  // 多隧道 G0 与旧单隧道 ABI 互斥，探针不改变产品配置。
  wireGuardMultiProbeStart(tunFd: number, mtu: number, configuration: string): string {
    return nativeModule.wireGuardMultiProbeStart(tunFd, mtu, configuration);
  }
  wireGuardMultiProbeStatus(): string { return nativeModule.wireGuardMultiProbeStatus(); }
  wireGuardMultiProbeStop(): boolean { return nativeModule.wireGuardMultiProbeStop(); }
  // 产品多隧道会话与探针共用 mux/NAT 运行时，状态为版本化白名单快照。
  wireGuardSessionStart(tunFd: number, mtu: number, configuration: string): string {
    return nativeModule.wireGuardSessionStart(tunFd, mtu, configuration);
  }
  wireGuardSessionStatus(): string { return nativeModule.wireGuardSessionStatus(); }
  wireGuardSessionStop(): boolean { return nativeModule.wireGuardSessionStop(); }
  probeFd(fd: number): number { return nativeModule.probeFd(fd); }
}

export default new WireGuardNativeBridge();
