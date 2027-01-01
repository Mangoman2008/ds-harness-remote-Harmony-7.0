import { ImageLoad } from '../util/ImageLoad';
import { RemoteClientCore } from './RemoteClientCore';
import { logInfo, logWarn, logError } from '../util/Log';
import { RemoteGateway, RemoteGatewayError, RemoteGatewayStream, StreamHandler, toGatewayError } from './RemoteGateway';
import { jsonStr, jsonNum, asArray, asBool, asRecord } from '../protocol/Types';
import { util } from '@kit.ArkTS';
import { randomId } from '../crypto/Bytes';
import { HostPluginBundle, readPluginInventory } from './PluginInventory';
import { parsePluginSettings } from './PluginSettings';
import { NetTrace } from '../util/NetTrace';
import { LinkLog } from '../services/LinkLog';
import { t } from '../services/I18n';
import { parseQueuedPrompts, QueuedPrompt } from '../util/QueuedPrompts';

/** 工作区 Git 改动的一项（`workspace.git.status`）。 */
export class WorkspaceGitFile {
  path: string = '';
  /** A/M/D/R/U 这类单字母状态。 */
  status: string = '';
  additions: number = 0;
  deletions: number = 0;
  binary: boolean = false;
}

/** 工作区 Git 状态汇总。 */
export class WorkspaceGitStatus {
  isGitRepo: boolean = false;
  branch: string = '';
  headShortSha: string = '';
  totalFiles: number = 0;
  totalAdditions: number = 0;
  totalDeletions: number = 0;
  truncated: boolean = false;
  files: WorkspaceGitFile[] = [];
}

/** 单个文件的 diff 结果。 */
export class WorkspaceGitDiff {
  diff: string = '';
  isBinary: boolean = false;
  additions: number = 0;
  deletions: number = 0;
  truncated: boolean = false;
}

/** 目录项（`host/listDirectory`）。 */
export class DirectoryEntry {
  name: string = '';
  path: string = '';
  isDirectory: boolean = false;
  size: number = 0;
}

/**
 * 会话的智能体团队投影（`agentTeam`）。
 *
 * Host 注册了团队子系统才会有这个投影；有投影就认为支持 `agentTeams/setEnabled`。
 * 开关状态取投影里的 `enabled`（上游 0.6.9 的 UI 也是这个字段；Host 不推时按关闭处理）。
 */
export class HostAgentTeamState {
  /** Host 是否支持切换（存在 agentTeam 投影）。 */
  supported: boolean = false;
  /** 投影里是否带了布尔 enabled（Host 不推时只能保留客户端上一次的值）。 */
  hasEnabled: boolean = false;
  enabled: boolean = false;
  /** 团队名册条数（没有团队时为 0）。 */
  members: number = 0;
  /** 任务板条数。 */
  tasks: number = 0;
}

/** 主机上的一个技能（`skills/list` item）。 */
export class HostSkill {
  name: string = '';
  description: string = '';
  path: string = '';
}

/** 一个 Host 工作区（`workspace/list` item）。 */
/** workspaceFiles/list 的结果：最多 500 项，超过时 truncated 为真。 */
export class DirectoryListing {
  entries: DirectoryEntry[] = [];
  truncated: boolean = false;
  /** 主机返回的绝对路径（directoryPicker/list 才有，workspaceFiles/list 可能是相对的）。 */
  path: string = '';
  /** 主机是否允许在这个目录下新建子目录（`directoryPicker/createDirectory`）。 */
  canCreateDirectory: boolean = false;
}

export class HarnessWorkspace {
  workspaceId: string = '';
  path: string = '';
  title: string = '';
  sessionIds: string[] = [];
  updatedAt: number = 0;
}

/** 一条自动化定时任务（`schedule/list` 的行，字段按 Host 版本宽容解析）。 */
export class HarnessSchedule {
  id: string = '';
  title: string = '';
  prompt: string = '';
  /** after | at | every | daily | weekly | cron（Host 给什么就是什么）。 */
  kind: string = '';
  /** 下次/预定触发时间（毫秒；0 表示未知）。 */
  scheduledAt: number = 0;
  /** 上次投递时间（毫秒；0 表示没有）。 */
  lastDeliveredAt: number = 0;
  timeZone: string = '';
  expression: string = '';
  /** true = 已结束/停用；Host 用不同字段表达，这里归一。 */
  inactive: boolean = false;
  /** 该任务绑定的会话。 */
  sessionId: string = '';
  /** 原始行，排障时打日志用。 */
  rawKeys: string = '';
}

/** 一条投递记录（`schedule/history`）。 */
export class HarnessScheduleDelivery {
  id: string = '';
  deliveredAt: number = 0;
  status: string = '';
  detail: string = '';
}

/** `workspace/follow` baseline 里的工作区列表 + 归档/置顶会话集合。 */
export class HarnessWorkspaceSnapshot {
  items: HarnessWorkspace[] = [];
  archivedSessionIds: string[] = [];
  pinnedSessionIds: string[] = [];
}

/** One remote Harness session row (`session/list` item). */
export class HarnessRemoteSession {
  sessionId: string = '';
  updatedAt: number = 0;
  running: boolean = false;
  /** 正在排队、等本轮结束后才发出去的消息（Host `inbox.next-turn` 投影）。 */
  queued: QueuedPrompt[] = [];
  /** 这次列表行是否带回了可信的 inbox.next-turn 快照；没有就不能据此清本地排队标记。 */
  hasQueueSnapshot: boolean = false;
  blank: boolean = false;
  title: string = '';
  cwd: string = '';
  turns: number = 0;
  /** Projected context pressure in percent of the context window; 0 when unknown. */
  contextPercent: number = 0;
  /**
   * 'subagent' 表示这是某个父会话派生的子会话：打开它必须用「durable parent address」，
   * 直接拿 sessionId 调 session/follow 会被主机拒绝（session/agent-busy）。
   */
  origin: string = '';
  parentSessionId: string = '';
}

/** One aggregated frame delivered to the UI reducer. */
export class HarnessClientFrame {
  rpcId: string = '';
  payload: Record<string, Object> = {};
}

/** One native Harness session event. */
/** prompt 里的一段图片：data 是标准 base64 的原始字节。 */
export class PromptFilePart {
  receiptId: string = '';
  name: string = '';
  /** 原始字节数（只用于界面显示大小，不进协议）。 */
  bytes: number = 0;
}

export class PromptImagePart {
  mediaType: string = 'image/jpeg';
  base64: string = '';
  name: string = '';
}

export class HarnessSessionEvent {
  type: string = '';
  seq: number = 0;
  time: number = 0;
  data: Record<string, Object> = {};
}

export class HarnessHistoryEntry {
  event: HarnessSessionEvent = new HarnessSessionEvent();
}

export class HistoryPage {
  entries: HarnessHistoryEntry[] = [];
  hasMore: boolean = false;
  throughSeq: number = -1;
}

class PendingRemoteEvent {
  event: string = '';
  eventId: string = '';
  sessionId: string = '';
  /** 当初推给界面的那一帧，原样留着才能在会话(重)开时补发。 */
  rpcId: string = '';
  payload: Record<string, Object> = {};
}

class AssistantStreamState {
  attemptId: string = '';
  startedAfterSeq: number = 0;
  turn: number = 0;
  step: number = 0;
  nextIndex: number = 0;
}

/**
 * Remote Harness business client (subset of HarnessAlphaClient): session list,
 * create, prompt, cancel, history paging and the live `session/follow` stream.
 * Aggregated frames flow to `onFrame` for UI reduction.
 */
/** 主机 workspaceFiles/readBytes 的单次读取上限（2 MiB）。 */
const MAX_READ_BYTES: number = 2097152;
/**
 * 预览分块大小。
 * 远端单帧有体积上限，2 MiB 块 base64 后约 2.7 MB 容易顶到上限（表现为读不回来），
 * 先降到 256 KiB；稳了可以再试 512 KiB。调这里就够了。
 */
export const PREVIEW_CHUNK_BYTES: number = 256 * 1024;

export class HarnessAlphaClient {
  private core: RemoteClientCore;
  private gateway: RemoteGateway;
  private onFrame: (frame: HarnessClientFrame) => void;
  private hostSessionFormat: number;
  private sessionsCache: Map<string, HarnessRemoteSession> = new Map();
  private followCursors: Map<string, number> = new Map();
  private pendingEvents: Map<string, PendingRemoteEvent> = new Map();
  private eventsStream: RemoteGatewayStream | undefined = undefined;
  private followStream: RemoteGatewayStream | undefined = undefined;
  private assistantState: AssistantStreamState | undefined = undefined;
  private followGeneration: number = 0;
  private eventClientId: string = '';
  /**
   * 中继链路把 follow 的打开/首帧预算放宽：中继实测只有 15–20 KB/s，
   * 30 条消息的首帧快照动辄几百 KB，按局域网口径的 12s/20s 必超时。
   */
  private slowLink: boolean = false;

  constructor(core: RemoteClientCore, hostSessionFormat: number,
    onFrame: (frame: HarnessClientFrame) => void) {
    this.core = core;
    this.gateway = new RemoteGateway(core);
    this.onFrame = onFrame;
    this.hostSessionFormat = hostSessionFormat;
  }

  /** Open the `$events` stream (approval/question waterfalls). */
  async start(): Promise<void> {
    if (this.eventsStream !== undefined) {
      return;
    }
    const handler: StreamHandler = new StreamHandler();
    handler.onFrame = (value: Object) => {
      this.routeEventFrame(value);
    };
    handler.onClosed = (error: RemoteGatewayError | undefined) => {
      this.eventsStream = undefined;
      if (error !== undefined) {
        this.emitStreamFailure(error);
      }
    };
    const args: Record<string, Object> = {};
    const payload: Record<string, Object> = { 'args': args };
    this.eventsStream = await this.gateway.open('$events', payload, handler);
  }

  async close(notifyRemote: boolean): Promise<void> {
    this.followGeneration += 1;
    const follow: RemoteGatewayStream | undefined = this.followStream;
    this.followStream = undefined;
    this.assistantState = undefined;
    const events: RemoteGatewayStream | undefined = this.eventsStream;
    this.eventsStream = undefined;
    if (follow !== undefined) {
      follow.close(notifyRemote);
    }
    if (events !== undefined) {
      events.close(notifyRemote);
    }
    this.pendingEvents.clear();
    this.eventClientId = '';
  }

  async sessionList(timeoutMs?: number): Promise<HarnessRemoteSession[]> {
    const request: Record<string, Object> = {};
    const args: Record<string, Object> = { '_request': request };
    const value: Object = await this.callValue('session/list', args, timeoutMs);
    const root: Record<string, Object> | undefined = asRecord(value);
    const items: Object[] | undefined = root !== undefined ? asArray(root['items']) : undefined;
    const sessions: HarnessRemoteSession[] = [];
    if (items !== undefined) {
      for (const item of items) {
        const session: HarnessRemoteSession | undefined = normalizeSession(item);
        if (session !== undefined) {
          sessions.push(session);
          this.sessionsCache.set(session.sessionId, session);
        }
      }
    }
    logInfo('session/list -> ' + sessions.length + ' item(s)');
    // 安全：会话标题通常来自用户第一句 prompt，按 protocol §25 不变量 12 不得进日志
    for (const s0 of sessions) { logInfo('  session ' + s0.sessionId + ' blank=' + s0.blank); }
    return sessions;
  }

