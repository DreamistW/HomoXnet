import { Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';

// SDK 没有独立的 VPN 权限查询接口；用不启动引擎的 Extension 请求系统授权。
export class VpnAuthorization {
  private static pending: Promise<void> | undefined = undefined;

  // 已授权时系统直接放行；未授权时等待系统弹窗，结束后释放空 Extension 才允许正式连接。
  static ensure(): Promise<void> {
    if (VpnAuthorization.pending !== undefined) { return VpnAuthorization.pending; }
    const request: Want = {
      bundleName: 'com.dreamist.homoxnet_oh', abilityName: 'HomoXnetVpnExtension',
      parameters: { tunnelMode: 'authorization-only' }
    };
    const pending: Promise<void> = vpnExtension.startVpnExtensionAbility(request)
      .then((): Promise<void> => vpnExtension.stopVpnExtensionAbility(request))
      .finally((): void => { VpnAuthorization.pending = undefined; });
    VpnAuthorization.pending = pending;
    return pending;
  }
}
