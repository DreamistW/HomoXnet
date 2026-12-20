export class WireGuardConfig {
  privateKey: string = '';
  address: string = '';
  peerPublicKey: string = '';
  presharedKey: string = '';
  endpoint: string = '';
  allowedIps: string = '';
  dns: string = '';
  // G4：该隧道归属的域名后缀规则（逗号分隔）；DNS 非空时才有意义。
  dnsDomains: string = '';
  persistentKeepalive: string = '0';
  mtu: string = '1420';

  clearSecrets(): void {
    this.privateKey = '';
    this.presharedKey = '';
  }

  // 密钥是否仍在内存中；用于判断导入草稿失败重试是否还有意义。
  hasSecrets(): boolean {
    return this.privateKey.length > 0 || this.presharedKey.length > 0;
  }
}

export class WireGuardConfigError extends Error {
  constructor(message: string) {
    super(message);
  }
}

// 重名可在原弹窗修改后重试，导入时需保留当前草稿。
export class WireGuardDuplicateNameError extends WireGuardConfigError {
  constructor() {
    super('隧道名称已存在，请更换名称');
  }
}

export function allowedIpsForEditor(value: string): string {
  return value.split(',').map((item: string): string => item.trim()).join('\n');
}

export function allowedIpsFromEditor(value: string): string {
  return value.split(/[,\r\n]/).map((item: string): string => item.trim())
    .filter((item: string): boolean => item.length > 0).join(',');
}

export function isWireGuardIPv4(value: string): boolean {
  const parts: string[] = value.split('.');
  return parts.length === 4 && parts.every((part: string): boolean =>
    /^(0|[1-9][0-9]{0,2})$/.test(part) && Number(part) <= 255);
}

export function isWireGuardIPv6(value: string): boolean {
  if (value.length === 0 || value.includes('%') || !/^[0-9a-fA-F:]+$/.test(value)) {
    return false;
  }
  const compression: number = value.indexOf('::');
  if (compression !== value.lastIndexOf('::')) {
    return false;
  }
  const validGroups = (part: string): boolean => part.length === 0 ||
    part.split(':').every((group: string): boolean => /^[0-9a-fA-F]{1,4}$/.test(group));
  if (compression >= 0) {
    const left: string = value.substring(0, compression);
    const right: string = value.substring(compression + 2);
    if (!validGroups(left) || !validGroups(right)) {
      return false;
    }
    const leftCount: number = left.length === 0 ? 0 : left.split(':').length;
    const rightCount: number = right.length === 0 ? 0 : right.split(':').length;
    return leftCount + rightCount < 8;
  }
  return validGroups(value) && value.split(':').length === 8;
}

function isWireGuardIp(value: string): boolean {
  return isWireGuardIPv4(value) || isWireGuardIPv6(value);
}

function isCidr(value: string, address: boolean): boolean {
  const separator: number = value.lastIndexOf('/');
  if (separator <= 0 || separator + 1 >= value.length) {
    return false;
  }
  const ip: string = value.substring(0, separator);
  const prefix: string = value.substring(separator + 1);
  const maxPrefix: number = isWireGuardIPv4(ip) ? 32 : (isWireGuardIPv6(ip) ? 128 : -1);
  return maxPrefix > 0 && /^(0|[1-9][0-9]{0,2})$/.test(prefix) && Number(prefix) <= maxPrefix &&
    (!address || Number(prefix) > 0);
}

// Endpoint 校验：host 为 IPv4/IPv6 字面量或 RFC 1123 ASCII 域名；
// 括号形式仅接受 IPv6 字面量（域名不用括号）。端口 1–65535。
function validEndpointHost(host: string): boolean {
  return isWireGuardIPv4(host) || isWireGuardIPv6(host) || validEndpointDomain(host);
}

// RFC 1123 ASCII 域名：总长 ≤253，每个标签 1–63 字符，仅字母数字与
// 内部连字符，标签不以连字符开头或结尾；末尾点与空标签一律拒绝。
export function validEndpointDomain(host: string): boolean {
  if (host.length === 0 || host.length > 253) {
    return false;
  }
  const labels: string[] = host.split('.');
  return labels.every((label: string): boolean => {
    if (label.length < 1 || label.length > 63 || label.startsWith('-') || label.endsWith('-')) {
      return false;
    }
    return /^[-A-Za-z0-9]+$/.test(label);
  });
}