  /**
   * 新建会话。workspaceId 与 cwd 互斥（Host 侧会拒绝同时传）；
   * 指定 workspaceId 时由 Host 决定路径。
   */
  async sessionCreate(cwd: string, workspaceId: string = ''): Promise<string> {
    const trimmedWorkspaceId: string = workspaceId.trim();
    const trimmedCwd: string = cwd.trim();
    // 借上游 0.6.10 的校验：两个都空时直接报错，别把空 cwd 发给主机
    // （主机可能因此建出一个没有工作区的怪会话）
    if (trimmedWorkspaceId.length === 0 && trimmedCwd.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE',
        'A workspaceId or explicit workspace cwd is required to create a session.');
    }
    const request: Record<string, Object> = {};
    if (trimmedWorkspaceId.length > 0) {
      request['workspaceId'] = trimmedWorkspaceId;
    } else {
      request['cwd'] = cwd;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/create', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const sessionId: string = root !== undefined ? jsonStr(root, 'sessionId', '') : '';
    logInfo('session/create -> ' + sessionId);
    if (sessionId.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE', 'The Host returned an invalid session creation result.');
    }
    return sessionId;
  }

  /**
   * Send one prompt.
   * mode='queue' 排在本轮之后，mode='steer' 立刻插话打断当前轮的下一步行动。
   */
  async sessionPrompt(sessionId: string, text: string, requestId: string,
    mode: string = 'queue', images: PromptImagePart[] = [],
    files: PromptFilePart[] = []): Promise<void> {
    // 顺序照 DSH：文件 → 图片 → 文字；空文字时只发附件（协议要求 content 至少一项）
    const content: Object[] = [];
    for (const file of files) {
      const part: Record<string, Object> = {
        'type': 'file',
        'receiptId': file.receiptId
      };
      content.push(part);
    }
    for (const image of images) {
      const part: Record<string, Object> = {
        'type': 'image',
        'mediaType': image.mediaType,
        'data': image.base64
      };
      if (image.name.length > 0) {
        part['name'] = image.name;
      }
      content.push(part);
    }
    if (text.length > 0) {
      const block: Record<string, Object> = { 'type': 'text', 'text': text };
      content.push(block);
    }
    const request: Record<string, Object> = {
      'requestId': requestId,
      'sessionId': sessionId,
      'mode': mode,
      'content': content
    };
    const args: Record<string, Object> = { 'request': request };
    logInfo('session/prompt -> ' + sessionId + ' len=' + text.length + ' images=' + images.length
      + ' files=' + files.length + ' mode=' + mode + ' req=' + requestId);
    try {
      await this.callValue('session/prompt', args);
      logInfo('session/prompt ok -> ' + sessionId);
    } catch (error) {
      // ArkTS 不允许 throw 任意类型（arkts-limited-throw），统一归一成 RemoteGatewayError
      if (error instanceof RemoteGatewayError) {
        logError('session/prompt failed');
        throw error;
      }
      const detail: string = error instanceof Error ? error.message : String(error);
      logError('session/prompt failed');
      throw new RemoteGatewayError('PROMPT_FAILED', detail);
    }
  }

