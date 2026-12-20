import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const CONNECTIVITY_HOST = 'connectivitycheck.platform.hicloud.com';

// Network Kit keeps HTTP/1.1 connections and DNS results across a VPN route
// rebuild. HarmonyOS documents a 1 ms request as the supported way to end a
// reused TCP stream so that the next request resolves and dials on the new
// network.
export class HttpConnectionInvalidator {
  async invalidateAfterVpnTransition(): Promise<void> {
    for (const scheme of ['http', 'https']) {
      const request: http.HttpRequest = http.createHttp();
      let outcome: string = 'completed';
      try {
        await request.request(`${scheme}://${CONNECTIVITY_HOST}/generate_204`, {
          method: http.RequestMethod.GET,
          usingCache: false,
          usingProxy: false,
          connectTimeout: 1,
          readTimeout: 1,
          expectDataType: http.HttpDataType.STRING
        });
      } catch (_) {
        outcome = 'expired';
      } finally {
        request.destroy();
      }
      hilog.info(0x0000, 'TailnetProduct',
        'TAILNET_HTTP_CONNECTION_INVALIDATED|scheme=%{public}s|outcome=%{public}s', scheme, outcome);
    }
  }
}
