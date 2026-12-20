import { common } from '@kit.AbilityKit';
import { SegmentButton, SegmentButtonOptions } from '@kit.ArkUI';
import { AppLocalization } from '../localization/AppLocalization';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { PageScaffold } from '../components/PageScaffold';
import { ScopeApp, scopeApps } from '../network/VpnAppCatalog';
import { AppScopeState, loadScope, saveScope, SCOPE_LIMIT, validBundle } from '../network/VpnAppScope';

// 应用范围名单编辑页：常用目录与自定义包名共用一个勾选集合，
// 勾选结果按当前模式写入 trustedApplications 或 blockedApplications。

function scopeSegmentOptions(first: string, second: string): SegmentButtonOptions {
  return SegmentButtonOptions.capsule({
    buttons: [{ text: first }, { text: second }],
    multiply: false,
    buttonPadding: { top: 13, right: 8, bottom: 13, left: 8 },
    backgroundColor: $r('app.color.brand_soft'),
    selectedBackgroundColor: $r('app.color.brand_primary'),
    fontColor: $r('app.color.text_secondary'),
    selectedFontColor: Color.White
  });
}
@Component
export struct VpnAppScopePage {
  @StorageLink('appLocale') @Watch('refreshCategories') private appLocale: string = 'zh-CN';
  // 分段只切换可见列表，两个列表始终使用同一份 selected。
  @State private category: number[] = [0];
  @State private categories: SegmentButtonOptions = scopeSegmentOptions('常用应用', '自定义应用');

  private refreshCategories(): void {
    this.categories = scopeSegmentOptions(this.t('常用应用'), this.t('自定义应用'));
  }

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  // 静态候选目录只在页面创建时读取一次，设备类型不会在页面存活期间变化。
  private availableApps: ScopeApp[] = scopeApps();
  private customCapacity: number = SCOPE_LIMIT - this.availableApps.length;
  @State private mode: number = 0;
  @State private selected: string[] = [];
  @State private custom: string[] = [];
  @State private draftBundle: string = '';
  @State private scopeReady: boolean = false;
  // 读取失败只提示一次，反复进入页面不重复弹窗。
  private loadFailureReported: boolean = false;

  private filesDir(): string {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return context.filesDir;
  }

  aboutToAppear(): void {
    this.refreshCategories();
    this.reloadScope();
  }

  // 与 VpnAppScope 的校验保持一致，失败时保留原文件内容。
  private reloadScope(): void {
    try {
      const state: AppScopeState = loadScope(this.filesDir());
      this.mode = state.mode;
      this.selected = state.selected.slice();
      this.custom = state.custom.slice();
      this.scopeReady = true;
      this.loadFailureReported = false;
    } catch (error) {
      this.scopeReady = false;
      if (!this.loadFailureReported) {
        this.loadFailureReported = true;
        AppErrorReporter.report('读取应用范围失败，请重试', error, '操作失败', false);
      }
    }
  }

  // 先落盘再更新界面，避免写入失败时界面显示未生效的名单。
  private commit(nextSelected: string[], nextCustom: string[]): boolean {
    const next: AppScopeState = { mode: this.mode, selected: nextSelected, custom: nextCustom };
    try {
      saveScope(this.filesDir(), next);
    } catch (error) {
      AppErrorReporter.report('应用范围设置保存失败，请重试', error, '操作失败', false);
      return false;
    }
    this.selected = nextSelected;
    this.custom = nextCustom;
    return true;
  }

  private setChecked(bundle: string, checked: boolean): void {
    if (!this.scopeReady) { return; }
    const has: boolean = this.selected.includes(bundle);
    if (checked === has) { return; }
    if (checked && this.selected.length >= SCOPE_LIMIT) {
      this.toast(this.limitText('最多选择 %s 个应用', SCOPE_LIMIT));
      return;
    }
    const nextSelected: string[] = checked ? this.selected.concat(bundle) :
      this.selected.filter((item: string): boolean => item !== bundle);
    this.commit(nextSelected, this.custom);
  }

  // 自定义包名默认加入勾选集合；容量与重复校验在执行写入前完成。
  private addCustom(): void {
    if (!this.scopeReady) { return; }
    const bundle: string = this.draftBundle.trim();
    if (!validBundle(bundle)) {
      this.toast(this.t('请输入有效的包名'));
      return;
    }
    const capacity = this.customCapacity;
    if (this.custom.length >= capacity) {
      this.toast(this.limitText('最多添加 %s 个自定义应用', capacity));
      return;
    }
    const exists: boolean = this.custom.includes(bundle) ||
      this.availableApps.some((app: ScopeApp): boolean => app.bundle === bundle);
    if (exists) {
      this.toast(this.t('该应用已添加'));
      return;
    }
    if (this.selected.length >= SCOPE_LIMIT) {
      this.toast(this.limitText('最多选择 %s 个应用', SCOPE_LIMIT));
      return;
    }
    if (this.commit(this.selected.concat(bundle), this.custom.concat(bundle))) {
      this.draftBundle = '';
    }
  }

