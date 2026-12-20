import { TailscaleState } from './TailscaleState';
import { WireGuardState } from './WireGuardState';

export { TailnetPeerState } from './TailscaleState';

export class ConnectionMode {
  static readonly TAILSCALE: string = 'tailscale';
  static readonly WIREGUARD: string = 'wireguard';
}

export class AppearanceMode {
  static readonly SYSTEM: string = 'system';
  static readonly LIGHT: string = 'light';
  static readonly DARK: string = 'dark';
}

@Observed
export class AppState {
  activeMode: string = ConnectionMode.TAILSCALE;
  appearanceMode: string = AppearanceMode.SYSTEM;
  languageMode: string = 'system';
  backgroundKeepAliveEnabled: boolean = true;
  backgroundKeepAliveSaving: boolean = false;
  backgroundKeepAlivePhase: string = 'disabled';
  backgroundKeepAliveStatus: string = '未开启';
  connectionBusy: boolean = false;
  // 首页开关的预显示；实际 VPN 启停仍以协议状态为准。
  connectionPreviewMode: string = '';
  protocolSwitchBusy: boolean = false;
  networkPreferencesSaving: boolean = false;
  tailscale: TailscaleState = new TailscaleState();
  wireGuard: WireGuardState = new WireGuardState();

}

export class AppSessionStore {
  static readonly state: AppState = new AppState();
}
