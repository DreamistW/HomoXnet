export class AppRoutes {
  static readonly SETTINGS: string = 'settings';
  static readonly GENERAL: string = 'general';
  static readonly APP_SCOPE: string = 'appScope';
  static readonly TAILSCALE_SETTINGS: string = 'tailscaleSettings';
  static readonly WIREGUARD_SETTINGS: string = 'wireGuardSettings';
  static readonly CONNECTION_TEST: string = 'connectionTest';
  static readonly DIAGNOSTICS: string = 'diagnostics';
  static readonly ABOUT: string = 'about';
  static readonly TAILDROP_SEND: string = 'taildropSend';
  static readonly TAILDROP_INBOX: string = 'taildropInbox';
}

// 发送页只依赖账号主键；接收方节点由页面按当前会话实时查询。
export class TaildropSendRouteParam {
  profileId: string = '';
}

// 暂存冷启动收到的收件箱意图，直到主导航挂载后只消费一次。
export class TaildropInboxRoute {
  private static pending: boolean = false;
  private static open: (() => void) | undefined = undefined;

  static request(): void {
    const open = TaildropInboxRoute.open;
    if (open === undefined) {
      TaildropInboxRoute.pending = true;
    } else {
      open();
    }
  }

  static attach(open: () => void): void {
    TaildropInboxRoute.open = open;
    if (TaildropInboxRoute.pending) {
      TaildropInboxRoute.pending = false;
      open();
    }
  }

  static detach(open: () => void): void {
    if (TaildropInboxRoute.open === open) { TaildropInboxRoute.open = undefined; }
  }
}
