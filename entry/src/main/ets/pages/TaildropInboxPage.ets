import { common, Want, wantConstant } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { AppLocalization } from '../localization/AppLocalization';
import { MessageDialogHost } from '../components/MessageDialogHost';
import { PageScaffold } from '../components/PageScaffold';
import { MessageDialogState } from '../models/MessageDialogState';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { OperationLog } from '../services/OperationLog';
import { TaildropInboxEntry, TaildropInboxStore } from '../services/TaildropInboxStore';

// 收件箱页：只读本地持久记录与缓存文件，断网或 VPN 未连接时仍可浏览。
// 所有写入（删除/清除历史记录）都在仓储事务内完成，页面不直接拼 SQL 或缓存路径。
// 常见扩展名到 MIME 的映射；未命中时交回系统按 * / * 选择。
class MimeEntry {
  extension: string = '';
  mime: string = '';

  constructor(extension: string, mime: string) {
    this.extension = extension;
    this.mime = mime;
  }
}

const MIME_TYPES: MimeEntry[] = [
  new MimeEntry('txt', 'text/plain'), new MimeEntry('log', 'text/plain'),
  new MimeEntry('md', 'text/plain'), new MimeEntry('csv', 'text/comma-separated-values'),
  new MimeEntry('json', 'application/json'), new MimeEntry('xml', 'text/xml'),
  new MimeEntry('html', 'text/html'), new MimeEntry('htm', 'text/html'),
  new MimeEntry('pdf', 'application/pdf'), new MimeEntry('zip', 'application/zip'),
  new MimeEntry('jpg', 'image/jpeg'), new MimeEntry('jpeg', 'image/jpeg'),
  new MimeEntry('png', 'image/png'), new MimeEntry('gif', 'image/gif'),
  new MimeEntry('webp', 'image/webp'), new MimeEntry('heic', 'image/heic'),
  new MimeEntry('svg', 'image/svg+xml'), new MimeEntry('mp3', 'audio/mpeg'),
  new MimeEntry('wav', 'audio/x-wav'), new MimeEntry('aac', 'audio/aac'),
  new MimeEntry('m4a', 'audio/mp4'), new MimeEntry('mp4', 'video/mp4'),
  new MimeEntry('mov', 'video/quicktime'), new MimeEntry('mkv', 'video/x-matroska')
];

// 残留页面时以 1.5s 轻量轮询发现后台新收件，兼顾及时性与查询开销。
const POLL_INTERVAL_MS: number = 1500;
// 缓存清理与暂存回收以较低频率运行，避免频繁文件系统扫描。
const MAINTENANCE_INTERVAL_MS: number = 30000;
// 无人认领的 .part 需超过该时长且无 pending 回执才会被回收。
const ORPHAN_PART_AGE_MS: number = 10 * 60 * 1000;

