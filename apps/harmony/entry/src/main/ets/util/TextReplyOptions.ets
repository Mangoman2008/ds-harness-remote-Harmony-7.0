/**
 * 助手文字里的「选择题」选项卡片（对齐上游 0.7.0 text-reply-options）。
 *
 * 只做纯文本建议：从最后一条 assistant 正文里识别结尾的选项列表，点一下等于把该选项
 * 文本作为普通消息发出去——不解析审批、不调用工具。原生问答/审批/正在跑的提问工具
 * 优先，命中时不出文字选项卡（避免重复回答）。
 */
import { ChatItem, ChatQuestion } from '../services/AppRuntime';

export class TextReplyQuestion {
  id: string = '';
  question: string = '';
  options: string[] = [];
}

const LIST_LINE: RegExp = /^ {0,3}(?:[-*+]|\d+[.)、])\s+(.+)$/;
const FENCE_LINE: RegExp = /^ {0,3}(?:```|~~~)/;
const QUESTION_END: RegExp = /[?？][*_]*\s*$/;

function optionText(line: string): string {
  const match: RegExpExecArray | null = LIST_LINE.exec(line);
  if (match === null) {
    return '';
  }
  return match[1].trim();
}

function hasFence(text: string): boolean {
  const lines: string[] = text.split('\n');
  for (const line of lines) {
    if (FENCE_LINE.test(line)) {
      return true;
    }
  }
  return false;
}

const ASK_TOOLS: string[] = ['ask_user_question', 'request_user_input', 'ask_question'];

function hasNativePending(items: ChatItem[]): boolean {
  for (const item of items) {
    if (item.kind === 'approval' && item.approvalOutcome.length === 0) {
      return true;
    }
    if (item.kind === 'question' && item.questionOutcome.length === 0) {
      return true;
    }
    if (item.kind === 'tool' && item.toolState === 'running' && ASK_TOOLS.indexOf(item.toolName) >= 0) {
      return true;
    }
  }
  return false;
}

/** 返回当前可点的「文字选择题」；没有就 undefined。 */
export function textReplyOptions(items: ChatItem[]): TextReplyQuestion | undefined {
  for (let i = items.length - 1; i >= 0; i--) {
    const item: ChatItem = items[i];
    if (item.kind === 'approval' || item.kind === 'question') {
      return undefined;
    }
    if (item.kind !== 'assistant' && item.kind !== 'user') {
      continue;
    }
    if (item.kind === 'user') {
      return undefined;
    }
    if (item.text.trim().length === 0) {
      continue;
    }
    const text: string = item.text.trimEnd();
    if (text.indexOf('?') < 0 && text.indexOf('？') < 0) {
      return undefined;
    }
    if (hasFence(text)) {
      return undefined;
    }
    const options: string[] = [];
    const lines: string[] = text.split('\n');
    for (let j = lines.length - 1; j >= 0; j--) {
      const line: string = lines[j];
      if (line.trim().length === 0) {
        continue;
      }
      const option: string = optionText(line);
      if (option.length === 0) {
        if (QUESTION_END.test(line) && options.length >= 2 && line.length <= 500) {
          if (hasNativePending(items)) {
            return undefined;
          }
          const result: TextReplyQuestion = new TextReplyQuestion();
          result.id = item.id;
          result.question = line.trim();
          result.options = options;
          return result;
        }
        return undefined;
      }
      if (option.startsWith('/') || option.length > 240 || options.length >= 6 || options.indexOf(option) >= 0) {
        return undefined;
      }
      options.unshift(option);
    }
    return undefined;
  }
  return undefined;
}