  /**
   * 读历史图片字节：`session/attachment` 只允许读该会话日志引用过的附件，
   * 返回标准 base64（主机会校验归属，不是通用文件读取）。
   */
  async sessionAttachment(sessionId: string, attachmentId: string,
    reference?: Record<string, Object>): Promise<string> {
    const request: Record<string, Object> = {
      'sessionId': sessionId,
      'attachmentId': attachmentId
    };
    // 0.2.2+ 的 Host 认完整 `ImageAttachmentRef`（少了 mediaType 等字段会回填失败），
    // 老 Host 只认 `attachmentId`：两个都带上，两边都能过；回执不完整时也不当失败。
    if (reference !== undefined) {
      request['attachment'] = reference;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/attachment', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    if (root === undefined) {
      throw new RemoteGatewayError('INVALID_MESSAGE', 'The Host returned an invalid attachment result.');
    }
    const data: string = jsonStr(root, 'data', '');
    if (data.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE',
        'The Host returned an empty attachment.');
    }
    return data;
  }

  async sessionCancel(sessionId: string): Promise<void> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('session/cancel', args);
  }

  /** 列目录；兼容 entries/items 与 isDirectory/type 两种字段形状。 */
  /**
   * 找排队项的 MessageId：`session/state` 不在 Remote 插件的白名单里（会回
   * 「endpoint is not allowed」），改用允许的 `session/projections` 读 inbox 投影，
   * 里面 next-turn / next-step 的每条消息都带 id 与 source.rpcId。
   */
  async findQueuedItemId(sessionId: string, requestId: string): Promise<string> {
    if (requestId.length === 0) {
      return '';
    }
    const raw: Record<string, Object> = await this.sessionProjections(sessionId);
    const values: Record<string, Object> | undefined = asRecord(raw['values']) ?? raw;
    const inbox: Record<string, Object> | undefined = asRecord(values['inbox']);
    if (inbox === undefined) {
      return '';
    }
    for (const key of ['next-turn', 'next-step']) {
      const list: Object[] | undefined = asArray(inbox[key]);
      for (const item of list ?? []) {
        const message: Record<string, Object> | undefined = asRecord(item);
        if (message === undefined) {
          continue;
        }
        const source: Record<string, Object> | undefined = asRecord(message['source']);
        const rpcId: string = source === undefined ? '' : jsonStr(source, 'rpcId', '');
        if (rpcId === requestId) {
          return jsonStr(message, 'id', '');
        }
      }
    }
    return '';
  }

  /**
   * 改组队项：edit / remove / steer（steer = 插队进当前回合）。
   * 网关的 descriptor 要求参数包在 `request` 里（和 session/projections 同款），
   * 直接平铺 sessionId/itemId/action 会被判成 args 字段不匹配。
   */
  async updateQueue(sessionId: string, itemId: string, kind: string): Promise<void> {
    const action: Record<string, Object> = { 'kind': kind };
    const request: Record<string, Object> = {
      'sessionId': sessionId,
      'itemId': itemId,
      'action': action
    };
    await this.callValue('session/updateQueue', { 'request': request });
  }

  /** 主机是否声明了 workspace.git.read.v1（0.6.8+ 才有 Git 审查）。 */
  private supportsWorkspaceGit: boolean = false;

  /** 连接方式变化时由运行时告知：中继=true，直连/TURN=false。 */
  setSlowLink(slow: boolean): void {
    this.slowLink = slow;
  }

  setHostCapabilities(capabilities: string[]): void {
    this.supportsWorkspaceGit = capabilities.includes('workspace.git.read.v1');
  }

  gitReviewSupported(): boolean {
    return this.supportsWorkspaceGit;
  }

  /**
   * 读会话的智能体团队投影（`agentTeam`），探测 Host 是否支持协作开关。
   *
   * Host 注册了 Team 子系统才会发布 `agentTeam` 投影；没有投影（例如本机 dsh
   * 0.2.2-rc.1 的 web profile 没装 agent-team）就按「主机不支持」处理，不伪造开关。
   * 投影读取失败会照常抛给调用方，由界面决定怎么提示。
   */
  async agentTeamState(sessionId: string): Promise<HostAgentTeamState> {
    if (sessionId.length === 0) {
      return new HostAgentTeamState();
    }
    const raw: Record<string, Object> = await this.sessionProjections(sessionId);
    return parseAgentTeamState(raw);
  }

  /**
   * 开关智能体团队协作。参数与上游 client-core 一致：
   * `agentTeams/setEnabled` + `{ agentId, enabled }`（agentId 就是会话 id）。
   */
  async setAgentTeamEnabled(sessionId: string, enabled: boolean): Promise<void> {
    if (sessionId.trim().length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE', 'Invalid agent team toggle parameters.');
    }
    await this.callValue('agentTeams/setEnabled', { 'agentId': sessionId, 'enabled': enabled });
    logInfo('agentTeams/setEnabled ok -> ' + (enabled ? 'on' : 'off'));
  }

  /** 工作区改动清单（相对会话工作区根）。 */
  async workspaceGitStatus(sessionId: string, scope: string = 'all'): Promise<WorkspaceGitStatus> {
    if (!this.supportsWorkspaceGit) {
      throw new RemoteGatewayError('FEATURE_NOT_SUPPORTED', '主机不支持 Git 审查（需要 Host 插件 0.6.8+）');
    }
    const args: Record<string, Object> = { 'sessionId': sessionId, 'scope': scope };
    const root: Record<string, Object> | undefined = asRecord(await this.core.rpc('workspace.git.status', args));
    if (root === undefined) {
      throw new RemoteGatewayError('INVALID_MESSAGE', '主机返回的 Git 状态不合法');
    }
    const result: WorkspaceGitStatus = new WorkspaceGitStatus();
    result.isGitRepo = root['isGitRepo'] === true;
    result.branch = jsonStr(root, 'branch', '');
    result.headShortSha = jsonStr(root, 'headShortSha', '');
    result.totalFiles = jsonNum(root, 'totalFiles', 0);
    result.totalAdditions = jsonNum(root, 'totalAdditions', 0);
    result.totalDeletions = jsonNum(root, 'totalDeletions', 0);
    result.truncated = root['truncated'] === true;
    for (const item of asArray(root['files']) ?? []) {
      const record: Record<string, Object> | undefined = asRecord(item);
      if (record === undefined) {
        continue;
      }
      const file: WorkspaceGitFile = new WorkspaceGitFile();
      file.path = jsonStr(record, 'path', '');
      file.status = jsonStr(record, 'status', '');
      file.additions = jsonNum(record, 'additions', 0);
      file.deletions = jsonNum(record, 'deletions', 0);
      file.binary = record['binary'] === true;
      if (file.path.length > 0) {
        result.files.push(file);
      }
    }
    return result;
  }

  /** 单个文件的 unified diff。 */
  async workspaceGitDiff(sessionId: string, path: string): Promise<WorkspaceGitDiff> {
    if (!this.supportsWorkspaceGit) {
      throw new RemoteGatewayError('FEATURE_NOT_SUPPORTED', '主机不支持 Git 审查（需要 Host 插件 0.6.8+）');
    }
    const args: Record<string, Object> = { 'sessionId': sessionId, 'path': path };
    const root: Record<string, Object> | undefined = asRecord(await this.core.rpc('workspace.git.diff', args));
    if (root === undefined) {
      throw new RemoteGatewayError('INVALID_MESSAGE', '主机返回的 diff 不合法');
    }
    const result: WorkspaceGitDiff = new WorkspaceGitDiff();
    result.diff = jsonStr(root, 'diff', '');
    result.isBinary = root['isBinary'] === true;
    result.additions = jsonNum(root, 'additions', 0);
    result.deletions = jsonNum(root, 'deletions', 0);
    result.truncated = root['truncated'] === true;
    return result;
  }

  /** 主机插件清单（bundles + plugins + settings 合成）。 */
  async pluginInventory(): Promise<HostPluginBundle[]> {
    const bundles: Object = await this.callValue('pluginManager/listBundles', {});
    const plugins: Object = await this.callValue('pluginManager/listPlugins', {});
    const settings: Object = await this.callValue('settings/describe', {})
      .catch((): Object => new Object());
    return readPluginInventory(bundles, plugins, parsePluginSettings(settings));
  }

  /** 保存某命名空间下的插件设置（按 revision 做冲突检测）。 */
  async saveHostPluginSettings(namespace: string, revision: number, operations: Object[]): Promise<void> {
    const args: Record<string, Object> = {
      'ns': namespace,
      'expectedRevision': revision,
      'ops': operations
    };
    await this.callValue('settings/mutate', args);
  }

  /** 启停一个插件或插件包；返回宿主给出的一条说明。 */
  async setHostPluginEnabled(target: string, enabled: boolean, bundle: boolean): Promise<string> {
    const args: Record<string, Object> = bundle ? { 'name': target, 'enabled': enabled }
      : { 'id': target, 'enabled': enabled };
    const value: Record<string, Object> | undefined = asRecord(await this.callValue(bundle
      ? 'pluginManager/setBundleEnabled' : 'pluginManager/setPluginEnabled', args));
    if (value === undefined || typeof value['application'] !== 'string') {
      throw new Error('INVALID_MESSAGE');
    }
    return value['application'] as string;
  }

  /**
   * 列工作区目录（含文件）。主机 workspaceFiles/list：
   *   {path} → { path, entries:[{name,type:'directory'|'file'|'other',size?}], truncated }
   * sessionId 决定作用域根（不传就是当前会话的工作区）。
   */
  async listWorkspaceFiles(path: string, sessionId: string): Promise<DirectoryListing> {
    const args: Record<string, Object> = { 'path': path.length > 0 ? path : '.' };
    if (sessionId.length > 0) {
      args['workspaceFileScopeId'] = sessionId;
    }
    const value: Object = await this.callValue('workspaceFiles/list', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const listing: DirectoryListing = new DirectoryListing();
    if (root === undefined) {
      return listing;
    }
    listing.truncated = asBool(root['truncated']) === true;
    listing.path = jsonStr(root, 'path', '');
    const items: Object[] | undefined = asArray(root['entries']);
    if (items !== undefined) {
      for (const item of items) {
        const record: Record<string, Object> | undefined = asRecord(item);
        if (record === undefined) {
          continue;
        }
        const name: string = jsonStr(record, 'name', '');
        if (name.length === 0) {
          continue;
        }
        const entry: DirectoryEntry = new DirectoryEntry();
        entry.name = name;
        entry.isDirectory = jsonStr(record, 'type', '') === 'directory';
        entry.size = jsonNum(record, 'size', 0);
        const base: string = path.length > 0 && path !== '.' ? (path.endsWith('/') ? path : path + '/') : '';
        entry.path = base + name;
        listing.entries.push(entry);
      }
    }
    logInfo('listWorkspaceFiles ' + path + ' -> ' + listing.entries.length + ' item(s)'
      + (listing.truncated ? ' (truncated)' : ''));
    return listing;
  }

  /**
   * 列主机上的技能：`skills/list` → { skills: [{ name, description, path }] }。
   * 注意：主机默认实现返回空数组，需要跑 scripts/patch-remote-skills-list.mjs 才有内容。
   */
  async skillsList(): Promise<HostSkill[]> {
    const out: HostSkill[] = [];
    const value: Object = await this.callValue('skills/list', {});
    const root: Record<string, Object> | undefined = asRecord(value);
    if (root === undefined) {
      return out;
    }
    const items: Object[] | undefined = asArray(root['skills']);
    if (items === undefined) {
      return out;
    }
    for (const item of items) {
      const record: Record<string, Object> | undefined = asRecord(item);
      if (record === undefined) {
        continue;
      }
      const name: string = jsonStr(record, 'name', '');
      if (name.length === 0) {
        continue;
      }
      const skill: HostSkill = new HostSkill();
      skill.name = name;
      skill.description = jsonStr(record, 'description', '');
      skill.path = jsonStr(record, 'path', '');
      out.push(skill);
    }
    logInfo('skillsList -> ' + out.length + ' skill(s)');
    return out;
  }

  /**
   * 列主机上的目录（`directoryPicker/list`）：entries + 绝对路径 + 能否建子目录。
   * 协议 0.6.9 起 Host 会带 `canCreateDirectory`，老 Host 没有这个字段就按 false 处理。
   */
  async listDirectory(path: string): Promise<DirectoryListing> {
    // 主机侧对应的是 directoryPicker/list，参数是裸 path（不是 {request:{path}}）
    const args: Record<string, Object> = { 'path': path };
    const value: Object = await this.callValue('directoryPicker/list', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    let items: Object[] | undefined = root !== undefined ? asArray(root['entries']) : undefined;
    if (items === undefined && root !== undefined) {
      items = asArray(root['items']);
    }
    const listing: DirectoryListing = new DirectoryListing();
    if (root !== undefined) {
      listing.path = jsonStr(root, 'path', '');
      listing.canCreateDirectory = asBool(root['canCreateDirectory']) === true;
    }
    if (items !== undefined) {
      for (const item of items) {
        const record: Record<string, Object> | undefined = asRecord(item);
        if (record === undefined) {
          continue;
        }
        const entry: DirectoryEntry = new DirectoryEntry();
        entry.name = jsonStr(record, 'name', '');
        entry.path = jsonStr(record, 'path', '');
        const isDir: Object | undefined = record['isDirectory'];
        if (typeof isDir === 'boolean') {
          entry.isDirectory = isDir as boolean;
        } else {
          entry.isDirectory = jsonStr(record, 'type', '') === 'directory';
        }
        const size: Object | undefined = record['size'];
        entry.size = typeof size === 'number' ? size as number : 0;
        if (entry.name.length > 0) {
          listing.entries.push(entry);
        }
      }
    }
    logInfo('listDirectory -> ' + listing.entries.length + ' item(s), canCreate='
      + (listing.canCreateDirectory ? 'yes' : 'no'));
    return listing;
  }

  /**
   * 在已有的绝对父目录下新建一个子目录（`directoryPicker/createDirectory`，0.6.9+）。
   * 返回新建目录的绝对路径；Host 不支持时网关会拒绝，由调用方按「主机不支持」提示。
   */
  async createDirectory(path: string, name: string): Promise<string> {
    const args: Record<string, Object> = { 'path': path, 'name': name };
    const value: Object = await this.callValue('directoryPicker/createDirectory', args);
    if (typeof value !== 'string') {
      return '';
    }
    const created: string = value as string;
    logInfo('directoryPicker/createDirectory ok');
    return created;
  }

  /** 新建工作区（Host 侧创建目录并登记）。 */
  async workspaceCreate(path: string, title: string): Promise<string> {
    const request: Record<string, Object> = { 'path': path };
    if (title.length > 0) {
      request['title'] = title;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('workspace/create', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    return root !== undefined ? jsonStr(root, 'workspaceId', '') : '';
  }

  /** 工作区重命名。 */
  async workspaceRename(workspaceId: string, title: string): Promise<void> {
    const request: Record<string, Object> = { 'workspaceId': workspaceId, 'title': title };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('workspace/rename', args);
    logInfo('workspace/rename ok');
  }

  /** 删除工作区（不删除磁盘目录，Host 侧只摘除登记）。 */
  async workspaceDelete(workspaceId: string): Promise<void> {
    const request: Record<string, Object> = { 'workspaceId': workspaceId };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('workspace/delete', args);
    logInfo('workspace/delete ok');
  }

  /**
   * 列出 Host 上的工作区。
   *
   * 主机没有 `workspace/list`（不在 Remote allowlist 里），目录来自
   * `workspace/follow` 的第一帧 baseline（`{type:'baseline', value:{items:[…]}}`），
   * 取到就立刻关掉这条流。
   */
  async workspaceList(): Promise<HarnessWorkspaceSnapshot> {
    let items: Object[] | undefined = undefined;
    let archivedIds: string[] = [];
    let pinnedIds: string[] = [];
    let firstFrame: ((value: Object) => void) | undefined = undefined;
    const first: Promise<Object> = new Promise<Object>((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new RemoteGatewayError('STREAM_TIMEOUT', 'The workspace baseline did not arrive in time.'));
      }, 15000);
      firstFrame = (value: Object): void => {
        clearTimeout(timer);
        resolve(value);
      };
    });
    const onFrame: (value: Object) => void = (value: Object) => {
      const cb = firstFrame;
      if (cb !== undefined) {
        firstFrame = undefined;
        cb(value);
      }
    };
    const handler: StreamHandler = new StreamHandler();
    handler.onFrame = onFrame;
    handler.onClosed = () => {
      return;
    };
    // 流的 payload 走 Typert 信封 {args:{…}}（和 session/follow 一致）；workspace/follow 无参数
    const emptyArgs: Record<string, Object> = {};
    const payload: Record<string, Object> = { 'args': emptyArgs };
    const stream: RemoteGatewayStream = await this.gateway.open('workspace/follow', payload, handler);
    try {
      const frame: Record<string, Object> | undefined = asRecord(await first);
      const baseline: Record<string, Object> | undefined =
        frame !== undefined ? asRecord(frame['value']) : undefined;
      items = baseline !== undefined ? asArray(baseline['items']) : undefined;
      archivedIds = baseline !== undefined ? stringListOf(baseline['archivedSessionIds']) : [];
      pinnedIds = baseline !== undefined ? stringListOf(baseline['pinnedSessionIds']) : [];
      logInfo('workspace/follow baseline -> ' + (items !== undefined ? items.length : 0) + ' item(s), archived='
        + archivedIds.length + ' pinned=' + pinnedIds.length);
    } finally {
      stream.close(false);
    }
    const out: HarnessWorkspace[] = [];
    if (items !== undefined) {
      for (const item of items) {
        const record: Record<string, Object> | undefined = asRecord(item);
        if (record === undefined) {
          continue;
        }
        const workspace: HarnessWorkspace = new HarnessWorkspace();
        workspace.workspaceId = jsonStr(record, 'workspaceId', '');
        workspace.path = jsonStr(record, 'path', '').trim();
        workspace.title = jsonStr(record, 'title', '');
        const updated: Object | undefined = record['updatedAt'];
        workspace.updatedAt = typeof updated === 'number' ? updated : 0;
        // 借上游 #730 的思路：没有路径、或路径是文件系统根/用户主目录这类「危险兜底」的
        // 工作区一律不认（上游已去掉 process.cwd() 兜底，这里再拦一层，避免把根目录
        // 当成项目根来读文件、建会话）。
        const pathText: string = workspace.path;
        const dangerous: boolean = pathText.length === 0 || pathText === '/' || pathText === 'C:\\'
          || pathText === 'C:/' || pathText.indexOf('/storage/Users/currentUser') === 0
            && pathText.split('/').length <= 4;
        if (workspace.workspaceId.length > 0 && !dangerous) {
          out.push(workspace);
        } else if (workspace.workspaceId.length > 0) {
          logWarn('workspace/list: drop dangerous workspace path ' + pathText);
        }
      }
    }
    logInfo('workspace/list -> ' + out.length + ' item(s)');
    const snapshot: HarnessWorkspaceSnapshot = new HarnessWorkspaceSnapshot();
    snapshot.items = out;
    snapshot.archivedSessionIds = archivedIds;
    snapshot.pinnedSessionIds = pinnedIds;
    return snapshot;
  }

  /** 列出可用斜杠命令；主机返回空时由调用方回退到内置清单。 */
  async commandsList(sessionId: string): Promise<Record<string, Object>[]> {
    // commands/list 同样按 agentId 传参，且返回的是数组本身（不是 {items}）
    const args: Record<string, Object> = { 'agentId': sessionId };
    const value: Object = await this.callValue('commands/list', args);
    const direct: Object[] | undefined = asArray(value);
    const root: Record<string, Object> | undefined = asRecord(value);
    const items: Object[] | undefined = direct !== undefined ? direct
      : (root !== undefined ? asArray(root['items']) : undefined);
    const out: Record<string, Object>[] = [];
    if (items !== undefined) {
      for (const item of items) {
        const record: Record<string, Object> | undefined = asRecord(item);
        if (record !== undefined) {
          out.push(record);
        }
      }
    }
    return out;
  }

  /**
   * 执行一条斜杠命令。
   * 主机不识别时返回 undefined，调用方应回退成普通 prompt 发送。
   */
  /**
   * 执行一条斜杠命令。
   *
   * 参数形状按 DSH 的 commands/execute descriptor：`agentId`（= SessionId，lookup 传参）、
   * `line`、以及必填的 `submittedAttachments`（空数组）。以前包成 {request:{sessionId,line}}
   * 会被判 "RPC parameters are invalid"，于是 /compact、/permission 全都静默回退成普通消息。
   */
  async commandsExecute(sessionId: string, line: string): Promise<Record<string, Object> | undefined> {
    const attachments: Object[] = [];
    const args: Record<string, Object> = {
      'agentId': sessionId,
      'line': line,
      'submittedAttachments': attachments
    };
    const value: Object = await this.callValue('commands/execute', args);
    logInfo('commands/execute ok');
    return asRecord(value);
  }

  /**
   * 读主机上的图片字节（base64）。路径可以是绝对路径，也可以是相对工作区根目录的路径；
   * 主机侧 workspaceFiles/readBytes 允许读工作区外的文件，所以 /tmp 这类也能取。
   */
  async readFileBase64(sessionId: string, path: string): Promise<string> {
    // 主机对单次读取有 2 MiB 上限，而「不带 range」会被当成要读默认的 4 MiB 窗口，
    // 直接被拒（报 4194304 bytes exceed the 2097152 byte cap），再小的文件也读不出来。
    // 所以先 stat 拿真实大小，再按实际字节数请求。
    let size: number = 0;
    try {
      const statValue: Object = await this.callValue('workspaceFiles/stat', {
        'workspaceFileScopeId': sessionId,
        'path': path
      });
      const statRoot: Record<string, Object> | undefined = asRecord(statValue);
      if (statRoot !== undefined) {
        size = jsonNum(statRoot, 'size', 0);
      }
    } catch (error) {
      logWarn('workspaceFiles/stat failed: ' + (error instanceof Error ? error.message : String(error)));
    }
    if (size > MAX_READ_BYTES) {
      throw new Error('图片 ' + Math.round(size / 1024) + ' KB，超过主机单次读取上限 '
        + Math.round(MAX_READ_BYTES / 1024) + ' KB，无法预览');
    }
    const options: Record<string, Object> = {};
    if (size > 0) {
      const range: Record<string, Object> = { 'offset': 0, 'length': size };
      options['range'] = range;
    } else {
      // 拿不到大小时按上限减 1 请求：主机的判定是「超过上限」，等于上限也有被拒的风险。
      const range: Record<string, Object> = { 'offset': 0, 'length': MAX_READ_BYTES - 1 };
      options['range'] = range;
    }
    const args: Record<string, Object> = {
      'workspaceFileScopeId': sessionId,
      'path': path,
      'options': options
    };
    const value: Object = await this.callValue('workspaceFiles/readBytes', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const data: string = root !== undefined ? jsonStr(root, 'data', '') : '';
    logInfo('workspaceFiles/readBytes ok bytes(base64)=' + data.length);
    return data;
  }

  /**
   * 经 Host 的 loopback 白名单端口拉取一张图片（返回标准 base64）。
   * 用于把图片发布在 Host `127.0.0.1:<port>` 上的插件；端口须在 Host Remote
   * 设置的 `loopback.ports` 白名单里。Host 未声明该能力或端口不允许时会抛错，
   * 由调用方降级成「图片加载失败」。
   */
  async loopbackHttpGet(port: number, path: string, task: ImageLoad): Promise<string> {
    const id: string = randomId();
    const openArgs: Record<string, Object> = {
      'op': 'http.open',
      'id': id,
      'port': port,
      'path': path,
      'method': 'GET',
      'headers': []
    };
    // 每段 http.read 是独立补齐的 base64，直接字符串拼接会因 padding 错位；先逐段解码再整体重编码。
    const helper: util.Base64Helper = new util.Base64Helper();
    const parts: Uint8Array[] = [];
    let done: boolean = false;
    let rounds: number = 0;
    // open 之前也要计时：Host 不响应时可能卡在第一步，界面不能一直停在「图片加载中」。
    task.progress();
    // open 尚未返回时 Host 可能还没登记句柄；取消要等 open 结束之后再清理。
    let closing: boolean = false;
    try {
      const opened: Record<string, Object> | undefined = asRecord(await this.loopbackCall(openArgs));
      task.progress();
      task.onCancel = () => {
        closing = true;
        this.closeLoopback(id);
      };
      const rawStatus: Object | undefined = opened === undefined ? undefined : opened['status'];
      const status: number = typeof rawStatus === 'number' ? rawStatus as number : 0;
      if (status < 200 || status >= 300) {
        throw new RemoteGatewayError('LOOPBACK_HTTP', t('图片服务返回') + ' ' + status);
      }
      logInfo('loopback open ok status=' + status + ' path=' + path);
      while (!done) {
        rounds = rounds + 1;
        if (rounds > 40) {
          throw new RemoteGatewayError('LOOPBACK_LOOP', t('图片读取超过上限'));
        }
        const readArgs: Record<string, Object> = { 'op': 'http.read', 'id': id };
        const read: Record<string, Object> | undefined = asRecord(await this.loopbackCall(readArgs));
        task.progress();
        if (read === undefined) {
          throw new RemoteGatewayError('LOOPBACK_READ', t('读取图片失败'));
        }
        const segment: string = jsonStr(read, 'data', '');
        if (segment.length > 0) {
          parts.push(helper.decodeSync(segment));
        }
        done = read['done'] === true;
        logInfo('loopback read round=' + rounds + ' seg=' + segment.length + ' done=' + String(done));
      }
    } catch (error) {
      // 失败（含超时被取消）就别再让上层继续等计时器。
      task.finish();
      throw toGatewayError(error);
    } finally {
      task.onCancel = undefined;
      if (!closing) {
        await this.closeLoopback(id);
      }
    }
    let total: number = 0;
    for (const part of parts) {
      total += part.length;
    }
    if (total === 0) {
      task.finish();
      throw new RemoteGatewayError('LOOPBACK_EMPTY', t('图片为空'));
    }
    const all: Uint8Array = new Uint8Array(total);
    let offset: number = 0;
    for (const part of parts) {
      all.set(part, offset);
      offset += part.length;
    }
    logInfo('loopback image bytes=' + total);
    return helper.encodeToStringSync(all);
  }

  /**
   * 调 Host 的顶层 RPC `loopback.call`：该方法直接吃 LoopbackRequest，
   * 不像 harness.remote.call 的 endpoint 那样由 callValue 包一层 `{ args }`。
   */
  private async loopbackCall(request: Record<string, Object>): Promise<Object> {
    let response: Object;
    try {
      response = await this.core.rpc('loopback.call', request, 20000);
    } catch (error) {
      throw toGatewayError(error);
    }
    const root: Record<string, Object> | undefined = asRecord(response);
    if (root !== undefined) {
      const okValue: Object | undefined = root['ok'];
      if (okValue === true) {
        const value: Object | undefined = root['value'];
        return value !== undefined ? value : new Object();
      }
      if (okValue === false) {
        const error: Record<string, Object> | undefined = asRecord(root['error']);
        if (error !== undefined) {
          throw new RemoteGatewayError(jsonStr(error, 'code', 'internal'),
            jsonStr(error, 'message', 'The Host rejected the loopback request.'));
        }
      }
    }
    return response;
  }

  private async closeLoopback(id: string): Promise<void> {
    try {
      const closeArgs: Record<string, Object> = { 'op': 'close', 'id': id };
      await this.loopbackCall(closeArgs);
    } catch (error) {
      // 关闭失败不影响结果，忽略。
    }
  }

  /** 主机上某个文件多大（字节）；拿不到返回 0。 */
  async workspaceFileSize(sessionId: string, path: string): Promise<number> {
    try {
      const value: Object = await this.callValue('workspaceFiles/stat', {
        'workspaceFileScopeId': sessionId,
        'path': path
      });
      const root: Record<string, Object> | undefined = asRecord(value);
      if (root === undefined) {
        return 0;
      }
      // 主机 workspaceFiles/stat 回的是 bytes（不是 size）；两个都认，免得 0 字节误判
      const bytes: number = jsonNum(root, 'bytes', 0);
      const total: number = bytes > 0 ? bytes : jsonNum(root, 'size', 0);
      LinkLog.write('ws', 'stat path=' + path + ' bytes=' + total
        + ' version=' + jsonStr(root, 'version', ''));
      return total;
    } catch (error) {
      LinkLog.write('ws', 'stat failed path=' + path + ' ' + (error instanceof Error ? error.message : String(error)));
      return 0;
    }
  }

  /**
   * 读主机文件的一段字节（单次 RPC，最多 MAX_READ_BYTES-1）。
   * 给「下载」的断点续传用：传输断开后按同一个 offset/length 重试，不用从头再来。
   */
  async readFileBytesRange(sessionId: string, path: string, offset: number,
    length: number): Promise<Uint8Array> {
    if (length <= 0 || length > MAX_READ_BYTES - 1) {
      throw new Error('读块长度不合法');
    }
    const helper: util.Base64Helper = new util.Base64Helper();
    const range: Record<string, Object> = { 'offset': offset, 'length': length };
    const options: Record<string, Object> = { 'range': range };
    const args: Record<string, Object> = {
      'workspaceFileScopeId': sessionId,
      'path': path,
      'options': options
    };
    // 2 MiB 块 base64 后约 2.7 MB：中继只有几十 KB/s，按默认 30s 必超时；
    // 慢链路给 3 分钟，局域网 30s 足够。
    const budgetMs: number = this.slowLink ? 180000 : 30000;
    const value: Object = await this.callValue('workspaceFiles/readBytes', args, budgetMs);
    const root: Record<string, Object> | undefined = asRecord(value);
    const data: string = root !== undefined ? jsonStr(root, 'data', '') : '';
    if (data.length === 0) {
      throw new Error('没读到数据（offset=' + offset + '）');
    }
    const bytes: Uint8Array = helper.decodeSync(data);
    if (bytes.length !== length) {
      throw new Error('块长度不对（' + bytes.length + '/' + length + '）');
    }
    return bytes;
  }

  /**
   * 分块读一个大文件（超过主机单次 2 MiB 上限也能读）。
   *
   * 主机 `workspaceFiles/readBytes` 每次最多 2 MiB，所以按块发 range 请求、
   * 每块单独 base64 传回来，客户端解码后拼成完整字节。
   * onProgress(已读字节, 总字节) 用来在界面上显示进度。
   */
  async readFileBytesChunked(sessionId: string, path: string, maxBytes: number,
    onProgress?: (done: number, total: number) => void, prefixBytes: number = 0): Promise<Uint8Array> {
    const size: number = await this.workspaceFileSize(sessionId, path);
    if (size <= 0) {
      throw new Error('读不到文件大小（主机没返回 stat.bytes）');
    }
    if (size > maxBytes) {
      throw new Error('文件 ' + Math.round(size / 1024 / 1024) + ' MB，超过本机能预览的上限 '
        + Math.round(maxBytes / 1024 / 1024) + ' MB');
    }
    // prefixBytes > 0 表示只读前一段（大文本只看开头，别等整份读完）
    const readLength: number = prefixBytes > 0 ? Math.min(size, prefixBytes) : size;
    const chunk: number = Math.min(MAX_READ_BYTES - 1, PREVIEW_CHUNK_BYTES);
    const out: Uint8Array = new Uint8Array(readLength);
    const helper: util.Base64Helper = new util.Base64Helper();
    let offset: number = 0;
    while (offset < readLength) {
      const length: number = Math.min(chunk, readLength - offset);
      const options: Record<string, Object> = {};
      const range: Record<string, Object> = { 'offset': offset, 'length': length };
      options['range'] = range;
      const args: Record<string, Object> = {
        'workspaceFileScopeId': sessionId,
        'path': path,
        'options': options
      };
      LinkLog.write('ws', 'read offset=' + offset + ' limit=' + length);
      let value: Object;
      try {
        value = await this.callValue('workspaceFiles/readBytes', args);
      } catch (error) {
        LinkLog.write('ws', 'read failed offset=' + offset + ' ' + (error instanceof Error ? error.message : String(error)));
        throw new Error(error instanceof Error ? error.message : String(error));
      }
      const root: Record<string, Object> | undefined = asRecord(value);
      const data: string = root !== undefined ? jsonStr(root, 'data', '') : '';
      LinkLog.write('ws', 'read offset=' + offset + ' -> ' + data.length + ' base64 chars');
      if (data.length === 0) {
        throw new Error('第 ' + (Math.floor(offset / chunk) + 1) + ' 块没读到数据');
      }
      const bytes: Uint8Array = helper.decodeSync(data);
      if (bytes.length !== length) {
        throw new Error('第 ' + (Math.floor(offset / chunk) + 1) + ' 块长度不对（'
          + bytes.length + '/' + length + '）');
      }
      out.set(bytes, offset);
      offset += length;
      if (onProgress !== undefined) {
        onProgress(offset, readLength);
      }
    }
    logInfo('workspaceFiles readBytes chunked ok bytes=' + readLength + '/' + size);
    return out;
  }

  /** 语音转文字：把手里的 WAV（base64）交给主机上的语音提供商。 */
  async speechTranscribe(audioBase64: string, language: string): Promise<string> {
    const request: Record<string, Object> = { 'audioBase64': audioBase64 };
    if (language.length > 0) {
      request['language'] = language;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('speech/transcribe', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const text: string = root !== undefined ? jsonStr(root, 'text', '') : '';
    logInfo('speech/transcribe ok -> ' + text.length + ' chars');
    return text;
  }

  /** 重命名会话。 */
  async sessionRename(sessionId: string, title: string): Promise<void> {
    const request: Record<string, Object> = { 'sessionId': sessionId, 'title': title };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('session/rename', args);
    logInfo('session/rename ok -> ' + sessionId);
  }

  /**
   * 定时任务列表。协议不放行 `schedule/create`（创建走会话里的官方 `schedule_create` 工具），
   * 客户端只做列表 / 投递历史 / 修改 / 删除。
   */
  async scheduleList(sessionId: string): Promise<HarnessSchedule[]> {
    const request: Record<string, Object> = {};
    if (sessionId.length > 0) {
      request['sessionId'] = sessionId;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('schedule/list', args);
    const direct: Object[] | undefined = asArray(value);
    const root: Record<string, Object> | undefined = asRecord(value);
    const items: Object[] | undefined = direct !== undefined ? direct
      : (root !== undefined ? asArray(root['items']) : undefined);
    const out: HarnessSchedule[] = [];
    if (items !== undefined) {
      for (const item of items) {
        const parsed: HarnessSchedule | undefined = normalizeSchedule(item, sessionId);
        if (parsed !== undefined) {
          out.push(parsed);
        }
      }
    }
    logInfo('schedule/list -> ' + out.length + ' item(s)');
    return out;
  }

  /** 删除一条定时任务；返回 Host 的业务结果文本（失败时抛出）。 */
  async scheduleDelete(sessionId: string, id: string): Promise<void> {
    const request: Record<string, Object> = { 'sessionId': sessionId, 'id': id };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('schedule/delete', args);
    logInfo('schedule/delete ok -> ' + id);
  }

  /** 投递历史（最近的在前）。 */
  async scheduleHistory(sessionId: string, id: string, limit: number): Promise<HarnessScheduleDelivery[]> {
    const request: Record<string, Object> = {
      'sessionId': sessionId,
      'id': id,
      'limit': limit
    };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('schedule/history', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const records: Object[] | undefined = root !== undefined ? asArray(root['records']) : undefined;
    const out: HarnessScheduleDelivery[] = [];
    if (records !== undefined) {
      for (const item of records) {
        const record: Record<string, Object> | undefined = asRecord(item);
        if (record === undefined) {
          continue;
        }
        const delivery: HarnessScheduleDelivery = new HarnessScheduleDelivery();
        delivery.id = jsonStr(record, 'id', '');
        delivery.deliveredAt = toMs(record['deliveredAt']);
        delivery.status = jsonStr(record, 'status', '');
        delivery.detail = jsonStr(record, 'detail', jsonStr(record, 'message', ''));
        out.push(delivery);
      }
    }
    logInfo('schedule/history -> ' + out.length + ' record(s)');
    return out;
  }

  /** 归档会话；返回主机确认后的完整归档集合。 */
  async sessionArchive(sessionId: string): Promise<string[]> {
    const request: Record<string, Object> = { 'sessionId': sessionId, 'stopActivity': true };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('workspace/archiveSession', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const ids: string[] = root !== undefined ? stringListOf(root['archivedSessionIds']) : [];
    logInfo('session/archive ok -> ' + sessionId + ' archived=' + ids.length);
    return ids;
  }

  /** 取消归档；返回主机确认后的完整归档集合。 */
  async sessionUnarchive(sessionId: string): Promise<string[]> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('workspace/unarchiveSession', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const ids: string[] = root !== undefined ? stringListOf(root['archivedSessionIds']) : [];
    logInfo('session/unarchive ok -> ' + sessionId + ' archived=' + ids.length);
    return ids;
  }

  /** 把会话置顶；返回主机确认后的完整置顶集合。 */
  async sessionPin(sessionId: string): Promise<string[]> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('workspace/pinSession', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const ids: string[] = root !== undefined ? stringListOf(root['pinnedSessionIds']) : [];
    logInfo('session/pin ok -> ' + sessionId + ' pinned=' + ids.length);
    return ids;
  }

  /** 取消置顶；返回主机确认后的完整置顶集合。 */
  async sessionUnpin(sessionId: string): Promise<string[]> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('workspace/unpinSession', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const ids: string[] = root !== undefined ? stringListOf(root['pinnedSessionIds']) : [];
    logInfo('session/unpin ok -> ' + sessionId + ' pinned=' + ids.length);
    return ids;
  }

  /** 全文搜索会话（标题与消息正文）。 */
  async sessionSearch(query: string): Promise<HarnessRemoteSession[]> {
    const request: Record<string, Object> = { 'query': query };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/search', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const items: Object[] | undefined = root !== undefined ? asArray(root['items']) : undefined;
    const sessions: HarnessRemoteSession[] = [];
    let skipped: number = 0;
    if (items !== undefined) {
      for (const item of items) {
        const normalized: HarnessRemoteSession | undefined = normalizeSearchItem(item);
        if (normalized !== undefined) {
          sessions.push(normalized);
        } else {
          skipped++;
        }
      }
    }
    // 搜索结果的字段形状随主机版本变化，记录跳过数量便于排查「搜不到」。
    logInfo('session/search -> ' + sessions.length + ' item(s), skipped=' + skipped);
    return sessions;
  }

  /** 会话的用量与上下文占用等投影值（主机侧观察，不会激活 Agent）。 */
  async sessionProjections(sessionId: string): Promise<Record<string, Object>> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/projections', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    return root !== undefined ? root : {};
  }

  /** 可用模型目录（含每个模型的推理等级选项）。 */
  async modelCatalog(): Promise<Record<string, Object>> {
    // session/modelCatalog 在主机侧没有参数（descriptor parameters: []），
    // 包一层 {request:{}} 会被 typert gateway 判成 unexpected "request"。
    const args: Record<string, Object> = {};
    const value: Object = await this.callValue('session/modelCatalog', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    return root !== undefined ? root : {};
  }

  /** 为当前会话切换模型。 */
  async selectModel(sessionId: string, provider: string, model: string,
    reasoningEffort: string): Promise<void> {
    const request: Record<string, Object> = {
      'sessionId': sessionId,
      'provider': provider,
      'model': model
    };
    if (reasoningEffort.length > 0) {
      request['reasoningEffort'] = reasoningEffort;
    }
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('session/selectModel', args);
    logInfo('session/selectModel ok -> ' + provider + '/' + model);
  }

  /** 切换当前会话的权限预设（read-only / workspace-write / danger-full-access）。 */
  async selectPermission(sessionId: string, preset: string): Promise<void> {
    const request: Record<string, Object> = { 'sessionId': sessionId, 'preset': preset };
    const args: Record<string, Object> = { 'request': request };
    await this.callValue('session/selectPermission', args);
    logInfo('session/selectPermission ok -> ' + preset);
  }

  /** 从某个消息序号分叉出一个新会话。 */
  async sessionFork(sessionId: string, atSeq: number): Promise<string> {
    const request: Record<string, Object> = { 'sessionId': sessionId };
    if (atSeq >= 0) {
      request['atSeq'] = atSeq;
    }
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/fork', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const forkedId: string = root !== undefined ? jsonStr(root, 'sessionId', '') : '';
    if (forkedId.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE', 'The Host returned an invalid fork result.');
    }
    return forkedId;
  }

  /** Page older history through `session/page` (needs a live follow cursor). */
  async sessionPage(sessionId: string, beforeSeq: number, maxMessages: number): Promise<HistoryPage> {
    const cursor: number | undefined = this.followCursors.get(sessionId);
    const throughSeq: number = cursor !== undefined ? cursor : beforeSeq;
    const address: Record<string, Object> = this.sessionAddress(sessionId, this.followParentOf(sessionId));
    const request: Record<string, Object> = {
      'address': address,
      'throughSeq': throughSeq,
      'beforeSeq': beforeSeq,
      'maxMessages': maxMessages
    };
    const args: Record<string, Object> = { 'request': request };
    const value: Object = await this.callValue('session/page', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const records: Object[] | undefined = root !== undefined ? asArray(root['records']) : undefined;
    const page: HistoryPage = new HistoryPage();
    page.entries = records !== undefined ? entriesFromRecords(records) : [];
    page.hasMore = root !== undefined ? asBool(root['hasMore']) === true : false;
    page.throughSeq = throughSeq;
    return page;
  }

  /**
   * Load one session: without `beforeSeq` opens a fresh `session/follow`
   * stream (snapshot + live events); with `beforeSeq` pages older history.
   */
  async sessionHistory(sessionId: string, beforeSeq: number, maxMessages: number): Promise<HistoryPage> {
    if (beforeSeq >= 0) {
      return this.sessionPage(sessionId, beforeSeq, maxMessages);
    }
    const generation: number = ++this.followGeneration;
    await this.closeFollowStream();
    if (generation !== this.followGeneration) {
      throw new RemoteGatewayError('CANCELLED', 'The session follow was superseded.');
    }
    let page: HistoryPage;
    try {
      page = await this.openFollow(sessionId, maxMessages, generation);
    } catch (error) {
      // 偶发的一次「首帧没回来」（切直连的瞬间、主机刚好在回放大快照）不该直接糊用户一脸红条：
      // 关掉这条流，等 600ms 自动重开一次。只有第二次也失败才往上抛。
      if (error instanceof RemoteGatewayError && error.code === 'CANCELLED') {
        throw error;
      }
      const detail: string = error instanceof Error ? error.message : String(error);
      logWarn('openFollow failed once (' + detail + ')');
      NetTrace.record('session/follow 自动重开', 0, '首次打开失败', true);
      await this.closeFollowStream();
      await delay(600);
      if (generation !== this.followGeneration) {
        throw new RemoteGatewayError('CANCELLED', 'The session follow was superseded.');
      }
      page = await this.openFollow(sessionId, maxMessages, generation);
    }
    if (generation !== this.followGeneration) {
      throw new RemoteGatewayError('CANCELLED', 'The session follow was superseded.');
    }
    return page;
  }

  /** 子会话 → 父会话 id（打开会话前由运行时登记，见 rememberSessionParent）。 */
  private sessionParents: Map<string, string> = new Map<string, string>();

  rememberSessionParent(sessionId: string, parentSessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    if (parentSessionId.length > 0) {
      this.sessionParents.set(sessionId, parentSessionId);
    } else {
      this.sessionParents.delete(sessionId);
    }
  }

  private followParentOf(sessionId: string): string {
    const parent: string | undefined = this.sessionParents.get(sessionId);
    return parent === undefined ? '' : parent;
  }

  /** 官方 SessionAddress：子会话必须经由父会话寻址，直接用 sessionId 会被拒。 */
  private sessionAddress(sessionId: string, parentSessionId: string): Record<string, Object> {
    if (parentSessionId.length === 0) {
      const plain: Record<string, Object> = { 'kind': 'session', 'sessionId': sessionId };
      return plain;
    }
    const sub: Record<string, Object> = {
      'kind': 'subagent',
      'parentSessionId': parentSessionId,
      'childSessionId': sessionId,
      'mode': 'unknown'
    };
    return sub;
  }

  private async openFollow(sessionId: string, maxMessages: number, generation: number): Promise<HistoryPage> {
    logInfo('openFollow sessionId=' + sessionId + ' maxMessages=' + maxMessages);
    let firstFrameResolve: ((value: Object) => void) | undefined = undefined;
    let firstFrameReject: ((error: RemoteGatewayError) => void) | undefined = undefined;
    const firstFrame: Promise<Object> = new Promise<Object>((resolve, reject) => {
      firstFrameResolve = resolve;
      firstFrameReject = reject;
    });
    const handler: StreamHandler = new StreamHandler();
    handler.onFrame = (value: Object) => {
      const resolveFirst: ((value: Object) => void) | undefined = firstFrameResolve;
      if (resolveFirst !== undefined) {
        firstFrameResolve = undefined;
        firstFrameReject = undefined;
        resolveFirst(value);
        return;
      }
      if (this.followGeneration !== generation) {
        return;
      }
      for (const entry of this.entriesFromFollowFrame(value)) {
        const payload: Record<string, Object> = {
          'type': 'session/event',
          'sessionId': sessionId,
          'event': entry.event
        };
        this.emitFrame('', payload);
      }
    };
    handler.onClosed = (error: RemoteGatewayError | undefined) => {
      if (this.followStream !== undefined && this.followStream.isClosed()) {
        this.followStream = undefined;
      }
      const rejectFirst: ((error: RemoteGatewayError) => void) | undefined = firstFrameReject;
      if (rejectFirst !== undefined) {
        firstFrameResolve = undefined;
        firstFrameReject = undefined;
        rejectFirst(error !== undefined ? error
          : new RemoteGatewayError('CANCELLED', 'The session follow closed.'));
        return;
      }
      if (error !== undefined) {
        this.emitStreamFailure(error);
      }
    };
    const address: Record<string, Object> = this.sessionAddress(sessionId, this.followParentOf(sessionId));
    const request: Record<string, Object> = {
      'address': address,
      'maxMessages': maxMessages
    };
    // The Host gateway requires the Typert argument envelope { args: { request } };
    // `assistantStream` is a response-side snapshot field, never a request flag.
    const inner: Record<string, Object> = { 'request': request };
    const payload: Record<string, Object> = { 'args': inner };
    // 流打开给 12 秒、首帧 20 秒（中继链路放宽到 25s/60s）：中继只有十几 KB/s，
    // 30 条消息的首帧快照几百 KB 要几十秒，按局域网口径会把正常慢的中继判成失败。
    // 打点分两段：打开 RPC（谁在拖：链路还是主机）与首帧快照（主机回放历史要多久）。
    // 打开 RPC 本身的耗时由 RemoteClientCore 以 endpoint 为标签记，这里只补首帧这一段。
    const openStartedAt: number = Date.now();
    const openBudget: number = this.slowLink ? 25000 : 12000;
    const stream: RemoteGatewayStream = await this.gateway.open('session/follow', payload, handler, openBudget);
    const openMs: number = Date.now() - openStartedAt;
    if (generation !== this.followGeneration) {
      stream.close(false);
      throw new RemoteGatewayError('CANCELLED', 'The session follow was superseded.');
    }
    this.followStream = stream;
    const firstFrameAt: number = Date.now();
    let first: Object;
    try {
      first = await withTimeout(firstFrame, this.slowLink ? 60000 : 20000);
    } catch (error) {
      // ArkTS 不允许 throw 任意类型（arkts-limited-throw），统一归一成 RemoteGatewayError
      const detail: string = error instanceof Error ? error.message : String(error);
      NetTrace.record('session/follow 首帧 ✗', Date.now() - firstFrameAt,
        '打开 ' + openMs + 'ms · 首帧失败', true);
      if (error instanceof RemoteGatewayError) {
        throw error;
      }
      throw new RemoteGatewayError('FOLLOW_TIMEOUT', 'session/follow 首帧没回来：' + detail);
    }
    NetTrace.record('session/follow 首帧', Date.now() - firstFrameAt, '打开 ' + openMs + 'ms', true);
    if (generation !== this.followGeneration) {
      throw new RemoteGatewayError('CANCELLED', 'The session follow was superseded.');
    }
    const snapshot: Record<string, Object> | undefined = asRecord(first);
    if (snapshot === undefined || jsonStr(snapshot, 'type', '') !== 'snapshot') {
      await this.closeFollowStream();
      throw new RemoteGatewayError('INVALID_MESSAGE', 'The Host returned an invalid session follow snapshot.');
    }
    const cursorRaw: Object | undefined = snapshot['cursor'];
    if (typeof cursorRaw === 'number') {
      this.followCursors.set(sessionId, cursorRaw);
    }
    if (this.hostSessionFormat === 3) {
      this.assistantState = assistantStreamBaseline(snapshot['assistantStream']);
    }
    const records: Object[] | undefined = asArray(snapshot['records']);
    const page: HistoryPage = new HistoryPage();
    page.entries = records !== undefined ? entriesFromRecords(records) : [];
    page.hasMore = asBool(snapshot['hasMore']) === true;
    if (typeof cursorRaw === 'number') {
      page.throughSeq = cursorRaw;
    }
    return page;
  }

  /**
   * 先把文件字节交给主机暂存，拿回 receiptId；prompt 里只放 `{type:'file', receiptId}`。
   * 旧主机没有这个端点会直接报错，调用方负责提示「主机不支持文件上传」。
   */
  async sessionUploadFile(sessionId: string, base64: string, name: string): Promise<string> {
    const request: Record<string, Object> = { 'data': base64 };
    if (name.length > 0) {
      request['name'] = name;
    }
    const args: Record<string, Object> = { 'agentId': sessionId, 'request': request };
    const value: Object = await this.callValue('fileUploads/upload', args);
    const root: Record<string, Object> | undefined = asRecord(value);
    const receiptId: string = root !== undefined ? jsonStr(root, 'receiptId', '') : '';
    if (receiptId.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE', '主机没有返回文件回执');
    }
    logInfo('fileUploads/upload ok name=' + name + ' bytes=' + base64.length);
    return receiptId;
  }

  /**
   * 主机侧把 Office 文档渲染成 PDF（officeKit，老主机是 officeToPdf）。
   * 客户端不碰 Office 格式：只拿渲染好的 PDF 字节，交给现有的 PDF 阅读器。
   */
  async officeGeneration(): Promise<string> {
    const timeoutMs: number = 120000;
    try {
      return officeGenerationValue(await this.callValue('officeKit/generation', {}, timeoutMs));
    } catch (error) {
      if (!officeFallbackAllowed(error)) {
        throw new Error(String(error));
      }
      return officeGenerationValue(await this.callValue('officeToPdf/generation', {}, timeoutMs));
    }
  }

  /** 让主机把某个工作区文件渲染成 PDF，返回 base64。 */
  async renderOfficePdf(sessionId: string, path: string): Promise<string> {
    const args: Record<string, Object> = {
      'workspaceFileScopeId': sessionId,
      'path': path,
      'priority': 'foreground'
    };
    let value: Record<string, Object> | undefined = undefined;
    try {
      value = asRecord(await this.callValue('officeKit/render', args, 120000));
    } catch (error) {
      if (!officeFallbackAllowed(error)) {
        throw new Error(String(error));
      }
      value = asRecord(await this.callValue('officeToPdf/render', args, 120000));
    }
    return value === undefined ? '' : jsonStr(value, 'data', '');
  }

  /** Answer an `approval/requested` frame ('allowed-once' | 'rejected'). */
  async respondApproval(frameRpcId: string, sessionId: string, approvalId: string, outcome: string): Promise<void> {
    const known: boolean = this.pendingEvents.has(frameRpcId);
    const eventId: string = known ? frameRpcId : approvalId;
    logInfo('respondApproval event=' + eventId + ' outcome=' + outcome
      + ' pending=' + this.pendingEvents.size + ' known=' + known
      + ' clientId=' + (this.eventClientId.length > 0 ? '有' : '空'));
    try {
      await this.respondEvent(eventId, outcome);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : String(error);
      logWarn('respondApproval 失败 event=' + eventId + ' : ' + detail);
      // 主机那头已经不认这条交互（超时/撤销/换了连接）：本地别再留着
      this.pendingEvents.delete(eventId);
      if (error instanceof Error) {
        throw error;
      }
      throw new RemoteGatewayError('INVALID_MESSAGE', '作答失败：' + detail);
    }
    this.pendingEvents.delete(eventId);
    const payload: Record<string, Object> = {
      'type': 'approval/resolved',
      'sessionId': sessionId,
      'approvalId': approvalId,
      'outcome': outcome
    };
    this.emitFrame('', payload);
    logInfo('respondApproval 已提交 event=' + eventId);
  }

  /** Answer a `question/requested` frame with `{answers:[{id,selected,custom?}]}`. */
  async respondQuestion(frameRpcId: string, sessionId: string, answer: Record<string, Object>): Promise<void> {
    await this.respondEvent(frameRpcId, answer);
    this.pendingEvents.delete(frameRpcId);
    const payload: Record<string, Object> = {
      'type': 'question/resolved',
      'sessionId': sessionId,
      'questionRpcId': frameRpcId,
      'outcome': 'answered'
    };
    this.emitFrame('', payload);
  }

  private async respondEvent(eventId: string, value: Object): Promise<void> {
    if (this.eventClientId.length === 0) {
      throw new RemoteGatewayError('INVALID_MESSAGE', 'The Host event stream is not ready.');
    }
    const outcome: Record<string, Object> = {
      'kind': 'result',
      'value': value
    };
    const args: Record<string, Object> = {
      'clientId': this.eventClientId,
      'eventId': eventId,
      'outcome': outcome
    };
    const payload: Record<string, Object> = { 'args': args };
    await this.gateway.call('$events/result', payload);
  }

  private async callValue(endpoint: string, args: Record<string, Object>, timeoutMs?: number): Promise<Object> {
    const payload: Record<string, Object> = { 'args': args };
    const value: Object = await this.gateway.call(endpoint, payload, timeoutMs);
    const root: Record<string, Object> | undefined = asRecord(value);
    if (root !== undefined) {
      const okValue: Object | undefined = root['ok'];
      if (okValue === true) {
        const inner: Object | undefined = root['value'];
        return inner !== undefined ? inner : new Object();
      }
      if (okValue === false) {
        const error: Record<string, Object> | undefined = asRecord(root['error']);
        if (error !== undefined) {
          throw new RemoteGatewayError(
            jsonStr(error, 'code', 'internal'),
            jsonStr(error, 'message', 'The Host rejected the Remote request.'));
        }
      }
    }
    return value;
  }

  private routeEventFrame(value: Object): void {
    const root: Record<string, Object> | undefined = asRecord(value);
    if (root === undefined) {
      return;
    }
    const type: string = jsonStr(root, 'type', '');
    if (type === 'ready') {
      this.eventClientId = jsonStr(root, 'clientId', '');
      return;
    }
    if (type === 'waterfall') {
      const eventId: string = jsonStr(root, 'eventId', '');
      const agentId: string = jsonStr(root, 'agentId', '');
      const event: string = jsonStr(root, 'event', '');
      const request: Record<string, Object> | undefined = asRecord(root['request']);
      if (eventId.length > 0 && agentId.length > 0 && request !== undefined) {
        this.routeWaterfall(event, eventId, agentId, request);
      }
      return;
    }
    if (type === 'cancel') {
      const eventId: string = jsonStr(root, 'eventId', '');
      if (eventId.length > 0) {
        this.cancelRemoteEvent(eventId);
      }
    }
  }

  private routeWaterfall(event: string, eventId: string, sessionId: string,
    request: Record<string, Object>): void {
    if (event === 'approval/request') {
      const payload: Record<string, Object> = {
        'type': 'approval/requested',
        'sessionId': sessionId,
        'approvalId': eventId,
        'toolName': jsonStr(request, 'toolName', 'Harness tool')
      };
      const callId: string = jsonStr(request, 'callId', '');
      if (callId.length > 0) {
        payload['callId'] = callId;
      }
      const reason: string = jsonStr(request, 'reason', '');
      if (reason.length > 0) {
        payload['reason'] = reason;
      }
      this.rememberPendingEvent(event, eventId, sessionId, eventId, payload);
      this.emitFrame(eventId, payload);
      return;
    }
    if (event === 'user-questions/request') {
      const questions: Object | undefined = request['questions'];
      const payload: Record<string, Object> = {
        'type': 'question/requested',
        'sessionId': sessionId,
        'questions': questions !== undefined ? questions : []
      };
      this.rememberPendingEvent(event, eventId, sessionId, eventId, payload);
      this.emitFrame(eventId, payload);
    }
  }

  /**
   * 暂存待作答的审批/提问帧。
   * 只发一次是不够的：审批可能在别的会话、界面还没切过来、或刚重连完的时候到达，
   * 那一帧就永远错过了（上游 `republishPendingSessionInteractions` 同理）。
   */
  private rememberPendingEvent(event: string, eventId: string, sessionId: string,
    rpcId: string, payload: Record<string, Object>): void {
    const pending: PendingRemoteEvent = new PendingRemoteEvent();
    pending.event = event;
    pending.eventId = eventId;
    pending.sessionId = sessionId;
    pending.rpcId = rpcId;
    pending.payload = payload;
    this.pendingEvents.set(eventId, pending);
  }

  /**
   * 重连后换的是新的客户端实例，客户端里的暂存会随实例消失，
   * 所以宿主层要把它记着的那几帧交还回来（断线期间到达的审批只能靠这条路径活下来）。
   */
  restorePendingInteractions(frames: HarnessClientFrame[]): void {
    for (const frame of frames) {
      const type: string = jsonStr(frame.payload, 'type', '');
      const sessionId: string = jsonStr(frame.payload, 'sessionId', '');
      if (sessionId.length === 0) {
        continue;
      }
      if (type === 'approval/requested') {
        const approvalId: string = jsonStr(frame.payload, 'approvalId', '');
        if (approvalId.length > 0) {
          this.rememberPendingEvent('approval/request', approvalId, sessionId, frame.rpcId, frame.payload);
        }
        continue;
      }
      if (type === 'question/requested' && frame.rpcId.length > 0) {
        this.rememberPendingEvent('user-questions/request', frame.rpcId, sessionId, frame.rpcId, frame.payload);
      }
    }
  }

  /**
   * 会话(重)开时补发该会话里还没作答的审批/提问帧。
   * 返回补发的条数，方便宿主层决定是否需要再兜一层。
   */
  republishPendingSessionInteractions(sessionId: string): number {
    if (sessionId.length === 0) {
      return 0;
    }
    let count: number = 0;
    this.pendingEvents.forEach((pending: PendingRemoteEvent) => {
      if (pending.sessionId === sessionId && pending.rpcId.length > 0) {
        this.emitFrame(pending.rpcId, pending.payload);
        count += 1;
      }
    });
    if (count > 0) {
      logInfo('republish pending interactions session=' + sessionId + ' n=' + count);
    }
    return count;
  }

  private cancelRemoteEvent(eventId: string): void {
    const pending: PendingRemoteEvent | undefined = this.pendingEvents.get(eventId);
    if (pending === undefined) {
      return;
    }
    this.pendingEvents.delete(eventId);
    if (pending.event === 'approval/request') {
      const payload: Record<string, Object> = {
        'type': 'approval/resolved',
        'sessionId': pending.sessionId,
        'approvalId': eventId,
        'outcome': 'cancelled'
      };
      this.emitFrame('', payload);
      return;
    }
    const payload: Record<string, Object> = {
      'type': 'question/resolved',
      'sessionId': pending.sessionId,
      'questionRpcId': eventId,
      'outcome': 'cancelled'
    };
    this.emitFrame('', payload);
  }

  /** Follow frames: `event`/`chunks` records or v3 `assistant-stream` frames. */
  private entriesFromFollowFrame(value: Object): HarnessHistoryEntry[] {
    const root: Record<string, Object> | undefined = asRecord(value);
    if (root === undefined) {
      return [];
    }
    const type: string = jsonStr(root, 'type', '');
    if (this.hostSessionFormat === 3 && type === 'assistant-stream') {
      return this.entriesFromAssistantStream(root);
    }
    if (type === 'event') {
      const event: Record<string, Object> | undefined = asRecord(root['event']);
      return event !== undefined ? historyEntryFromEvent(event) : [];
    }
    if (type === 'chunks') {
      const event: Record<string, Object> | undefined = asRecord(root['event']);
      return event !== undefined ? entriesFromChunkRun(event) : [];
    }
    return [];
  }

  private entriesFromAssistantStream(frame: Record<string, Object>): HarnessHistoryEntry[] {
    const inner: Record<string, Object> | undefined = asRecord(frame['frame']);
    if (inner === undefined) {
      return [];
    }
    const type: string = jsonStr(inner, 'type', '');
    if (type === 'start') {
      const attempt: AssistantStreamState | undefined = assistantStreamAttempt(inner, 0);
      if (attempt !== undefined) {
        this.assistantState = attempt;
      }
      return [];
    }
    const attempt: AssistantStreamState | undefined = this.assistantState;
    if (type === 'end') {
      if (attempt !== undefined && jsonStr(inner, 'attemptId', '') === attempt.attemptId) {
        this.assistantState = undefined;
      }
      return [];
    }
    if (type !== 'chunk' || attempt === undefined
      || jsonStr(inner, 'attemptId', '') !== attempt.attemptId) {
      return [];
    }
    const indexRaw: Object | undefined = inner['index'];
    const timeRaw: Object | undefined = inner['time'];
    const chunk: Record<string, Object> | undefined = asRecord(inner['chunk']);
    if (typeof indexRaw !== 'number' || indexRaw !== attempt.nextIndex
      || typeof timeRaw !== 'number' || chunk === undefined) {
      return [];
    }
    attempt.nextIndex += 1;
    const data: Record<string, Object> = {
      'turn': attempt.turn,
      'step': attempt.step,
      'chunk': chunk
    };
    const event: HarnessSessionEvent = new HarnessSessionEvent();
    event.type = 'assistant/chunk';
    event.seq = attempt.startedAfterSeq + 1 - 1 / (attempt.nextIndex + 1);
    event.time = timeRaw;
    event.data = data;
    const entry: HarnessHistoryEntry = new HarnessHistoryEntry();
    entry.event = event;
    return [entry];
  }

  private emitStreamFailure(error: RemoteGatewayError): void {
    const errorObj: Record<string, Object> = {
      'code': error.code,
      'message': error.message
    };
    const payload: Record<string, Object> = {
      'type': 'stream/closed',
      'reason': 'failed',
      'error': errorObj
    };
    this.emitFrame('', payload);
  }

  private emitFrame(rpcId: string, payload: Record<string, Object>): void {
    const frame: HarnessClientFrame = new HarnessClientFrame();
    frame.rpcId = rpcId;
    frame.payload = payload;
    this.onFrame(frame);
  }

  private async closeFollowStream(): Promise<void> {
    const follow: RemoteGatewayStream | undefined = this.followStream;
    this.followStream = undefined;
    this.assistantState = undefined;
    if (follow !== undefined) {
      follow.close(true);
    }
  }
}

/** 主机把会话 id 集合放在数组里；只认字符串，别把 undefined 传下去。 */
function stringListOf(value: Object | undefined): string[] {
  const out: string[] = [];
  const raw: Object[] | undefined = asArray(value);
  if (raw !== undefined) {
    for (const item of raw) {
      if (typeof item === 'string') {
        out.push(item);
      }
    }
  }
  return out;
}

/**
 * 从 `session/projections` 的返回值里解析智能体团队状态。
 * 形状：`{ values: { agentTeam: { enabled, members, tasks } } }`（部分 Host 直接平铺）。
 */
export function parseAgentTeamState(value: Record<string, Object>): HostAgentTeamState {
  const state: HostAgentTeamState = new HostAgentTeamState();
  const values: Record<string, Object> | undefined = asRecord(value['values']);
  const source: Record<string, Object> = values !== undefined ? values : value;
  const team: Record<string, Object> | undefined = asRecord(source['agentTeam']);
  if (team === undefined) {
    return state;
  }
  // 有投影 = Host 跑着 Team 子系统，可以给开关；enabled 缺省（Host 尚未推送）按关闭显示。
  state.supported = true;
  state.hasEnabled = typeof team['enabled'] === 'boolean';
  state.enabled = team['enabled'] === true;
  const members: Object[] | undefined = asArray(team['members']);
  state.members = members !== undefined ? members.length : 0;
  const tasks: Object[] | undefined = asArray(team['tasks']);
  state.tasks = tasks !== undefined ? tasks.length : 0;
  return state;
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

function withTimeout(work: Promise<Object>, budgetMs: number): Promise<Object> {
  return new Promise<Object>((resolve, reject) => {
    const timer: number = setTimeout(() => {
      reject(new RemoteGatewayError('STREAM_TIMEOUT', 'The session follow did not open in time.'));
    }, budgetMs);
    work.then((value: Object) => {
      clearTimeout(timer);
      resolve(value);
    }, (error: Error) => {
      clearTimeout(timer);
      reject(error);
    });
  });
}

/**
 * 搜索结果可能有两种形状：
 *   { sessionId, updatedAt, running, blank, ... }  或  { session: {...}, snippet }
 * 这里都接受，避免主版本差异导致「搜索永远为空」。
 */
function normalizeSearchItem(value: Object): HarnessRemoteSession | undefined {
  const root: Record<string, Object> | undefined = asRecord(value);
  if (root === undefined) {
    return undefined;
  }
  const direct: HarnessRemoteSession | undefined = normalizeSession(root);
  if (direct !== undefined) {
    return direct;
  }
  const nested: Record<string, Object> | undefined = asRecord(root['session']);
  if (nested !== undefined) {
    const inner: HarnessRemoteSession | undefined = normalizeSession(nested);
    if (inner !== undefined) {
      return inner;
    }
  }
  // 最后兜底：只要有 id 就当成一条可打开的会话，缺省字段按「未知」处理。
  const id: string = jsonStr(root, 'sessionId', jsonStr(root, 'id',
    nested !== undefined ? jsonStr(nested, 'sessionId', jsonStr(nested, 'id', '')) : ''));
  if (id.length === 0) {
    return undefined;
  }
  const session: HarnessRemoteSession = new HarnessRemoteSession();
  session.sessionId = id;
  session.title = jsonStr(root, 'title', nested !== undefined ? jsonStr(nested, 'title', '') : '');
  session.cwd = jsonStr(root, 'cwd', nested !== undefined ? jsonStr(nested, 'cwd', '') : '');
  const updated: Object | undefined = root['updatedAt'];
  session.updatedAt = typeof updated === 'number' ? (updated >= 1e12 ? updated : updated * 1000) : 0;
  return session;
}

/** 时间字段既可能是毫秒也可能是秒；统一成毫秒。 */
function toMs(value: Object | undefined): number {
  if (typeof value !== 'number' || value <= 0) {
    return 0;
  }
  return value >= 1e12 ? value : value * 1000;
}

/** `schedule/list` 的行：字段名随 Host 版本变，这里按候选名逐个试。 */
function normalizeSchedule(value: Object, fallbackSessionId: string): HarnessSchedule | undefined {
  const row: Record<string, Object> | undefined = asRecord(value);
  if (row === undefined) {
    return undefined;
  }
  const schedule: HarnessSchedule = new HarnessSchedule();
  schedule.id = jsonStr(row, 'id', '');
  if (schedule.id.length === 0) {
    return undefined;
  }
  schedule.title = jsonStr(row, 'title', '');
  schedule.prompt = jsonStr(row, 'prompt', jsonStr(row, 'instructions', ''));
  schedule.kind = jsonStr(row, 'kind', '');
  schedule.sessionId = jsonStr(row, 'sessionId', fallbackSessionId);
  schedule.timeZone = jsonStr(row, 'timeZone', '');
  schedule.expression = jsonStr(row, 'expression', '');
  schedule.scheduledAt = toMs(row['scheduledAt']);
  schedule.lastDeliveredAt = toMs(row['lastDeliveredAt']);
  const inactive: Object | undefined = row['inactive'];
  const active: Object | undefined = row['active'];
  const enabled: Object | undefined = row['enabled'];
  if (typeof inactive === 'boolean') {
    schedule.inactive = inactive;
  } else if (typeof active === 'boolean') {
    schedule.inactive = !active;
  } else if (typeof enabled === 'boolean') {
    schedule.inactive = !enabled;
  }
  const keys: string[] = [];
  for (const key of Object.keys(row)) {
    keys.push(key);
  }
  schedule.rawKeys = keys.join(',');
  logInfo('schedule row id=' + schedule.id + ' kind=' + schedule.kind + ' keys=' + schedule.rawKeys);
  return schedule;
}

function normalizeSession(value: Object): HarnessRemoteSession | undefined {
  const root: Record<string, Object> | undefined = asRecord(value);
  if (root === undefined) {
    return undefined;
  }
  const session: HarnessRemoteSession = new HarnessRemoteSession();
  session.sessionId = jsonStr(root, 'sessionId', '');
  const updatedAt: Object | undefined = root['updatedAt'];
  const running: Object | undefined = root['running'];
  const blank: Object | undefined = root['blank'];
  if (session.sessionId.length === 0 || typeof updatedAt !== 'number'
    || typeof running !== 'boolean' || typeof blank !== 'boolean') {
    return undefined;
  }
  session.updatedAt = updatedAt >= 1e12 ? updatedAt : updatedAt * 1000;
  session.running = running;
  session.blank = blank;
  session.title = jsonStr(root, 'title', '');
  session.cwd = jsonStr(root, 'cwd', '');
  session.origin = jsonStr(root, 'origin', '');
  session.parentSessionId = jsonStr(root, 'parentSessionId', '');
  const projections: Record<string, Object> | undefined = asRecord(root['projections']);
  const values: Record<string, Object> | undefined = projections !== undefined
    ? asRecord(projections['values']) : undefined;
  session.queued = parseQueuedPrompts(values);
  session.hasQueueSnapshot = asArray(asRecord(values?.['inbox'])?.['next-turn']) !== undefined;
  if (session.title.length === 0 && values !== undefined) {
    // Hosts surface the display title through the whitelisted projection values
    // (`title`, `sessionTitle`, `conversationTitle`) rather than the row top level.
    const candidates: string[] = ['title', 'sessionTitle', 'conversationTitle'];
    for (const key of candidates) {
      const projected: string = jsonStr(values, key, '');
      if (projected.length > 0) {
        session.title = projected;
        break;
      }
    }
  }
  if (values !== undefined) {
    const stats: Record<string, Object> | undefined = asRecord(values['sessionStats']);
    const turnsRaw: Object | undefined = stats !== undefined ? stats['turns'] : undefined;
    if (typeof turnsRaw === 'number' && turnsRaw > 0) {
      session.turns = Math.floor(turnsRaw);
    }
    const pressure: Record<string, Object> | undefined = asRecord(values['contextPressure']);
    const projectedTokens: Object | undefined = pressure !== undefined ? pressure['projectedTokens'] : undefined;
    const contextWindow: Object | undefined = pressure !== undefined ? pressure['contextWindow'] : undefined;
    if (typeof projectedTokens === 'number' && typeof contextWindow === 'number' && contextWindow > 0) {
      const pct: number = Math.round(projectedTokens * 100 / contextWindow);
      session.contextPercent = Math.min(100, Math.max(1, pct));
    }
  }
  return session;
}

function entriesFromRecords(records: Object[]): HarnessHistoryEntry[] {
  const entries: HarnessHistoryEntry[] = [];
  for (const record of records) {
    const root: Record<string, Object> | undefined = asRecord(record);
    if (root === undefined) {
      continue;
    }
    const type: string = jsonStr(root, 'type', '');
    const event: Record<string, Object> | undefined = asRecord(root['event']);
    if (event === undefined) {
      continue;
    }
    if (type === 'event') {
      const list: HarnessHistoryEntry[] = historyEntryFromEvent(event);
      for (const entry of list) {
        entries.push(entry);
      }
    } else if (type === 'chunks') {
      const list: HarnessHistoryEntry[] = entriesFromChunkRun(event);
      for (const entry of list) {
        entries.push(entry);
      }
    }
  }
  return entries;
}

function historyEntryFromEvent(event: Record<string, Object>): HarnessHistoryEntry[] {
  const type: string = jsonStr(event, 'type', '');
  const seqRaw: Object | undefined = event['seq'];
  const timeRaw: Object | undefined = event['time'];
  if (type.length === 0 || typeof seqRaw !== 'number' || typeof timeRaw !== 'number') {
    return [];
  }
  const sessionEvent: HarnessSessionEvent = new HarnessSessionEvent();
  sessionEvent.type = type;
  sessionEvent.seq = seqRaw;
  sessionEvent.time = timeRaw;
  const data: Record<string, Object> | undefined = asRecord(event['data']);
  sessionEvent.data = data !== undefined ? data : {};
  const entry: HarnessHistoryEntry = new HarnessHistoryEntry();
  entry.event = sessionEvent;
  return [entry];
}

/** Expand one compact `chunkrow/*` history record into `assistant/chunk` events. */
function entriesFromChunkRun(event: Record<string, Object>): HarnessHistoryEntry[] {
  const type: string = jsonStr(event, 'type', '');
  const seqRaw: Object | undefined = event['seq'];
  const timeRaw: Object | undefined = event['time'];
  const data: Record<string, Object> | undefined = asRecord(event['data']);
  if (type.length === 0 || typeof seqRaw !== 'number' || typeof timeRaw !== 'number'
    || data === undefined) {
    return [];
  }
  const seq: number = seqRaw;
  const time: number = timeRaw;
  const turnRaw: Object | undefined = data['turn'];
  const stepRaw: Object | undefined = data['step'];
  const indexRaw: Object | undefined = data['index'];
  const dt: number[] = [];
  const dtRaw: Object[] | undefined = asArray(data['dt']);
  if (dtRaw !== undefined) {
    for (const item of dtRaw) {
      if (typeof item === 'number') {
        dt.push(item);
      }
    }
  }
  const entries: HarnessHistoryEntry[] = [];
  if (type === 'chunkrow/text-chunks' || type === 'chunkrow/reasoning-chunks') {
    const texts: string[] = [];
    const textsRaw: Object[] | undefined = asArray(data['texts']);
    if (textsRaw !== undefined) {
      for (const item of textsRaw) {
        if (typeof item === 'string') {
          texts.push(item);
        }
      }
    }
    let currentTime: number = time;
    for (let offset = 0; offset < texts.length; offset++) {
      if (offset > 0 && offset - 1 < dt.length) {
        currentTime += dt[offset - 1];
      }
      const chunk: Record<string, Object> = {
        'type': type === 'chunkrow/text-chunks' ? 'text-delta' : 'reasoning-delta',
        'text': texts[offset]
      };
      if (typeof indexRaw === 'number') {
        chunk['index'] = indexRaw;
      }
      entries.push(chunkEntry(chunk, seq + offset, currentTime, turnRaw, stepRaw));
    }
    return entries;
  }
  if (type !== 'chunkrow/tool-call-chunks') {
    return entries;
  }
  const args: string[] = [];
  const argsRaw: Object[] | undefined = asArray(data['args']);
  if (argsRaw !== undefined) {
    for (const item of argsRaw) {
      if (typeof item === 'string') {
        args.push(item);
      }
    }
  }
  let currentTime: number = time;
  for (let offset = 0; offset < args.length; offset++) {
    if (offset > 0 && offset - 1 < dt.length) {
      currentTime += dt[offset - 1];
    }
    const chunk: Record<string, Object> = {
      'type': 'tool-call-delta',
      'argumentsDelta': args[offset]
    };
    if (typeof indexRaw === 'number') {
      chunk['index'] = indexRaw;
    }
    const id: string = jsonStr(data, 'id', '');
    if (id.length > 0) {
      chunk['id'] = id;
    }
    const name: string = jsonStr(data, 'name', '');
    if (name.length > 0) {
      chunk['name'] = name;
    }
    entries.push(chunkEntry(chunk, seq + offset, currentTime, turnRaw, stepRaw));
  }
  return entries;
}

function chunkEntry(chunk: Record<string, Object>, seq: number, time: number,
  turnRaw: Object | undefined, stepRaw: Object | undefined): HarnessHistoryEntry {
  const data: Record<string, Object> = { 'chunk': chunk };
  if (typeof turnRaw === 'number') {
    data['turn'] = turnRaw;
  }
  if (typeof stepRaw === 'number') {
    data['step'] = stepRaw;
  }
  const event: HarnessSessionEvent = new HarnessSessionEvent();
  event.type = 'assistant/chunk';
  event.seq = seq;
  event.time = time;
  event.data = data;
  const entry: HarnessHistoryEntry = new HarnessHistoryEntry();
  entry.event = event;
  return entry;
}

function assistantStreamBaseline(value: Object | undefined): AssistantStreamState | undefined {
  const root: Record<string, Object> | undefined = asRecord(value);
  if (root === undefined) {
    return undefined;
  }
  const attempt: Record<string, Object> | undefined = asRecord(root['activeAttempt']);
  return attempt !== undefined ? assistantStreamAttempt(attempt, 0) : undefined;
}

function assistantStreamAttempt(value: Record<string, Object>, defaultNextIndex: number):
  AssistantStreamState | undefined {
  const nextIndexRaw: Object | undefined = value['nextIndex'];
  const nextIndex: number = typeof nextIndexRaw === 'number' ? nextIndexRaw : defaultNextIndex;
  const startedAfterSeq: Object | undefined = value['startedAfterSeq'];
  const turnRaw: Object | undefined = value['turn'];
  const stepRaw: Object | undefined = value['step'];
  if (typeof startedAfterSeq !== 'number' || typeof turnRaw !== 'number'
    || typeof stepRaw !== 'number') {
    return undefined;
  }
  const state: AssistantStreamState = new AssistantStreamState();
  state.attemptId = jsonStr(value, 'attemptId', '');
  state.startedAfterSeq = startedAfterSeq;
  state.turn = turnRaw;
  state.step = stepRaw;
  state.nextIndex = nextIndex;
  if (state.attemptId.length === 0) {
    return undefined;
  }
  return state;
}

/** officeKit/generation 可能直接给字符串，也可能包在 { generation } 里。 */
function officeGenerationValue(value: Object): string {
  if (typeof value === 'string') {
    return value;
  }
  const root: Record<string, Object> | undefined = asRecord(value);
  return root === undefined ? '' : jsonStr(root, 'generation', '');
}

/** 只有「主机没有这个端点」这类错误才回退到老接口；渲染失败要直接报给用户。 */
function officeFallbackAllowed(error: Object): boolean {
  if (!(error instanceof RemoteGatewayError)) {
    return false;
  }
  return ['METHOD_NOT_ALLOWED', 'METHOD_NOT_FOUND', 'unknown-endpoint',
    'gateway/invocation-unavailable', 'gateway/method-unavailable',
    'gateway/definition-unavailable'].indexOf(error.code) >= 0;
}
