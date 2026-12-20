import { Want } from '@kit.AbilityKit';
import { FormExtensionAbility, formBindingData, formProvider } from '@kit.FormKit';
import { VpnCardStatus } from './VpnCardStatus';

// 卡片冷启动和系统刷新均从共享状态取值，避免读取账户和隧道配置。
export default class VpnStatusFormAbility extends FormExtensionAbility {
  onAddForm(_want: Want): formBindingData.FormBindingData {
    return this.binding();
  }

  onUpdateForm(formId: string): void {
    void formProvider.updateForm(formId, this.binding()).catch((): void => {});
  }

  private binding(): formBindingData.FormBindingData {
    return VpnCardStatus.binding(this.context.filesDir);
  }
}
