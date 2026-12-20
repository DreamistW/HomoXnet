import { connection } from '@kit.NetworkKit';
import { isWireGuardIPv4, isWireGuardIPv6, validEndpointDomain } from '../wireguard/WireGuardConfig';

// 附带 IPv4 尾部的 IPv6 地址也可直接交给系统 DNS 配置。
function isDnsIp(value: string): boolean {
  if (isWireGuardIPv4(value) || isWireGuardIPv6(value)) { return true; }
  const colon: number = value.lastIndexOf(':');
  return colon >= 0 && isWireGuardIPv4(value.substring(colon + 1)) &&
    isWireGuardIPv6(value.substring(0, colon + 1) + '0:0');
}

// 空值沿用系统 DNS；拒绝端口、URL 和看起来像错误 IPv4 的纯数字域名。
export function validTailnetCustomDns(value: string): boolean {
  if (value.length === 0 || isDnsIp(value)) { return true; }
  const host: string = value.endsWith('.') ? value.slice(0, -1) : value;
  return !/^[0-9.]+$/.test(host) && validEndpointDomain(host);
}

// VpnConfig 只接受 IP；在启用 TUN 前用底层网络解析 DNS 服务的域名。
export async function resolveTailnetCustomDns(customDns: string): Promise<string[]> {
  if (customDns.length === 0) { return []; }
  if (isDnsIp(customDns)) { return [customDns]; }
  if (!validTailnetCustomDns(customDns)) { throw new Error('请输入有效的 DNS IP 地址或域名'); }
  try {
    const result: connection.NetAddress[] = await connection.getAddressesByName(customDns);
    const addresses: string[] = result.map((item: connection.NetAddress): string => item.address)
      .filter((address: string): boolean => isDnsIp(address));
    if (addresses.length > 0) { return Array.from(new Set<string>(addresses)); }
  } catch (_) {}
  throw new Error('无法解析自定义 DNS 域名');
}
