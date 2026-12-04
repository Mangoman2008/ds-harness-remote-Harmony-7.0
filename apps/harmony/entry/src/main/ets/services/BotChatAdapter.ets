/**
 * DS-Bot 会话的渲染适配层：把 Bot 的数据源（BotRow）投影成主会话的 ChatItem，
 * 让 Bot 会话列表复用主会话的行渲染入口与行样式（NoticeRow / ApprovalCard / 气泡 / Markdown）。
 *
 * 这里只做「读」的投影：BotRow 仍然是唯一数据源（AppRuntime.botRows），
 * 不反向写回，也不把 Bot 的行塞进主会话的消息流；主会话的 ChatItem 也不会流到这里。
 */
import { ChatItem } from './AppRuntime';
import { BotApprovalRow, BotRow, botRowKey } from '../net/BotApi';

/** ChatItem.origin 的取值：这一行来自 Bot 适配层。 */
export const BOT_ORIGIN: string = 'bot';

/** Bot 事件 → 主会话 notice 的级别：失败/停止算 error，审批/运行中算 warn。 */
export function botNoticeKindOf(event: string): string {
  if (event === 'failed' || event === 'stopped') {
    return 'error';
  }
  if (event === 'approval' || event === 'working') {
    return 'warn';
  }
  return '';
}

/** 事件行主机没给正文时的兜底文案：保留 Bot 原来的信息，不让它变成空行。 */
function botEventText(event: string): string {
  if (event === 'working') {
    return '运行中';
  }
  if (event === 'failed') {
    return '失败';
  }
  if (event === 'stopped') {
    return '已停止';
  }
  if (event === 'approval') {
    return '等待批准';
  }
  return event;
}

/** 这一行会不会画出东西：没正文、没图、没附件的非事件行按老样子不投影。 */
export function botRowVisible(row: BotRow): boolean {
  return row.kind === 'event' || row.text.length > 0
    || row.imageRefs.length > 0 || row.fileNames.length > 0;
}

/**
 * BotRow → ChatItem。
 * - user：kind='user'，id / text / time 原样（本地回显行的 `local:` 前缀必须留住）
 * - bot：kind='assistant'，name → role，time 原样；live 只记在 botLive，绝不设 streaming
 * - event：kind='notice'，noticeKind 按事件类型映射
 */
export function botRowToChatItem(row: BotRow): ChatItem {
  const item: ChatItem = new ChatItem();
  item.origin = BOT_ORIGIN;
  // 主机给的行 id 常常是空串：补一个稳定 id，展开/打码这些按 id 记状态的功能才不会串行。
  // 本地回显行的 id 本来就有 `local:` 前缀，原样保留。
  item.id = row.id.length > 0 ? row.id : 'bot:' + botRowKey(row);
  item.seq = row.seq;
  item.timestamp = row.time;
  item.botLive = row.live;
  item.botId = row.botId;
  item.botColor = row.color;
  item.botImageRefs = row.imageRefs.slice();
  if (row.kind === 'user') {
    item.kind = 'user';
    item.text = row.text;
    item.role = row.name;
    item.fileNames = row.fileNames.slice();
  } else if (row.kind === 'event') {
    item.kind = 'notice';
    item.text = row.text.length > 0 ? row.text : botEventText(row.event);
    item.noticeKind = botNoticeKindOf(row.event);
  } else {
    // 'bot' 以及主机以后可能新加的发言类型：按机器人气泡渲染（和以前一样，不吞行）
    item.kind = 'assistant';
    item.text = row.text;
    item.role = row.name;
    item.fileNames = row.fileNames.slice();
  }
  return item;
}

/** 审批时间可能是秒也可能是毫秒，统一成毫秒（和 botRowClock 一个口径）。 */
function approvalTime(at: number): number {
  if (!Number.isFinite(at) || at <= 0) {
    return 0;
  }
  return at > 1e12 ? at : (at > 1e9 ? at * 1000 : 0);
}

/**
 * BotApprovalRow → ChatItem：只为复用主会话 ApprovalCard 的外观。
 * 允许/拒绝的回调由调用方注入（Bot 走 runtime.answerBotApproval），数据流仍是 Bot 自己的。
 */
export function botApprovalToChatItem(row: BotApprovalRow): ChatItem {
  const item: ChatItem = new ChatItem();
  item.origin = BOT_ORIGIN;
  item.id = row.id;
  item.kind = 'approval';
  item.toolName = row.tool;
  item.reason = row.reason;
  // at 挂在 timestamp 上：ApprovalCard 的「已等待 X 分钟」用的就是它
  item.timestamp = approvalTime(row.at);
  item.approvalOutcome = '';
  item.botId = row.botId;
  return item;
}