function validEndpoint(value: string): boolean {
  let host: string = '';
  let port: string = '';
  if (value.startsWith('[')) {
    const close: number = value.indexOf(']');
    if (close <= 1 || value.substring(close + 1, close + 2) !== ':') {
      return false;
    }
    host = value.substring(1, close);
    port = value.substring(close + 2);
    if (!isWireGuardIPv6(host)) {
      return false;
    }
  } else {
    const separator: number = value.lastIndexOf(':');
    if (separator <= 0 || value.indexOf(':') !== separator) {
      return false;
    }
    host = value.substring(0, separator);
    port = value.substring(separator + 1);
    if (!validEndpointHost(host)) {
      return false;
    }
  }
  return /^[0-9]{1,5}$/.test(port) && Number(port) >= 1 && Number(port) <= 65535;
}

function validKey(value: string): boolean {
  // Canonical 32-byte Base64: the last sextet's two unused bits must be zero.
  return value.length === 44 && /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/.test(value) &&
    value !== 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
}

export function validateWireGuardConfig(config: WireGuardConfig): void {
  if (!validKey(config.privateKey)) {
    throw new WireGuardConfigError('私钥格式无效，应为非零的 32 字节 Base64 密钥');
  }
  if (!validKey(config.peerPublicKey)) {
    throw new WireGuardConfigError('Peer 公钥格式无效，应为非零的 32 字节 Base64 密钥');
  }
  if (config.presharedKey.length > 0 && !validKey(config.presharedKey)) {
    throw new WireGuardConfigError('预共享密钥格式无效');
  }
  if (!isCidr(config.address, true)) {
    throw new WireGuardConfigError('当前仅支持一个 IPv4 或 IPv6 Address（CIDR）');
  }
  if (!validEndpoint(config.endpoint)) {
    throw new WireGuardConfigError('Endpoint 必须是域名:端口、IPv4:端口或 [IPv6]:端口');
  }
  if (!config.allowedIps.split(',').every((item: string): boolean => isCidr(item.trim(), false))) {
    throw new WireGuardConfigError('AllowedIPs 必须是以逗号分隔的 IPv4/IPv6 CIDR');
  }
  if (config.dns.length > 0 && !config.dns.split(',').every((item: string): boolean => isWireGuardIp(item.trim()))) {
    throw new WireGuardConfigError('DNS 仅支持 IPv4/IPv6 地址，不支持搜索域');
  }
  // G4：域名后缀规则必须语法合法，且不能脱离 DNS 服务器单独存在。
  if (config.dnsDomains.length > 0) {
    if (config.dns.trim().length === 0) {
      throw new WireGuardConfigError('配置域名规则前必须先填写该隧道的 DNS 服务器');
    }
    if (config.dnsDomains.split(',').length > 32) {
      throw new WireGuardConfigError('单条隧道的域名规则不得超过 32 条');
    }
  }
  if (!/^[0-9]{1,5}$/.test(config.persistentKeepalive) || Number(config.persistentKeepalive) > 65535) {
    throw new WireGuardConfigError('PersistentKeepalive 必须在 0 到 65535 之间');
  }
  if (!/^[0-9]{3,4}$/.test(config.mtu) || Number(config.mtu) < 576 || Number(config.mtu) > 1500) {
    throw new WireGuardConfigError('当前 MTU 必须在 576 到 1500 之间');
  }
  const usesIPv6: boolean = isWireGuardIPv6(config.address.substring(0, config.address.lastIndexOf('/'))) ||
    config.allowedIps.split(',').some((item: string): boolean => isWireGuardIPv6(item.trim().split('/')[0]));
  if (usesIPv6 && Number(config.mtu) < 1280) {
    throw new WireGuardConfigError('包含 IPv6 时 MTU 不得低于 1280');
  }
}