@Component
export struct TaildropInboxPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';
  @State private entries: TaildropInboxEntry[] = [];
  @State private loading: boolean = true;
  @State private busyId: string = '';
  @State private clearing: boolean = false;
  // 弹窗宿主依赖 @Observed 实例，父组件必须以状态装饰持有才能触发刷新。
  @State private messageDialogs: MessageDialogState = new MessageDialogState();
  private store: TaildropInboxStore | undefined = undefined;
  private viewActive: boolean = true;
  // 后台接收由 Extension 写入同一库；页面停留时轻量轮询即可看到新记录。
  private pollTimer: number = -1;
  private polling: boolean = false;
  // 轮询进行中被用户操作打断时，标记一次补跑，避免删除后列表停留在旧内容。
  private reloadPending: boolean = false;
  private reloadPendingSilent: boolean = true;
  // 低频维护：重试删除失败登记的缓存，并回收无人认领的暂存片段。
  private maintenanceTimer: number = -1;

  // 返回钩子只做通知，页面退出由 Navigation 栈负责；实现方不得在此再 pop 一次。
  onBack: () => void = (): void => {
  };

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_) {
    }
  }

  private hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  // 默认使用产品固定库与产品缓存目录；隔离测试通过构造参数注入数据库名与缓存目录。
  private inbox(): TaildropInboxStore {
    if (this.store === undefined) {
      this.store = new TaildropInboxStore(this.hostContext());
    }
    return this.store;
  }

  aboutToAppear(): void {
    this.viewActive = true;
    void this.reload(false);
    this.startPolling();
    // 上轮遗留的清理凭据与暂存片段在进入页面时补跑一次。
    void this.maintain();
  }

  aboutToDisappear(): void {
    this.viewActive = false;
    this.stopPolling();
  }

  // 单飞轮询：只在页面可见时运行，上一次读取未结束就跳过本次，避免堆叠查询。
  private startPolling(): void {
    this.stopPolling();
    this.pollTimer = setInterval((): void => {
      if (!this.viewActive || this.polling) { return; }
      void this.reload(true);
    }, POLL_INTERVAL_MS);
    this.maintenanceTimer = setInterval((): void => {
      void this.maintain();
    }, MAINTENANCE_INTERVAL_MS);
  }

  private stopPolling(): void {
    if (this.pollTimer !== -1) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.maintenanceTimer !== -1) {
      clearInterval(this.maintenanceTimer);
      this.maintenanceTimer = -1;
    }
  }

  // 维护不改变列表可见性，失败只记录日志，不影响收件箱浏览。
  private async maintain(): Promise<void> {
    if (!this.viewActive) { return; }
    try {
      await this.inbox().drainCleanup();
      await this.inbox().pruneOrphanParts(ORPHAN_PART_AGE_MS);
    } catch (_) {
      OperationLog.warn('Taildrop inbox maintenance failed');
    }
  }

  // 首次加载失败需要告知用户；轮询失败只记录日志，避免后台写入抖动反复弹窗。
  private async reload(silent: boolean): Promise<void> {
    if (this.polling) {
      // 不并发查询：记录一次补跑，由当前查询结束时串行执行。
      this.reloadPending = true;
      this.reloadPendingSilent = this.reloadPendingSilent && silent;
      return;
    }
    this.polling = true;
    try {
      const entries: TaildropInboxEntry[] = await this.inbox().list();
      if (this.viewActive && !this.sameEntries(entries)) { this.entries = entries; }
    } catch (error) {
      if (this.viewActive && !silent) {
        AppErrorReporter.report('读取收件箱失败', error, '操作失败', false);
      } else if (!silent) {
        OperationLog.warn('Taildrop inbox reload failed');
      }
    } finally {
      this.polling = false;
      if (this.viewActive) { this.loading = false; }
    }
    if (this.reloadPending) {
      const pendingSilent: boolean = this.reloadPendingSilent;
      this.reloadPending = false;
      this.reloadPendingSilent = true;
      if (this.viewActive) { void this.reload(pendingSilent); }
    }
  }

  // 内容相同不重设状态，避免每轮轮询都触发卡片重建与动画。
  private sameEntries(next: TaildropInboxEntry[]): boolean {
    if (next.length !== this.entries.length) { return false; }
    for (let index: number = 0; index < next.length; index++) {
      const left: TaildropInboxEntry = this.entries[index];
      const right: TaildropInboxEntry = next[index];
      if (left.id !== right.id || left.name !== right.name || left.size !== right.size ||
        left.receivedAt !== right.receivedAt || left.cached !== right.cached || left.source !== right.source) {
        return false;
      }
    }
    return true;
  }

  private pad(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  // 与协议页一致使用本地时区的完整时间，便于对照接收先后。
  private formatTime(at: number): string {
    const date: Date = new Date(at);
    return `${date.getFullYear()}-${this.pad(date.getMonth() + 1)}-${this.pad(date.getDate())} ` +
      `${this.pad(date.getHours())}:${this.pad(date.getMinutes())}:${this.pad(date.getSeconds())}`;
  }

  private formatSize(bytes: number): string {
    if (!Number.isFinite(bytes) || bytes < 0) { return '—'; }
    if (bytes < 1024) { return `${bytes} B`; }
    const units: string[] = ['KB', 'MB', 'GB', 'TB'];
    let value: number = bytes / 1024;
    let index: number = 0;
    while (value >= 1024 && index < units.length - 1) {
      value = value / 1024;
      index++;
    }
    return `${value.toFixed(value >= 100 ? 0 : 1)} ${units[index]}`;
  }

  // 卡片第二行由「时间 · 来源名称 · 大小」拼接，来源缺失时回落占位符。
  private metaLine(entry: TaildropInboxEntry): string {
    const source: string = entry.source.length > 0 ? entry.source : '—';
    return `${this.formatTime(entry.receivedAt)} · ${source} · ${this.formatSize(entry.size)}`;
  }

  // 系统应用按扩展名选择打开方式；未知类型交回系统判断。
  private mimeFor(name: string): string {
    const dot: number = name.lastIndexOf('.');
    const extension: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const match: MimeEntry | undefined = MIME_TYPES.find((item: MimeEntry): boolean => item.extension === extension);
    return match?.mime ?? '*/*';
  }

  // 缓存文件缺失时保留记录并给出精确提示，不误报为删除或网络问题。
  private missingCacheToast(): void {
    this.toast(this.t('找不到对应文件，可能是清除缓存导致'));
  }

  private async openEntry(entry: TaildropInboxEntry): Promise<void> {
    if (this.busyId.length > 0) { return; }
    this.busyId = entry.id;
    try {
      await this.inbox().prepare();
      // 先确认缓存文件此刻确实存在，缺失时给出精确提示而不是启动失败对话框。
      if (!this.sourceExists(entry)) {
        this.missingCacheToast();
        return;
      }
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: fileUri.getUriFromPath(this.inbox().cachePath(entry.cacheName)),
        type: this.mimeFor(entry.name),
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
      };
      await this.hostContext().startAbility(want);
    } catch (error) {
      // 启动失败时再探测一次源文件：确实已被清理则给出缺缓存提示，而非泛化失败对话框。
      if (!this.sourceExists(entry)) {
        this.missingCacheToast();
      } else {
        AppErrorReporter.report('无法打开文件', error, '操作失败', false);
      }
    } finally {
      if (this.viewActive) { this.busyId = ''; }
      void this.reload(true);
    }
  }

  // 以只读句柄探测缓存文件是否仍可访问；失败一律按缓存缺失处理。
  private sourceExists(entry: TaildropInboxEntry): boolean {
    const opened: fileIo.File | undefined = this.openSource(entry);
    if (opened === undefined) { return false; }
    try { fileIo.closeSync(opened); } catch (_) { }
    return true;
  }

  // 打开缓存副本的只读句柄；文件已被清理或不可读时返回 undefined。
  private openSource(entry: TaildropInboxEntry): fileIo.File | undefined {
    try {
      return fileIo.openSync(this.inbox().cachePath(entry.cacheName), fileIo.OpenMode.READ_ONLY);
    } catch (_) {
      return undefined;
    }
  }

  // 另存为只复制缓存副本，保留收件记录，供用户导出到任意目录。
  // 先持有只读源 fd 再打开系统保存面板：面板停留期间缓存被清理时复制仍能完成，
  // 而源文件在动作用户确认时已不存在则给出精确缺缓存提示。
  private async saveAs(entry: TaildropInboxEntry): Promise<void> {
    if (this.busyId.length > 0) { return; }
    this.busyId = entry.id;
    try {
      await this.inbox().prepare();
    } catch (error) {
      // 缓存目录不可用时是环境错误，不能误报为缺缓存。
      AppErrorReporter.report('另存为失败', error, '操作失败', false);
      if (this.viewActive) { this.busyId = ''; }
      return;
    }
    // 先持有只读源 fd 再打开系统保存面板：面板停留期间缓存被清理，复制仍可完成。
    const candidate: fileIo.File | undefined = this.openSource(entry);
    if (candidate === undefined) {
      this.missingCacheToast();
      if (this.viewActive) { this.busyId = ''; }
      void this.reload(false);
      return;
    }
    const source: fileIo.File = candidate;
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [entry.name];
      const uris: string[] = await new picker.DocumentViewPicker(this.hostContext()).save(options);
      const target: string = uris.length > 0 ? uris[0] : '';
      if (target.length === 0) { return; }
      const destination: fileIo.File = await fileIo.open(target,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.copyFile(source.fd, destination.fd);
      } finally {
        await fileIo.close(destination);
      }
    } catch (error) {
      AppErrorReporter.report('另存为失败', error, '操作失败', false);
    } finally {
      try { await fileIo.close(source); } catch (_) { }
      if (this.viewActive) { this.busyId = ''; }
      void this.reload(false);
    }
  }

  // 单条删除先确认再提交，目标在打开确认框时按 id 捕获，列表刷新不会误删其他记录。
  private confirmRemove(entry: TaildropInboxEntry): void {
    if (this.clearing || this.busyId.length > 0) { return; }
    const id: string = entry.id;
    const name: string = entry.name;
    this.messageDialogs.show({
      id: 'taildrop-inbox-delete-dialog',
      title: this.t('删除'),
      message: this.t('将删除“%s”，确定删除吗？').replace('%s', name),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('删除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index !== 1 || !this.viewActive) { return; }
      void this.removeEntry(id);
    });
  }

  private async removeEntry(id: string): Promise<void> {
    this.busyId = id;
    try {
      await this.inbox().remove(id);
    } catch (error) {
      AppErrorReporter.report('删除失败', error, '操作失败', false);
    } finally {
      if (this.viewActive) { this.busyId = ''; }
      void this.reload(false);
    }
  }

  // 清除历史记录提升仓储代次，正在写入的接收不会在清除后复活；
  // 正文使用已确认文案，按钮置于标题下方。
  private confirmClear(): void {
    if (this.clearing || this.busyId.length > 0 || this.entries.length === 0) { return; }
    this.messageDialogs.show({
      id: 'taildrop-inbox-clear-dialog',
      title: this.t('清除历史记录'),
      message: this.t('确定删除所有历史记录及对应的缓存文件？'),
      buttons: [{ text: this.t('取消'), color: $r('app.color.text_primary') },
        { text: this.t('清除'), color: $r('app.color.status_danger'), primary: true }]
    }).then((result): void => {
      if (result.index !== 1 || !this.viewActive) { return; }
      void this.clearAll();
    });
  }

  private async clearAll(): Promise<void> {
    this.clearing = true;
    try {
      await this.inbox().clear();
    } catch (error) {
      AppErrorReporter.report('清除失败', error, '操作失败', false);
    } finally {
      if (this.viewActive) { this.clearing = false; }
      void this.reload(false);
    }
  }

  // 标题下方只放“清除历史记录”入口；未确认的统计与说明文案不在此新增。
  @Builder
  private header() {
    Row() {
      Button(this.t('清除历史记录'), { type: ButtonType.ROUNDED_RECTANGLE })
        .id('taildrop-inbox-clear')
        .height(40)
        .borderRadius(10)
        .fontSize(15)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.status_danger_button'))
        .enabled(!this.clearing && this.busyId.length === 0 && this.entries.length > 0)
        .onClick((): void => this.confirmClear())
    }
    .width('100%')
    .justifyContent(FlexAlign.End)
    .padding({ left: 4, right: 4 })
  }

  // 采用与发送按钮相同的实底圆角样式，危险操作使用红底。
  @Builder
  private actionButton(label: string, controlId: string, danger: boolean, enabled: boolean, action: () => void) {
    Button(label, { type: ButtonType.ROUNDED_RECTANGLE })
      .id(controlId)
      .layoutWeight(1)
      .constraintSize({ minHeight: 40 })
      .borderRadius(10)
      .fontSize(15)
      .fontColor(Color.White)
      .backgroundColor(danger ? $r('app.color.status_danger_button') : $r('app.color.brand_primary'))
      .enabled(enabled)
      .onClick(action)
  }

  @Builder
  private entryCard(entry: TaildropInboxEntry) {
    Column({ space: 8 }) {
      Text(entry.name)
        .id(`taildrop-inbox-name-${entry.id}`)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      // 第二行以「时间 · 来源名称 · 大小」为主，窄窗允许折行，避免截断关键信息。
      Text(this.metaLine(entry))
        .id(`taildrop-inbox-meta-${entry.id}`)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .maxLines(3)
        .wordBreak(WordBreak.BREAK_WORD)
      Row({ space: 8 }) {
        this.actionButton(this.t('打开'), `taildrop-inbox-open-${entry.id}`, false,
          this.busyId.length === 0 && !this.clearing, (): void => { void this.openEntry(entry); })
        this.actionButton(this.t('另存为'), `taildrop-inbox-save-${entry.id}`, false,
          this.busyId.length === 0 && !this.clearing, (): void => { void this.saveAs(entry); })
        this.actionButton(this.t('删除'), `taildrop-inbox-delete-${entry.id}`, true,
          this.busyId.length === 0 && !this.clearing, (): void => this.confirmRemove(entry))
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(16)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private content() {
    Column({ space: 12 }) {
      // 弹窗宿主保留生命周期，但不占首项前的列间距。
      MessageDialogHost({ state: this.messageDialogs })
        .visibility(Visibility.None)
      this.header()
      if (this.loading) {
        Row() { LoadingProgress().width(24).height(24) }
          .width('100%')
          .height(96)
          .justifyContent(FlexAlign.Center)
      } else if (this.entries.length === 0) {
        Text(this.t('暂无收件'))
          .id('taildrop-inbox-empty')
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding(24)
      } else {
        ForEach(this.entries, (entry: TaildropInboxEntry): void => {
          this.entryCard(entry)
        }, (entry: TaildropInboxEntry): string =>
          `${entry.id}:${entry.name}:${entry.receivedAt}:${entry.cached}`)
      }
    }
    .width('100%')
  }

  build() {
    NavDestination() {
      PageScaffold({
        maxWidth: 840,
        content: (): void => {
          this.content()
        }
      })
    }
    .title(this.t('收件箱'))
    .onBackPressed((): boolean => {
      this.onBack();
      return false;
    })
  }
}
