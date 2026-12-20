import nativeBridge from '../../native/TailscaleNativeBridge';
import { PhysicalNetworkListener } from '../../network/PhysicalNetworkMonitor';

export class TailnetPhysicalNetworkListener implements PhysicalNetworkListener {
  onSelected(interfaceName: string): void {
    nativeBridge.tailnetSetPhysicalInterface(interfaceName);
  }
}
