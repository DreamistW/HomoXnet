// OpenHarmony 允许同协议多通道，连接选择只核对配置是否仍存在。
export class VpnChannelPolicy {
  static allowsConnection(allIds: string[], selectedIds: string[]): boolean {
    return selectedIds.every((id: string): boolean => allIds.includes(id));
  }
}
