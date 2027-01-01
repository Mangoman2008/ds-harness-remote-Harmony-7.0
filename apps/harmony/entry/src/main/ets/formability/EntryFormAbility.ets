/**
 * 服务卡片（万能卡片）提供方：把 App 写下的「连接 / 会话 / 待确认 / 生成中」摘要
 * 读出来塞进卡片。卡片进程与主界面不共享内存，所以走应用沙箱里的 form_summary.json。
 */
import { Want } from '@kit.AbilityKit';
import { FormExtensionAbility, formBindingData, formProvider } from '@kit.FormKit';
import { fileIo } from '@kit.CoreFileKit';
import { LinkLog } from '../services/LinkLog';

const SUMMARY_FILE: string = '/form_summary.json';

/** 读出 App 最近写下的摘要（没有就给默认值）。 */
function readSummary(filesDir: string): Record<string, Object> {
  const data: Record<string, Object> = {
    'title': 'DSH 远程',
    'pending': 0,
    'generating': 0,
    'connected': 0,
    'sessionId': '',
    'pendingSession': ''
  };
  try {
    const path: string = filesDir + SUMMARY_FILE;
    if (!fileIo.accessSync(path)) {
      return data;
    }
    const text: string = fileIo.readTextSync(path);
    if (text.length === 0) {
      return data;
    }
    const parsed: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const title: Object | undefined = parsed['title'];
    if (typeof title === 'string' && title.length > 0) {
      data['title'] = title;
    }
    data['pending'] = typeof parsed['pending'] === 'number' ? parsed['pending'] : 0;
    data['generating'] = typeof parsed['generating'] === 'number' ? parsed['generating'] : 0;
    data['connected'] = typeof parsed['connected'] === 'number' ? parsed['connected'] : 0;
    data['sessionId'] = typeof parsed['sessionId'] === 'string' ? parsed['sessionId'] : '';
    data['pendingSession'] = typeof parsed['pendingSession'] === 'string' ? parsed['pendingSession'] : '';
  } catch (error) {
    // 读不到就用默认摘要
  }
  return data;
}

export default class EntryFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    const data: Record<string, Object> = readSummary(this.context.filesDir);
    LinkLog.write('form', 'onAddForm title=' + String(data['title']));
    return formBindingData.createFormBindingData(data);
  }

  onUpdateForm(formId: string, wantParams?: Record<string, Object>): void {
    const data: Record<string, Object> = readSummary(this.context.filesDir);
    try {
      formProvider.updateForm(formId, formBindingData.createFormBindingData(data)).catch(() => {
        return;
      });
    } catch (error) {
      // 更新失败下次定时刷新再试
    }
  }

  /** 卡片上「刷新」按钮（postCardAction message）→ 不等 30 分钟定时，立刻重读摘要。 */
  onFormEvent(formId: string, message: string): void {
    try {
      const data: Record<string, Object> = readSummary(this.context.filesDir);
      formProvider.updateForm(formId, formBindingData.createFormBindingData(data)).catch(() => {
        return;
      });
    } catch (error) {
      // 刷新失败下次定时再试
    }
  }

  onRemoveForm(formId: string): void {
    LinkLog.write('form', 'onRemoveForm ' + formId.slice(0, 8));
  }
}