  // 删除自定义条目时同步移出勾选集合，否则落盘校验会拒绝未知包名。
  private removeCustom(bundle: string): void {
    if (!this.scopeReady) { return; }
    this.commit(this.selected.filter((item: string): boolean => item !== bundle),
      this.custom.filter((item: string): boolean => item !== bundle));
  }

  // 先替换占位符再翻译，让英文资源按 %s 参数格式化。
  private limitText(source: string, limit: number): string {
    return this.t(source.replace('%s', `${limit}`));
  }

  // 传入已完成本地化的最终文案；Toast 依赖活动窗口，窗口关闭时忽略。
  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_) {
    }
  }

  private pageTitle(): string {
    return this.t('生效范围');
  }

  @Builder
  private appRow(app: ScopeApp) {
    Row({ space: 12 }) {
      Toggle({ type: ToggleType.Switch, isOn: this.selected.includes(app.bundle) })
        .accessibilityText(app.name)
        .id(`app-scope-toggle-${app.bundle}`)
        .selectedColor($r('app.color.brand_primary'))
        .enabled(this.scopeReady)
        .onChange((isOn: boolean): void => this.setChecked(app.bundle, isOn))
      Text(app.name)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .id(`app-scope-row-${app.bundle}`)
    .width('100%')
    .height(56)
    .padding({ left: 20, right: 20 })
  }

  @Builder
  private customRow(bundle: string) {
    Row({ space: 12 }) {
      Toggle({ type: ToggleType.Switch, isOn: this.selected.includes(bundle) })
        .accessibilityText(bundle)
        .id(`app-scope-toggle-${bundle}`)
        .selectedColor($r('app.color.brand_primary'))
        .enabled(this.scopeReady)
        .onChange((isOn: boolean): void => this.setChecked(bundle, isOn))
      Text(bundle)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Button(this.t('删除'))
        .id(`app-scope-delete-${bundle}`)
        .height(32)
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontSize(13)
        .fontColor($r('app.color.status_danger'))
        .enabled(this.scopeReady)
        .onClick((): void => this.removeCustom(bundle))
    }
    .id(`app-scope-row-${bundle}`)
    .width('100%')
    .height(56)
    .padding({ left: 20, right: 12 })
  }

  @Builder
  private scopeList() {
    Column() {
      if (this.category[0] === 0) {
        ForEach(this.availableApps, (app: ScopeApp): void => {
          this.appRow(app);
        }, (app: ScopeApp): string => app.bundle)
      } else {
        Text(`${this.t('自定义应用')}  ${this.custom.length}/${this.customCapacity}`)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          .padding({ left: 20, right: 20, top: 16, bottom: 8 })
        Row({ space: 12 }) {
          TextInput({ text: this.draftBundle, placeholder: this.t('输入包名') })
            .id('app-scope-custom-input')
            .enabled(this.scopeReady)
            .height(48)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_tertiary'))
            .backgroundColor($r('app.color.surface_subtle'))
            .borderRadius(12)
            .layoutWeight(1)
            .onChange((value: string): void => {
              this.draftBundle = value;
            })
          Button(this.t('添加'))
            .id('app-scope-add-custom')
            .height(48)
            .enabled(this.scopeReady && this.draftBundle.trim().length > 0 &&
              this.custom.length < this.customCapacity)
            .onClick((): void => this.addCustom())
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 8 })
        ForEach(this.custom, (bundle: string): void => {
          this.customRow(bundle);
        }, (bundle: string): string => bundle)
      }
    }
    .width('100%')
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius(16)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  // 滚动长名单时仍可直接切换分类。
  @Builder
  private content() {
    Column({ space: 16 }) {
      SegmentButton({
        options: this.categories,
        selectedIndexes: this.category,
        onItemClicked: (index: number): void => { this.category = [index]; }
      })
        .id('app-scope-category')
      Scroll() {
        this.scopeList()
      }
      .align(Alignment.Top)
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
  }

  build() {
    NavDestination() {
      PageScaffold({
        maxWidth: 840,
        scrollContent: false,
        content: (): void => {
          this.content();
        }
      })
    }
    .title(this.pageTitle())
  }
}