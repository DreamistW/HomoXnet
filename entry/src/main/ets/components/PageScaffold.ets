@Component
export struct PageScaffold {
  @BuilderParam content: () => void = this.emptyContent;
  maxWidth: number = 840;
  // 自带滚动区的页面可以固定视口，同时复用标准背景和内容边距。
  scrollContent: boolean = true;
  @State currentBreakpoint: string = 'xs';

  @Builder
  private emptyContent() {
  }

  private pagePadding(): number {
    return this.currentBreakpoint === 'xs' ? 16 : 24;
  }

  // 两种视口布局使用相同的响应式内容宽度和间距。
  @Builder
  private pageContent() {
    Column() {
      GridRow({
        columns: 12,
        breakpoints: {
          value: ['600vp', '840vp'],
          reference: BreakpointsReference.WindowSize
        }
      }) {
        GridCol({ span: 12 }) {
          this.content()
        }
        .height(this.scrollContent ? undefined : '100%')
      }
      .width('100%')
      .height(this.scrollContent ? undefined : '100%')
      .alignItems(ItemAlign.Start)
      .onBreakpointChange((breakpoint: string): void => {
        this.currentBreakpoint = breakpoint;
      })
    }
    .width('100%')
    .height(this.scrollContent ? undefined : '100%')
    .constraintSize({ minHeight: '100%', maxWidth: this.maxWidth })
    .justifyContent(FlexAlign.Start)
    .padding({
      left: this.pagePadding(),
      right: this.pagePadding(),
      top: 16,
      bottom: 32
    })
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Column() {
      if (this.scrollContent) {
        Scroll() {
          this.pageContent()
        }
        .height('100%')
        .width('100%')
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Auto)
      } else {
        this.pageContent()
      }
    }
    .height('100%')
    .width('100%')
    .backgroundColor($r('app.color.page_background'))
  }
}
