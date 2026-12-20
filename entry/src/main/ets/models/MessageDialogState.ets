// 提示与确认弹窗的展示参数；文案由调用方本地化，目标身份在打开时捕获。
export interface MessageDialogButton {
  text: string;
  color?: ResourceColor;
  primary?: boolean;
  // 异步按钮先等待操作结果，再决定以确认或取消关闭弹窗。
  run?: () => Promise<boolean>;
}

export interface MessageDialogOptions {
  id: string;
  title: string;
  message: string;
  buttons: MessageDialogButton[];
  waitingMessage?: string;
}

export interface MessageDialogResult {
  // 遮罩、返回或宿主销毁均返回 -1，不执行确认操作。
  index: number;
}

// 每个请求独立持有完成回调，关闭动画结束前不推进队列。
export interface MessageDialogRequest {
  sequence: number;
  options: MessageDialogOptions;
  resolve: (result: MessageDialogResult) => void;
}

@Observed
export class MessageDialogState {
  revision: number = 0;
  private nextSequence: number = 0;
  private available: boolean = true;
  private requests: MessageDialogRequest[] = [];

  // 请求可早于子组件挂载；宿主就绪后读取队首，避免丢失首次弹窗。
  show(options: MessageDialogOptions): Promise<MessageDialogResult> {
    if (!this.available) { return Promise.resolve<MessageDialogResult>({ index: -1 }); }
    // 无按钮的确认框既无法确认也无法明确取消，直接视为取消请求。
    if (options.buttons.length === 0) { return Promise.resolve<MessageDialogResult>({ index: -1 }); }
    return new Promise((resolve: (result: MessageDialogResult) => void): void => {
      const snapshot: MessageDialogOptions = { id: options.id, title: options.title, message: options.message,
        waitingMessage: options.waitingMessage,
        buttons: options.buttons.map((button: MessageDialogButton): MessageDialogButton => ({
          text: button.text, color: button.color, primary: button.primary, run: button.run
        })) };
      this.requests.push({ sequence: ++this.nextSequence, options: snapshot, resolve });
      this.revision++;
    });
  }

  current(): MessageDialogRequest | undefined { return this.requests[0]; }

  // 旧控制器的迟到关闭不能完成新请求；结果只在真正消失后交给调用方。
  complete(sequence: number, index: number): void {
    const request: MessageDialogRequest | undefined = this.requests[0];
    if (request === undefined || request.sequence !== sequence) { return; }
    this.requests.shift();
    this.revision++;
    request.resolve({ index: index >= 0 && index < request.options.buttons.length ? index : -1 });
  }

  attach(): void { this.available = true; }

  // 离页时一并取消排队请求，防止异步确认在已销毁页面上继续操作。
  detach(): void {
    this.available = false;
    const pending: MessageDialogRequest[] = this.requests.slice();
    this.requests = [];
    this.revision++;
    pending.forEach((request: MessageDialogRequest): void => request.resolve({ index: -1 }));
  }
}
