import { TailnetSessionPolicy } from './TailnetSessionState';

// 核心返回的同账号节点，展示名不参与发送寻址或来源匹配。
export interface TaildropPeer {
  id: string;
  name: string;
  dnsName?: string;
  ipv4: string;
  online: boolean;
  canReceive: boolean;
}

interface TaildropPeerList {
  peers?: TaildropPeer[];
}

// 收发两端沿用节点列表的设备名和地址回退规则。
export function taildropPeers(response: string): TaildropPeer[] {
  const peers = (JSON.parse(response) as TaildropPeerList).peers ?? [];
  for (const peer of peers) {
    peer.name = TailnetSessionPolicy.deviceDisplayName(peer.dnsName ?? '', peer.name ?? '') || peer.ipv4 || '';
  }
  return peers;
}
