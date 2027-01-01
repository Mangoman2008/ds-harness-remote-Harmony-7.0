/**
 * 意图框架（小艺）入口：打开 DSH 远程并回到待确认的会话（没有就留在最近会话）。
 * 注意：自定义 intent 要在 AGC 意图框架里登记后小艺才能调用；这里先做好端侧。
 */
import { InsightIntentExecutor, insightIntent } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { getAppRuntime } from '../services/AppRuntime';

export default class OpenRemoteIntent extends InsightIntentExecutor {
  onExecuteInUIAbilityForegroundMode(name: string, param: Record<string, Object>,
    pageLoader: window.WindowStage): insightIntent.ExecuteResult | Promise<insightIntent.ExecuteResult> {
    const result: insightIntent.ExecuteResult = { code: 0, result: {} };
    try {
      getAppRuntime().requestAttentionOpen();
      pageLoader.loadContent('pages/Index', (err) => {
        if (err.code !== 0) {
          // 页面已由 EntryAbility 打开时忽略
        }
      });
    } catch (error) {
      // 页面已经打开时忽略
    }
    return result;
  }
}
