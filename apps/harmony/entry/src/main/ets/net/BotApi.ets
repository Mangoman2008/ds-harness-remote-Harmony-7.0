import { RemoteClientCore } from './RemoteClientCore';
import { asArray, asBool, asRecord, jsonNum, jsonStr } from '../protocol/Types';

/**
 * DS-Bot 的移动端 API（`plugin.route.call` → `POST api/bot`）。
 *
 * 端点语义见 DS-Bot 的 mobile-api 文档：
 *   hello / state / chat / room-chat / send / image / file-download / notices /
 *   approval-answer / answer-question / view-reply / stop-member-work / task-cancel …
 * 这里只做「调用 + 解析」，状态留在 AppRuntime；UI 不认识原始 JSON。
 *
 * 注意：本机 Host 是 0.6.8，走的是 `plugin.route.call` 转发（不是 0.6.9 的 dsBot/call），
 * 所以没有 dsBot/feed 推送，只能靠轮询。
 */
export class BotCallError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

/** 一条提醒（谁说了话 / 哪张卡在等人）。 */
export class BotNotice {
  seq: number = 0;
  kind: string = '';
  botId: string = '';
  name: string = '';
  roomId: string = '';
  title: string = '';
  sessionId: string = '';
  text: string = '';
  time: number = 0;
}

/** 会话里的一行：用户 / 机器人发言 / 事件。 */
export class BotRow {
  id: string = '';
  kind: string = '';
  text: string = '';
  name: string = '';
  color: string = '';
  botId: string = '';
  event: string = '';
  time: number = 0;
  live: boolean = false;
  imageCount: number = 0;
  imageRefs: string[] = [];
}

/** 队伍里的一张待办/卡片（来自 state）。 */
export class BotCardRow {
  id: string = '';
  kind: string = '';
  botId: string = '';
  roomId: string = '';
  title: string = '';
  text: string = '';
  sessionId: string = '';
  time: number = 0;
}

/** 一个正在跑的活（任务胶囊用）。 */
export class BotTaskRow {
  id: string = '';
  botId: string = '';
  roomId: string = '';
  name: string = '';
  phase: string = '';
  text: string = '';
  startedAt: number = 0;
}

export class BotTeam {
  bots: BotCardRow[] = [];
  rooms: BotCardRow[] = [];
  cards: BotCardRow[] = [];
  tasks: BotTaskRow[] = [];
  readOnly: boolean = false;
  revision: number = 0;
}

const BOT_TIMEOUT_MS: number = 30000;

export class BotApi {
  private readonly core: RemoteClientCore;

  constructor(core: RemoteClientCore) {
    this.core = core;
  }

  /** 调用一个 DS-Bot 端点，返回 `value`（没有就是空对象）。 */
  async call(endpoint: string, payload: Record<string, Object> | null): Promise<Record<string, Object>> {
    const body: Record<string, Object | null> = {};
    body['endpoint'] = endpoint;
    body['payload'] = payload;
    const request: Record<string, Object> = { 'route': 'api/bot', 'body': body };
    const raw: Object = await this.core.rpc('plugin.route.call', request, BOT_TIMEOUT_MS);
    return parseBotEnvelope(raw, endpoint);
  }

  async hello(): Promise<Record<string, Object>> {
    return await this.call('hello', null);
  }

  async state(): Promise<BotTeam> {
    return parseBotTeam(await this.call('state', null));
  }

