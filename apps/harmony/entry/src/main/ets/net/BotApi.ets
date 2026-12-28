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
  /**
   * 稳定序号：主机事件 seq（翻页后也不变）；主机没给时为 0，
   * 由 AppRuntime 拼页时补成「当前列表里前一行 - 1」这样的值。
   */
  seq: number = 0;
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
  /** 附件文件名（主机 send 带 files 时，行里会有 files/attachments）。 */
  fileNames: string[] = [];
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

/** 等用户批准的一条（state.work.approvals）。 */
export class BotApprovalRow {
  id: string = '';
  sessionId: string = '';
  botId: string = '';
  roomId: string = '';
  tool: string = '';
  reason: string = '';
  at: number = 0;
}

/** 等用户回答的一条（state.questions）。 */
export class BotQuestionRow {
  id: string = '';
  sessionId: string = '';
  question: string = '';
  options: string[] = [];
}

/** 交互卡片（state.views）。 */
/** 卡片里的一个可点动作：节点 id + 类型 + 按钮文字。 */
export class BotViewAction {
  id: string = '';
  kind: string = '';
  label: string = '';
  /**
   * 这个选项所属的 options 节点是不是多选（view 树里 `multi: true`）。
   * 客户端原来没有这个字段，于是把每个选项都渲染成「点一下就提交」的按钮，
   * 多选卡片在手机上只能选一个 —— 这是用户报的卡片不正常问题。
   */
  multi: boolean = false;
}

export class BotViewRow {
  id: string = '';
  sessionId: string = '';
  title: string = '';
  text: string = '';
  options: string[] = [];
  actions: BotViewAction[] = [];
}

/** 一个连接器（state.connectors 或 connectors 端点的 items）。 */
export class BotConnectorRow {
  id: string = '';
  name: string = '';
  state: string = '';
  error: string = '';
  tools: number = 0;
}

/** Bot 请求的密钥（state.secretRequests，等到用户在卡片上填/允许/取消）。 */
export class BotSecretRow {
  id: string = '';
  botId: string = '';
  name: string = '';
  purpose: string = '';
  /** vault：存进保险库；ref：一次性引用；file：落成文件。 */
  delivery: string = 'vault';
  sessionId: string = '';
  at: number = 0;
}

export class BotTeam {
  /** 主 Bot 的 id（state.mainBotId），列表里要给它单独的蓝色标识。 */
  mainBotId: string = '';
  bots: BotCardRow[] = [];
  rooms: BotCardRow[] = [];
  cards: BotCardRow[] = [];
  tasks: BotTaskRow[] = [];
  approvals: BotApprovalRow[] = [];
  secrets: BotSecretRow[] = [];
  questions: BotQuestionRow[] = [];
  views: BotViewRow[] = [];
  readOnly: boolean = false;
  revision: number = 0;
  /**
   * 会话 → 这一轮开始的时间戳（毫秒），来自 `state.work.turns`（主机 turnsView()）。
   * Bot 私聊的 `chat` 不返回 running，只能靠它判断「这个会话正在跑」。
   */
  turns: Record<string, number> = {};
  /**
   * DS-Bot 0.4 的「正在干活」视图（state.work）：
   *  - bots：botId 列表，有 turn 在跑的 Bot
   *  - agents：agentId 列表，有 turn 在跑的 DSH Agent
   *  - rooms：roomId → 正在跑的成员数
   * 旧版 state 才有顶层 tasks；0.4 起 tasks 拆到每个 bot / 每个 room 里。
   */
  workBots: string[] = [];
  workAgents: string[] = [];
  workRooms: Record<string, number> = {};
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

  /**
   * 先把一个文件交给 DS-Bot 暂存（stage-file，主机上限 16MB），拿回 id。
   * 主机没有 fileUploads 能力时会返回 bot/refused。
   */
  async stageFile(name: string, dataBase64: string): Promise<string> {
    const value: Record<string, Object> = await this.call('stage-file', {
      'name': name,
      'data': dataBase64
    });
    return jsonStr(value, 'id', '');
  }