export function parseWireGuardConfig(text: string): WireGuardConfig {
  if (text.length === 0 || text.length > 65536 || text.includes('\0')) {
    throw new WireGuardConfigError('配置文件为空、过大或包含无效字符');
  }
  const config = new WireGuardConfig();
  const seen = new Set<string>();
  let section: string = '';
  const lines: string[] = text.replace(/^\uFEFF/, '').split(/\r?\n/);
  try {
    for (let index: number = 0; index < lines.length; index++) {
      const line: string = lines[index].split('#')[0].trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith('[')) {
        if (line !== '[Interface]' && line !== '[Peer]') {
          throw new WireGuardConfigError(`第 ${index + 1} 行：不支持的配置节`);
        }
        if (seen.has(line)) {
          throw new WireGuardConfigError('当前仅支持一个 Interface 和一个 Peer');
        }
        if (line === '[Peer]' && !seen.has('[Interface]')) {
          throw new WireGuardConfigError('Interface 必须位于 Peer 之前');
        }
        seen.add(line);
        section = line;
        continue;
      }
      const separator: number = line.indexOf('=');
      if (separator <= 0 || section.length === 0) {
        throw new WireGuardConfigError(`第 ${index + 1} 行：配置语法无效`);
      }
      const name: string = line.substring(0, separator).trim();
      const value: string = line.substring(separator + 1).trim();
      if (['PreUp', 'PostUp', 'PreDown', 'PostDown'].includes(name)) {
        throw new WireGuardConfigError('不支持 wg-quick shell hooks，导入已取消');
      }
      const supported: string[] = section === '[Interface]' ?
        ['PrivateKey', 'Address', 'DNS', 'MTU', 'DNSDomains'] :
        ['PublicKey', 'PresharedKey', 'Endpoint', 'AllowedIPs', 'PersistentKeepalive'];
      if (!supported.includes(name)) {
        // Never echo arbitrary field names or values: either can contain a secret.
        throw new WireGuardConfigError(`第 ${index + 1} 行：不支持的字段`);
      }
      if (seen.has(section + name) || value.length === 0) {
        throw new WireGuardConfigError(`第 ${index + 1} 行：字段重复或为空`);
      }
      seen.add(section + name);
      switch (name) {
        case 'PrivateKey': config.privateKey = value; break;
        case 'Address': config.address = value; break;
        case 'DNS': config.dns = value; break;
        case 'DNSDomains': config.dnsDomains = value; break;
        case 'MTU': config.mtu = value; break;
        case 'PublicKey': config.peerPublicKey = value; break;
        case 'PresharedKey': config.presharedKey = value; break;
        case 'Endpoint': config.endpoint = value; break;
        case 'AllowedIPs': config.allowedIps = value; break;
        case 'PersistentKeepalive': config.persistentKeepalive = value; break;
      }
    }
    if (!seen.has('[Interface]') || !seen.has('[Peer]')) {
      throw new WireGuardConfigError('配置必须包含 Interface 和 Peer');
    }
    validateWireGuardConfig(config);
    return config;
  } catch (error) {
    config.clearSecrets();
    throw error as Error;
  } finally {
    lines.fill('');
    text = '';
  }
}

export function serializeWireGuardConfig(config: WireGuardConfig): string {
  validateWireGuardConfig(config);
  const allowedIps: string = config.allowedIps.split(',').map((item: string): string => item.trim()).join(',');
  const dns: string = config.dns.split(',').map((item: string): string => item.trim()).join(',');
  const domains: string = config.dnsDomains.split(',').map((item: string): string => item.trim())
    .filter((item: string): boolean => item.length > 0).join(',');
  return `[Interface]\nPrivateKey=${config.privateKey}\nAddress=${config.address}\nMTU=${config.mtu}\n` +
    (dns.length > 0 ? `DNS=${dns}\n` : '') +
    // 产品私有扩展节：标准 .conf 不支持按域名分流，导入时忽略即可。
    (domains.length > 0 ? `DNSDomains=${domains}\n` : '') +
    `[Peer]\nPublicKey=${config.peerPublicKey}\nEndpoint=${config.endpoint}\nAllowedIPs=${allowedIps}\n` +
    (config.presharedKey.length > 0 ? `PresharedKey=${config.presharedKey}\n` : '') +
    `PersistentKeepalive=${config.persistentKeepalive}\n`;
}