  /** 私聊一页（新→旧）。DS-Bot 的 chat 是按 botId 取，不是 sessionId。 */
  async chat(botId: string, cursor: Record<string, Object> | null): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'botId': botId };
    if (cursor !== null) {
      payload['cursor'] = cursor;
    }
    return await this.call('chat', payload);
  }

  /** 群聊一页（新→旧，最多 60 条）。 */
  async roomChat(roomId: string, cursor: Record<string, Object> | null): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'roomId': roomId };
    if (cursor !== null) {
      payload['cursor'] = cursor;
    }
    return await this.call('room-chat', payload);
  }

  /** 先把图片交给 DS-Bot 暂存，拿回 id；发消息时只传 id。 */
  async stageImage(mediaType: string, dataBase64: string): Promise<string> {
    const value: Record<string, Object> = await this.call('stage-image', {
      'mediaType': mediaType,
      'data': dataBase64
    });
    return jsonStr(value, 'id', '');
  }

  /** 发一条消息（sessionId 是 Bot 私聊段或群的 sessionId，images 是 stage 出来的 id）。 */
  async send(sessionId: string, text: string, images: string[]): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'sessionId': sessionId, 'text': text };
    if (images.length > 0) {
      payload['images'] = images;
    }
    return await this.call('send', payload);
  }

  /** 取一张图片附件的字节（base64）。 */
  async image(sessionId: string, attachmentId: string, preview: boolean): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = {
      'sessionId': sessionId,
      'attachmentId': attachmentId
    };
    if (preview) {
      payload['preview'] = true;
    }
    return await this.call('image', payload);
  }

  async notices(boot: number, since: number): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = {};
    if (boot > 0) {
      payload['boot'] = boot;
    }
    if (since > 0) {
      payload['since'] = since;
    }
    return await this.call('notices', payload);
  }

  /** 审批：DS-Bot 按审批 id 作答（`id` + `choice`）。 */
  async answerApproval(id: string, choice: string): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'id': id, 'choice': choice };
    return await this.call('approval-answer', payload);
  }

  /** 提问：sessionId + questionId + 选中的答案文本。 */
  async answerQuestion(sessionId: string, questionId: string,
    answer: string): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = {
      'sessionId': sessionId,
      'questionId': questionId,
      'answer': answer
    };
    return await this.call('answer-question', payload);
  }

  /** 交互卡片：选择/确认/表单提交。 */
  async viewReply(sessionId: string, viewId: string, action: string,
    values: Record<string, Object> | null): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = {
      'sessionId': sessionId,
      'viewId': viewId,
      'action': action
    };
    if (values !== null) {
      payload['values'] = values;
    }
    return await this.call('view-reply', payload);
  }

  async stopMemberWork(roomId: string, botId: string): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'roomId': roomId, 'botId': botId };
    return await this.call('stop-member-work', payload);
  }

  async stopChat(sessionId: string): Promise<Record<string, Object>> {
    return await this.call('stop-chat', { 'sessionId': sessionId });
  }

  async taskCancel(taskId: string): Promise<Record<string, Object>> {
    return await this.call('task-cancel', { 'taskId': taskId });
  }

  /** 旁问（Side chat）。 */
  async sideAsk(sessionId: string, text: string): Promise<Record<string, Object>> {
    return await this.call('side-ask', { 'sessionId': sessionId, 'text': text });
  }

  async sideCancel(sessionId: string, id: string): Promise<Record<string, Object>> {
    return await this.call('side-cancel', { 'sessionId': sessionId, 'id': id });
  }

  async avatar(botId: string): Promise<Record<string, Object>> {
    return await this.call('avatar', { 'botId': botId });
  }

  async usageSummary(botId: string): Promise<Record<string, Object>> {
    return await this.call('usage-summary', { 'botId': botId });
  }

  async schedules(): Promise<Record<string, Object>> {
    return await this.call('schedules', null);
  }

  async providers(): Promise<Record<string, Object>> {
    return await this.call('providers', null);
  }

  async connectors(): Promise<Record<string, Object>> {
    return await this.call('connectors', null);
  }
}

/** 拆 `{ status, json: { ok, value | error } }` 这层信封。 */
function parseBotEnvelope(raw: Object, endpoint: string): Record<string, Object> {
  const root: Record<string, Object> | undefined = asRecord(raw);
  if (root === undefined) {
    throw new BotCallError('bot/invalid', endpoint + '：返回不是对象');
  }
  const status: number = jsonNum(root, 'status', 0);
  if (status === 404) {
    throw new BotCallError('bot/not-installed', '主机没装 DS-Bot');
  }
  if (status === 503) {
    throw new BotCallError('bot/unavailable', '主机的 DS-Bot 路由不可用');
  }
  const json: Record<string, Object> | undefined = asRecord(root['json']);
  if (json === undefined) {
    throw new BotCallError('bot/invalid', endpoint + '：缺少 json');
  }
  if (asBool(json['ok']) !== true) {
    const error: Record<string, Object> | undefined = asRecord(json['error']);
    const code: string = error !== undefined ? jsonStr(error, 'code', 'bot/failed') : 'bot/failed';
    const message: string = error !== undefined ? jsonStr(error, 'message', code) : code;
    throw new BotCallError(code, message);
  }
  const value: Record<string, Object> | undefined = asRecord(json['value']);
  return value !== undefined ? value : {};
}

