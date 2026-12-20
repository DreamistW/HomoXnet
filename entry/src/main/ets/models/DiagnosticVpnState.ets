export interface DiagnosticVpnSnapshot {
  mode: string;
  status: string;
  ipAddress: string;
}

// Browsing another protocol page does not transfer ownership of the VPN.
export function resolveDiagnosticVpnState(tailscalePhase: string, tailscaleIp: string,
  wireGuardPhase: string, wireGuardAddress: string): DiagnosticVpnSnapshot {
  let mode: string = '';
  let phase: string = 'disconnected';
  for (const candidate of ['connected', 'connecting', 'error']) {
    if (tailscalePhase === candidate) {
      mode = 'Tailscale';
      phase = candidate;
      break;
    }
    if (wireGuardPhase === candidate) {
      mode = 'WireGuard';
      phase = candidate;
      break;
    }
  }
  let ipAddress: string = '';
  if (phase === 'connected') {
    if (mode === 'Tailscale') {
      ipAddress = tailscaleIp.trim();
    } else {
      ipAddress = wireGuardAddress.split('/')[0].trim();
    }
  }
  const phaseLabel: string = phase === 'connected' ? '已连接' :
    phase === 'connecting' ? '连接中' : phase === 'error' ? '连接失败' : '未连接';
  return { mode: mode, status: mode.length > 0 ? `${mode} · ${phaseLabel}` : phaseLabel,
    ipAddress: ipAddress };
}
