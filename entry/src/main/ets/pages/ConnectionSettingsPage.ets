import { AppLocalization } from '../localization/AppLocalization';
import { AppRoutes } from '../navigation/AppRoutes';
import { NavigationRow } from '../components/ProductControls';
import { PageScaffold } from '../components/PageScaffold';

@Component
export struct ConnectionSettingsPage {
  @StorageLink('appLocale') private appLocale: string = 'zh-CN';

  private t(message: string): string {
    return AppLocalization.text(message, this.appLocale);
  }

  pathStack: NavPathStack = new NavPathStack();

  @Builder
  private content() {
    Column({ space: 14 }) {
      NavigationRow({
        label: this.t('通用'),
        controlId: 'general-settings-navigation',
        onNavigate: (): void => {
          this.pathStack.pushPath({ name: AppRoutes.GENERAL });
        }
      })
      NavigationRow({
        label: this.t('Tailscale 设置'),
        controlId: 'tailscale-settings-navigation',
        onNavigate: (): void => {
          this.pathStack.pushPath({ name: AppRoutes.TAILSCALE_SETTINGS });
        }
      })
      NavigationRow({
        label: this.t('WireGuard 设置'),
        controlId: 'wireguard-settings-navigation',
        onNavigate: (): void => {
          this.pathStack.pushPath({ name: AppRoutes.WIREGUARD_SETTINGS });
        }
      })
      NavigationRow({
        label: this.t('开发者诊断'),
        controlId: 'diagnostics-navigation',
        onNavigate: (): void => {
          this.pathStack.pushPath({ name: AppRoutes.DIAGNOSTICS });
        }
      })
      NavigationRow({
        label: this.t('关于'),
        controlId: 'about-navigation',
        onNavigate: (): void => {
          this.pathStack.pushPath({ name: AppRoutes.ABOUT });
        }
      })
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
    .title(this.t('设置'))
  }
}