function parseBotCard(value: Object): BotCardRow | undefined {
  const row: Record<string, Object> | undefined = asRecord(value);
  if (row === undefined) {
    return undefined;
  }
  const card: BotCardRow = new BotCardRow();
  card.id = jsonStr(row, 'id', '');
  card.kind = jsonStr(row, 'kind', '');
  card.botId = jsonStr(row, 'botId', '');
  card.roomId = jsonStr(row, 'roomId', '');
  card.title = jsonStr(row, 'title', jsonStr(row, 'name', ''));
  card.text = jsonStr(row, 'text', '');
  card.sessionId = jsonStr(row, 'sessionId', '');
  card.time = jsonNum(row, 'time', 0);
  return card;
}

/** `state` → 队伍（机器人、群、待办卡、跑着的活）。 */
export function parseBotTeam(value: Record<string, Object>): BotTeam {
  const team: BotTeam = new BotTeam();
  team.readOnly = asBool(value['readOnly']) === true;
  team.revision = jsonNum(value, 'revision', 0);
  const bots: Object[] | undefined = asArray(value['bots']);
  if (bots !== undefined) {
    for (const item of bots) {
      const card: BotCardRow | undefined = parseBotCard(item);
      if (card !== undefined) {
        team.bots.push(card);
      }
    }
  }
  const rooms: Object[] | undefined = asArray(value['rooms']);
  if (rooms !== undefined) {
    for (const item of rooms) {
      const card: BotCardRow | undefined = parseBotCard(item);
      if (card !== undefined) {
        card.kind = 'room';
        team.rooms.push(card);
      }
    }
  }
  // 待办：提问卡 / 视图卡 / 审批，字段名按 DS-Bot state 的原样取，取不到就跳过
  const cards: Object[] | undefined = asArray(value['cards']);
  if (cards !== undefined) {
    for (const item of cards) {
      const card: BotCardRow | undefined = parseBotCard(item);
      if (card !== undefined) {
        team.cards.push(card);
      }
    }
  }
  const tasks: Object[] | undefined = asArray(value['tasks']);
  if (tasks !== undefined) {
    for (const item of tasks) {
      const row: Record<string, Object> | undefined = asRecord(item);
      if (row === undefined) {
        continue;
      }
      const task: BotTaskRow = new BotTaskRow();
      task.id = jsonStr(row, 'id', '');
      task.botId = jsonStr(row, 'botId', '');
      task.roomId = jsonStr(row, 'roomId', '');
      task.name = jsonStr(row, 'name', '');
      task.phase = jsonStr(row, 'phase', '');
      task.text = jsonStr(row, 'text', '');
      task.startedAt = jsonNum(row, 'startedAt', 0);
      team.tasks.push(task);
    }
  }
  return team;
}

/** `chat` / `room-chat` 的 items → 统一的行。 */
export function parseBotRows(value: Record<string, Object>): BotRow[] {
  const items: Object[] | undefined = asArray(value['items']);
  const out: BotRow[] = [];
  if (items === undefined) {
    return out;
  }
  for (const item of items) {
    const raw: Record<string, Object> | undefined = asRecord(item);
    if (raw === undefined) {
      continue;
    }
    const row: BotRow = new BotRow();
    row.id = jsonStr(raw, 'id', '');
    row.kind = jsonStr(raw, 'kind', '');
    row.text = jsonStr(raw, 'text', '');
    row.name = jsonStr(raw, 'name', '');
    row.color = jsonStr(raw, 'color', '');
    row.botId = jsonStr(raw, 'botId', '');
    row.event = jsonStr(raw, 'event', '');
    row.time = jsonNum(raw, 'time', 0);
    row.live = asBool(raw['live']) === true;
    const refs: Object[] | undefined = asArray(raw['imageRefs']);
    if (refs !== undefined) {
      for (const ref of refs) {
        const one: Record<string, Object> | undefined = asRecord(ref);
        if (one !== undefined) {
          row.imageRefs.push(jsonStr(one, 'attachmentId', ''));
        }
      }
    }
    row.imageCount = jsonNum(raw, 'images', row.imageRefs.length);
    out.push(row);
  }
  return out;
}
