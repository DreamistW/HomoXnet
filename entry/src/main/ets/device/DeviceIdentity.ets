import { deviceInfo } from '@kit.BasicServicesKit';

const FALLBACK_TAILNET_HOSTNAME = 'harmony-tsnet';
const MAX_DNS_LABEL_LENGTH = 63;

export function defaultTailnetHostname(): string {
  const productModel: string = deviceInfo.productModel.trim();
  let hostname: string = productModel
    .replace(/[^A-Za-z0-9-]/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-+|-+$/g, '');
  if (hostname.length > MAX_DNS_LABEL_LENGTH) {
    hostname = hostname.substring(0, MAX_DNS_LABEL_LENGTH).replace(/-+$/g, '');
  }
  return hostname.length > 0 ? hostname : FALLBACK_TAILNET_HOSTNAME;
}