  /** 发一条消息（images / files 都是 stage 出来的 id）。requestId 让主机按同一逻辑消息去重。 */
  async send(sessionId: string, text: string, images: string[],
    files: string[] = [], requestId: string = ''): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'sessionId': sessionId, 'text': text };
    if (images.length > 0) {
      payload['images'] = images;
    }
    if (files.length > 0) {
      payload['files'] = files;
    }
    if (requestId.length > 0) {
      payload['requestId'] = requestId;
    }
    return await this.call('send', payload);
  }

  /**
   * 让主机自己读一张 markdown 图片（路径可以是主机上任意位置，由 DS-Bot 校验）。
   * 返回 `{ mime, bytes }`，bytes 是 base64；比 workspaceFiles 宽松，
   * 会话工作区之外的图（例如 .dsh/bot/workspace 里的）只能靠它。
   */
  async markdownImage(sessionId: string, path: string): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'sessionId': sessionId, 'path': path };
    return await this.call('markdown-image', payload);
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

  /** 收件箱：`since` 之后错过的提醒（重启后 boot 变了会 reset）。 */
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

  /**
   * 提问：sessionId + questionId + 回答。
   * 主机要的是 `{ selected: [label] }` 或 `{ custom: '文本' }`，传裸字符串会被拒（Nothing to send）。
   */
  async answerQuestion(sessionId: string, questionId: string,
    answer: Object): Promise<Record<string, Object>> {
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

  /** 停掉一个 Bot 私聊里正在跑的那一轮。主机读的是 `botId`，不是 sessionId。 */
  async stopChat(botId: string): Promise<Record<string, Object>> {
    return await this.call('stop-chat', { 'botId': botId });
  }

  async taskCancel(taskId: string): Promise<Record<string, Object>> {
    return await this.call('task-cancel', { 'taskId': taskId });
  }

  /** 旁问（Side chat）：在主对话之外问一句，不影响会话历史。 */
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

  /**
   * 分块下载 Bot 聊天里的文件：`file-download` 每次最多回 512 KiB，
   * 用 `offset` 逐块拉，`done` 为真时结束。
   */
  async fileDownload(sessionId: string, path: string, offset: number,
    version: number): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = { 'sessionId': sessionId, 'path': path };
    if (offset > 0) {
      payload['offset'] = offset;
    }
    if (version > 0) {
      payload['version'] = version;
    }
    return await this.call('file-download', payload);
  }

  /** 密钥卡片：保存用户填的值。 */
  async secretSet(requestId: string, value: string): Promise<Record<string, Object>> {
    return await this.call('secret-set', { 'requestId': requestId, 'value': value });
  }

  /** 密钥卡片：用保险库里已有的同名密钥放行。 */
  async secretAllow(requestId: string): Promise<Record<string, Object>> {
    return await this.call('secret-allow', { 'requestId': requestId });
  }

  /** 密钥卡片：取消这次请求。 */
  async secretCancel(requestId: string): Promise<Record<string, Object>> {
    return await this.call('secret-cancel', { 'requestId': requestId });
  }

  /** 记忆（某个 Bot 或群）。 */
  async memoryView(botId: string, roomId: string): Promise<Record<string, Object>> {
    const payload: Record<string, Object> = {};
    if (roomId.length > 0) {
      payload['roomId'] = roomId;
    } else {
      payload['botId'] = botId;
    }
    return await this.call('memory-view', payload);
  }

  async schedules(): Promise<Record<string, Object>> {
    return await this.call('schedules', null);
  }

  async providers(): Promise<Record<string, Object>> {
    return await this.call('providers', null);
  }

  /** 连接器动作：connect / disconnect / retry，返回最新视图。 */
  async connectorAction(id: string, action: string): Promise<Record<string, Object>> {
    const endpoint: string = action === 'disconnect' ? 'connector-disconnect'
      : (action === 'retry' ? 'connector-retry' : 'connector-connect');
    return await this.call(endpoint, { 'id': id });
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
  team.mainBotId = jsonStr(value, 'mainBotId', '');
  team.revision = jsonNum(value, 'revision', 0);
  // state.work.turns：每 2 秒随 state 回来的「哪个会话有一轮在跑」——私聊 running 的唯一来源
  const stateWork: Record<string, Object> | undefined = asRecord(value['work']);
  const turns: Record<string, Object> | undefined =
    stateWork === undefined ? undefined : asRecord(stateWork['turns']);
  if (turns !== undefined) {
    for (const key of Object.keys(turns)) {
      team.turns[key] = jsonNum(turns, key, 0);
    }
  }
  if (stateWork !== undefined) {
    const runningBots: Record<string, Object> | undefined = asRecord(stateWork['bots']);
    if (runningBots !== undefined) {
      team.workBots = Object.keys(runningBots);
    }
    const runningAgents: Record<string, Object> | undefined = asRecord(stateWork['agents']);
    if (runningAgents !== undefined) {
      team.workAgents = Object.keys(runningAgents);
    }
    const runningRooms: Record<string, Object> | undefined = asRecord(stateWork['rooms']);
    if (runningRooms !== undefined) {
      for (const key of Object.keys(runningRooms)) {
        const list: Object[] | undefined = asArray(runningRooms[key]);
        team.workRooms[key] = list !== undefined
          ? list.length : (asRecord(runningRooms[key]) !== undefined ? 1 : 0);
      }
    }
  }
  const bots: Object[] | undefined = asArray(value['bots']);
  if (bots !== undefined) {
    for (const item of bots) {
      const card: BotCardRow | undefined = parseBotCard(item);
      if (card !== undefined) {
        team.bots.push(card);
        // DS-Bot 0.4：每个 Bot 的任务挂在 bots[].tasks（协调层的 task works，含历史）
        const botRow: Record<string, Object> | undefined = asRecord(item);
        const botTasks: Object[] | undefined = botRow === undefined ? undefined : asArray(botRow['tasks']);
        if (botTasks !== undefined) {
          for (const raw of botTasks) {
            const task: BotTaskRow | undefined = parseBotTask(raw, card.id, '');
            if (task !== undefined) {
              team.tasks.push(task);
            }
          }
        }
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
        // 群聊任务板：rooms[].tasks 是 { taskId: { goal, status, botId, startedAt, ... } }（也可能是数组）
        const roomRow: Record<string, Object> | undefined = asRecord(item);
        const rawRoomTasks: Object | undefined = roomRow === undefined ? undefined : roomRow['tasks'];
        const roomTaskList: Object[] | undefined = asArray(rawRoomTasks);
        if (roomTaskList !== undefined) {
          for (const raw of roomTaskList) {
            const task: BotTaskRow | undefined = parseBotTask(raw, '', card.id);
            if (task !== undefined) {
              team.tasks.push(task);
            }
          }
        } else {
          const roomTaskMap: Record<string, Object> | undefined = asRecord(rawRoomTasks);
          if (roomTaskMap !== undefined) {
            for (const key of Object.keys(roomTaskMap)) {
              const task: BotTaskRow | undefined = parseBotTask(roomTaskMap[key], '', card.id);
              if (task !== undefined) {
                if (task.id.length === 0) {
                  task.id = key;
                }
                team.tasks.push(task);
              }
            }
          }
        }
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
  // 审批：state.work.approvals
  const work: Record<string, Object> | undefined = asRecord(value['work']);
  const approvals: Object[] | undefined = work !== undefined ? asArray(work['approvals']) : undefined;
  if (approvals !== undefined) {
    for (const item of approvals) {
      const row: Record<string, Object> | undefined = asRecord(item);
      if (row === undefined) {
        continue;
      }
      const one: BotApprovalRow = new BotApprovalRow();
      one.id = jsonStr(row, 'id', '');
      one.sessionId = jsonStr(row, 'sessionId', '');
      one.botId = jsonStr(row, 'botId', '');
      one.roomId = jsonStr(row, 'roomId', '');
      one.tool = jsonStr(row, 'tool', '');
      one.reason = jsonStr(row, 'reason', '');
      one.at = jsonNum(row, 'at', 0);
      team.approvals.push(one);
    }
  }
  // 密钥请求：state.secretRequests 是 botId → [{ id, name, purpose, delivery, status }]
  const secretRequests: Record<string, Object> | undefined = asRecord(value['secretRequests']);
  if (secretRequests !== undefined) {
    for (const key of Object.keys(secretRequests)) {
      const list: Object[] | undefined = asArray(secretRequests[key]);
      if (list === undefined) {
        continue;
      }
      for (const item of list) {
        const row: Record<string, Object> | undefined = asRecord(item);
        if (row === undefined) {
          continue;
        }
        const status: string = jsonStr(row, 'status', 'pending');
        if (status !== 'pending') {
          continue;
        }
        const one: BotSecretRow = new BotSecretRow();
        one.id = jsonStr(row, 'id', '');
        one.botId = key;
        one.name = jsonStr(row, 'name', '');
        one.purpose = jsonStr(row, 'purpose', '');
        one.delivery = jsonStr(row, 'delivery', 'vault');
        one.sessionId = jsonStr(row, 'sessionId', '');
        one.at = jsonNum(row, 'at', 0);
        team.secrets.push(one);
      }
    }
  }
  // 提问：state.questions 是 sessionId → { id, question, options }
  const questions: Record<string, Object> | undefined = asRecord(value['questions']);
  if (questions !== undefined) {
    for (const key of Object.keys(questions)) {
      const row: Record<string, Object> | undefined = asRecord(questions[key]);
      if (row === undefined) {
        continue;
      }
      const one: BotQuestionRow = new BotQuestionRow();
      one.sessionId = key;
      one.id = jsonStr(row, 'id', '');
      one.question = jsonStr(row, 'question', jsonStr(row, 'text', ''));
      const options: Object[] | undefined = asArray(row['options']);
      if (options !== undefined) {
        for (const option of options) {
          if (typeof option === 'string') {
            one.options.push(option as string);
          } else {
            const obj: Record<string, Object> | undefined = asRecord(option);
            if (obj !== undefined) {
              one.options.push(jsonStr(obj, 'label', jsonStr(obj, 'value', '')));
            }
          }
        }
      }
      team.questions.push(one);
    }
  }
  // 交互卡片：state.views 是 sessionId → { id, view }
  const views: Record<string, Object> | undefined = asRecord(value['views']);
  if (views !== undefined) {
    for (const key of Object.keys(views)) {
      const entry: Record<string, Object> | undefined = asRecord(views[key]);
      if (entry === undefined) {
        continue;
      }
      const card: Record<string, Object> | undefined = asRecord(entry['view']);
      const one: BotViewRow = new BotViewRow();
      one.sessionId = key;
      one.id = jsonStr(entry, 'id', '');
      if (card !== undefined) {
        // 标题挂在 state.views[sessionId].title 上，view 树里一般没有；两处都看
        one.title = jsonStr(entry, 'title', jsonStr(card, 'title', jsonStr(card, 'heading', '')));
        one.text = jsonStr(card, 'text', jsonStr(card, 'body', ''));
        // 主机给的是规范化 deep-view 树（stack/row/children…），交互控件是树里的
        // options / confirm / form / submit 节点，每个带 id；回填时必须用节点 id 当 action。
        collectViewActions(card, one.actions);
        if (one.title.length === 0) {
          one.title = firstViewText(card);
        }
      }
      team.views.push(one);
    }
  }
  // 旧版 state 顶层 tasks（0.4 起已拆到 bots/rooms，这里只是向后兼容）
  const tasks: Object[] | undefined = asArray(value['tasks']);
  if (tasks !== undefined) {
    for (const item of tasks) {
      const task: BotTaskRow | undefined = parseBotTask(item, '', '');
      if (task !== undefined) {
        team.tasks.push(task);
      }
    }
  }
  // 同一个任务可能同时出现在顶层和 bots[].tasks：按 id 去重
  const seenTaskIds: Set<string> = new Set<string>();
  const uniqueTasks: BotTaskRow[] = [];
  for (const task of team.tasks) {
    if (task.id.length > 0) {
      if (seenTaskIds.has(task.id)) {
        continue;
      }
      seenTaskIds.add(task.id);
    }
    uniqueTasks.push(task);
  }
  team.tasks = uniqueTasks;
  return team;
}

/** 一条 Bot / 群聊任务。DS-Bot 0.4 用 title/status/brief，旧版用 name/phase/text。 */
function parseBotTask(value: Object, botId: string, roomId: string): BotTaskRow | undefined {
  const row: Record<string, Object> | undefined = asRecord(value);
  if (row === undefined) {
    return undefined;
  }
  const task: BotTaskRow = new BotTaskRow();
  task.id = jsonStr(row, 'id', '');
  task.botId = jsonStr(row, 'botId', botId);
  task.roomId = jsonStr(row, 'roomId', roomId);
  task.name = jsonStr(row, 'title', jsonStr(row, 'goal', jsonStr(row, 'name', '')));
  task.phase = jsonStr(row, 'status', jsonStr(row, 'phase', ''));
  task.text = jsonStr(row, 'brief', jsonStr(row, 'progress',
    jsonStr(row, 'summary', jsonStr(row, 'text', ''))));
  task.startedAt = jsonNum(row, 'startedAt', 0);
  return task;
}

/** 任务状态是否已经结束（完成/取消/失败/停止）。只有没结束的才在任务胶囊里算「在跑」。 */
export function isBotTaskFinished(phase: string): boolean {
  const status: string = phase.toLowerCase();
  return status === 'completed' || status === 'complete' || status === 'done'
    || status === 'cancelled' || status === 'canceled' || status === 'failed'
    || status === 'stopped' || status === 'interrupted' || status === 'error';
}

/** `chat` / `room-chat` 的 items → 统一的行。 */
/** 从聊天行里取附件名（主机可能给 files / attachments 两种字段）。 */
function fileNamesOf(raw: Record<string, Object>): string[] {
  const out: string[] = [];
  // 单文件（群里长贴成文件）挂在 file.attachment 或 file 上
  const single: Record<string, Object> | undefined = asRecord(raw['file']);
  if (single !== undefined) {
    const attachment: Record<string, Object> | undefined = asRecord(single['attachment']);
    const name: string = attachment !== undefined
      ? jsonStr(attachment, 'name', '') : jsonStr(single, 'name', '');
    if (name.length > 0) {
      out.push(name);
    }
  }
  let list: Object[] | undefined = asArray(raw['files']);
  if (list === undefined) {
    list = asArray(raw['attachments']);
  }
  if (list === undefined) {
    list = asArray(raw['presented']);
  }
  if (list !== undefined) {
    for (const item of list) {
      const one: Record<string, Object> | undefined = asRecord(item);
      if (one !== undefined) {
        const name: string = jsonStr(one, 'name', jsonStr(one, 'fileName', ''));
        if (name.length > 0) {
          out.push(name);
        }
      } else if (typeof item === 'string') {
        out.push(item as string);
      }
    }
  }
  return out;
}

export function parseBotRows(value: Record<string, Object>): BotRow[] {
  const items: Object[] | undefined = asArray(value['items']);
  const out: BotRow[] = [];
  if (items === undefined) {
    return out;
  }
  for (let index = 0; index < items.length; index++) {
    const raw: Record<string, Object> | undefined = asRecord(items[index]);
    if (raw === undefined) {
      continue;
    }
    const row: BotRow = new BotRow();
    // 稳定序号：只认主机给的 seq（翻页也一致）。
    // 主机没给就先留 0，由 AppRuntime 在拼页时按「前面还有几行」补——
    // 在这里用本页下标的话，翻页时新旧两页的行会拿到同一批 seq，key 撞车丢行。
    const hostSeq: number = jsonNum(raw, 'seq', 0);
    row.seq = hostSeq > 0 ? hostSeq : 0;
    row.id = jsonStr(raw, 'id', '');
    // 群聊的行 id 就是事件 seq 的字符串形式（主机 room-chat 的约定），
    // 没带 seq 字段时拿它兜底，翻页合并才有顺序可比。
    if (row.seq <= 0 && row.id.length > 0 && row.id.length <= 12 && isDigits(row.id)) {
      row.seq = Number(row.id);
    }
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
    row.fileNames = fileNamesOf(raw);
    out.push(row);
  }
  return out;
}

/** 纯数字字符串？给「id 就是 seq」的群聊行兜底用。 */
function isDigits(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

/**
 * 消息行的稳定键：ForEach 的 key 和去重都用它。
 * 必须以解析层的 seq 打头 —— 主机给的行 id 常常是空串，同一秒里两条正文相同的
 * 消息只剩时间能区分，按下标算 key 翻页就会撞车丢行。
 */
export function botRowKey(row: BotRow): string {
  return row.seq + '|' + row.id + '|' + row.time;
}

/** `notices` → 提醒列表（新→旧看调用方）。 */
export function parseBotNotices(value: Record<string, Object>): BotNotice[] {
  const list: Object[] | undefined = asArray(value['notices']);
  const out: BotNotice[] = [];
  if (list === undefined) {
    return out;
  }
  for (const item of list) {
    const raw: Record<string, Object> | undefined = asRecord(item);
    if (raw === undefined) {
      continue;
    }
    const one: BotNotice = new BotNotice();
    one.seq = jsonNum(raw, 'seq', 0);
    one.kind = jsonStr(raw, 'kind', '');
    one.botId = jsonStr(raw, 'botId', '');
    one.name = jsonStr(raw, 'name', '');
    one.roomId = jsonStr(raw, 'roomId', '');
    one.title = jsonStr(raw, 'title', '');
    one.sessionId = jsonStr(raw, 'sessionId', '');
    one.text = jsonStr(raw, 'text', '');
    one.time = jsonNum(raw, 'time', 0);
    out.push(one);
  }
  return out;
}

/** 卡片里可点的控件类型（deep-view 的交互节点）。 */
const VIEW_INTERACTIVE: string[] = ['options', 'confirm', 'form', 'submit'];

/** 在规范化 view 树里找交互节点，摊平成按钮列表（节点 id 就是回填要用的 action）。 */
export function collectViewActions(node: Object, out: BotViewAction[]): void {
  if (Array.isArray(node)) {
    for (const item of node as Object[]) {
      collectViewActions(item, out);
    }
    return;
  }
  const rec: Record<string, Object> | undefined = asRecord(node);
  if (rec === undefined) {
    return;
  }
  const type: string = jsonStr(rec, 'type', '');
  const id: string = jsonStr(rec, 'id', '');
  if (id.length > 0 && type === 'options') {
    const multi: boolean = asBool(rec['multi']) === true;
    const options: Object[] | undefined = asArray(rec['options']);
    if (options !== undefined) {
      for (const option of options) {
        const obj: Record<string, Object> | undefined = asRecord(option);
        let label: string = '';
        if (obj !== undefined) {
          label = jsonStr(obj, 'label', jsonStr(obj, 'value', ''));
        } else if (typeof option === 'string') {
          label = option as string;
        }
        if (label.length > 0) {
          const action: BotViewAction = new BotViewAction();
          action.id = id;
          action.kind = 'options';
          action.label = label;
          action.multi = multi;
          out.push(action);
        }
      }
    }
  } else if (id.length > 0 && type === 'submit') {
    const action: BotViewAction = new BotViewAction();
    action.id = id;
    action.kind = 'submit';
    action.label = jsonStr(rec, 'label', '确定');
    out.push(action);
  } else if (id.length > 0 && type === 'confirm') {
    const yes: BotViewAction = new BotViewAction();
    yes.id = id;
    yes.kind = 'confirm';
    yes.label = jsonStr(rec, 'confirmLabel', '确认');
    out.push(yes);
    const no: BotViewAction = new BotViewAction();
    no.id = id;
    no.kind = 'cancel';
    no.label = jsonStr(rec, 'cancelLabel', '取消');
    out.push(no);
  }
  if (VIEW_INTERACTIVE.indexOf(type) >= 0) {
    return;
  }
  for (const key of Object.keys(rec)) {
    const child: Object = rec[key];
    if (Array.isArray(child) || asRecord(child) !== undefined) {
      collectViewActions(child, out);
    }
  }
}

/** 卡片没有 title 时，拿树里第一段文字当标题。 */
export function firstViewText(node: Object): string {
  if (Array.isArray(node)) {
    for (const item of node as Object[]) {
      const found: string = firstViewText(item);
      if (found.length > 0) {
        return found;
      }
    }
    return '';
  }
  const rec: Record<string, Object> | undefined = asRecord(node);
  if (rec === undefined) {
    return '';
  }
  const type: string = jsonStr(rec, 'type', '');
  if (type === 'text') {
    const text: string = jsonStr(rec, 'text', jsonStr(rec, 'value', ''));
    if (text.length > 0) {
      return text;
    }
  }
  for (const key of Object.keys(rec)) {
    const child: Object = rec[key];
    if (Array.isArray(child) || asRecord(child) !== undefined) {
      const found: string = firstViewText(child);
      if (found.length > 0) {
        return found;
      }
    }
  }
  return '';
}

/** `connectors` 视图 → 行（数组或 map 两种形态都认）。 */
export function parseBotConnectors(value: Record<string, Object>): BotConnectorRow[] {
  const out: BotConnectorRow[] = [];
  const list: Object[] | undefined = asArray(value['connectors']);
  if (list !== undefined) {
    for (const item of list) {
      const row: Record<string, Object> | undefined = asRecord(item);
      if (row === undefined) {
        continue;
      }
      const one: BotConnectorRow = new BotConnectorRow();
      one.id = jsonStr(row, 'id', '');
      one.name = jsonStr(row, 'name', one.id);
      one.state = jsonStr(row, 'state', '');
      one.error = jsonStr(row, 'error', '');
      one.tools = jsonNum(row, 'tools', 0);
      out.push(one);
    }
    return out;
  }
  const map: Record<string, Object> | undefined = asRecord(value['connectors']);
  if (map !== undefined) {
    for (const key of Object.keys(map)) {
      const row: Record<string, Object> | undefined = asRecord(map[key]);
      const one: BotConnectorRow = new BotConnectorRow();
      one.id = key;
      one.name = row !== undefined ? jsonStr(row, 'name', key) : key;
      one.state = row !== undefined ? jsonStr(row, 'state', '') : '';
      one.error = row !== undefined ? jsonStr(row, 'error', '') : '';
      one.tools = row !== undefined ? jsonNum(row, 'tools', 0) : 0;
      out.push(one);
    }
  }
  return out;
}
