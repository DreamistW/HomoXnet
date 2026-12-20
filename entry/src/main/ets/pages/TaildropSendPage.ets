import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { AppLocalization } from '../localization/AppLocalization';
import { MessageDialogHost } from '../components/MessageDialogHost';
import { PageScaffold } from '../components/PageScaffold';
import { MessageDialogState } from '../models/MessageDialogState';
import { TaildropFileSource, TaildropSourceFile, getDroppedTaildropUris } from '../components/TaildropFileSource';
import { TaildropSendItem, TaildropSendStatus, formatTaildropSize } from '../models/TaildropSendModels';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { OperationLog } from '../services/OperationLog';
import {
  TaildropCancelledError,
  TaildropClient,
  TaildropCancelOutcome,
  TaildropTarget
} from '../services/TaildropClient';

// 单批最多 99 项；额度用尽后继续导入的入口保持禁用。
const MAX_ITEMS = 99;

// 发送页：接收方选择、待发送队列与批次进度；传输与取消语义全部委托 TaildropClient。
@Component
export struct TaildropSendPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  @Prop profileId: string = '';
  pathStack: NavPathStack = new NavPathStack();

  @State private targets: TaildropTarget[] = [];
  @State private targetsLoading: boolean = false;
  // 只有本轮查询成功的接收方快照才允许发送，避免旧数据继续可用。
  @State private targetsReady: boolean = false;
  @State private targetExpanded: boolean = false;
  @State private selectedTargetId: string = '';
  @State private items: TaildropSendItem[] = [];
  @State private sending: boolean = false;
  @State private paused: boolean = false;
  @State private cancelling: boolean = false;
  @State private adding: boolean = false;
  @State private dragOver: boolean = false;
  // 弹窗宿主需要 @Observed 实例由状态持有，才能随 revision 刷新。
  @State private messageDialogs: MessageDialogState = new MessageDialogState();

  private client: TaildropClient | undefined = undefined;
  private fileSource: TaildropFileSource | undefined = undefined;
  private viewActive: boolean = true;
  private exitPromptOpen: boolean = false;
  // 批次运行标记先于状态更新置位，防止同一帧内重复点击启动两次批次。
  private batchRunning: boolean = false;
  private cancelRequested: boolean = false;
  private loopPromise: Promise<void> = Promise.resolve();
  private currentTransferId: string = '';
  private itemSequence: number = 0;
  // 选择器为异步；代次变化后到达的结果只清理自己复制的临时文件。
  private importGeneration: number = 0;
  private targetsGeneration: number = 0;
  // 已发送状态只属于最近一次启动批次的接收方。
  private batchTargetId: string = '';
  // 只登记 TaildropFileSource 实际创建成功的副本绝对路径，丢弃时按精确路径删除。
  private stagedPaths: Set<string> = new Set<string>();

  private hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private bridge(): TaildropClient {
    if (this.client === undefined) { this.client = new TaildropClient(this.hostContext()); }
    return this.client;
  }

  // 所有副本都由 TaildropFileSource 创建，丢弃时只处理这些已知路径。
  private sources(): TaildropFileSource {
    if (this.fileSource === undefined) { this.fileSource = new TaildropFileSource(this.hostContext()); }
    return this.fileSource;
  }

  aboutToAppear(): void {
    this.viewActive = true;
    void this.loadTargets();
  }

  aboutToDisappear(): void {
    this.viewActive = false;
    this.importGeneration++;
    this.targetsGeneration++;
    this.releaseStagedFiles();
  }

  // 所有待发内容都是应用自己复制的副本；离页时一并释放，原始 URI 不受影响。
  // 正在传输的一项交由其终态收尾，避免删除仍被读取的文件。
  private releaseStagedFiles(): void {
    for (const item of this.items) {
      if (item.status === TaildropSendStatus.SENDING) { continue; }
      this.discardStaged(item.path);
    }
  }

  // 只删除本次导入登记过的副本；原始 URI 从未登记，因此不会被删除。
  private registerStaged(path: string): void {
    if (path.length > 0) { this.stagedPaths.add(path); }
  }

  private discardStaged(path: string): void {
    if (path.length === 0 || !this.stagedPaths.delete(path)) { return; }
    try { fileIo.unlinkSync(path); } catch (_) { /* 副本可能已被发送流程消费 */ }
  }

  // 首次进入与展开时共用查询；等待已有查询时不再重复发起请求。
  private async loadTargets(): Promise<void> {
    if (this.profileId.length === 0 || this.targetsLoading) { return; }
    const generation: number = ++this.targetsGeneration;
    this.targetsLoading = true;
    // 刷新期间旧快照不可发送；失败后保持不可发送。
    this.targetsReady = false;
    try {
      const targets: TaildropTarget[] = await this.bridge().listTargets(this.profileId);
      if (!this.viewActive || generation !== this.targetsGeneration) { return; }
      this.applyTargets(targets);
      this.targetsReady = true;
    } catch (error) {
      if (this.viewActive && generation === this.targetsGeneration) {
        this.clearTargets();
        AppErrorReporter.report('无法读取 tailnet 状态', error, '操作失败', false);
      }
    } finally {
      if (this.viewActive && generation === this.targetsGeneration) { this.targetsLoading = false; }
    }
  }

  private clearTargets(): void {
    this.targets = [];
    this.targetsReady = false;
    this.selectedTargetId = '';
  }

  private applyTargets(targets: TaildropTarget[]): void {
    // 离线或不可接收的节点保留展示，但不可被选中。
    this.targets = targets.filter((target: TaildropTarget): boolean => target.id.length > 0);
    const previous: string = this.selectedTargetId;
    if (!this.targets.some((target: TaildropTarget): boolean =>
      target.id === previous && target.online && target.canReceive)) {
      this.selectedTargetId = '';
    }
  }

  // 打开时刷新接收方；浮层的关闭回调同步外部点击和返回键的状态。
  private toggleTargets(): void {
    if (this.inputLocked()) { return; }
    if (!this.targetExpanded) { void this.loadTargets(); }
    this.targetExpanded = !this.targetExpanded;
  }

  private selectedTarget(): TaildropTarget | undefined {
    return this.targets.find((target: TaildropTarget): boolean => target.id === this.selectedTargetId);
  }

  private targetSelectable(target: TaildropTarget): boolean {
    return target.online && target.canReceive;
  }

  // 同一接收方可以继续未完成项；切换接收方时保留文件，但清除旧批次进度。
  private selectTarget(target: TaildropTarget): void {
    if (this.inputLocked() || !this.targetsReady || !this.targetSelectable(target)) { return; }
    if (this.batchTargetId.length > 0 && this.batchTargetId !== target.id) {
      this.resetItemStatuses(true);
      this.batchTargetId = '';
    }
    this.selectedTargetId = target.id;
    this.targetExpanded = false;
  }

  private doneCount(): number {
    return this.items.filter((item: TaildropSendItem): boolean => item.status === TaildropSendStatus.DONE).length;
  }

  private hasFailedItems(): boolean {
    return this.items.some((item: TaildropSendItem): boolean =>
      item.status === TaildropSendStatus.FAILED || item.status === TaildropSendStatus.CANCELLED);
  }

  // 传输、取消与导入期间统一禁用所有输入，避免改选接收方或追加文件打乱批次。
  private inputLocked(): boolean {
    return this.sending || this.cancelling || this.adding;
  }

  private remainingQuota(): number {
    return Math.max(0, MAX_ITEMS - this.items.length);
  }

  private canAdd(): boolean {
    return !this.inputLocked() && this.remainingQuota() > 0;
  }

  // 所有导入入口共用同一额度与代次保护，避免并发选择突破 99 项限制。
  private async addFiles(action: (limit: number) => Promise<TaildropSourceFile[]>): Promise<void> {
    const limit: number = this.remainingQuota();
    if (!this.canAdd() || limit <= 0) { return; }
    const generation: number = this.importGeneration;
    this.adding = true;
    try {
      const files: TaildropSourceFile[] = await action(limit);
      // 迟到结果（已离页或已重新导入）只释放自己复制的副本。
      if (!this.viewActive || generation !== this.importGeneration) {
        for (const file of files) {
          this.registerStaged(file.path);
          this.discardStaged(file.path);
        }
        return;
      }
      if (files.length === 0) { return; }
      const next: TaildropSendItem[] = this.items.slice();
      for (const file of files) {
        this.registerStaged(file.path);
        if (next.length >= MAX_ITEMS) {
          // 超出额度时立即丢弃刚复制出来的副本。
          this.discardStaged(file.path);
          continue;
        }
        next.push(this.toItem(file));
      }
      this.items = next;
      this.paused = false;
    } catch (error) {
      if (this.viewActive) { AppErrorReporter.report('操作失败', error, '操作失败', true); }
    } finally {
      if (this.viewActive) { this.adding = false; }
    }
  }

  private toItem(file: TaildropSourceFile): TaildropSendItem {
    const item: TaildropSendItem = new TaildropSendItem();
    this.itemSequence++;
    item.id = `taildrop-item-${this.itemSequence}-${Date.now()}`;
    item.name = file.name;
    item.path = file.path;
    item.size = file.size;
    item.status = TaildropSendStatus.PENDING;
    item.transferId = item.id;
    return item;
  }

  private addImages(): void {
    void this.addFiles((limit: number): Promise<TaildropSourceFile[]> => this.sources().pickImages(limit));
  }

  private addDocuments(): void {
    void this.addFiles((limit: number): Promise<TaildropSourceFile[]> => this.sources().pickFiles(limit));
  }

  // 安全粘贴依赖系统安全控件授予的临时读取权限，本页不申请剪贴板常驻权限。
  private addPasted(): void {
    void this.addFiles((): Promise<TaildropSourceFile[]> => {
      const stamp: number = Date.now();
      return this.sources().importClipboard(`paste-${stamp}.txt`, `image-${stamp}.png`)
        .then((file: TaildropSourceFile | undefined): TaildropSourceFile[] =>
          file === undefined ? [] : [file]);
    });
  }

  // 拖拽先按剩余额度截断，多余 URI 不复制；导入中途异常时清理已复制副本。
  private addDropped(uris: string[]): void {
    const limit: number = this.remainingQuota();
    if (uris.length === 0 || !this.canAdd() || limit <= 0) { return; }
    void this.addFiles((count: number): Promise<TaildropSourceFile[]> =>
      this.sources().importUris(uris.slice(0, count)));
  }

  private removeItem(item: TaildropSendItem): void {
    if (this.inputLocked() || item.status === TaildropSendStatus.SENDING) { return; }
    this.items = this.items.filter((current: TaildropSendItem): boolean => current.id !== item.id);
    this.discardStaged(item.path);
  }

  // 数组整体替换，保证 ArkUI 能观察到单条状态与错误文本变化。
  private setStatus(id: string, status: string, error: string = ''): void {
    this.items = this.items.map((item: TaildropSendItem): TaildropSendItem => {
      if (item.id !== id) { return item; }
      const next: TaildropSendItem = new TaildropSendItem();
      next.id = item.id;
      next.name = item.name;
      next.path = item.path;
      next.size = item.size;
      next.transferId = item.transferId;
      next.status = status;
      next.error = error;
      return next;
    });
  }

  private currentStatus(id: string): string {
    const item: TaildropSendItem | undefined = this.items.find(
      (current: TaildropSendItem): boolean => current.id === id);
    return item === undefined ? '' : item.status;
  }

  private firstUnfinishedIndex(): number {
    for (let index: number = 0; index < this.items.length; index++) {
      if (this.items[index].status !== TaildropSendStatus.DONE) { return index; }
    }
    return -1;
  }

  private sendEnabled(): boolean {
    if (this.inputLocked() || !this.targetsReady || this.firstUnfinishedIndex() < 0) { return false; }
    const target: TaildropTarget | undefined = this.selectedTarget();
    return target !== undefined && this.targetSelectable(target);
  }

  // 重试跳过已发送项；更换接收方时，所有文件都重新进入待发送状态。
  private resetItemStatuses(includeDone: boolean): void {
    this.items = this.items.map((item: TaildropSendItem): TaildropSendItem => {
      if (item.status === TaildropSendStatus.PENDING ||
        (!includeDone && item.status === TaildropSendStatus.DONE)) { return item; }
      const next: TaildropSendItem = new TaildropSendItem();
      next.id = item.id;
      next.name = item.name;
      next.path = item.path;
      next.size = item.size;
      next.transferId = item.transferId;
      next.status = TaildropSendStatus.PENDING;
      return next;
    });
    this.paused = false;
  }

  private startSend(): void {
    if (!this.sendEnabled() || this.batchRunning) { return; }
    const target: TaildropTarget | undefined = this.selectedTarget();
    if (target === undefined) { return; }
    const start: number = this.firstUnfinishedIndex();
    if (start < 0) { return; }
    // 本轮发送使用捕获的接收方，传输结束后恢复选择。
    this.batchTargetId = target.id;
    this.resetItemStatuses(false);
    this.cancelRequested = false;
    this.batchRunning = true;
    this.sending = true;
    this.paused = false;
    this.loopPromise = this.runBatch(start, target);
    void this.loopPromise.catch((): void => {});
  }

  // 顺序发送；单项失败即暂停整批，等待用户重试剩余项。
  private async runBatch(start: number, target: TaildropTarget): Promise<void> {
    const client: TaildropClient = this.bridge();
    try {
      for (let index: number = start; index < this.items.length; index++) {
        if (this.cancelRequested) { break; }
        const item: TaildropSendItem = this.items[index];
        if (item.status === TaildropSendStatus.DONE) { continue; }
        this.currentTransferId = item.transferId;
        this.setStatus(item.id, TaildropSendStatus.SENDING);
        try {
          await client.send(this.profileId, target.id, item.transferId, item.name, item.path);
          // 完成与取消并发时以最后写入的状态为准，不覆盖已成功的发送结果。
          if (this.currentStatus(item.id) !== TaildropSendStatus.SENDING) { continue; }
          this.setStatus(item.id, TaildropSendStatus.DONE);
        } catch (error) {
          if (error instanceof TaildropCancelledError) {
            this.setStatus(item.id, TaildropSendStatus.CANCELLED);
            break;
          }
          this.setStatus(item.id, TaildropSendStatus.FAILED);
          this.paused = true;
          // 原始堆栈按产品错误边界统一展示，便于定位真实发送失败。
          AppErrorReporter.report('发送文件失败', error, '操作失败', true);
          break;
        }
      }
    } finally {
      this.batchRunning = false;
      this.currentTransferId = '';
      if (this.viewActive) {
        this.sending = false;
        this.paused = this.paused || this.hasFailedItems();
      }
    }
  }

  // 页面内取消批次：等待当前传输真正结束后再更新状态，不提前宣告取消成功。
  private async cancelBatch(): Promise<void> {
    if (!this.sending || this.cancelling) { return; }
    this.cancelling = true;
    this.cancelRequested = true;
    let cancelError: Error | undefined = undefined;
    let outcome: TaildropCancelOutcome = 'notFound';
    try {
      if (this.currentTransferId.length > 0) {
        outcome = await this.bridge().cancel(this.profileId, this.currentTransferId);
      }
    } catch (error) {
      // 取消命令失败保留真实异常，等终态后再提示。
      cancelError = error as Error;
    }
    try {
      await this.loopPromise;
    } catch (_) {
      OperationLog.warn('Taildrop batch did not settle cleanly');
    }
    if (!this.viewActive) { return; }
    this.cancelling = false;
    this.paused = this.hasFailedItems();
    if (cancelError !== undefined) {
      AppErrorReporter.report('取消发送失败', cancelError, '操作失败', true);
      return;
    }
    // 取消与完成并发时保留已完成状态，仅记录本次取消的终态。
    if (outcome === 'completed') {
      OperationLog.info('Taildrop cancel raced with completion');
    }
  }

  // 返回键与页面返回共用同一确认；继续或关闭弹窗都不停止传输。
  private confirmExit(): void {
    // 取消正在等待终态时，再次返回只消费按键：不弹第二个确认框，也不提前 pop。
    if (this.cancelling) { return; }
    if (this.exitPromptOpen) { return; }
    if (!this.batchRunning) {
      this.pathStack.pop();
      return;
    }
    this.exitPromptOpen = true;
    this.messageDialogs.show({
      id: 'taildrop-send-exit-dialog',
      title: this.t('取消发送？'),
      message: this.t('正在发送文件，是否取消发送并返回上一级？'),
      buttons: [{ text: this.t('继续发送'), color: $r('app.color.text_primary') },
        { text: this.t('取消发送并返回'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      this.exitPromptOpen = false;
      if (result.index !== 1 || !this.viewActive) { return; }
      void this.cancelAndExit();
    });
  }

  // 取消失败时不提前离页：先等当前传输终态，再保留页面并提示真实错误。
  private async cancelAndExit(): Promise<void> {
    if (this.cancelling) { return; }
    this.cancelling = true;
    this.cancelRequested = true;
    let cancelError: Error | undefined = undefined;
    let outcome: TaildropCancelOutcome = 'notFound';
    try {
      if (this.currentTransferId.length > 0) {
        outcome = await this.bridge().cancel(this.profileId, this.currentTransferId);
      }
    } catch (error) {
      cancelError = error as Error;
    }
    // 无论取消命令是否成功都先等待当前传输进入终态，避免下一项被启动。
    try {
      await this.loopPromise;
    } catch (_) {
      OperationLog.warn('Taildrop batch did not settle cleanly');
    }
    if (!this.viewActive) { return; }
    this.cancelling = false;
    if (cancelError !== undefined) {
      this.paused = this.hasFailedItems();
      AppErrorReporter.report('取消发送失败', cancelError, '操作失败', true);
      return;
    }
    if (outcome === 'completed') {
      OperationLog.info('Taildrop cancel raced with completion');
    }
    this.pathStack.pop();
  }

  private statusText(item: TaildropSendItem): string {
    if (item.status === TaildropSendStatus.DONE) { return this.t('已发送'); }
    if (item.status === TaildropSendStatus.SENDING) { return this.t('发送中'); }
    if (item.status === TaildropSendStatus.FAILED) { return this.t('发送失败'); }
    if (item.status === TaildropSendStatus.CANCELLED) { return this.t('已取消'); }
    return this.t('待发送');
  }

  private statusColor(item: TaildropSendItem): ResourceColor {
    if (item.status === TaildropSendStatus.DONE) { return $r('app.color.status_success'); }
    if (item.status === TaildropSendStatus.FAILED) { return $r('app.color.status_danger'); }
    if (item.status === TaildropSendStatus.SENDING) { return $r('app.color.brand_primary'); }
    return $r('app.color.text_secondary');
  }

  private progressText(): string {
    return this.t('已发送 %s/%s').replace('%s', `${this.doneCount()}`).replace('%s', `${this.items.length}`);
  }

  private deviceAcceptsDrop(): boolean {
    const type: string = deviceInfo.deviceType;
    return type === '2in1' || type === 'tablet';
  }

  // 固定操作位：同一按钮在发送、取消与重试间切换，避免布局跳动。
  private actionLabel(): string {
    if (this.sending || this.cancelling) { return this.t('取消'); }
    if (this.paused && this.hasFailedItems()) { return this.t('重试剩余'); }
    return this.t('发送');
  }

  @Builder
  private actionButton() {
    Button(this.actionLabel(), { type: ButtonType.ROUNDED_RECTANGLE })
      .id('taildrop-send-action')
      .constraintSize({ minWidth: 88 })
      .height(40)
      .borderRadius(10)
      .fontSize(15)
      .fontColor(this.sending ? $r('app.color.status_danger') : Color.White)
      .backgroundColor(this.sending ? $r('app.color.surface_subtle') : $r('app.color.brand_primary'))
      .enabled(this.sending ? !this.cancelling : this.sendEnabled())
      .onClick((): void => {
        if (this.sending) { void this.cancelBatch(); } else { this.startSend(); }
      })
  }

  private targetStateText(target: TaildropTarget): string {
    if (!target.online) { return this.t('离线'); }
    // 在线但不能接收时明确区分，避免把接收端限制误判为网络故障。
    return target.canReceive ? this.t('在线') : this.t('在线 · 不可接收');
  }

  // 名称独占首行，第二行保留 IPv4 与在线状态，避免长设备名把两者挤掉。
  @Builder
  private targetRow(target: TaildropTarget) {
    Column({ space: 3 }) {
      Text(target.name)
        .id(`taildrop-target-name-${target.id}`)
        .fontSize(15)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      Row({ space: 8 }) {
        Text(target.ipv4.length > 0 ? target.ipv4 : '—')
          .id(`taildrop-target-ip-${target.id}`)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.targetStateText(target))
          .id(`taildrop-target-state-${target.id}`)
          .fontSize(12)
          .fontColor(this.targetSelectable(target) ? $r('app.color.status_success') :
            $r('app.color.text_secondary'))
          .maxLines(1)
      }
      .width('100%')
    }
    .id(`taildrop-target-${target.id}`)
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.selectedTargetId === target.id ? $r('app.color.brand_soft') : Color.Transparent)
    .hoverEffect(HoverEffect.Highlight)
    // 离线和不可接收的节点仍显示详情，传输期间不允许改选。
    .enabled(!this.inputLocked() && this.targetSelectable(target))
    .onClick((): void => this.selectTarget(target))
  }

  // 收起时只显示已选名称（不含 IP），展开项才显示 IPv4 与在线状态。
  @Builder
  private targetField() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 4 }) {
        Text(this.selectedTarget()?.name ?? this.t('选择节点'))
          .id('taildrop-target-value')
          .fontSize(15)
          .fontColor(this.selectedTarget() === undefined ? $r('app.color.text_tertiary') :
            $r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Image($r('app.media.tailnet_submenu_arrow'))
          .width(16)
          .height(16)
      }
      .width('100%')
    }
    .id('taildrop-target-toggle')
    .layoutWeight(1)
    .height(40)
    .padding({ left: 12, right: 12 })
    .backgroundColor($r('app.color.surface_subtle'))
    .borderRadius(10)
    .hoverEffect(HoverEffect.Highlight)
    .enabled(!this.inputLocked())
    .onClick((): void => this.toggleTargets())
    .bindPopup(this.targetExpanded, {
      builder: this.targetDropdown,
      placement: Placement.BottomLeft,
      width: 320,
      targetSpace: 4,
      enableArrow: false,
      popupColor: $r('app.color.surface_card'),
      focusable: true,
      onStateChange: (event): void => {
        if (!event.isVisible) { this.targetExpanded = false; }
      }
    })
  }

  // 接收方列表在锚定浮层内独立滚动，不改变发送页正文的位置。
  @Builder
  private targetDropdown() {
    Column() {
      if (this.targetsLoading) {
        Row() {
          LoadingProgress()
            .id('taildrop-target-loading')
            .width(24)
            .height(24)
            .color($r('app.color.brand_primary'))
        }
        .width('100%')
        .height(56)
        .justifyContent(FlexAlign.Center)
      } else if (this.targets.length === 0) {
        Text(this.t('暂无节点'))
          .id('taildrop-target-empty')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .padding(12)
          .width('100%')
      } else {
        Scroll() {
          Column() {
            ForEach(this.targets, (target: TaildropTarget): void => {
              this.targetRow(target)
            }, (target: TaildropTarget): string =>
              `${target.id}:${target.name}:${target.ipv4}:${target.online}:${target.canReceive}:${this.selectedTargetId}`)
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 280 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
      }
    }
    .width('100%')
    .borderRadius(12)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private addActions() {
    Row({ space: 8 }) {
      Button(this.t('选择图片'), { type: ButtonType.ROUNDED_RECTANGLE })
        .id('taildrop-add-image')
        .layoutWeight(1)
        .height(40)
        .borderRadius(10)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .border({ width: 1, color: $r('app.color.border_subtle') })
        .enabled(this.canAdd())
        .onClick((): void => this.addImages())
      Button(this.t('选择文件'), { type: ButtonType.ROUNDED_RECTANGLE })
        .id('taildrop-add-file')
        .layoutWeight(1)
        .height(40)
        .borderRadius(10)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor($r('app.color.surface_subtle'))
        .border({ width: 1, color: $r('app.color.border_subtle') })
        .enabled(this.canAdd())
        .onClick((): void => this.addDocuments())
      // 用等宽容器分配空间，安全粘贴控件用专用属性匹配普通按钮的边框。
      Column() {
        PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE,
          buttonType: ButtonType.ROUNDED_RECTANGLE })
          .id('taildrop-add-paste')
          .width('100%')
          .height(40)
          .borderRadius(10)
          .fontSize(14)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.surface_subtle'))
          .borderStyle(BorderStyle.Solid)
          .borderWidth(1)
          .borderColor($r('app.color.border_subtle'))
          .enabled(this.canAdd())
          .onClick((event: ClickEvent, result: PasteButtonOnClickResult): void => {
            if (result === PasteButtonOnClickResult.SUCCESS) { this.addPasted(); }
          })
      }
      .layoutWeight(1)
    }
    .width('100%')
  }

  // 完整文件名、状态和删除按钮共用一行；空间不足时只滚动文件名。
  @Builder
  private itemRow(item: TaildropSendItem) {
    Column() {
      Row({ space: 12 }) {
        Text(item.name)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.MARQUEE })
          .layoutWeight(1)
        Row({ space: 6 }) {
          if (item.status === TaildropSendStatus.SENDING) {
            LoadingProgress().width(12).height(12).color($r('app.color.brand_primary'))
          }
          Text(this.statusText(item))
            .id(`taildrop-item-status-${item.id}`)
            .fontSize(12)
            .fontColor(this.statusColor(item))
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
        if (!this.sending && !this.cancelling) {
          Button({ type: ButtonType.Circle, stateEffect: true }) {
            Image($r('app.media.taildrop_remove'))
              .width(16).height(16)
              .fillColor($r('app.color.text_secondary'))
              .accessibilityLevel('no')
          }
          .id(`taildrop-item-remove-${item.id}`)
          .width(32).height(32)
          .backgroundColor(Color.Transparent)
          .enabled(!this.inputLocked())
          // 操作只把文件移出发送队列，提示与朗读沿用「移除」。
          .bindTips(this.t('移除'))
          .accessibilityText(this.t('移除'))
          .onClick((): void => this.removeItem(item))
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 32 })
      .alignItems(VerticalAlign.Center)
      Text(formatTaildropSize(item.size))
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
        .maxLines(1)
    }
    .id(`taildrop-item-${item.id}`)
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private queue() {
    Column() {
      Row({ space: 8 }) {
        Text(this.t('文件列表'))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
        if (this.paused && this.items.some((item: TaildropSendItem): boolean =>
          item.status === TaildropSendStatus.FAILED)) {
          Text(this.t('发送失败'))
            .id('taildrop-queue-paused')
            .fontSize(12)
            .fontColor($r('app.color.status_danger'))
        }
      }
      .width('100%')
      .height(36)
      ForEach(this.items, (item: TaildropSendItem): void => {
        this.itemRow(item)
      }, (item: TaildropSendItem): string => `${item.id}:${item.status}:${item.error}`)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // 进度位于选择/粘贴操作下方、文件列表上方，随批次推进刷新。
  @Builder
  private progressRow() {
    Row({ space: 8 }) {
      Progress({ value: this.doneCount(), total: Math.max(1, this.items.length),
        type: ProgressType.Linear })
        .id('taildrop-send-progress')
        .layoutWeight(1)
        .color($r('app.color.brand_primary'))
      Text(this.progressText())
        .id('taildrop-send-progress-text')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(1)
    }
    .width('100%')
  }

  @Builder
  private content() {
    Column({ space: 20 }) {
      // 弹窗宿主保留生命周期，但不占首项前的列间距。
      MessageDialogHost({ state: this.messageDialogs })
        .visibility(Visibility.None)
      // 顶部固定区：接收方标签、仅名称下拉与发送/取消同排。
      Row({ space: 12 }) {
        Text(this.t('接收方'))
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
        this.targetField()
        this.actionButton()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      Scroll() {
        Column({ space: 12 }) {
          this.addActions()
          if (this.items.length > 0) {
            this.progressRow()
          }
          this.queue()
        }
        .width('100%')
        .padding(16)
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius(20)
        .border({ width: 1, color: this.dragOver ? $r('app.color.brand_primary') : $r('app.color.border_subtle'),
          style: this.dragOver ? BorderStyle.Dashed : BorderStyle.Solid })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
    }
    .width('100%')
    .height('100%')
  }

  build() {
    NavDestination() {
      PageScaffold({ scrollContent: false, content: (): void => this.content() })
    }
    .title(this.t('发送文件'))
    .onBackPressed((): boolean => {
      // 取消确认已打开或正在等待终态时只消费返回，不重叠弹窗也不重复 pop。
      if (this.exitPromptOpen || this.cancelling) { return true; }
      if (!this.batchRunning) { return false; }
      this.confirmExit();
      return true;
    })
    .allowDrop(this.deviceAcceptsDrop() && this.canAdd() ? ['general.file', 'general.file-uri'] : [])
    // PC／平板只在仍可接纳文件时高亮拖入区域。
    .onDragEnter((): void => { this.dragOver = this.deviceAcceptsDrop() && this.canAdd(); })
    .onDragLeave((): void => { this.dragOver = false; })
    .onDrop((event?: DragEvent): void => {
      this.dragOver = false;
      const uris: string[] = getDroppedTaildropUris(event);
      const accepted: boolean = this.deviceAcceptsDrop() && this.canAdd() && uris.length > 0;
      event?.setResult(accepted ? DragResult.DRAG_SUCCESSFUL : DragResult.DRAG_FAILED);
      if (accepted) { this.addDropped(uris); }
    })
  }
}
