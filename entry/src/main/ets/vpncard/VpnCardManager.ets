import { BusinessError } from '@kit.BasicServicesKit';
import { Want } from '@kit.AbilityKit';
import { formInfo, formProvider } from '@kit.FormKit';
import { OperationLog } from '../services/OperationLog';

const VPN_CARD_NAME: string = 'VpnStatusCard';

// 统一组装 VPN 卡片管理请求，并检查桌面上是否已有本应用卡片。
export class VpnCardManager {
  // 检查 API 20 提供的位置枚举，避免重复提示已在桌面的 VPN 卡片。
  static async hasDesktopCard(): Promise<boolean> {
    const forms: formInfo.RunningFormInfo[] = await VpnCardManager.getPublishedRunningFormInfos();
    return forms.some((form: formInfo.RunningFormInfo): boolean =>
      form.formName === VPN_CARD_NAME && form.formLocation === formInfo.FormLocation.DESKTOP);
  }

  // 系统在没有已发布卡片时会以 16500100 表示空结果，其他查询错误继续交给调用方处理。
  static async getPublishedRunningFormInfos(): Promise<formInfo.RunningFormInfo[]> {
    try {
      return await formProvider.getPublishedRunningFormInfos();
    } catch (error) {
      const code: number = (error as BusinessError).code;
      if (code === 16500100) { return []; }
      throw new Error(`Form Kit published form query failed with code ${code}`);
    }
  }

  // 拉起当前应用的系统卡片管理页，供首次引导和设置入口共用。
  static open(): boolean {
    const want: Want = {
      bundleName: 'com.dreamist.homoxnet_oh',
      abilityName: 'VpnStatusFormAbility',
      parameters: {
        'ohos.extra.param.key.form_dimension': formInfo.FormDimension.Dimension_2_2,
        'ohos.extra.param.key.form_name': VPN_CARD_NAME,
        'ohos.extra.param.key.module_name': 'entry'
      }
    };
    try {
      formProvider.openFormManager(want);
      return true;
    } catch (error) {
      OperationLog.error('Could not open VPN desktop card manager', error as BusinessError);
      return false;
    }
  }
}
