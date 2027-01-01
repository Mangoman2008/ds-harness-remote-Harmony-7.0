import { ImageLoad } from '../util/ImageLoad';
import { common, wantAgent } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { SecureStore, StoredServerConfig, SavedProfile } from './SecureStore';
import { RemoteServerApi, RemoteApiError, AccountMembership, normalizeServerUrl, isGatewayOrigin, websocketUrl, QrLoginSession,
  QrLoginPoll, OAuthProvider, HostPresence, HostGatewayRoute, initClientVersion, clientVersion } from '../net/ServerApi';
import { CloseVerdict, RelayConnectionInfo, RelayTransport, RelayTransportOptions } from '../net/RelayTransport';
import { SecureTransport } from '../net/SecureTransport';
import { TransportUpgrader, TransportUpgraderOptions, TransportUpgradeTelemetry } from '../net/TransportUpgrader';
import { TRANSPORT_UPGRADE_CAPABILITY } from '../protocol/TransportUpgrade';
import { LARGE_SECURE_MESSAGES_CAPABILITY, NEGOTIATED_SECURE_MESSAGE_BYTES, WORKSPACE_DOWNLOAD_CAPABILITY } from '../protocol/Protocol';
import { fetchWorkspaceFile, streamDownloadSupported } from '../net/WorkspaceDownload';
import { HARMONY_LIVE_UPGRADE_ENABLED, normalizeTransportPreference, TRANSPORT_AUTO, TRANSPORT_RELAY,
  TransportPlan, transportPlan } from '../net/TransportPreference';
import { RemoteClientCore, RemoteClientError } from '../net/RemoteClientCore';
import { RemoteGateway, RemoteGatewayError, RemoteHostFeatures } from '../net/RemoteGateway';
import { TerminalAttachment, TerminalDimensions, TerminalInfo, TerminalSession } from '../net/TerminalSession';
import { HostPluginBundle } from '../net/PluginInventory';
import { HostSkill, WorkspaceGitDiff, WorkspaceGitFile, WorkspaceGitStatus } from '../net/HarnessClient';
import { PluginSettingOperation } from '../net/PluginSettings';
import { BotCatalogRow, parseBotCatalog } from '../net/BotCatalog';
import { DshWebLan } from '../net/DshWebLan';
import { BotApi, BotApprovalRow, BotCardRow, BotConnectorRow, BotNotice, BotQuestionRow, BotRow,
  BotSecretRow, BotTeam, BotViewRow, parseBotConnectors,
  parseBotNotices, parseBotRows, parseBotTeam, botRowKey, isBotTaskFinished } from '../net/BotApi';
import { PickedImage } from './ImagePicker';
import { DshWebGrant } from '../net/DshWebGrant';
import { HarnessAlphaClient, HarnessClientFrame, HarnessHistoryEntry, HarnessRemoteSession,
  DirectoryEntry, DirectoryListing, HarnessSchedule, HarnessScheduleDelivery, HarnessSessionEvent, HarnessWorkspace,
  HarnessWorkspaceSnapshot, HistoryPage, PromptImagePart, PromptFilePart,
  HostAgentTeamState, parseAgentTeamState } from '../net/HarnessClient';
import { PickedFile } from './FilePicker';
import { explainError, ErrorExplanation } from './ErrorText';
import { ReplayVerdict, classifyPending } from './ReplayPolicy';
import { DeviceIdentity, TokenPair, RemoteHostDevice, AuthorizedPeerDevice, AccountLoginResult } from '../model/Types';
import { asArray, asBool, asNum, asRecord, asStr, jsonStr, jsonNum } from '../protocol/Types';
import { randomId } from '../crypto/Bytes';
import { logInfo, logWarn, logError } from '../util/Log';
import { setEnglish, resolveEnglish, systemEnglish, t } from './I18n';
import { RtcBridge } from './RtcBridge';
import { ConnectAttemptGuard } from './ConnectAttemptGuard';
import { NetworkMonitor, networkTypeLabel } from './NetworkMonitor';
import { NetTrace, TraceSample } from '../util/NetTrace';
import { LinkLog } from './LinkLog';
import { removedHostIds } from '../util/HostCleanup';
import { HostCompat, HostCompatReport } from './HostCompat';
import { KeepAlive } from './KeepAlive';
import { keepQueuedUnlessHostSaysIn } from '../util/QueuedPrompts';

// 首屏拉多少条历史：条数越多，主机经中继回放越久（更早的仍可 session/page 翻页）
const HISTORY_PAGE_SIZE: number = 64;
// 最近看过的会话历史在内存里留几份，切回去可以立刻显示
const HISTORY_CACHE_LIMIT: number = 8;

/** Bot 会话里「本地先插、等主机回显认领」的那条乐观消息的 id 前缀。 */
const BOT_LOCAL_PREFIX: string = 'local:';

export const PHASE_BOOT: string = 'boot';
export const PHASE_SETUP: string = 'setup';
export const PHASE_DEVICES: string = 'devices';
export const PHASE_CONNECTING: string = 'connecting';
export const PHASE_CHAT: string = 'chat';

/** Official public Server, used to prefill the setup screen and as the QR-login fallback
 *  so a fresh install never dials a dead placeholder address. */
/**
 * 本地专用版的默认服务器：局域网自建 server。
 *
 * 这个 fork 就是给「日常只连自家 LAN」用的，省得每次在登录页切服务器。
 * 官方服务器仍可在登录页手动改地址登录（不会删掉这个默认值）。
 */
export const DEFAULT_SERVER_URL: string = 'http://192.168.11.128:8080';
/** 本地专用版预填的账号。 */
export const DEFAULT_ACCOUNT: string = 'admin@dsh.local';

const MAX_TOOL_DETAIL_CHARS: number = 8000;

/**
 * 待作答的远程交互（审批/提问）最多替用户留着多久。
 * 断线期间主机撤销的事件我们收不到 resolved，只能按时间兜底，否则会一直摆一张点不动的卡。
 */
const PENDING_INTERACTION_TTL_MS: number = 15 * 60 * 1000;

class PendingInteraction {
  frame: HarnessClientFrame = new HarnessClientFrame();
  at: number = 0;
}

/** 断线期间排队的消息：重连后按原样补发。 */
class QueuedSend {
  sessionId: string = '';
  itemId: string = '';
  /** 入队时生成的 RPC id：补发时原样复用，让主机按 rpcId 去重。 */
  requestId: string = '';
  text: string = '';
  images: PromptImagePart[] = [];
  files: PromptFilePart[] = [];
  fileNames: string[] = [];
  at: number = 0;
}

/** 外部送进来的内容（系统分享、拖拽等）：文本进输入框，图片/文件进待发送区。 */
export class ExternalInput {
  text: string = '';
  images: PickedImage[] = [];
  files: PickedFile[] = [];
}

/** One rendered question inside a `question` chat card. */
export class ChatQuestion {
  id: string = '';
  question: string = '';
  detail: string = '';
  header: string = '';
  options: string[] = [];
  multiSelect: boolean = false;
  selectedLabels: string[] = [];
}

/** One row in the chat transcript. */
export class ChatItem {
  id: string = '';
  kind: string = ''; // 'user' | 'assistant' | 'tool' | 'approval' | 'question'
  role: string = '';
  text: string = '';
  reasoning: string = '';
  streaming: boolean = false;
  requestRpcId: string = '';
  sessionId: string = '';
  timestamp: number = 0;
  toolName: string = '';
  toolState: string = ''; // '' | 'running' | 'finished' | 'failed'
  summary: string = '';
  approvalId: string = '';
  approvalOutcome: string = ''; // '' pending | 'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'
  frameRpcId: string = '';
  reason: string = '';
  questions: ChatQuestion[] = [];
  questionOutcome: string = ''; // '' pending | 'answered' | 'queued' | 'cancelled'
  /** 问答卡当前页（0 起）；改页要 bump rev，让消息列表重建该条（@Builder 参数是值传递）。 */
  questionPage: number = 0;
  /** 折叠的工具组正在跑时，最后那条命令的尾部文字（跑马灯用）。 */
  runTail: string = '';
  /** 该消息对应的事件序号，用于「从这里分叉」。 */
  seq: number = 0;
  rev: number = 0;
  /** kind === 'notice' 时的提示级别：'' 普通 | 'warn' 需要用户处理 | 'error' 失败。 */
  noticeKind: string = '';
  /** notice 上的操作按钮要执行的斜杠命令（例如 '/compact'），空表示没有按钮。 */
  actionCommand: string = '';
  /** 跨连接补发出来的审批：主机可能在断线期间已经作废，界面上要提前说一句。 */
  staleHint: string = '';
  /**
   * 用户消息的发送状态：
   *   ''            已发出并进入当前回合
   *   'failed'      发送失败（可原地重试）
   *   'queued'      断线排队中（重连后自动补发）
   *   'turn-queued' 主机正在跑这一轮，消息已入队等下一轮
   *   'turn-steer'  已插入当前回合（steer 模式）
   *   'withdrawn'   排队中被撤回
   */
  sendState: string = '';
  /**
   * 这条消息还在主机队列里排队（本轮结束后才发出去）。
   * 排队的消息不出现在会话流里，只列在输入框上方的队列条——否则和已发出的
   * 消息长得一模一样，用户分不清哪条真的送出去了。
   */
  queued: boolean = false;
  queueItemId: string = '';
  /** 用户消息里带的图片（标准 base64）；本地刚发的直接用，历史的按 attachmentId 拉。 */
  images: string[] = [];
  /** 用户消息里附带的文件名（只用于气泡展示，字节已经上传成 receipt）。 */
  fileNames: string[] = [];
  /** 历史图片的附件 id：拿到字节前先占位，下拉时逐张补。 */
  imageAttachmentIds: string[] = [];
  /**
   * 与 `imageAttachmentIds` 一一对应的完整 `ImageAttachmentRef`（JSON 字符串）。
   * 0.2.2+ 的主机 `session/attachment` 必须收到 mediaType/bytes/width/height 并逐项校验，
   * 只给 attachmentId 会被网关判参数不合法；历史记录里本来就存着完整引用，原样回传最稳。
   */
  imageRefs: string[] = [];
  /**
   * 用户消息里带的普通文件（主机只收 png/jpeg/webp/gif，HEIC 之类会落成 file part）。
   * 远端没有读文件字节的接口，所以这里只保留「名称 · 大小」用于展示，至少别把消息吞掉。
   */
  files: string[] = [];
  /**
   * 适配层标记：'bot' 表示这一行由 `BotRow` 投影而来（services/BotChatAdapter）。
   * 渲染时走 Bot 分支，不参与主会话的 streaming / 工具行 / 分叉 / 引用逻辑。
   * 主会话自己产生的行恒为空串。
   */
  origin: string = '';
  /** 以下字段只在 origin === 'bot' 时有值：Bot 行的展示信息，主会话不使用。 */
  botId: string = '';
  botColor: string = '';
  /** Bot 行是否仍在「活」的状态（主机给的 live）：只用于光标与时间戳显隐，不等于 streaming。 */
  botLive: boolean = false;
  /** Bot 行带的历史图片引用（attachmentId），渲染时去 runtime.botImages 里取图。 */
  botImageRefs: string[] = [];
}

/** 失败消息条：只把摘要放进 ArkUI 状态，原始请求留在内存里按 key 找回。 */
export class FailedPromptRow {
  key: string = '';
  text: string = '';
  imageCount: number = 0;
  error: string = '';
}

/** 一次发送请求的完整上下文：失败后可原样重试，也可单独丢弃。 */
interface PromptAttempt {
  harness: HarnessAlphaClient;
  sessionId: string;
  item: ChatItem;
  images: PromptImagePart[];
  files: PromptFilePart[];
  fileNames: string[];
  mode: string;
  failure?: FailedPromptRow;
}

/**
 * Application state machine: login -> devices -> connect -> chat.
 * The UI subscribes via `onUiUpdate` and copies the public fields into @State.
 */
/** commands/execute 的回执是 `{commandId, result:{kind,text}}`，文案在里层。 */
/** 插件版本够不够新：只比三段数字，预发布后缀忽略（0.6.5-rc.1 也算 0.6.5）。 */
function pluginAtLeast(version: string, major: number, minor: number, patch: number): boolean {
  const match = /^(\d+)\.(\d+)\.(\d+)/.exec(version.trim());
  if (match === null) {
    return false;
  }
  const values: number[] = [Number(match[1]), Number(match[2]), Number(match[3])];
  const wanted: number[] = [major, minor, patch];
  for (let i = 0; i < 3; i += 1) {
    if (values[i] > wanted[i]) {
      return true;
    }
    if (values[i] < wanted[i]) {
      return false;
    }
  }
  return true;
}

// 审批、提问使用互不重叠的正整数区间，避开固定的完成通知 ID（101）。
const NOTICE_RANGE: number = 1000000000;
const APPROVAL_NOTICE_BASE: number = 102000;
const QUESTION_NOTICE_BASE: number = APPROVAL_NOTICE_BASE + NOTICE_RANGE;

/** 按业务键把通知 id 散列进指定区间：并发审批/提问各用各的 id，不会互相覆盖。 */
function noticeIdFor(base: number, key: string): number {
  let hash: number = 0;
  for (let i = 0; i < key.length; i++) {
    hash = (hash * 131 + key.charCodeAt(i)) % NOTICE_RANGE;
  }
  return base + hash;
}

function commandReplyText(result: Record<string, Object> | undefined): string {
  if (result === undefined) {
    return '';
  }
  const inner: Record<string, Object> | undefined = asRecord(result['result']);
  if (inner !== undefined) {
    return jsonStr(inner, 'text', '');
  }
  return jsonStr(result, 'text', '');
}

export class AppRuntime {
  private store: SecureStore = new SecureStore();
  /** 应用沙箱目录（导出诊断文件用）。 */
  private filesDir: string = '';
  /** 通知点击回拉用的自身 ability 身份（从 UIAbilityContext 读取，别硬编码包名）。 */
  private notifyBundleName: string = '';
  private notifyAbilityName: string = '';
  /** 同一条通知的发布/撤销串行化：撤销必须排在在途 publish 之后，否则清掉的通知会又冒出来。 */
  private noticeOperations: Map<number, Promise<void>> = new Map<number, Promise<void>>();
  /** 已发过提醒的交互 key -> 通知 id；撤销时按这一条的具体 id 撤。 */
  private attentionNoticeIds: Map<string, number> = new Map<string, number>();
  private config: StoredServerConfig | undefined = undefined;
  private identity: DeviceIdentity | undefined = undefined;
  private credentials: TokenPair | undefined = undefined;
  private core: RemoteClientCore | undefined = undefined;
  private harness: HarnessAlphaClient | undefined = undefined;
  private unsubscribeClose: (() => void) | undefined = undefined;
  /** 预热中的中继通道：还没交给 SecureTransport/Core 就失败时由 teardown 负责关掉，否则会漏一条 socket。 */
  private pendingRelay: RelayTransport | undefined = undefined;
  /** 已交给 Core 的那条中继通道：只为断线时读 closeVerdict（决定要不要继续自动重连）。 */
  private activeRelay: RelayTransport | undefined = undefined;
  /** 系统网络事件（断网/恢复/切网）。 */
  private netMonitor: NetworkMonitor | undefined = undefined;
  /** ArkWeb 里的 WebRTC 桥（LAN 直连用），由页面在 aboutToAppear 时挂进来。 */
  private rtcBridge: RtcBridge | undefined = undefined;
  /** relay-first 认证完成后的带内 WebRTC 升级（remote.transport.upgrade.v1）。 */
  private upgrader: TransportUpgrader | undefined = undefined;
  /** 退回设备列表时保留连接的那台主机；空表示没有保活连接。 */
  keepAliveDeviceId: string = '';
  /** 这次连接最终用的数据面：'' | 'relay' | 'lan' | 'p2p' | 'turn'。 */
  transportLabel: string = '';
  /** 当前链路是否「慢」（中继）：决定加载预算与首屏快照条数。 */
  private slowLink: boolean = false;
  /** 只缓存当前会话向主机读取的附件。空值代表读取中或已失败，避免重复请求。 */
  private attachmentScope: string = '';
  private attachmentCache: Map<string, string> = new Map<string, string>();
  /** 断线时排队的消息（按会话），重连回到该会话后补发。 */
  private queuedSends: QueuedSend[] = [];
  /** 每次发送请求一个 attempt：失败后可独立重试或丢弃，不落盘、不自动重放。 */
  private promptAttempts: Map<string, PromptAttempt> = new Map<string, PromptAttempt>();
  private failureSequence: number = 0;
  /** 还没作答的审批/提问帧，按事件 id 暂存：重连会换新的客户端实例，只有这层活得下来。 */
  private pendingInteractions: Map<string, PendingInteraction> = new Map<string, PendingInteraction>();
  /** 这批待答交互属于哪台主机：换主机就整批作废。 */
  private pendingInteractionsHost: string = '';
  /**
   * 已经提醒过的交互 id。重连补发会把同一条审批重新走一遍 handleFrame，
   * 不去重的话后台每重连一次就再响一遍铃声。
   */
  private notifiedInteractions: Set<string> = new Set<string>();
  /** 历史图片补水已排程（历史是异步帧回来的，不能在 openSession 里只跑一次）。 */
  private imageHydrateScheduled: boolean = false;
  /**
   * 断线后的重连退避：前 6 档快速重试（1→30 秒），之后转长退避（60→300 秒），**永远不放弃**。
   * 用户在电梯里、开会断网一小时，回来时应该自己连上，而不是看到「重连次数用尽」再去点。
   */
  private static readonly RECONNECT_DELAYS_MS: number[] =
    [1000, 2000, 4000, 8000, 15000, 30000, 60000, 120000, 240000, 300000];
  /** 前几档算「快速重连」；超过就进长退避模式（界面照示出来，但继续试）。 */
  private static readonly FAST_RECONNECT_ATTEMPTS: number = 6;
  /** 长退避封顶：5 分钟一次。 */
  private static readonly LONG_RETRY_CAP_MS: number = 300000;
  /** 设备列表页的探测间隔：那边没有下行流量，比会话页放宽到 60 秒。 */
  private static readonly DEVICE_PROBE_IDLE_MS: number = 60000;
  /** 在线状态探测预算（毫秒）：超时按「未知」处理，不挡连接。 */
  private static readonly PRESENCE_BUDGET_MS: number = 4000;
  /** session/list 的单次预算：中继下主机实测 9 秒上下，给足 20 秒再用重试兜底。 */
  private static readonly SESSION_LIST_BUDGET_MS: number = 20000;
  /**
   * 链路「算活着」的最大静默：服务端 25 秒一跳心跳，两个周期没消息就当作可疑。
   * 复用连接、回前台体检都用这个阈值——以前只有 90 秒看门狗，用户早就点不动了。
   */
  private static readonly LINK_STALE_MS: number = 45000;
  /**
   * 建连看门狗（一次连接含握手、能力探测、订阅的总预算）：卡住就判超时，
   * 别让界面永远停在「正在连接」。它是兜底，不是性能预算。
   * 上游 0.6.11 用 30s；我们原来是 12s，主机在跑任务、会话列表大时经常
   * 「握手 12 秒没走完」被误判成失败（日志里 stage=建立加密通道/读取主机信息）。
   */
  private static readonly CONNECT_DEADLINE_MS: number = 30000;
  /**
   * 「换网关重试一次」前的短暂等待：给上一条 socket 一点时间收尾，
   * 也避免在 catch 里同步递归调用 connectDevice（会重入看门狗与 teardown）。
   */
  private static readonly GATEWAY_RETRY_DELAY_MS: number = 300;
  /**
   * 查线路的预算：只是建连前的一次小 JSON 查询，绝不能把 12 秒连接预算吃光。
   * 慢过这个数就按标准地址先连，并把这次算作「查询失败」以便失败时再查。
   */
  private static readonly GATEWAY_DISCOVERY_BUDGET_MS: number = 4000;
  private refreshTimer: number = -1;
  /** In-flight credential renewal. The Server rotates the refresh token on every call and
   *  invalidates every token of this device when a spent one is presented again, so two
   *  concurrent refreshes would log the user out for good. */
  private authPromise: Promise<RemoteServerApi> | undefined = undefined;
  private connectCancelled: boolean = false;
  /** 每次 connectDevice 的代际；旧异步尝试不得触碰新连接的共享状态。 */
  private readonly connectAttempts: ConnectAttemptGuard = new ConnectAttemptGuard();
  private activeConnectAttempt: number = 0;
  /**
   * 「已为哪台主机做过换网关重试」的一次性闸门。
   *
   * 路由失效 → 清缓存 → 立刻换址重试**一次**；重试后再失败就走普通失败/退避路径，
   * 不能在 catch 里自己递归（否则服务端持续回 1013 时会变成热循环）。
   * 连上以后清空，下次断线还能再享受一次即时换址。
   */
  private gatewayRetryDeviceId: string = '';
  /**
   * 下一次连这台主机时直接用标准地址（一次性）。
   *
   * 「缓存命中优先用缓存；失败则回退到标准地址」——缓存里记的是 pro 线路而它连不上时，
   * 重试这一枪不该再去问 Server 要同一个答案，而是直接落到标准地址上。
   */
  private gatewayFallbackDeviceId: string = '';
  /** QR login state: the scanned URL plus the poll timer that watches it. */
  qrUrl: string = '';
  /** Login providers offered by the Server; empty until loaded. */
  providers: OAuthProvider[] = [];
  providerId: string = 'google';
  private qrId: string = '';
  private qrBaseUrl: string = '';
  private qrDeadline: number = 0;
  private qrTimer: number = -1;
  /** 最近一次成功连接的主机，断线自动重连时复用。 */
  private lastDeviceId: string = '';
  /** 会话列表失败后是否已经排过一次自动重试（防抖，别循环）。 */
  private sessionListAutoRetried: boolean = false;
  /** 队列快照/改队列的版本号：晚到的 session/list 不能覆盖刚改过的队列。 */
  private queueRevision: number = 0;
  private queueMutationPending: boolean = false;
  /** 上一次成功拉到的会话列表（按主机记）：抖动时侧栏不要一下清空。 */
  private sessionsSnapshot: HarnessRemoteSession[] = [];
  private sessionsSnapshotHost: string = '';
  /** 在会话页里重连时记下当前会话，连上后直接回到它，不从列表重新挑。 */
  private pendingResumeSessionId: string = '';
  /** 主机能力探测结果缓存：同一版本的主机能力是固定的，重连不必再问一遍（上游 #326 同一思路）。 */
  /** 本次连接探测到的 Host 能力（下载大块/16m 协商等按它决定）；断线清空。 */
  private hostCapabilities: string[] = [];
  private featuresCacheKey: string = '';
  private featuresCacheValue: RemoteHostFeatures | undefined = undefined;
  private reconnectAttempt: number = 0;
  private reconnectTimer: number = -1;
  /** 退避耗尽后仍允许「网络恢复/回前台」再试一轮，否则用户只能手点或杀进程。 */
  private reconnectExhausted: boolean = false;
  /** 长退避模式：快速重连用尽后每 60→300 秒再试一次，不再交回用户。 */
  private longRetryMode: boolean = false;
  /** 下次自动重连的计划时刻（0 = 没有安排）：诊断面板算倒计时用。 */
  private nextRetryAt: number = 0;
  /** 回前台探针：正在跑的标志 + 上次发出的时刻（onPageShow 可能连发，做 3 秒去抖）。 */
  private foregroundProbeInFlight: boolean = false;
  private lastForegroundProbeAt: number = 0;
  /** 「等主机重新上线」的起始时刻（0 = 不在等）；此状态下不消耗重连次数，最多等 90 秒。 */
  private offlineWaitSince: number = 0;
  /**
   * 这次的失败是「恢复尝试」触发的：即使 reconnectAttempt 被清零，
   * connectDevice 的 catch 也必须继续按退避排下一次，否则网络刚回来那一下没连上就彻底停了。
   */
  private autoRecovering: boolean = false;
  /** 当前这次连接的看门狗（CONNECT_DEADLINE_MS 到点判超时）。 */
  private connectDeadlineTimer: number = -1;
  /** 主机技能（skills/list 的结果）：Bot 面板「技能」入口用。 */
  hostSkills: HostSkill[] = [];
  /** 拉技能失败的原因（空串=没失败）。 */
  hostSkillsError: string = '';

  /** 系统网络是否掉过（掉过之后要把链路当作可疑，别信「WebSocket 还开着」）。 */
  private awaitingNetwork: boolean = false;
  /** 用户主动断开/退出登录后，本次运行内别再自动连。 */
  private autoConnectSuppressed: boolean = false;
  /** 掉网 8 秒后主动判死的那次定时器。 */
  private netLossTimer: number = -1;
  /**
   * 空闲多久才值得探一次：服务端心跳 25 秒一跳，超过 35 秒没动静
   * 说明至少漏了一拍（正常情况永远探不到，不产生额外流量）。
   */
  private static readonly PROBE_IDLE_MS: number = 35000;
  /** 探测间隔：每 5 秒看一次要不要探，不空转。 */
  private static readonly PROBE_TICK_MS: number = 5000;
  /** 最近一次拉会话列表的失败原因（复用时判定「链路是不是真的死了」用）。 */
  private lastListError: Object | undefined = undefined;
  /** 应用层心跳探测：空闲一段时间就主动要一个回包，把「静默判死」从 45~90 秒压到 20 秒级。 */
  private probeTimer: number = -1;
  private probeInFlight: boolean = false;
  /** 最近一次「测延迟」结果（毫秒）；-1 表示没测过。 */
  latencyMs: number = -1;
  latencyAt: number = 0;
  /** 是否正在测延迟（按钮转圈用）。 */
  latencyTesting: boolean = false;
  /** 精简历史：主机把历史里的工具参数/输出转摘要，省流量、首屏更快。 */
  compactHistory: boolean = false;
  /** 已发送文本里的 Key/Token 默认打码（点气泡可看原文）。 */
  secretMask: boolean = true;
  /** 连接方式：0 自动 / 1 TURN 优先 / 2 仅服务器中继（设置页可切换）。 */
  transportPreference: number = TRANSPORT_AUTO;
  /**
   * 上一次在「读取主机能力」阶段超时 → 下一次强制只用服务器中继。
   * P2P/TURN 建链成功但数据不通时，重连只会重复同样的失败，必须换一条路。
   */
  private relayFallback = false;
  /** 本轮开始时刻/步数：用来看「这一轮跑了多久、走了几步」。 */
  private turnStartedAt: number = 0;
  private turnSteps: number = 0;
  /** 上一轮结束后展示的摘要（步数/耗时/用量），空串表示还没跑完一轮。 */
  lastTurnSummary: string = '';
  /** 稳定性统计（诊断面板 + 落盘日志用）。 */
  private connectCount: number = 0;
  private disconnectCount: number = 0;
  /** 这条链路是否已经记过一次断线（一条链路只记一次，避免 close/判死重复累加）。 */
  private linkDownNoted: boolean = false;
  /** 「已恢复连接 · 用时 Xs」提示显示到什么时候（0=不显示）。 */
  recoveredNoticeUntil: number = 0;
  /** 可达性探测在飞（net-available 后先探再连，避免重复探测）。 */
  private netProbeInFlight: boolean = false;
  /** 断线原因归类（'link-silent' / '4003' / 'unknown'…），诊断里直接看哪类最多。 */
  private disconnectReasons: Map<string, number> = new Map<string, number>();
  private connectedAt: number = 0;
  private lastDisconnectAt: number = 0;
  private lastRecoveryMs: number = -1;
  /** 错误条上「重试」按钮的文案与要重跑的动作：失败时登记，成功或手动关闭时清掉。 */
  private retryText: string = '';
  private retryAction: (() => void) | undefined = undefined;

  phase: string = PHASE_BOOT;
  busy: boolean = false;
  busyAction: string = '';
  errorMsg: string = '';
  /** true = 发送走 steer（插话打断当前轮），false = 排队到本轮之后。 */
  steerMode: boolean = false;
  /** 会话搜索结果；null 表示未在搜索。 */
  searchResults: HarnessRemoteSession[] | undefined = undefined;
  /** 当前会话的上下文占用百分比（0 表示未知）。 */
  contextPercent: number = 0;
  /**
   * 智能体团队协作（对齐上游 0.6.9）：以 Host 的 `agentTeam` 投影为准。
   * checked=false 表示还没探测完（面板显示「读取中…」），不要当成不支持。
   */
  agentTeamChecked: boolean = false;
  agentTeamSupported: boolean = false;
  agentTeamEnabled: boolean = false;
  agentTeamMembers: number = 0;
  agentTeamTasks: number = 0;
  /** 切换请求在飞：面板上的开关先禁用，避免连点。 */
  agentTeamToggling: boolean = false;
  /** 当前会话的权限预设；空表示未从主机读到。 */
  permissionPreset: string = '';
  /** 主机上可切换的权限预设名（来自 /permission 回执，拿不到用内置三项）。 */
  permissionOptions: string[] = [];
  /** 文件浏览：当前目录路径与条目。 */
  browsePath: string = '';
  directoryEntries: DirectoryEntry[] = [];
  /** 当前浏览目录的绝对路径（主机 directoryPicker/list 返回；拿不到就是空串）。 */
  browseAbsPath: string = '';
  /** 主机是否声明可在浏览目录下新建子目录（directoryPicker/list 的 canCreateDirectory）。 */
  canCreateDirectory: boolean = false;
  /** Host 上的工作区列表。 */
  workspaces: HarnessWorkspace[] = [];
  /** 新建会话时使用的工作区；空表示沿用当前会话的 cwd。 */
  selectedWorkspaceId: string = '';
  /** 可选模型列表（来自主机模型目录）。 */
  modelOptions: ModelOption[] = [];
  /** 当前模型展示名；空表示未知。 */
  currentModelLabel: string = '';
  /** 当前模型完整选择（面板显示与高亮用）。 */
  currentModelProvider: string = '';
  currentModelEffort: string = '';
  modelCatalogLoaded: boolean = false;
  /** 斜杠命令候选（主机清单 + 内置兜底）。 */
  slashCommands: SlashCommand[] = [];
  /** 模型目录的原始结构，交给 UI 按需解析。 */
  modelCatalogRaw: Record<string, Object> = {};
  /** 自动重连状态文案；空字符串表示没有正在进行的重连。 */
  reconnectStatus: string = '';
  /** true = 断线后正在会话页里等重连（短抖动不把用户踢回设备列表）。 */
  reconnecting: boolean = false;
  /** 最近的链路事件（环形，最多 20 条），诊断面板直接看，不用连电脑抓 hilog。 */
  linkEvents: string[] = [];
  /** 当前会话的定时任务列表（schedule/list）。 */
  schedules: HarnessSchedule[] = [];
  /** 定时任务投递历史（面板打开某条时才拉）。 */
  scheduleHistory: HarnessScheduleDelivery[] = [];
  scheduleHistoryId: string = '';
  schedulesLoading: boolean = false;
  /** 该主机是否导出 `schedule/*`：老插件会回「no active Remote method exports this endpoint」。 */
  schedulesSupported: boolean = true;
  serverUrl: string = '';
  email: string = '';
  devices: RemoteHostDevice[] = [];
  sessions: HarnessRemoteSession[] = [];
  /** True when the session list failed to load; the chat shows a retry entry point. */
  sessionsLoadFailed: boolean = false;
  messages: ChatItem[] = [];
  generating: boolean = false;
  currentSessionId: string = '';
  /** 当前会话是否还有更早的历史可翻（session/page 的 hasMore）。 */
  historyHasMore: boolean = false;
  /** 正在翻更早历史，防连点。 */
  loadingOlderHistory: boolean = false;
  /** 已加载历史里最早的 seq，session/page 的 beforeSeq 用它。 */
  private oldestHistorySeq: number = -1;
  /** 会话历史本地缓存（按最近使用淘汰），用于切换会话时立刻出内容 */
  private historyCache: Map<string, ChatItem[]> = new Map<string, ChatItem[]>();
  private historyOrder: string[] = [];
  /** 最近一次见到的真实工作区路径；新建会话时用它，避免传空 cwd */
  private lastSessionCwd: string = '';
  currentSessionTitle: string = '';
  connectedHostName: string = '';
  connectedDeviceId: string = '';
  /** User-defined display names for host devices, keyed by deviceId. */
  deviceAliases: Record<string, string> = {};
  /** Theme preference: 0 = follow system, 1 = light, 2 = dark. */
  themeMode: number = 0;
  /** 主题着色（配色预设）：0 默认 · 1 深海 · 2 森林 · 3 暖沙 · 4 玫紫 · 5 靛蓝 · 6 石墨 · 7 青瓷 · 8 琥珀 · 9 樱粉 */
  themeTint: number = 0;
  /** 设备列表是否隐藏离线主机（对齐上游 0.6.9，本机持久化）。 */
  hideOfflineHosts: boolean = false;
  /** 聊天排版：字号档位 0 小 / 1 标准 / 2 大。 */
  chatFontStep: number = 1;
  /** 聊天排版：行距档位 0 紧凑 / 1 标准 / 2 宽松。 */
  chatLeadingStep: number = 1;
  /** 桌宠（鲸娘）开关。 */
  petEnabled: boolean = true;
  /** 当前连接的 Gateway（终端等功能要用它开流）。 */
  private activeGateway: RemoteGateway | undefined = undefined;
  private terminalSession: TerminalSession | undefined = undefined;
  private terminalAttachment: TerminalAttachment | undefined = undefined;

  /** 首页（设备列表）那张会呼吸的立绘是否显示。 */
  homeMascotEnabled: boolean = true;
  /** 自定义首页立绘（压缩后的 JPEG base64）；空 = 用内置资源图。 */
  homeMascotImage: string = '';
  /** 桌宠「完成」动作只亮一会儿，记录时刻。 */
  petDoneAt: number = 0;
  /** 鱼娘临时要说的话（事件触发，优先于状态台词），到期自动失效。 */
  private petSpeech: string = '';
  private petSpeechUntil: number = 0;

  /** 长任务陪伴：这一轮超过 30 秒就提醒一次（每轮只提醒一次）。 */
  private longTaskSaid: boolean = false;

  /** 每一轮检查一次是否已经跑太久；由定时器或事件顺带调用。 */
  checkLongTask(): void {
    if (!this.generating || this.longTaskSaid || this.turnStartedAt <= 0) {
      return;
    }
    if (Date.now() - this.turnStartedAt > 30000) {
      this.longTaskSaid = true;
      this.sayPet('这个有点久，我盯着呢', 8000);
    }
  }

  /** 让鱼娘说一句（事件驱动），ms 后回到状态台词。 */
  sayPet(text: string, ms: number): void {
    this.petSpeech = text;
    this.petSpeechUntil = Date.now() + ms;
  }

  /** 鱼娘此刻该说的话：事件台词优先，其次按状态 + 轮换取一句。 */
  petLine(tick: number): string {
    if (this.petSpeech.length > 0 && Date.now() < this.petSpeechUntil) {
      return this.petSpeech;
    }
    const state: string = this.petState();
    if (state === 'working') {
      return this.petLooksLikeCoding()
        ? ['正在敲代码，马上好', '别催别催，这个活有点难', '等我捋捋这段代码',
           '这段有点绕，我仔细看看', '马上改完，别急'][tick % 5]
        : ['让我想想…', '再等等，马上就好了', '这个我得琢磨一下',
           '快好了，让我理一理', '在想一个靠谱的办法'][tick % 5];
    }
    if (state === 'waiting') {
      return '你看一眼嘛，卡在确认上了';
    }
    if (state === 'done') {
      return '完工啦，好开心！';
    }
    return ['鱼娘待命中', '等你派活', '我在呢，随时喊我', '闲着也是闲着'][tick % 4];
  }

  /** 最近几条工具调用里有没有写代码/跑命令（决定鱼娘说“敲代码”还是“让我想想”）。 */
  petLooksLikeCoding(): boolean {
    let seen: number = 0;
    for (let i = this.messages.length - 1; i >= 0 && seen < 6; i--) {
      const item: ChatItem = this.messages[i];
      if (item.kind !== 'tool') {
        continue;
      }
      seen += 1;
      const name: string = item.toolName.toLowerCase();
      if (name.indexOf('write') >= 0 || name.indexOf('edit') >= 0 || name.indexOf('patch') >= 0
        || name.indexOf('bash') >= 0 || name.indexOf('shell') >= 0 || name.indexOf('apply') >= 0) {
        return true;
      }
    }
    return false;
  }
  /** 会话输入草稿（sessionId -> 文本）。 */
  drafts: Record<string, string> = {};
  /** 本地提示词库。 */
  prompts: string[] = [];
  /** 主机侧的归档 / 置顶集合（workspace/follow baseline 与归档、置顶回执同步）。 */
  archivedSessionIds: string[] = [];
  pinnedSessionIds: string[] = [];
  /** 分栏布局里会话栏的宽度（vp）；0 = 用默认比例。 */
  splitWidth: number = 0;
  /** 会话列表密度：0 自动 / 1 紧凑 / 2 超紧凑。 */
  layoutDensity: number = 0;
  /** 超宽窗口是否显示右侧「会话详情」栏。 */
  showInspector: boolean = true;
  /** 会话收藏与最近访问（sessionId 列表）。 */
  favoriteSessions: string[] = [];
  recentSessions: string[] = [];
  /** 完成通知开关（默认开），以及 App 是否在后台——只有后台才值得打扰。 */
  /** busy 的起始时间，用于泄漏自愈。 */
  private busySince: number = 0;
  /** 切换服务器时用的独立锁：不再共用 busy，避免别处的 busy 把切换挡回去。 */
  switchingServer: boolean = false;
  switchingTo: string = '';
  notificationsEnabled: boolean = true;
  /** 系统层面这条 App 的通知是否被允许（和上面的用户开关是两回事：系统关了照样发不出去）。 */
  systemNotificationEnabled: boolean = false;
  /** 是否已经查过一次系统通知状态（没查过就别在诊断里冒充「已关闭」）。 */
  notificationStateChecked: boolean = false;
  /** 上一次通知发布失败的错误码（'' = 没失败过）。 */
  notificationLastError: string = '';
  /** 通知点进来要打开的会话：EntryAbility 拿到 want 参数先放这儿，界面切过去后清掉。 */
  private pendingOpenSessionId: string = '';
  /** 外部送进来的内容（分享/拖拽）：界面在聊天页时取走。 */
  private pendingExternalInput: ExternalInput = new ExternalInput();
  /** 快捷方式「新建会话」/「待确认」的待办标记（等连上并进聊天页再处理）。 */
  private pendingNewSessionRequest: boolean = false;
  private pendingAttentionRequest: boolean = false;
  /** 服务卡片的摘要文件写入防抖计时器。 */
  private formSummaryTimer: number = -1;
  appBackground: boolean = false;
  /** 系统网络是否可用（断网时立刻把 UI 变灰，而不是等 socket 自己断）。 */
  networkOnline: boolean = true;
  /** 当前承载名：'Wi-Fi' | '移动数据' | '有线网络' | '无网络' | ''（未知）。 */
  networkType: string = '';
  /** 文件预览：主机上某个文本文件的内容。 */
  filePreviewPath: string = '';
  filePreviewText: string = '';
  filePreviewError: string = '';
  filePreviewLoading: boolean = false;
  /** Language preference: 0 = follow system, 1 = Chinese, 2 = English. */
  languageMode: number = 0;
  /** 文字大小档位：0 小 / 1 标准 / 2 大 / 3 特大（对应 0.9 / 1.0 / 1.15 / 1.3 倍）。 */
  textScaleMode: number = 1;
  /** 已保存的服务器/账号登录态（一键切换，不用重输密码）。 */
  profiles: SavedProfile[] = [];
  /** 设备身份读不出来（安全存储不可用）时置位，解锁回到前台后自动重试。 */
  identityBlocked: boolean = false;
  /** 服务端下发的 ICE 配置（空串表示没有），将来给 RtcBridge.startOffer 用。 */
  iceServersJson: string = '';
  /** 连接过程中的阶段文案（连接页显示，让等待有进度感）。 */
  connectStage: string = '';
  /** System dark-mode flag, kept fresh by EntryAbility configuration updates. */
  systemDark: boolean = false;
  /** System orientation flag, kept fresh by EntryAbility configuration updates. */
  systemLandscape: boolean = false;
  onUiUpdate: (() => void) | undefined = undefined;

  notify(): void {
    // 通知前按状态收敛一次轮询（断线/离开会话页自动停，回来自动恢复）
    this.ensureBotPolling();
    this.scheduleFormSummary();
    const callback: (() => void) | undefined = this.onUiUpdate;
    if (callback !== undefined) {
      callback();
    }
  }

  /**
   * 服务卡片数据：把「连接/会话/待确认/生成中」摘要写到沙箱文件，FormExtensionAbility
   * 定时刷新时读它（卡片进程与 UI 进程不共享内存，文件是最简单的桥）。
   */
  private scheduleFormSummary(): void {
    if (this.filesDir.length === 0 || this.formSummaryTimer >= 0) {
      return;
    }
    this.formSummaryTimer = setTimeout(() => {
      this.formSummaryTimer = -1;
      this.writeFormSummary();
    }, 800);
  }

  private writeFormSummary(): void {
    try {
      const pending: number = this.pendingInteractions.size;
      let pendingSession: string = '';
      this.pendingInteractions.forEach((entry: PendingInteraction) => {
        if (pendingSession.length > 0) {
          return;
        }
        pendingSession = jsonStr(entry.frame.payload, 'sessionId', '');
      });
      const record: Record<string, Object> = {
        'title': this.currentSessionTitle.length > 0 ? this.currentSessionTitle
          : (this.connectedHostName.length > 0 ? this.connectedHostName : 'DSH 远程'),
        'pending': pending,
        'generating': this.generating ? 1 : 0,
        'connected': this.core !== undefined ? 1 : 0,
        'sessionId': this.currentSessionId,
        'pendingSession': pendingSession,
        'updated': Date.now()
      };
      const file = fileIo.openSync(this.filesDir + '/form_summary.json',
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, JSON.stringify(record));
      } finally {
        fileIo.closeSync(file);
      }
    } catch (error) {
      // 卡片是附属功能，写失败不影响主流程
    }
  }

  /** Whether the UI should render the dark palette. */
  isDark(): boolean {
    return this.themeMode === 2 || (this.themeMode === 0 && this.systemDark);
  }

  /** Persist and apply a new theme preference. */
  /** 思考时是否用字符雨动效（关掉就是安静的静态思考文本）。 */
  thinkAnim: boolean = true;

  setThinkAnim(enabled: boolean): void {
    this.thinkAnim = enabled;
    this.store.saveThinkAnim(enabled);
    this.notify();
  }

  setPetEnabled(enabled: boolean): void {
    this.petEnabled = enabled;
    this.store.savePet(enabled);
    this.notify();
  }

  setHomeMascotImage(base64: string): void {
    this.homeMascotImage = base64;
    this.store.saveHomeMascotImage(base64);
    this.notify();
  }

  setHomeMascotEnabled(enabled: boolean): void {
    this.homeMascotEnabled = enabled;
    this.store.saveHomeMascot(enabled);
    this.notify();
  }

  /** 桌宠状态：'working' 干活 · 'waiting' 等你确认 · 'done' 刚做完 · 'idle' 待命。 */
  petState(): string {
    if (this.generating) {
      return 'working';
    }
    for (const item of this.messages) {
      if (item.kind === 'approval' && item.approvalOutcome.length === 0) {
        return 'waiting';
      }
      if (item.kind === 'question' && item.questionOutcome.length === 0) {
        return 'waiting';
      }
    }
    if (this.petDoneAt > 0 && Date.now() - this.petDoneAt < 4000) {
      return 'done';
    }
    return 'idle';
  }

  setThemeTint(tint: number): void {
    this.themeTint = tint;
    this.store.saveThemeTint(tint);
    this.notify();
  }

  setHideOfflineHosts(hidden: boolean): void {
    this.hideOfflineHosts = hidden;
    this.store.saveHideOffline(hidden);
    this.notify();
  }

  /** 聊天字号：0 小（0.9×）/ 1 标准 / 2 大（1.15×）。 */
  setChatFontStep(step: number): void {
    const next: number = step < 0 ? 0 : (step > 2 ? 2 : step);
    this.chatFontStep = next;
    this.store.saveChatFontStep(next);
    this.notify();
  }

  chatFontScale(): number {
    if (this.chatFontStep === 0) {
      return 0.9;
    }
    if (this.chatFontStep === 2) {
      return 1.15;
    }
    return 1;
  }

  /** 聊天行距：0 紧凑（1.35）/ 1 标准（1.5）/ 2 宽松（1.7）。 */
  setChatLeadingStep(step: number): void {
    const next: number = step < 0 ? 0 : (step > 2 ? 2 : step);
    this.chatLeadingStep = next;
    this.store.saveChatLeadingStep(next);
    this.notify();
  }

  chatLineHeightFactor(): number {
    if (this.chatLeadingStep === 0) {
      return 1.35;
    }
    if (this.chatLeadingStep === 2) {
      return 1.7;
    }
    return 1.5;
  }

  setThemeMode(mode: number): void {
    this.themeMode = mode;
    const saving: Promise<void> = this.store.saveThemeMode(mode);
    saving.catch((error: Error) => {
      logError('save themeMode failed');
    });
    this.notify();
  }

  /** Persist and apply a new language preference (the UI re-renders through notify). */
  setLanguageMode(mode: number): void {
    this.languageMode = mode;
    this.applyLanguage();
    const saving: Promise<void> = this.store.saveLanguageMode(mode);
    saving.catch((error: Error) => {
      logError('save languageMode failed');
    });
    this.notify();
  }

  /** 文字大小倍数。 */
  textScale(): number {
    if (this.textScaleMode === 0) {
      return 0.9;
    }
    if (this.textScaleMode === 2) {
      return 1.15;
    }
    if (this.textScaleMode === 3) {
      return 1.3;
    }
    return 1;
  }

  /** 持久化并应用新的文字大小档位。 */
  setTextScaleMode(mode: number): void {
    this.textScaleMode = mode;
    const saving: Promise<void> = this.store.saveTextScale(mode);
    saving.catch((error: Error) => {
      logError('save textScale failed');
    });
    this.notify();
  }

  /** Push the effective language into the module-level translator. */
  applyLanguage(): void {
    setEnglish(resolveEnglish(this.languageMode, systemEnglish()));
  }

  /** Called by EntryAbility when the system dark mode changes. */
  setSystemDark(dark: boolean): void {
    if (this.systemDark !== dark) {
      this.systemDark = dark;
      this.notify();
    }
  }

  /** Called by EntryAbility when the system orientation changes. */
  setSystemLandscape(landscape: boolean): void {
    if (this.systemLandscape !== landscape) {
      this.systemLandscape = landscape;
      this.notify();
    }
  }

  /** Persisted user-defined display name for a device, or its server name. */
  deviceDisplayName(device: RemoteHostDevice): string {
    const alias: string | undefined = this.deviceAliases[device.deviceId];
    if (alias !== undefined && alias.length > 0) {
      return alias;
    }
    return device.name;
  }

  /** Display name for the currently connected host; alias wins over server name. */
  connectedHostDisplayName(): string {
    const id: string = this.connectedDeviceId;
    if (id.length > 0) {
      const alias: string | undefined = this.deviceAliases[id];
      if (alias !== undefined && alias.length > 0) {
        return alias;
      }
    }
    return this.connectedHostName;
  }

  /** Set (or clear, when empty) the local alias of a device and persist it. */
  setDeviceAlias(deviceId: string, name: string): void {
    const trimmed: string = name.trim();
    const next: Record<string, string> = {};
    for (const key of Object.keys(this.deviceAliases)) {
      if (key !== deviceId) {
        next[key] = this.deviceAliases[key];
      }
    }
    if (trimmed.length > 0) {
      next[deviceId] = trimmed;
    }
    this.deviceAliases = next;
    const saving: Promise<void> = this.store.saveDeviceAliases(next);
    saving.catch((error: Error) => {
      logError('save aliases failed');
    });
    this.notify();
  }

  async bootstrap(context: common.Context): Promise<void> {
    if (this.phase !== PHASE_BOOT) {
      return;
    }
    try {
      this.filesDir = context.filesDir;
    } catch (error) {
      this.filesDir = '';
    }
    try {
      const abilityContext: common.UIAbilityContext = context as common.UIAbilityContext;
      this.notifyBundleName = abilityContext.abilityInfo.bundleName;
      this.notifyAbilityName = abilityContext.abilityInfo.name;
    } catch (error) {
      this.notifyBundleName = '';
      this.notifyAbilityName = '';
    }
    LinkLog.init(context);
    this.startNetworkMonitor();
    this.startLinkProbe();
    try {
      await initClientVersion();
      await this.store.init(context);
      this.config = await this.store.loadConfig();
      this.identity = await this.store.loadOrCreateIdentity();
      this.credentials = await this.store.loadCredentials();
      this.deviceAliases = this.store.loadDeviceAliases();
      this.themeMode = this.store.loadThemeMode();
      this.themeTint = this.store.loadThemeTint();
      this.hideOfflineHosts = this.store.loadHideOffline();
      this.chatFontStep = this.store.loadChatFontStep();
      this.chatLeadingStep = this.store.loadChatLeadingStep();
      this.petEnabled = this.store.loadPet();
      this.thinkAnim = this.store.loadThinkAnim();
    this.homeMascotEnabled = this.store.loadHomeMascot();
    this.homeMascotImage = this.store.loadHomeMascotImage();
      this.languageMode = this.store.loadLanguageMode();
      this.textScaleMode = this.store.loadTextScale();
      this.splitWidth = this.store.loadSplitWidth();
      this.layoutDensity = this.store.loadLayoutDensity();
      this.showInspector = this.store.loadShowInspector();
      this.compactHistory = this.store.loadCompactHistory();
      this.secretMask = this.store.loadSecretMask();
      this.transportPreference = this.store.loadTransportPreference();
    this.wallpaper = this.store.loadWallpaper();
    this.wallpaperDim = this.store.loadWallpaperDim();
    this.webConsoleUrl = this.store.loadWebConsoleUrl();
      this.profiles = this.store.loadProfiles();
      this.drafts = this.store.loadDrafts();
      this.prompts = this.store.loadPrompts();
      const meta: Record<string, string[]> = this.store.loadSessionMeta();
      this.favoriteSessions = meta['favorites'] !== undefined ? meta['favorites'] : [];
      this.recentSessions = meta['recents'] !== undefined ? meta['recents'] : [];
      this.applyLanguage();
    } catch (error) {
      const text: string = errorMessage(error);
      this.errorMsg = text;
      this.identityBlocked = text.indexOf('设备身份读取失败') >= 0;
      this.phase = PHASE_SETUP;
      this.notify();
      return;
    }
    const config: StoredServerConfig | undefined = this.config;
    if (config !== undefined) {
      this.serverUrl = config.baseUrl;
      this.email = config.email;
    }
    if (this.config !== undefined && this.credentials !== undefined && this.identity !== undefined) {
      this.phase = PHASE_DEVICES;
      this.notify();
      const lastHost: string = this.store.loadLastHost();
      if (lastHost.length > 0 && !this.autoConnectSuppressed) {
        // 上次连着主机：启动后直接连它，不用每次手点「连接」。
        // 失败照常落到设备列表 + 重试按钮，不影响用户重新选主机。
        logInfo('auto-connect last host ' + lastHost);
        LinkLog.write('conn', '启动后自动连接上次的主机 ' + lastHost);
        setTimeout(() => {
          if (this.phase === PHASE_DEVICES && this.core === undefined) {
            this.connectDevice(lastHost).catch((error: Error) => {
              logWarn('auto connect failed');
            });
          }
        }, 400);
      }
      this.refreshDevices();
      return;
    }
    this.phase = PHASE_SETUP;
    this.notify();
  }

  async login(baseUrl: string, email: string, password: string,
    challenge: string = '', code: string = ''): Promise<string | undefined> {
    if (this.busy) {
      return undefined;
    }
    this.setBusy(true);
    this.errorMsg = '';
    this.notify();
    try {
      const normalized: string = normalizeServerUrl(baseUrl);
      const api: RemoteServerApi = new RemoteServerApi(normalized);
      await api.health();
      const account: AccountLoginResult = challenge.length > 0
        ? await api.verifyAccountLogin(challenge, code)
        : await api.loginAccount(email, password);
      if (account.challenge.length > 0) {
        // 账号开了两步验证：把挑战交回界面，等用户输入验证码/恢复码
        this.setBusy(false);
        this.notify();
        return account.challenge;
      }
      const identity: DeviceIdentity = await this.store.loadOrCreateIdentity();
      const tokens: TokenPair = await api.registerDevice(identity, account.token);
      const config: StoredServerConfig = new StoredServerConfig();
      config.baseUrl = normalized;
      config.email = email.trim();
      await this.store.saveConfig(config);
      await this.store.saveCredentials(tokens);
      this.config = config;
      this.identity = identity;
      this.credentials = tokens;
      this.serverUrl = config.baseUrl;
      this.email = config.email;
      this.phase = PHASE_DEVICES;
      this.setBusy(false);
      await this.rememberProfile();
      this.notify();
      await this.refreshDevices();
      return undefined;
    } catch (error) {
      this.errorMsg = errorMessage(error);
    }
    this.setBusy(false);
    this.notify();
    return undefined;
  }

  /** DS-Bot 目录（机器人 + 群组）；主机没装 DS-Bot 时抛 BOT_NOT_INSTALLED。 */
  async fetchBotCatalog(): Promise<BotCatalogRow[]> {
    const core: RemoteClientCore | undefined = this.core;
    if (core === undefined) {
      throw new Error('尚未连接主机');
    }
    const body: Record<string, Object | null> = { 'endpoint': 'state', 'payload': null };
    const request: Record<string, Object> = { 'route': 'api/bot', 'body': body };
    const value: Object = await core.rpc('plugin.route.call', request);
    return parseBotCatalog(value);
  }

  // ——— DS-Bot（阶段一：目录 → 会话 → 收发 → 任务状态） ———

  /** 最近一次 state 原文（设置页要用 providers/connectors/secrets/imStatus）。 */
  private botStateRaw: Record<string, Object> = {};

  /** 队伍快照（机器人 / 群 / 待办 / 跑着的活）。 */
  botTeam: BotTeam = new BotTeam();
  /** 当前打开的是 `bot` 还是 `room`。 */
  botTargetKind: string = '';
  botTargetId: string = '';
  botTargetName: string = '';
  /** 发消息用的 sessionId（Bot 私聊段或群自己的会话）。 */
  botTargetSession: string = '';
  botRows: BotRow[] = [];
  /**
   * 会话是否在跑。
   * 主机私聊 `chat` 不回 running（只有群聊回），所以这里 = 主机值 || 轮询到的
   * `state.work.turns` 里有当前会话。见 applyBotRunning()。
   */
  botRunning: boolean = false;
  /** 主机 chat 页自己回的 running（将来主机补上就直接用）。 */
  private botRunningHost: boolean = false;
  /** 每 2 秒随 state 回来的「哪个会话有一轮在跑」：sessionId → 开始时间。 */
  private botTurns: Record<string, number> = {};
  botSpeaking: string = '';
  botLoading: boolean = false;
  botSending: boolean = false;
  botError: string = '';
  /**
   * 最近一次失败的 Bot 操作，供会话里的「重试」卡片复用：
   *   'send' → 重新发 botFailureText；'load' → 重拉当前页；'' → 没有可复用的操作。
   * 只记文本不记图片/附件：附件 base64 常驻内存代价太大，而且需求只要求重发上一条文本。
   */
  botFailureOp: string = '';
  botFailureText: string = '';
  botHasMore: boolean = false;
  private botCursor: Record<string, Object> | null = null;
  /**
   * 还没被主机回显的本地行，按目标（bot/room id）保存。
   * 主机 send 是「排队」语义：消息可能几分钟后才出现在会话里，
   * 这期间退出再进来，本地那条不能丢（丢了就像“发出去不见了”）。
   */
  private botPendingEcho: Record<string, BotRow[]> = {};
  /** 待回显行是否已经从沙箱读回。 */
  private botEchoLoaded: boolean = false;
  /** 空段自动往回翻的次数上限（防死循环）。 */
  private botAutoBack: number = 0;
  /** 是否用「加载更早」翻过历史：翻过之后轮询不能再整页替换、清游标。 */
  private botOlderLoaded: boolean = false;
  /** 「保留已翻历史」日志上次的行数：轮询每 2 秒重复同一件事时不重复记。 */
  private botKeptLogged: number = 0;
  private botPollTimer: number = -1;
  private botPollBusy: boolean = false;

  /** 连上主机后跑一次 DS-Bot 自检（排查「目录空/报错」时用；正常不打扰用户）。 */
  private botProbeDone: boolean = false;

  private probeBotTeam(): void {
    if (this.botProbeDone) {
      return;
    }
    this.botProbeDone = true;
    this.botClient()?.state().then((team: BotTeam) => {
      LinkLog.write('bot', '自检 bots=' + team.bots.length + ' rooms=' + team.rooms.length
        + ' approvals=' + team.approvals.length + ' questions=' + team.questions.length
        + ' views=' + team.views.length + ' tasks=' + team.tasks.length
        + ' running=' + (team.workBots.length + team.workAgents.length
          + Object.keys(team.workRooms).length) + ' turns=' + Object.keys(team.turns).length);
    }).catch((error: Object) => {
      LinkLog.write('bot', '自检失败 ' + errorMessage(error));
    });
  }

  private botClient(): BotApi | undefined {
    const core: RemoteClientCore | undefined = this.core;
    return core === undefined ? undefined : new BotApi(core);
  }

  /** 拉一次队伍（目录页用）。 */
  async refreshBotTeam(): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      throw new Error('尚未连接主机');
    }
    this.botStateRaw = await api.call('state', null);
    this.botTeam = parseBotTeam(this.botStateRaw);
    this.botTurns = this.botTeam.turns;
    this.applyBotRunning();
    this.notify();
    this.ensureBotAvatars(this.botTeam.bots).catch(() => undefined);
  }

  /** 打开一个 Bot 私聊或群聊，并加载最新一页。 */
  async openBotTarget(kind: string, id: string, name: string, sessionId: string): Promise<void> {
    this.botTargetKind = kind;
    this.botTargetId = id;
    this.botTargetName = name;
    this.botTargetSession = sessionId;
    this.botRows = [];
    this.botCursor = null;
    this.botAutoBack = 0;
    this.botHasMore = false;
    this.botOlderLoaded = false;
    this.botKeptLogged = 0;
    this.botError = '';
    this.clearBotFailure();
    this.botLoading = true;
    this.botRunningHost = false;
    this.sideOpen = false;
    this.sidePairs = [];
    this.sideBusy = false;
    this.applyBotRunning();
    // 首屏加载期间占住轮询闸门：notify() 会确保轮询启动，不占住的话首屏与第一跳轮询
    // 会并发两次 chat（两个响应都写 botRows，白跑一次）。
    this.botPollBusy = true;
    this.notify();
    LinkLog.write('bot', '打开 ' + kind + ' id=' + id + ' session=' + (sessionId.length > 0 ? '有' : '无'));
    try {
      await this.refreshBotTeam();
      await this.loadBotPage(false);
      this.restorePendingEcho();
      this.startBotPolling();
      LinkLog.write('bot', '打开完成 rows=' + this.botRows.length
        + ' running=' + (this.botRunning ? '1' : '0'));
    } catch (error) {
      this.botError = errorMessage(error);
      this.recordBotFailure('load');
      LinkLog.write('bot', '打开失败 ' + this.botError);
    } finally {
      this.botLoading = false;
      this.botPollBusy = false;   // 放开轮询闸门，这时首屏已经就位
      this.notify();
    }
  }

  /**
   * 重算「这个会话是否在跑」。
   * 主机 chat 页没有 running 字段时，用 `state.work.turns` 里有没有当前会话兜底；
   * 主机以后补了 running，两者取或，谁先到都算（最多差一个 2 秒轮询周期）。
   */
  /** 1520 → 1.5 KB，给附件行用。 */
  static sizeText(bytes: number): string {
    if (!Number.isFinite(bytes) || bytes <= 0) {
      return '';
    }
    if (bytes < 1024) {
      return bytes + ' B';
    }
    if (bytes < 1024 * 1024) {
      return (bytes / 1024).toFixed(1) + ' KB';
    }
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }

  private applyBotRunning(): void {
    const session: string = this.botTargetSession;
    const turnRunning: boolean = session.length > 0 && this.botTurns[session] !== undefined;
    this.botRunning = this.botRunningHost || turnRunning;
  }

  /** 加载一页：older=true 时往更早翻。 */
  async loadBotPage(older: boolean): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined || this.botTargetId.length === 0) {
      return;
    }
    const cursor: Record<string, Object> | null = older ? this.botCursor : null;
    let value: Record<string, Object>;
    try {
      value = this.botTargetKind === 'room'
        ? await api.roomChat(this.botTargetId, cursor)
        : await api.chat(this.botTargetId, cursor);
    } catch (error) {
      // 读取失败也要留一条可重试登记：会话里的错误卡片据此重拉当前页。
      this.recordBotFailure('load');
      throw new Error(errorMessage(error));
    }
    const rows: BotRow[] = parseBotRows(value);
    const pageCursor: Record<string, Object> | null = asRecord(value['cursor']) !== undefined
      ? asRecord(value['cursor']) as Record<string, Object> : null;
    if (!older && rows.length === 0 && pageCursor !== null && this.botAutoBack < 6) {
      // 当前段是空的，但主机说还有更早的段：自动往回翻，别让会话看起来是空的
      this.botAutoBack += 1;
      await this.loadBotPage(true);
      return;
    }
    // 排查用：主机到底给了什么（空会话 vs 结构不认识，一眼可分）
    const items: Object[] | undefined = asArray(value['items']);
    LinkLog.write('bot', 'chat kind=' + this.botTargetKind + ' items=' + (items === undefined ? -1 : items.length)
      + ' rows=' + rows.length + ' cursor=' + (pageCursor === null ? 'null' : 'set')
      + (items !== undefined && items.length > 0
        ? ' first=' + JSON.stringify(items[0]).substring(0, 320) : ''));
    this.botRunningHost = asBool(value['running']) === true;
    this.applyBotRunning();
    this.botSpeaking = jsonStr(value, 'speaking', '');
    const beforeCount: number = this.botRows.length;
    const beforeTail: string = beforeCount > 0 ? botRowKey(this.botRows[beforeCount - 1]) : '';
    if (older) {
      // 旧页拼在前面。去重用和 ForEach key 同一个 botRowKey：
      // 以前按 id 去重，而 Agent 发言的 id 是空串 —— 所有旧页行都被当成「已存在」丢掉了。
      const known: Set<string> = new Set<string>();
      for (const row of this.botRows) {
        known.add(botRowKey(row));
      }
      const head: BotRow[] = [];
      let skipped: number = 0;
      for (const row of rows) {
        const key: string = botRowKey(row);
        if (known.has(key)) {
          skipped += 1;
          continue;
        }
        known.add(key);
        head.push(row);
      }
      if (head.length > 0) {
        // 旧页行主机没给 seq 时，补成「当前最老一行之前」的递减值，别和现有行撞 key
        const oldest: number = this.botRows.length > 0 && this.botRows[0].seq > 0 ? this.botRows[0].seq : 1;
        const base: number = oldest - head.length;
        for (let i = 0; i < head.length; i++) {
          if (head[i].seq <= 0) {
            head[i].seq = base + i;
          }
        }
      }
      this.botRows = head.concat(this.botRows);
      if (skipped > 0) {
        LinkLog.write('bot', '行去重 翻页跳过重复 ' + skipped + ' 行（页内 ' + rows.length + ' 行）');
      }
      // 翻过更早页之后，游标与「还有更早」都由这一页说了算，轮询不再覆盖。
      this.botRows = this.dedupeBotRows(this.botRows);
      this.botOlderLoaded = true;
      this.botCursor = pageCursor;
      this.botHasMore = pageCursor !== null && this.botRows.length > 0;
    } else {
      // 新页补 seq：主机没给的行按下标补 1 起（整页替换，不会和别的页混）
      for (let i = 0; i < rows.length; i++) {
        if (rows[i].seq <= 0) {
          rows[i].seq = i + 1;
        }
      }
      // 已经用「加载更早」翻出来的历史不能丢：2 秒轮询每跳都会拉最新页，
      // 以前是整页替换，翻出来的更早行 1.5 秒后就被冲掉了（看起来就是「翻页丢行」）。
      const freshMin: number = rows.length > 0 ? rows[0].seq : 0;
      const kept: BotRow[] = [];
      if (freshMin > 0) {
        for (const row of this.botRows) {
          if (row.id.indexOf(BOT_LOCAL_PREFIX) === 0) {
            continue;   // 本地行交给 claimBotLocalRows 认领
          }
          if (row.seq > 0 && row.seq < freshMin) {
            kept.push(row);
          }
        }
      }
      let merged: BotRow[] = rows;
      if (kept.length > 0) {
        const freshKeys: Set<string> = new Set<string>();
        for (const row of rows) {
          freshKeys.add(botRowKey(row));
        }
        const head: BotRow[] = [];
        for (const row of kept) {
          if (!freshKeys.has(botRowKey(row))) {
            head.push(row);
          }
        }
        // 窗口外的历史最多留 500 行：长期挂着会话时别无限涨内存
        let keepHead: BotRow[] = head;
        if (keepHead.length > 500) {
          keepHead = keepHead.slice(keepHead.length - 500);
        }
        merged = keepHead.concat(rows);
        if (keepHead.length > 0 && keepHead.length !== this.botKeptLogged) {
          this.botKeptLogged = keepHead.length;
          LinkLog.write('bot', '行去重 保留窗口外历史 ' + keepHead.length + ' 行（新页 ' + rows.length + ' 行）');
        }
      }
      // 把「发了还没等到主机回显」的本地行认领掉；认领不了就保留，绝不两条都删
      this.botRows = this.dedupeBotRows(this.claimBotLocalRows(merged));
      // 翻过更早历史后，游标归「更早」那一页说了算；轮询别把它清回 null，
      // 否则「加载更早」按钮会消失、再点又从头拉同一页。
      if (!this.botOlderLoaded) {
        this.botCursor = pageCursor;
        this.botHasMore = pageCursor !== null;
      }
    }
    const tail: string = this.botRows.length > 0 ? botRowKey(this.botRows[this.botRows.length - 1]) : '';
    // 2 秒轮询每跳都写一行会把日志撑爆：只在条数或最后一行真的变了时记
    if (older || this.botRows.length !== beforeCount || tail !== beforeTail) {
      LinkLog.write('bot', '页面 rows=' + rows.length + ' older=' + (older ? '1' : '0')
        + ' 列表=' + this.botRows.length
        + ' 游标=' + (pageCursor === null ? '无' : '有')
        + (rows.length > 0 ? (' 尾=' + rows[rows.length - 1].id.slice(0, 8)
          + ' 尾文=' + rows[rows.length - 1].text.slice(0, 16)) : ''));
    }
    this.notify();
    this.ensureBotImages(rows).catch(() => undefined);
  }

  /** 一行文本的短摘要（日志用，控制长度）。 */
  private static textBrief(text: string): string {
    const one: string = text.replace(/\n/g, ' ');
    return one.length > 16 ? one.slice(0, 16) + '…' : one;
  }

  /** 合并后的最终兜底：同 key 只留一条，保证 ForEach 的 key 一定唯一。 */
  private dedupeBotRows(rows: BotRow[]): BotRow[] {
    const seen: Set<string> = new Set<string>();
    const out: BotRow[] = [];
    let dropped: number = 0;
    for (const row of rows) {
      const key: string = botRowKey(row);
      if (seen.has(key)) {
        dropped += 1;
        continue;
      }
      seen.add(key);
      out.push(row);
    }
    if (dropped > 0) {
      LinkLog.write('bot', '行去重 合并后丢弃重复 ' + dropped + ' 行（源 ' + rows.length + ' 行）');
    }
    return out;
  }

  /** 本地乐观行还挂着（主机回显没到）？ */
  private botLocalPending(localId: string): boolean {
    for (const row of this.botRows) {
      if (row.id === localId) {
        return true;
      }
    }
    return false;
  }

  /**
   * 主机最近一页回来时，把本地乐观行认领成对应的主机行：
   * 同文本 + 60 秒内（主机没给时间时放宽），从页尾往前找，先到先得。
   * 认领失败就保留本地行、追加在末尾 —— 宁可多一行，也不能让用户觉得消息没发出去。
   */
  private claimBotLocalRows(hostRows: BotRow[]): BotRow[] {
    const locals: BotRow[] = [];
    const displayed: Set<string> = new Set<string>();
    for (const row of this.botRows) {
      if (row.id.indexOf(BOT_LOCAL_PREFIX) === 0) {
        locals.push(row);
      } else {
        displayed.add(botRowKey(row));
      }
    }
    if (locals.length === 0) {
      return hostRows;
    }
    const used: number[] = [];
    const claimed: Set<string> = new Set<string>();
    const tryClaim = (local: BotRow, limitMs: number): boolean => {
      for (let i = hostRows.length - 1; i >= 0; i--) {
        const host: BotRow = hostRows[i];
        if (host.kind !== 'user' || used.includes(i)) {
          continue;
        }
        // 这一行已经在列表里显示过了：它是更早那条消息的回显，不能拿来认领新发的这条，
        // 否则连发两条同样的话时，第二条会被并进第一条（看起来就是「少了一条」）。
        if (displayed.has(botRowKey(host))) {
          continue;
        }
        if (host.text !== local.text) {
          continue;
        }
        if (limitMs > 0 && host.time > 0 && local.time > 0 && Math.abs(host.time - local.time) > limitMs) {
          continue;
        }
        used.push(i);
        claimed.add(local.id);
        LinkLog.write('bot', '行去重 认领本地行 ' + local.id.slice(0, 14)
          + ' → 主机行 seq=' + host.seq + ' 文本=' + AppRuntime.textBrief(local.text));
        return true;
      }
      return false;
    };
    // 第一遍按「同文本 + 60 秒内」认领；认领不到的第二遍放宽时间：
    // 消息排在一轮后面（正在跑时发的）时，主机落库时间可能比发送时间晚很久，
    // 只认 60 秒会把本地行永远留在列表里，最后出现两个一样的气泡。
    for (const local of locals) {
      tryClaim(local, 60000);
    }
    for (const local of locals) {
      if (claimed.has(local.id)) {
        continue;
      }
      if (tryClaim(local, 0)) {
        LinkLog.write('bot', '行去重 延迟回显按文本认领（超过 60 秒窗口）');
      }
    }
    const out: BotRow[] = [];
    for (const host of hostRows) {
      out.push(host);
    }
    for (const local of locals) {
      if (!claimed.has(local.id)) {
        out.push(local);
        LinkLog.write('bot', '行去重 本地行保留（主机还没回显）' + local.id.slice(0, 14)
          + ' 文本=' + AppRuntime.textBrief(local.text));
      }
    }
    return out;
  }

  /**
   * 发完立刻拉一页：主机常常在 send 返回后才把这条事件写进会话，
   * 第一次拉到的还是旧页（表现就是「发出去了但气泡没出现」）。
   * 所以按本地行是否被认领补拉几次，直到回显出现。
   */
  private async loadBotPageAfterSend(localId: string): Promise<void> {
    await this.loadBotPage(false);
    const waits: number[] = [350, 700, 1200];
    let attempt: number = 0;
    while (attempt < waits.length && this.botLocalPending(localId)) {
      await delay(waits[attempt]);
      attempt += 1;
      await this.loadBotPage(false);
      LinkLog.write('bot', '回显补拉 第' + attempt + '次 认领='
        + (this.botLocalPending(localId) ? '0' : '1'));
    }
    if (this.botLocalPending(localId)) {
      LinkLog.write('bot', '回显未到 本地行先留着 id=' + localId.slice(0, 14));
    }
  }

  /**
   * 发一条消息（图片/文件都先 stage 再发）。
   * 返回 true 仅表示主机已接收、界面可以清空提交时的草稿；返回 false 时要保留输入框内容，
   * 让用户能确认后手动重发（不能凭超时/报错猜消息没发出去，也不能自动重发）。
   */
  async sendBotMessage(text: string, images: PickedImage[], files: PickedFile[] = []): Promise<boolean> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined || this.botTargetSession.length === 0) {
      throw new Error('会话还没准备好');
    }
    if (this.botSending) {
      return false;
    }
    this.botSending = true;
    this.botError = '';
    this.clearBotFailure();
    this.notify();
    // 本次发送的本地乐观行：先插进列表让用户立刻看见，等主机回显再认领
    let localRow: BotRow | null = null;
    /** send 是否已经被主机接收：之后的失败算「读取失败」，不能再撤回本地行。 */
    let sendAccepted: boolean = false;
    try {
      const ids: string[] = [];
      for (const image of images) {
        const staged: string = await api.stageImage(image.mediaType, image.base64);
        if (staged.length > 0) {
          ids.push(staged);
        }
      }
      // 文件走主机的 stage-file（上限 16MB），和图片一起在同一条 send 里带过去
      const fileIds: string[] = [];
      for (const file of files) {
        const stagedFile: string = await api.stageFile(file.name, file.base64);
        if (stagedFile.length > 0) {
          fileIds.push(stagedFile);
        }
      }
      // 主机 chat 回显只带图片、不带文件块，纯附件消息会变成一行空文本。
      // 这里在发的时候带上一句附件说明，让消息行看得见文件名（文件本体仍走 files）。
      let body: string = text;
      if (body.trim().length === 0 && files.length > 0) {
        const lines: string[] = [];
        for (const file of files) {
          lines.push('📎 ' + file.name + (file.bytes > 0 ? '（' + AppRuntime.sizeText(file.bytes) + '）' : ''));
        }
        body = lines.join('\n');
      }
      const requestId: string = 'h' + Date.now().toString(36) + Math.floor(Math.random() * 1000000).toString(36);
      // 本地先插一条：主机 send 返回后、最近一页往往还是旧的（事件还没落库），
      // 不插这条用户就会觉得「发出去了但气泡没出现」。主机回显到了在 loadBotPage 里认领。
      localRow = new BotRow();
      localRow.id = BOT_LOCAL_PREFIX + requestId;
      localRow.kind = 'user';
      localRow.text = body;
      localRow.time = Date.now();
      this.botRows = this.botRows.concat([localRow]);
      this.rememberPendingEcho(localRow);
      LinkLog.write('bot', '本地回显 +1 文本=' + AppRuntime.textBrief(body)
        + ' 列表=' + this.botRows.length);
      this.notify();
      await api.send(this.botTargetSession, body, ids, fileIds, requestId);
      sendAccepted = true;
      this.runtime_logBotSend(ids.length);
      // 发送事务到此结束：放开 botSending，别让补拉回显的几百毫秒挡住用户连发下一条
      this.botSending = false;
      this.notify();
      await this.loadBotPageAfterSend(localRow.id);
      this.clearBotFailure();
      return true;
    } catch (error) {
      // 主机接收之前的失败才撤回本地行；send 成功后的补拉失败只是「读取失败」，
      // 撤回反而会让用户以为消息没发出去。
      if (localRow !== null && !sendAccepted) {
        const dropId: string = localRow.id;
        this.botRows = this.botRows.filter((row: BotRow) => row.id !== dropId);
        LinkLog.write('bot', '行去重 发送失败撤回本地行 ' + dropId.slice(0, 14)
          + ' 文本=' + AppRuntime.textBrief(localRow.text));
      }
      this.botError = errorMessage(error);
      this.recordBotFailure(sendAccepted ? 'load' : 'send', text);
      LinkLog.write('bot', (sendAccepted ? '发送后读取失败 ' : '发送失败 ') + this.botError);
      // 主机已接收时草稿可以清（只是补拉回显失败）；只有发送本身失败才保留草稿。
      return sendAccepted;
    } finally {
      this.botSending = false;
      this.notify();
    }
  }

  private runtime_logBotSend(images: number): void {
    LinkLog.write('bot', '发送 1 条（图片 ' + images + ' 张）→ ' + this.botTargetName);
  }

  /**
   * 停掉当前群成员 / Bot 手里的活。
   * 返回 true 表示主机接受了停止请求。注意：只中断「这一轮对话」，
   * 这一轮里已经转成后台运行的 shell 任务由宿主 DSH 管着，不会跟着停——
   * 界面据此给用户一句明确提示，不去动宿主的后台任务语义。
   */
  async stopBotTarget(): Promise<boolean> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return false;
    }
    try {
      if (this.botTargetKind === 'room') {
        await api.stopMemberWork(this.botTargetId, this.botSpeaking);
      } else {
        await api.stopChat(this.botTargetId);
      }
      await this.loadBotPage(false);
      return true;
    } catch (error) {
      this.botError = errorMessage(error);
      LinkLog.write('bot', '停止失败 ' + this.botError);
      this.notify();
      return false;
    }
  }

  /** Bot 头像（botId → data URL）与聊天图片（attachmentId → data URL）。 */
  botAvatars: Record<string, string> = {};
  botImages: Record<string, string> = {};

  /** 拉缺的头像（最多一次补 8 个，别把连接打满）。 */
  async ensureBotAvatars(bots: BotCardRow[]): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    let fetched: number = 0;
    for (const bot of bots) {
      if (fetched >= 8 || bot.id.length === 0 || this.botAvatars[bot.id] !== undefined) {
        continue;
      }
      fetched += 1;
      try {
        const value: Record<string, Object> = await api.avatar(bot.id);
        const image: string = jsonStr(value, 'image', '');
        if (image.length > 0) {
          const next: Record<string, string> = {};
          for (const key of Object.keys(this.botAvatars)) {
            next[key] = this.botAvatars[key];
          }
          next[bot.id] = image;
          this.botAvatars = next;
        }
      } catch (error) {
        // 没有头像就当没有，不弹错
      }
    }
    this.notify();
  }

  /** 拉聊天里缺的图片缩略图（一次最多 6 张）。 */
  async ensureBotImages(rows: BotRow[]): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    let fetched: number = 0;
    for (const row of rows) {
      for (const ref of row.imageRefs) {
        if (fetched >= 6 || ref.length === 0 || this.botImages[ref] !== undefined) {
          continue;
        }
        fetched += 1;
        try {
          const value: Record<string, Object> = await api.image(row.id.length > 0
            ? this.botTargetSession : this.botTargetSession, ref, true);
          const data: string = jsonStr(value, 'data', '');
          const mime: string = jsonStr(value, 'mime', 'image/jpeg');
          if (data.length > 0) {
            const next: Record<string, string> = {};
            for (const key of Object.keys(this.botImages)) {
              next[key] = this.botImages[key];
            }
            next[ref] = 'data:' + mime + ';base64,' + data;
            this.botImages = next;
          }
        } catch (error) {
          // 取不到就留空
        }
      }
    }
    this.notify();
  }

  /** 连接器列表（可操作：连接 / 断开 / 重试）。 */
  botConnectors: BotConnectorRow[] = [];

  async loadBotConnectors(): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      const value: Record<string, Object> = await api.connectors();
      this.botConnectors = parseBotConnectors(value);
      this.notify();
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /** 连接器动作；失败把主机原话写回 botError。 */
  async botConnectorAction(id: string, action: string): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      const value: Record<string, Object> = await api.connectorAction(id, action);
      const rows: BotConnectorRow[] = parseBotConnectors(value);
      if (rows.length > 0) {
        this.botConnectors = rows;
      } else {
        await this.loadBotConnectors();
      }
      LinkLog.write('bot', '连接器 ' + action + ' ' + id + ' ok');
      this.notify();
    } catch (error) {
      this.botError = errorMessage(error);
      LinkLog.write('bot', '连接器 ' + action + ' ' + id + ' 失败: ' + this.botError);
      this.notify();
    }
  }

  /** 设置页：模型供应商 / 连接器 / 密钥名 / IM 状态（全部只读）。 */
  botProviderRows(): string[] {
    const rows: string[] = [];
    const providers: Object[] | undefined = asArray(this.botStateRaw['models']);
    if (providers !== undefined) {
      for (const item of providers) {
        const one: Record<string, Object> | undefined = asRecord(item);
        if (one !== undefined) {
          rows.push(jsonStr(one, 'ref', jsonStr(one, 'id', '?')));
        }
      }
    }
    return rows;
  }

  botConnectorRows(): string[] {
    const rows: string[] = [];
    const list: Record<string, Object> | undefined = asRecord(this.botStateRaw['connectors']);
    if (list !== undefined) {
      for (const key of Object.keys(list)) {
        const one: Record<string, Object> | undefined = asRecord(list[key]);
        const state: string = one === undefined ? '' : jsonStr(one, 'state', jsonStr(one, 'status', ''));
        rows.push(key + (state.length > 0 ? ' · ' + state : ''));
      }
    }
    return rows;
  }

  botSecretRows(): string[] {
    const rows: string[] = [];
    const list: Record<string, Object> | undefined = asRecord(this.botStateRaw['secrets']);
    if (list !== undefined) {
      for (const key of Object.keys(list)) {
        rows.push(key);
      }
    }
    return rows;
  }

  botImRows(): string[] {
    const rows: string[] = [];
    const list: Record<string, Object> | undefined = asRecord(this.botStateRaw['imStatus']);
    if (list !== undefined) {
      for (const key of Object.keys(list)) {
        const one: Record<string, Object> | undefined = asRecord(list[key]);
        const state: string = one === undefined ? '' : jsonStr(one, 'state', jsonStr(one, 'status', ''));
        rows.push(key + (state.length > 0 ? ' · ' + state : ''));
      }
    }
    return rows;
  }

  /** 某个 Bot 的记忆条目（只读展示）。 */
  botMemory: string[] = [];

  async loadBotMemory(): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined || (this.botTargetId.length === 0
      && this.botTargetKind !== 'bot' && this.botTargetKind !== 'room')) {
      return;
    }
    try {
      const value: Record<string, Object> = await api.memoryView(
        this.botTargetKind === 'bot' ? this.botTargetId : '',
        this.botTargetKind === 'room' ? this.botTargetId : '');
      const entries: Object[] | undefined = asArray(value['entries']);
      const rows: string[] = [];
      if (entries !== undefined) {
        for (const item of entries) {
          const one: Record<string, Object> | undefined = asRecord(item);
          if (one !== undefined) {
            rows.push(jsonStr(one, 'text', jsonStr(one, 'topic', '')));
          }
        }
      }
      this.botMemory = rows;
      this.notify();
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /** 待回显行的落盘路径（沙箱内，退出/升级后还在）。 */
  private echoFilePath(): string {
    return this.filesDir.length > 0 ? this.filesDir + '/bot-pending-echo.json' : '';
  }

  /** 把待回显行写盘：只存必要字段，体积很小。 */
  private savePendingEchoFile(): void {
    const path: string = this.echoFilePath();
    if (path.length === 0) {
      return;
    }
    try {
      const out: Record<string, Object> = {};
      for (const key of Object.keys(this.botPendingEcho)) {
        const rows: BotRow[] = this.botPendingEcho[key];
        if (rows.length === 0) {
          continue;
        }
        const list: Record<string, Object>[] = [];
        for (const row of rows) {
          const one: Record<string, Object> = {
            'id': row.id, 'kind': row.kind, 'text': row.text, 'time': row.time
          };
          list.push(one);
        }
        out[key] = list;
      }
      const file: fileIo.File = fileIo.openSync(path,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, JSON.stringify(out));
      } finally {
        fileIo.closeSync(file);
      }
    } catch (error) {
      // 写不进去就当没有，不影响发消息
    }
  }

  /** 启动/首次打开会话时读回待回显行。 */
  private loadPendingEchoFile(): void {
    if (this.botEchoLoaded) {
      return;
    }
    this.botEchoLoaded = true;
    const path: string = this.echoFilePath();
    if (path.length === 0) {
      return;
    }
    try {
      if (!fileIo.accessSync(path)) {
        return;
      }
      const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const stat: fileIo.Stat = fileIo.statSync(file.fd);
        const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
        fileIo.readSync(file.fd, buffer);
        const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
        text = decoder.decodeToString(new Uint8Array(buffer));
      } finally {
        fileIo.closeSync(file);
      }
      if (text.length === 0) {
        return;
      }
      const root: Record<string, Object> | undefined = asRecord(JSON.parse(text) as Object);
      if (root === undefined) {
        return;
      }
      const cutoff: number = Date.now() - 10 * 60 * 1000;
      const next: Record<string, BotRow[]> = {};
      for (const key of Object.keys(root)) {
        const list: Object[] | undefined = asArray(root[key]);
        if (list === undefined) {
          continue;
        }
        const rows: BotRow[] = [];
        for (const item of list) {
          const one: Record<string, Object> | undefined = asRecord(item);
          if (one === undefined) {
            continue;
          }
          const row: BotRow = new BotRow();
          row.id = jsonStr(one, 'id', '');
          row.kind = jsonStr(one, 'kind', 'user');
          row.text = jsonStr(one, 'text', '');
          row.time = jsonNum(one, 'time', 0);
          if (row.time >= cutoff && row.text.length > 0) {
            rows.push(row);
          }
        }
        if (rows.length > 0) {
          next[key] = rows;
        }
      }
      this.botPendingEcho = next;
    } catch (error) {
      // 文件损坏就忽略
    }
  }

  /** 记下一条本地行，等主机回显后再删。 */
  private rememberPendingEcho(row: BotRow): void {
    if (this.botTargetId.length === 0) {
      return;
    }
    const key: string = this.botTargetKind + ':' + this.botTargetId;
    const list: BotRow[] = this.botPendingEcho[key] !== undefined ? this.botPendingEcho[key] : [];
    const next: BotRow[] = list.filter((one: BotRow) => one.id !== row.id);
    next.push(row);
    const cutoff: number = Date.now() - 10 * 60 * 1000;
    this.botPendingEcho[key] = next.filter((one: BotRow) => one.time >= cutoff).slice(-20);
    this.savePendingEchoFile();
  }

  /** 进入会话后，把上次没回显的行补回来（已在列表里的跳过）。 */
  private restorePendingEcho(): void {
    this.loadPendingEchoFile();
    if (this.botTargetId.length === 0) {
      return;
    }
    const key: string = this.botTargetKind + ':' + this.botTargetId;
    const list: BotRow[] | undefined = this.botPendingEcho[key];
    if (list === undefined || list.length === 0) {
      return;
    }
    const known: Set<string> = new Set<string>();
    for (const row of this.botRows) {
      known.add(row.id);
    }
    const restore: BotRow[] = [];
    for (const row of list) {
      if (!known.has(row.id)) {
        restore.push(row);
      }
    }
    if (restore.length > 0) {
      this.botRows = this.botRows.concat(restore);
      LinkLog.write('bot', '恢复未回显行 ' + restore.length + ' 条');
    }
  }

  /** 收件箱：错过的提醒（谁说了话、哪张卡在等人）。 */
  botNotices: BotNotice[] = [];
  botInboxOpen: boolean = false;

  async loadBotInbox(): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      const value: Record<string, Object> = await api.notices(0, 0);
      this.botNotices = parseBotNotices(value).reverse();
      this.notify();
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /**
   * 主会话视图里该显示的 DS-Bot 卡片：Bot 的密钥请求如果指向当前会话，
   * 就直接在聊天页弹出来（不用先切到 Bot 面板）。
   */
  /**
   * 主会话里要显示的交互卡片（show_view 的 options/confirm/form/submit）。
   * 原来只有 Bot 面板的会话页会渲染 botSessionViews()，主会话页完全没有卡片分支，
   * 所以 Bot 在主会话里发的卡片在手机上根本不出现 —— 这是「卡片不显示」的根因。
   */
  sessionViewCards(): BotViewRow[] {
    const out: BotViewRow[] = [];
    if (this.currentSessionId.length === 0) {
      return out;
    }
    for (const row of this.botTeam.views) {
      if (row.sessionId === this.currentSessionId) {
        out.push(row);
      }
    }
    return out;
  }

  sessionSecretCards(): BotSecretRow[] {
    const out: BotSecretRow[] = [];
    if (this.currentSessionId.length === 0) {
      return out;
    }
    for (const row of this.botTeam.secrets) {
      if (row.sessionId === this.currentSessionId) {
        out.push(row);
      }
    }
    return out;
  }

  /** 后台轻量轮询 DS-Bot 状态（20 秒一次），只为让会话里的卡片能自己冒出来。 */
  private botAutoTimer: number = -1;
  private botAutoFailures: number = 0;

  startBotAutoPoll(): void {
    if (this.botAutoTimer >= 0) {
      return;
    }
    this.botAutoTimer = setInterval(() => {
      if (this.core === undefined || this.botSending) {
        return;
      }
      this.refreshBotTeam().then(() => {
        this.botAutoFailures = 0;
      }).catch(() => {
        this.botAutoFailures += 1;
        if (this.botAutoFailures >= 3 && this.botAutoTimer >= 0) {
          clearInterval(this.botAutoTimer);
          this.botAutoTimer = -1;
        }
      });
    }, 20000);
  }

  stopBotAutoPoll(): void {
    if (this.botAutoTimer >= 0) {
      clearInterval(this.botAutoTimer);
      this.botAutoTimer = -1;
    }
    this.botAutoFailures = 0;
  }

  /** 当前 Bot 的密钥卡片（按 botId 过滤）。 */
  botSecretCards(): BotSecretRow[] {
    const out: BotSecretRow[] = [];
    for (const row of this.botTeam.secrets) {
      if (this.botTargetKind === 'bot' && row.botId === this.botTargetId) {
        out.push(row);
      }
    }
    return out;
  }

  /** 密钥卡片：保存 / 用已有 / 取消。 */
  async answerBotSecretSet(requestId: string, value: string): Promise<void> {
    await this.runBotSecret('secret-set', requestId, value);
  }

  async answerBotSecretAllow(requestId: string): Promise<void> {
    await this.runBotSecret('secret-allow', requestId, '');
  }

  async answerBotSecretCancel(requestId: string): Promise<void> {
    await this.runBotSecret('secret-cancel', requestId, '');
  }

  private async runBotSecret(kind: string, requestId: string, value: string): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      if (kind === 'secret-set') {
        await api.secretSet(requestId, value);
      } else if (kind === 'secret-allow') {
        await api.secretAllow(requestId);
      } else {
        await api.secretCancel(requestId);
      }
      LinkLog.write('bot', '密钥卡片 ' + kind + ' id=' + requestId.slice(0, 8));
      await this.refreshBotTeam();
      await this.loadBotPage(false);
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /** 当前会话里等我处理的：审批、提问、交互卡片。 */
  botSessionApprovals(): BotApprovalRow[] {
    const out: BotApprovalRow[] = [];
    for (const row of this.botTeam.approvals) {
      if (row.sessionId === this.botTargetSession) {
        out.push(row);
      }
    }
    return out;
  }

  botSessionQuestions(): BotQuestionRow[] {
    const out: BotQuestionRow[] = [];
    for (const row of this.botTeam.questions) {
      if (row.sessionId === this.botTargetSession) {
        out.push(row);
      }
    }
    return out;
  }

  botSessionViews(): BotViewRow[] {
    const out: BotViewRow[] = [];
    for (const row of this.botTeam.views) {
      if (row.sessionId === this.botTargetSession) {
        out.push(row);
      }
    }
    return out;
  }

  /** 批准/拒绝一条审批。 */
  async answerBotApproval(id: string, allow: boolean): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      await api.answerApproval(id, allow ? 'allow' : 'reject');
      LinkLog.write('bot', '审批 ' + (allow ? '允许' : '拒绝') + ' id=' + id.slice(0, 8));
      await this.refreshBotTeam();
      await this.loadBotPage(false);
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /** 回答一个提问。 */
  async answerBotQuestion(sessionId: string, questionId: string, answer: string): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      // 主机契约（ds-bot answerQuestion → questionReply）：answer 必须是
      // { selected: [选项 label] } 或 { custom: '自由输入' }，直接传字符串会被判成
      // 「Nothing to send」。这里按单选选项提交。
      const payload: Record<string, Object> = {};
      payload['selected'] = [answer as Object];
      await api.answerQuestion(sessionId, questionId, payload);
      await this.refreshBotTeam();
      await this.loadBotPage(false);
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /** 交互卡片的选择/确认：action 是交互节点 id，values 按节点类型给。 */
  async replyBotView(sessionId: string, viewId: string, action: string,
    values: Record<string, Object> | null): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return;
    }
    try {
      await api.viewReply(sessionId, viewId, action, values);
      await this.refreshBotTeam();
      await this.loadBotPage(false);
    } catch (error) {
      this.botError = errorMessage(error);
      this.notify();
    }
  }

  /**
   * 分块下载 Bot 聊天里的文件（附件），返回字节。
   * 单块 512 KiB，按 nextOffset 一直拉到达 done；上限 64 MB。
   */
  async downloadBotFile(path: string): Promise<ArrayBuffer> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined || this.botTargetSession.length === 0) {
      throw new Error('会话还没准备好');
    }
    const limit: number = AppRuntime.FILE_PREVIEW_LIMIT;
    const parts: Uint8Array[] = [];
    let offset: number = 0;
    let version: number = 0;
    let total: number = 0;
    for (let guard = 0; guard < 512; guard++) {
      const value: Record<string, Object> = await api.fileDownload(this.botTargetSession,
        path, offset, version);
      const data: string = jsonStr(value, 'data', '');
      if (data.length === 0) {
        break;
      }
      const bytes: Uint8Array = new util.Base64Helper().decodeSync(data);
      parts.push(bytes);
      total += bytes.length;
      if (total > limit) {
        throw new Error('文件超过 ' + Math.round(limit / 1024 / 1024) + ' MB');
      }
      this.fileReadProgress = -1;
      version = jsonNum(value, 'version', version);
      if (asBool(value['done']) === true) {
        break;
      }
      const next: number = jsonNum(value, 'nextOffset', offset + bytes.length);
      if (next <= offset) {
        break;
      }
      offset = next;
      this.fileReadProgress = total / Math.max(total, jsonNum(value, 'size', total));
      this.notify();
    }
    this.fileReadProgress = -1;
    this.notify();
    if (parts.length === 0) {
      throw new Error('主机没返回文件内容');
    }
    const out: Uint8Array = new Uint8Array(total);
    let at: number = 0;
    for (const part of parts) {
      out.set(part, at);
      at += part.length;
    }
    return out.buffer as ArrayBuffer;
  }

  /** 旁问：一条问、一条答（只留在本机面板里，不进会话历史）。 */
  sideOpen: boolean = false;
  sideInput: string = '';
  sideBusy: boolean = false;
  sidePairs: string[] = [];

  async askSideChat(text: string): Promise<void> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined || text.length === 0 || this.sideBusy) {
      return;
    }
    this.sideBusy = true;
    this.sidePairs = this.sidePairs.concat(['我：' + text]);
    this.notify();
    try {
      const value: Record<string, Object> = await api.sideAsk(this.botTargetSession, text);
      const answer: string = jsonStr(value, 'text', jsonStr(value, 'answer', ''));
      // 主机可能只回执不回答：把 chatId/entryId 记进日志，将来主机补了读取端点好对接
      const chatId: string = jsonStr(value, 'chatId', '');
      const entryId: string = jsonStr(value, 'entryId', '');
      LinkLog.write('side', '旁问已提交 answerLen=' + answer.length
        + ' chatId=' + (chatId.length > 0 ? chatId : '—')
        + ' entryId=' + (entryId.length > 0 ? entryId : '—'));
      this.sidePairs = this.sidePairs.concat([answer.length > 0
        ? answer : '（已提交；旁问回答目前只能在主机端查看）']);
    } catch (error) {
      this.sidePairs = this.sidePairs.concat(['（失败）' + errorMessage(error)]);
    } finally {
      this.sideBusy = false;
      this.notify();
    }
  }

  /**
   * 跑着的活（任务胶囊用）。
   * DS-Bot 0.4 的 state 里没有顶层 tasks：正在跑的是 state.work.bots / agents / rooms；
   * 旧版才用顶层 tasks。都拿不到时退回 state.work.turns 的会话数。
   */
  botTaskCount(): number {
    const team: BotTeam = this.botTeam;
    let count: number = team.workBots.length + team.workAgents.length;
    const roomIds: string[] = Object.keys(team.workRooms);
    for (const roomId of roomIds) {
      count += team.workRooms[roomId];
    }
    if (count === 0) {
      count = Object.keys(team.turns).length;
    }
    return count;
  }

  /**
   * 找一个「正在跑」的 Bot 私聊，任务胶囊点击时跳过去。
   * 私聊的 running 只能看 state.work.turns（按 sessionId）；turns 里没有时
   * 再退到任务行的 botId，覆盖「任务在跑但 turns 还没刷新」的瞬间。
   */
  runningBot(): BotCardRow | undefined {
    for (const bot of this.botTeam.bots) {
      if (bot.sessionId.length > 0 && this.botTeam.turns[bot.sessionId] !== undefined) {
        return bot;
      }
    }
    for (const task of this.botTeam.tasks) {
      if (task.botId.length === 0 || isBotTaskFinished(task.phase)) {
        continue;
      }
      for (const bot of this.botTeam.bots) {
        if (bot.id === task.botId) {
          return bot;
        }
      }
    }
    return undefined;
  }

  /** 登记「可重试」的 Bot 失败；op 为 'send' / 'load'。 */
  private recordBotFailure(op: string, text: string = ''): void {
    this.botFailureOp = op;
    this.botFailureText = text;
  }

  private clearBotFailure(): void {
    this.botFailureOp = '';
    this.botFailureText = '';
  }

  /**
   * 重跑上一次失败的 Bot 操作：
   * - 发送失败 → 重新发上一条文本（附件不保留，纯附件失败则退回重拉当前页）；
   * - 读取失败 → 重拉当前页。
   * 成功后清空 botError；再次失败则把错误和「可重试」登记一起留下。
   */
  async retryBotFailure(): Promise<void> {
    const op: string = this.botFailureOp;
    const text: string = this.botFailureText;
    this.botError = '';
    this.notify();
    try {
      if (op === 'send' && text.trim().length > 0) {
        await this.sendBotMessage(text, []);
      } else {
        await this.loadBotPage(false);
      }
      if (this.botError.length === 0) {
        this.clearBotFailure();
      }
    } catch (error) {
      this.botError = errorMessage(error);
      this.recordBotFailure(op, text);
      LinkLog.write('bot', '重试失败 ' + this.botError);
    }
    this.notify();
  }

  /** 关掉会话并停止轮询。 */
  closeBotTarget(): void {
    this.stopBotPolling();
    this.botTargetKind = '';
    this.botTargetId = '';
    this.botTargetName = '';
    this.botTargetSession = '';
    this.botRows = [];
    this.botCursor = null;
    this.botHasMore = false;
    this.botOlderLoaded = false;
    this.botKeptLogged = 0;
    this.botRunning = false;
    this.botRunningHost = false;
    this.botSpeaking = '';
    this.botError = '';
    this.clearBotFailure();
    this.notify();
  }

  /** 会话开着时每 2 秒刷一次最新一页（0.6.8 没有 dsBot/feed）。 */
  /** 上一次真正发轮询的时间（后台降频用）。 */
  private botLastPollAt: number = 0;

  /**
   * 按当前状态决定开/停轮询：只在会话页且在线时跑；后台降到 8 秒一次。
   * 每次 notify 都会调一次，内部有短路，开销可忽略。
   */
  /**
   * 按当前状态决定开/停轮询：Bot 会话开着且在线就跑；后台降到 8 秒一次。
   * 每次 notify 都会调一次，内部有短路，开销可忽略。
   *
   * 这里**不能**要求 phase === PHASE_CHAT：从首页（devices 阶段）直接进 Bot 面板
   * 时 phase 仍是 devices，以前那一版会把刚开起来的轮询立刻停掉，于是发完消息
   * 那一页如果是旧的（主机还没来得及落库）就再也没人补拉 —— 表现就是「发出去了
   * 但气泡一直不出现，直到手动刷新/重进」。
   */
  private ensureBotPolling(): void {
    const wanted: boolean = this.botTargetId.length > 0 && this.networkOnline;
    if (!wanted) {
      this.stopBotPolling();
      return;
    }
    this.startBotPolling();
  }

  private startBotPolling(): void {
    if (this.botPollTimer >= 0) {
      return;
    }
    this.botPollTimer = setInterval(() => {
      if (!this.networkOnline || this.botTargetId.length === 0) {
        this.stopBotPolling();
        return;
      }
      if (this.appBackground && Date.now() - this.botLastPollAt < 8000) {
        // 退到后台就降频，别每 2 秒唤醒一次
        return;
      }
      this.botLastPollAt = Date.now();
      if (this.botPollBusy || this.botTargetId.length === 0 || this.botSending) {
        return;
      }
      if (this.botTargetKind !== 'bot' && !this.botRunning) {
        // 群聊空闲时降频：只在有活在跑时轮询
        return;
      }
      this.botPollBusy = true;
      this.refreshBotTeam().catch(() => undefined).then(() => {
        return this.loadBotPage(false);
      }).catch(() => undefined).finally(() => {
        this.botPollBusy = false;
      });
    }, 2000);
  }

  private stopBotPolling(): void {
    if (this.botPollTimer >= 0) {
      clearInterval(this.botPollTimer);
      this.botPollTimer = -1;
    }
  }

  /** 会员状态：设置页显示，不用登录态以外的信息。 */
  membership: AccountMembership = new AccountMembership();

  async refreshMembership(): Promise<void> {
    try {
      const api: RemoteServerApi = await this.ensureApi();
      this.membership = await api.deviceAccountMembership();
    } catch (error) {
      // 自托管/旧服务器可能没有这个接口：保持当前值，别把设置页搞成红字
      logWarn('membership unavailable');
    }
    this.notify();
  }

  /** 保存插件设置：传一条「设置/取消」操作，宿主按 revision 校验。 */
  async savePluginSetting(namespace: string, revision: number, key: string, value: Object | undefined): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    const operation = new PluginSettingOperation(key, value);
    const operations: Object[] = [];
    operations.push(operation as Object);
    await harness.saveHostPluginSettings(namespace, revision, operations);
  }

  /** 当前主机能不能做 Git 审查（0.6.8+ 且工作区是 git 仓库）。 */
  gitReviewSupported(): boolean {
    const harness: HarnessAlphaClient | undefined = this.harness;
    return harness !== undefined && harness.gitReviewSupported();
  }

  async loadGitStatus(): Promise<WorkspaceGitStatus> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    return await harness.workspaceGitStatus(sessionId);
  }

  async loadGitDiff(path: string): Promise<WorkspaceGitDiff> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    return await harness.workspaceGitDiff(sessionId, path);
  }

  /** 主机插件清单（读一次，界面自己缓存）。 */
  /** 拉一次主机技能清单（失败如实记原因，界面要给可读提示）。 */
  async loadHostSkills(): Promise<void> {
    this.hostSkillsError = '';
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      this.hostSkillsError = '主机还没连上';
      this.notify();
      return;
    }
    try {
      this.hostSkills = await harness.skillsList();
    } catch (error) {
      this.hostSkills = [];
      this.hostSkillsError = errorMessage(error);
    }
    this.notify();
  }

  async loadHostPlugins(): Promise<HostPluginBundle[]> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    return await harness.pluginInventory();
  }

  /** 启停插件/插件包，返回宿主说明（可能需要重启 Harness 才生效）。 */
  async setHostPluginEnabled(target: string, enabled: boolean, bundle: boolean): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    return await harness.setHostPluginEnabled(target, enabled, bundle);
  }

  /** 打开（或复用）一个会话终端，把输出喂给回调。 */
  async openTerminal(onOutput: (data: string) => void,
    onState: (writable: boolean, running: boolean) => void): Promise<string> {
    const gateway: RemoteGateway | undefined = this.activeGateway;
    const sessionId: string = this.currentSessionId;
    if (gateway === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    if (this.terminalAttachment !== undefined) {
      return '已打开';
    }
    const session: TerminalSession = new TerminalSession(gateway, sessionId);
    this.terminalSession = session;
    await session.load();
    const size: TerminalDimensions = new TerminalDimensions();
    size.cols = 100;
    size.rows = 30;
    const info: TerminalInfo = await session.create(size);
    const attachment: TerminalAttachment = new TerminalAttachment(session, info.id, 8192);
    this.terminalAttachment = attachment;
    attachment.onOutput = async (data: string, reset: boolean): Promise<void> => {
      onOutput(data);
    };
    attachment.onState = (writable: boolean, running: boolean) => {
      onState(writable, running);
    };
    attachment.onFailure = () => {
      onState(false, false);
    };
    await attachment.open();
    return info.title.length > 0 ? info.title : info.id;
  }

  /** 往终端写按键/整行（用户输入）。 */
  writeTerminal(data: string): void {
    if (this.terminalAttachment !== undefined) {
      this.terminalAttachment.write(data);
    }
  }

  /** 关闭终端流。 */
  closeTerminal(): void {
    if (this.terminalAttachment !== undefined) {
      this.terminalAttachment.dispose();
      this.terminalAttachment = undefined;
    }
    this.terminalSession = undefined;
  }

  /**
   * 主机从账号里被移除/撤销后，清掉本机为它留的缓存（对齐上游 #1171）：
   * 会话/工作区快照、主机信息、网关缓存、设备别名、上次主机、host pin。
   * 只清「上一次列表里有、这次列表里没有」的 host；第一次加载（prev 为空）不清。
   */
  private pruneRemovedHostCaches(previous: RemoteHostDevice[], next: RemoteHostDevice[]): void {
    const previousIds: string[] = [];
    for (const device of previous) {
      previousIds.push(device.deviceId);
    }
    const nextIds: string[] = [];
    for (const device of next) {
      nextIds.push(device.deviceId);
    }
    const removed: string[] = removedHostIds(previousIds, nextIds);
    for (const deviceId of removed) {
      this.forgetHostCache(deviceId);
    }
  }

  private forgetHostCache(deviceId: string): void {
    try {
      this.store.clearSessionSnapshotFor(deviceId);
      this.store.clearWorkspaceSnapshotFor(deviceId);
      if (this.store.loadHostInfo(deviceId).length > 0) {
        this.store.clearHostInfo();
      }
      const config: StoredServerConfig | undefined = this.config;
      if (config !== undefined && this.identity !== undefined) {
        this.clearHostGatewayCache(this.routeKeyFor(config, this.identity.deviceId, deviceId),
          '主机已从账号移除');
      }
      if (this.deviceAliases[deviceId] !== undefined) {
        this.setDeviceAlias(deviceId, '');
      }
      if (this.store.loadLastHost() === deviceId) {
        this.store.saveLastHost('');
      }
      if (this.lastDeviceId === deviceId) {
        this.lastDeviceId = '';
      }
      if (this.sessionsSnapshotHost === deviceId) {
        this.sessionsSnapshot = [];
        this.sessionsSnapshotHost = '';
      }
      this.store.forgetHostPin(deviceId).catch(() => undefined);
      LinkLog.write('conn', '主机已从账号移除，清掉它的本机缓存 host=' + deviceId);
    } catch (error) {
      logWarn('forget host cache failed');
    }
  }

  async refreshDevices(): Promise<void> {
    if (this.phase !== PHASE_DEVICES) {
      return;
    }
    this.setBusy(true);
    this.errorMsg = '';
    this.notify();
    try {
      const devices: RemoteHostDevice[] = await this.listDevicesWithRetry();
      await this.fillPresence(devices);
      devices.sort(compareDevices);
      this.pruneRemovedHostCaches(this.devices, devices);
      this.devices = devices;
      this.clearRetry();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.setRetry('刷新主机', () => {
        this.refreshDevices();
      });
    }
    this.setBusy(false);
    this.notify();
  }

  /**
   * 等隐藏 WebRTC 桥就绪（最多 budgetMs，100ms 轮询）。
   * 桥没挂上（页面还没渲染到这里）就直接返回，让连接照常走中继。
   */
  private async waitForRtcBridge(budgetMs: number): Promise<void> {
    const bridge: RtcBridge | undefined = this.rtcBridge;
    if (bridge === undefined) {
      return;
    }
    const deadline: number = Date.now() + budgetMs;
    while (!bridge.isReady() && Date.now() < deadline) {
      await new Promise<void>((resolve) => {
        setTimeout(() => {
          resolve();
        }, 100);
      });
    }
    if (!bridge.isReady()) {
      logInfo('webrtc: 桥在 ' + budgetMs + 'ms 内没就绪，本次连接走中继');
    }
  }

  /** 页面把 WebRTC 桥交给运行时；没挂上时连接一律走中继。 */
  attachRtcBridge(bridge: RtcBridge): void {
    this.rtcBridge = bridge;
  }

  /**
   * 当前数据面标签：带内升级腿优先（'lan' | 'p2p' | 'turn'），
   * 否则用中继自身的判定（含旧式 pre-auth 直连与 'relay'）。全部小写，与 UI 徽标一致。
   */
  /** 中继下 follow 打开 25s / 首帧 60s / 列表 45s：中继实测只有 15–20 KB/s。 */
  private static readonly SLOW_SESSION_LIST_BUDGET_MS: number = 45000;
  /** 升级失败后这段时间内不再试，省得每次连接都白花 6~7 秒抢中继带宽。 */
  private static readonly UPGRADE_COOLDOWN_MS: number = 10 * 60000;

  private upgradeFailedAt: Map<string, number> = new Map<string, number>();
  /** 首屏（会话列表 + 首条会话）是否已加载完；决定第二轮 ICE 升级何时发起。 */
  private firstScreenLoaded: boolean = false;
  /** 第一轮 LAN-only 失败后，第二轮（带 STUN/TURN）被推迟到首屏之后。 */
  private upgradeIceRetryPending: boolean = false;
  /** 同一时刻只发一份 session/list：建连后首屏加载与事件触发的刷新可能并发，
   *  上游 #766 就是并发多次全量列表把中继打爆/断开。 */
  private sessionListInFlight: Promise<HarnessRemoteSession[]> | undefined = undefined;
  /** 每次 openSession/reopen/openInitialSession 递增；只有最新一次才有权把 busy 清掉。 */
  private openGeneration: number = 0;

  /** 链路快慢变化（中继 ↔ 直连）时同步给 HarnessClient / 列表预算。 */
  private applySlowLink(label: string): void {
    const slow: boolean = label === 'relay';
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness !== undefined) {
      harness.setSlowLink(slow);
    }
    if (slow === this.slowLink) {
      return;
    }
    this.slowLink = slow;
    if (slow) {
      LinkLog.write('conn', '中继链路：放宽加载预算（列表 45s / follow 打开 25s / 首帧 60s / 首屏 12 条）');
    }
  }

  /**
   * 启动带内升级：先按 LAN-only 试一轮（同局域网时最快）；失败再取一次 STUN/TURN
   * 配置试 P2P/TURN。慢链路（中继）下不能在建连瞬间跑——首屏会话列表要占满
   * 十几 KB/s 的中继管道，offer RPC 会排在它后面直到 8 秒超时（实测手机连
   * MatePad Edge 时就是这样）。所以慢链路由连接流程在首屏之后才调这里。
   */
  private startTransportUpgrade(upgrader: TransportUpgrader, preferLan: boolean, deviceId: string): void {
    upgrader.promote(preferLan).then((upgraded: boolean) => {
      if (this.upgrader !== upgrader) {
        // 这次升级已随连接被收掉（断线/换主机）：promote 的 false 是「被关闭」，不是「升级失败」，
        // 不能因此给主机记 10 分钟冷却。
        return;
      }
      if (upgraded) {
        return;
      }
      logInfo('transport upgrade skipped; staying on relay');
      if (!preferLan) {
        this.markUpgradeFailure(deviceId);
        return;
      }
      // Wi-Fi 下第一轮只带了本地候选（为了同局域网时最快）。打不通说明对端
      // 大概率不在同一个局域网——再取一次 STUN/TURN 配置试 P2P/TURN，
      // 不然跨网主机就永远卡在中继上（这就是用户说的「老是走中继」）。
      if (!this.firstScreenLoaded) {
        // 首屏还在下大包：现在跑第二轮 offer 只会排队超时，等首屏铺开再补。
        logInfo('transport upgrade lan-only missed; ice retry deferred until first screen');
        this.upgradeIceRetryPending = true;
        return;
      }
      logInfo('transport upgrade lan-only missed; retry with ice servers');
      upgrader.promote(false).then((second: boolean) => {
        if (this.upgrader !== upgrader) {
          return;
        }
        if (!second) {
          logInfo('transport upgrade skipped after ice retry; staying on relay');
          this.markUpgradeFailure(deviceId);
        }
      }).catch(() => {
        if (this.upgrader !== upgrader) {
          return;
        }
        logWarn('transport upgrade failed');
        this.markUpgradeFailure(deviceId);
      });
    }).catch(() => {
      if (this.upgrader !== upgrader) {
        return;
      }
      logWarn('transport upgrade failed');
      this.markUpgradeFailure(deviceId);
    });
  }

  private upgradeOnCooldown(deviceId: string): boolean {
    const at: number | undefined = this.upgradeFailedAt.get(deviceId);
    if (at === undefined) {
      return false;
    }
    if (Date.now() - at >= AppRuntime.UPGRADE_COOLDOWN_MS) {
      this.upgradeFailedAt.delete(deviceId);
      return false;
    }
    return true;
  }

  private markUpgradeFailure(deviceId: string): void {
    if (deviceId.length > 0) {
      this.upgradeFailedAt.set(deviceId, Date.now());
    }
  }

  /** 中继下首屏快照少拿几条，更早的历史靠 session/page 翻页补。 */
  private initialHistoryCount(): number {
    return this.slowLink ? 12 : HISTORY_PAGE_SIZE;
  }

  private transportLabelFor(relay: RelayTransport): string {
    const upgrader: TransportUpgrader | undefined = this.upgrader;
    if (upgrader !== undefined) {
      const tier: string = upgrader.currentMode();
      if (tier !== 'Relay') {
        return tier.toLowerCase();
      }
    }
    return relay.transportKind();
  }

  async connectDevice(deviceId: string): Promise<void> {
    // 正常入口在设备页；断线重连时允许从会话页直接重来（reconnecting 标记着这件事）
    const fromChatReconnect: boolean = this.phase === PHASE_CHAT && this.reconnecting;
    if (this.phase !== PHASE_DEVICES && !fromChatReconnect) {
      return;
    }
    // 刚从这台主机的会话页退回来（连接还活着）：不重新认证，直接回聊天
    if (this.keepAliveDeviceId === deviceId && this.core !== undefined && this.harness !== undefined) {
      // 复用前必须体检：飞行模式/切网之后 WebSocket 常常不报 close，
      // 这时 core/harness 还在，直接「复用」就是回到一条死连接——
      // 用户看到「连上了但点不动」，只能杀进程重进（这就是线上的主症状）。
      const aliveRelay: RelayTransport | undefined = this.activeRelay;
      const healthy: boolean = aliveRelay !== undefined && this.networkOnline
        && aliveRelay.isHealthy(AppRuntime.LINK_STALE_MS);
      if (healthy) {
        logInfo('reuse live connection to ' + deviceId);
        LinkLog.write('conn', '复用现有连接 device=' + deviceId
          + ' transport=' + this.transportLabel);
        this.phase = PHASE_CHAT;
      this.relayFallback = false;
        this.errorMsg = '';
        this.notify();
        this.reuseThenVerify(deviceId);
        return;
      }
      LinkLog.write('conn', '放弃复用（链路不健康：socket=' + (aliveRelay !== undefined)
        + ' online=' + this.networkOnline + ' silence='
        + (aliveRelay !== undefined ? aliveRelay.linkSilenceMs() : -1) + 'ms）→ 重新连接');
      this.pushLinkEvent('旧链路已不可用，重新连接');
      this.teardownConnection();
      this.keepAliveDeviceId = '';
    }
    // 之前连着别的设备：先干净断开再连新的
    if (this.core !== undefined) {
      this.teardownConnection();
      this.keepAliveDeviceId = '';
    }
    const attempt: number = this.connectAttempts.begin();
    this.activeConnectAttempt = attempt;
    this.connectCancelled = false;
    this.lastDeviceId = deviceId;
    this.phase = PHASE_CONNECTING;
    this.errorMsg = '';
    this.notify();
    this.armConnectDeadline(deviceId, attempt);
    // 网关（分线路由）相关状态：整段连接只在这一次调用里用，失败路径也要能读到。
    let routeKey: string = '';
    let serverBase: string = '';
    let gatewayOrigin: string = '';
    let cachedGateway: string = '';
    let usedCachedGateway: boolean = false;
    let discoveryFailed: boolean = false;
    let routeRelay: RelayTransport | undefined = undefined;
    let staleRoute: boolean = false;
    let gatewayRetry: boolean = false;
    let gatewayRetryToStandard: boolean = false;
    let attemptCore: RemoteClientCore | undefined = undefined;
    let attemptHarness: HarnessAlphaClient | undefined = undefined;
    const discardStaleAttempt = (): void => {
      if (attemptHarness !== undefined) {
        attemptHarness.close(false).catch(() => undefined);
      }
      if (attemptCore !== undefined) {
        attemptCore.close();
      }
      if (routeRelay !== undefined) {
        if (routeRelay === this.activeRelay) {
          this.activeRelay = undefined;
        }
        if (routeRelay === this.pendingRelay) {
          this.pendingRelay = undefined;
        }
        routeRelay.close();
      }
    };
    try {
      const config: StoredServerConfig | undefined = this.config;
      const identity: DeviceIdentity | undefined = this.identity;
      const credentials: TokenPair | undefined = this.credentials;
      if (config === undefined || identity === undefined || credentials === undefined) {
        throw new Error('尚未登录');
      }
      serverBase = config.baseUrl;
      // 建连前先把 accessToken 弄新鲜：中继握手只用这个 token，
      // 过期了服务器会回 4002 invalid access token。
      // 恢复场景跳过了设备查询（省一次往返），也就顺带跳过了那次刷新，所以这里必须补上。
      if (!this.hasFreshAccessToken(credentials)) {
        try {
          await this.ensureApi();
          LinkLog.write('conn', 'accessToken 即将过期，已先刷新再建连');
        } catch (error) {
          logWarn('refresh before connect failed');
        }
      }
      // 先定线路，再建中继：控制 WebSocket 与连接专属 TURN 都必须走这条线路。
      // 缓存命中优先用缓存（省一次 HTTP 往返）；否则向 Server 查这台 Host 的网关。
      routeKey = this.routeKeyFor(config, identity.deviceId, deviceId);
      // 上一次失败时缓存指向的线路已经作废：这一次直接回退到标准地址（只消费一次）。
      const fallbackToStandard: boolean = this.gatewayFallbackDeviceId === deviceId;
      if (fallbackToStandard) {
        this.gatewayFallbackDeviceId = '';
      }
      cachedGateway = this.store.loadHostGateway(routeKey);
      usedCachedGateway = isGatewayOrigin(config.baseUrl, cachedGateway);
      if (fallbackToStandard) {
        gatewayOrigin = config.baseUrl;
        usedCachedGateway = false;
        LinkLog.write('gateway', '回退到标准地址 ' + config.baseUrl + '（host=' + deviceId + '）');
      } else if (usedCachedGateway) {
        gatewayOrigin = cachedGateway;
        LinkLog.write('gateway', '用缓存线路 ' + gatewayOrigin + '（host=' + deviceId + '）');
      } else {
        const route: HostGatewayRoute = await this.resolveHostGateway(deviceId, config.baseUrl);
        gatewayOrigin = route.origin;
        discoveryFailed = route.failed;
      }
      if (this.config !== config || !this.isCurrentConnectAttempt(attempt)) {
        throw new Error('Connection cancelled');
      }
      // 先把中继/控制通道的建连预热起来，和下面的 REST 查询并行跑：
      // 二者互不依赖（RelayTransport 只需要 deviceId，身份公钥是给 Noise 用的）。
      const relayOptions: RelayTransportOptions = new RelayTransportOptions();
      relayOptions.deviceId = identity.deviceId;
      relayOptions.accessToken = credentials.accessToken;
      relayOptions.targetDeviceId = deviceId;
      // 隐藏的 Web 桥要 onPageEnd 之后才算 ready；刚启动就点「连接」时它常常还没好，
      // 那样会直接判「桥未就绪」回落中继，用户看到的就是"明明同网段却显示中继"。
      // 带内升级关闭时保持 0.17.403 的稳定路径：不声明 preferredTransports、不设 relayFirst、
      // 不创建 TransportUpgrader，中继上认证后由主机协商传输。
      let plan: TransportPlan | undefined = undefined;
      if (!HARMONY_LIVE_UPGRADE_ENABLED) {
        await this.waitForRtcBridge(2500);
        relayOptions.rtc = this.rtcBridge;
      } else {
        // 自动档对齐上游 v0.6.10：先在中继上完成握手/认证，连上后再尝试带内升级。
        // 「仅服务器中继」完全不碰 WebRTC，也就不必白等一个用不上的桥。
        const preference: number = normalizeTransportPreference(this.transportPreference);
        if (preference !== TRANSPORT_RELAY) {
          await this.waitForRtcBridge(2500);
        }
        if (!this.isCurrentConnectAttempt(attempt)) {
          throw new Error('Connection cancelled');
        }
        const bridgeReady: boolean = this.rtcBridge !== undefined && this.rtcBridge.isReady();
        plan = transportPlan(preference, bridgeReady);
        relayOptions.rtc = plan.useRtc ? this.rtcBridge : undefined;
        relayOptions.preferredTransports = plan.preferredTransports;
        relayOptions.iceTransportPolicy = plan.iceTransportPolicy;
        // 自动模式先在中继上认证、再带内升级；TURN 模式认证前就谈 RTC；中继模式只走中继。
        relayOptions.relayFirst = plan.relayFirst;
      }
      // WebRTC 要 TURN/STUN 配置时现取：接口要求 active connection，正好在 connect.accepted 之后
      relayOptions.fetchIceServers = (connectionId: string): Promise<string> => {
        return this.ensureApi().then((api: RemoteServerApi) => api.iceServersJson(connectionId, gatewayOrigin));
      };
      let relay: RelayTransport = new RelayTransport(websocketUrl(gatewayOrigin), relayOptions);
      routeRelay = relay;
      if (!this.isCurrentConnectAttempt(attempt)) {
        relay.close();
        throw new Error('Connection cancelled');
      }
      this.pendingRelay = relay;
      const tokenFresh: boolean = credentials.accessTokenExpiresAt - Date.now() > 120000;
      this.setConnectStage('读取主机信息…');
      const relayWarm: Promise<boolean> = tokenFresh
        ? relay.connect().then(() => true).catch(() => false)
        : Promise.resolve(false);
      const t0: number = Date.now();
      const recovering: boolean = this.autoRecovering || this.reconnectAttempt > 0;
      // 恢复场景优先用上次连上时缓存的主机信息（deviceId + 身份公钥 + 版本）：
      // 刚断线重连时这些一定没变，省掉一次服务器往返；公钥仍要用本地 pin 校验（见 enforceHostPin），
      // 主机真被重置过 → pin 不匹配 → 直接报错，不会拿错公钥硬连。
      const cachedHost: AuthorizedPeerDevice | undefined = recovering
        ? await this.cachedHostFor(deviceId) : undefined;
      const host: AuthorizedPeerDevice = cachedHost !== undefined
        ? cachedHost : await this.deviceForWithRetry(deviceId);
      const tDevice: number = Date.now();
      if (cachedHost !== undefined) {
        LinkLog.write('conn', '恢复场景：用缓存的主机信息建连（省掉一次设备查询）');
      }
      // 恢复场景（刚断线重连/网络刚恢复）不再单独探一次在线状态：
      // 我们几十秒前还连着这台主机，而 Wi-Fi 刚关联上时每个额外 HTTP 往返都要几秒。
      if (!host.presenceKnown && !recovering) {
        this.setConnectStage('检查主机在线状态…');
        const presence: HostPresence = await this.presenceWithRetry(host.deviceId);
        host.online = presence.online;
        host.presenceKnown = true;
      }
      if (!host.online && !recovering) {
        throw new Error('设备不在线');
      }
      if (recovering) {
        LinkLog.write('conn', '恢复场景：跳过在线探测，直接用列表里的状态连接（online=true 视为可试）');
      }
      const pinnedHostKey: string = await this.enforceHostPin(host);
      // ensureApi() may have renewed the credentials above: the relay handshake must use
      // the current access token, not the one captured before the renewal.
      const current: TokenPair | undefined = this.credentials;
      const warmed: boolean = await relayWarm;
      const rotated: boolean = current !== undefined && current.accessToken !== credentials.accessToken;
      // 预热期间服务器就可能已经喊「重新选路」（1013）：别拿这条 socket 去握手，
      // 直接按 staleRoute 走换址重试。
      if (relay.closeVerdict !== undefined && relay.closeVerdict.rediscoverGateway) {
        throw new Error(relay.closeVerdict.message);
      }
      if (!warmed || rotated) {
        // 预热失败，或凭证在 REST 期间轮换过（旧 token 的 socket 不能拿去握手）就重建一条
        if (warmed) {
          relay.close();
        }
        relayOptions.accessToken = current !== undefined ? current.accessToken : credentials.accessToken;
        relay = new RelayTransport(websocketUrl(gatewayOrigin), relayOptions);
        routeRelay = relay;
        if (!this.isCurrentConnectAttempt(attempt)) {
          relay.close();
          throw new Error('Connection cancelled');
        }
        this.pendingRelay = relay;
      }
      const secure: SecureTransport = new SecureTransport(relay, identity, host, pinnedHostKey);
      // relay-first 时 Noise 握手也在中继上跑：中继只有十几 KB/s，握手帧可能排队，
      // 15 秒预算偏紧（手机切网时实测 15 秒超时）。放宽到 30 秒，与建连看门狗一致。
      if (plan !== undefined && plan.relayFirst) {
        secure.handshakeTimeoutMs = 30000;
      }
      // 通道所有权交给 SecureTransport → Core，之后由 teardownConnection 关
      if (!this.isCurrentConnectAttempt(attempt)) {
        relay.close();
        throw new Error('Connection cancelled');
      }
      if (this.pendingRelay === relay) {
        this.pendingRelay = undefined;
      }
      // 留着引用只为断线时读关闭判词（RelayTransport.closeVerdict）：
      // 4003/授权失败要靠它决定「停止自动重连」。
      this.activeRelay = relay;
      const core: RemoteClientCore = new RemoteClientCore(secure, 45000);
      attemptCore = core;
      if (!this.isCurrentConnectAttempt(attempt)) {
        core.close();
        throw new Error('Connection cancelled');
      }
      this.core = core;
      this.unsubscribeClose = core.onClose((error: Error | undefined) => {
        if (this.core !== core || this.activeConnectAttempt !== attempt) {
          return;
        }
        // 连上以后服务器才喊「重新选路」：这条线路的缓存已经作废，
        // 清掉它，重连时自然会重新查询（否则会一直拿旧地址去连）。
        if (relay.closeVerdict !== undefined && relay.closeVerdict.rediscoverGateway) {
          this.clearHostGatewayCache(routeKey, '服务器要求重新选路（1013 rediscover gateway）');
        }
        this.handleDisconnect();
      });
      this.setConnectStage('建立加密通道（Noise IK 握手）…');
      const tRelay: number = Date.now();
      await core.connect();
      if (relay.closeVerdict !== undefined && relay.closeVerdict.rediscoverGateway) {
        throw new Error(relay.closeVerdict.message);
      }
      // 走通了才缓存：这条线路属于「本机 + 本账号 + 这台主机」。
      if (cachedGateway !== gatewayOrigin) {
        this.store.saveHostGateway(routeKey, gatewayOrigin).catch(() => undefined);
        LinkLog.write('gateway', '已缓存线路 ' + gatewayOrigin + '（host=' + deviceId + '）');
      }
      this.gatewayRetryDeviceId = '';
      this.gatewayFallbackDeviceId = '';
      const tSecure: number = Date.now();
      if (!this.isCurrentConnectAttempt(attempt)) {
        discardStaleAttempt();
        return;
      }
      // ICE 体检只用于诊断，绝不能挡在连接主链路上（慢链路下单次 HTTP 可能几十秒）
      if (relay.webRtcAllowed()) {
        this.probeIceConfig(relay, gatewayOrigin, attempt).catch(() => undefined);
      }
      this.setConnectStage('读取主机能力…');
      const gateway: RemoteGateway = new RemoteGateway(core);
      this.activeGateway = gateway;
      // 能力探测是每次连接一个 RPC 往返；主机版本不变就没有重新探测的必要
      const featureKey: string = host.clientVersion + '|' + host.harnessVersion;
      let features: RemoteHostFeatures | undefined = this.featuresCacheKey === featureKey
        ? this.featuresCacheValue : undefined;
      if (features === undefined) {
        features = await gateway.probeHostFeatures();
        this.featuresCacheKey = featureKey;
        this.featuresCacheValue = features;
      } else {
        logInfo('host features cached for ' + featureKey);
      }
      logInfo('host features: sessionFormat=' + features.sessionFormat + ' apiProxy=' + features.apiProxy
        + ' remoteGateway=' + features.remoteGateway + ' caps=' + features.capabilities.join(','));
      this.hostCapabilities = features.capabilities;
      if (!this.isCurrentConnectAttempt(attempt)) {
        discardStaleAttempt();
        return;
      }
      // 上游 0.7.0：Host 宣告 remote.secure.16m.v1 时协商把单条 secure message 上限
      // 提到 16 MiB（4 MiB 直连下载块的前提）。响应由 RemoteClientCore 处理并设置上限；
      // 老 Host 返回 METHOD_NOT_FOUND/FEATURE_NOT_SUPPORTED 就保持 4 MiB。
      if (features.capabilities.indexOf(LARGE_SECURE_MESSAGES_CAPABILITY) >= 0
        && !core.isLargeMessagesNegotiated()) {
        try {
          const accepted: Object = await core.rpc('remote.secure.negotiate',
            { 'maxMessageBytes': NEGOTIATED_SECURE_MESSAGE_BYTES }, 15000);
          const negotiated: Record<string, Object> | undefined = asRecord(accepted);
          if (negotiated === undefined || negotiated['maxMessageBytes'] !== NEGOTIATED_SECURE_MESSAGE_BYTES) {
            logWarn('secure message limit negotiation returned an invalid limit');
          } else {
            LinkLog.write('conn', '已协商 secure 消息上限 16 MiB');
          }
        } catch (error) {
          logInfo('secure message limit negotiation skipped: ' + errorMessage(error));
        }
      }
      // In-band 传输升级（remote.transport.upgrade.v1）：relay-first 认证完成后，
      // 与主机并行协商 WebRTC 直连；切腿不重建 Noise、不重置订阅，失败就留在中继。
      const upgradeBridge: RtcBridge | undefined = this.rtcBridge;
      const upgradeCapable: boolean = features.capabilities.indexOf(TRANSPORT_UPGRADE_CAPABILITY) >= 0;
      const serverWebRtcAllowed: boolean = relay.webRtcAllowed();
      if (HARMONY_LIVE_UPGRADE_ENABLED && plan !== undefined && plan.liveUpgrade
        && serverWebRtcAllowed
        && relay.transportKind() === 'relay' && upgradeCapable && upgradeBridge !== undefined
        && !this.upgradeOnCooldown(deviceId)) {
        const bearer: string = this.netMonitor !== undefined ? this.netMonitor.type : 'unknown';
        // Wi-Fi/有线/未知链路先按 LAN 思路只吃本地候选；蜂窝网络才去取 TURN 配置。
        const preferLan: boolean = bearer !== 'cellular';
        const waitMs: number = preferLan ? 450 : 250;
        const upgraderOptions: TransportUpgraderOptions =
          new TransportUpgraderOptions(core, secure, upgradeBridge);
        // 回调里用它校验「升级结果是否还属于当前连接」：断线重连后旧 upgrader 的
        // 迟到回调不能把新连接的传输标签改掉。
        let createdUpgrader: TransportUpgrader | undefined = undefined;
        upgraderOptions.connectionId = relay.connectionInfo().connectionId;
        upgraderOptions.fetchIceServers = (connectionId: string): Promise<string> => {
          return this.ensureApi().then((api: RemoteServerApi) => api.iceServersJson(connectionId, gatewayOrigin));
        };
        upgraderOptions.onUpgraded = (mode: string): void => {
          if (createdUpgrader === undefined || this.upgrader !== createdUpgrader
            || !this.isCurrentConnectAttempt(attempt) || this.core !== core || this.activeRelay !== relay) {
            return;
          }
          this.transportLabel = mode;
          this.applySlowLink(mode);
          LinkLog.write('conn', '传输已升级 · ' + mode);
          logInfo('transport upgraded transport=' + mode);
          this.pushLinkEvent('传输已升级 · ' + mode);
          this.notify();
        };
        upgraderOptions.onTelemetry = (telemetry: TransportUpgradeTelemetry): void => {
          // 只记阶段/时长/字节数，不记 SDP、候选地址或密文。
          logInfo('transport upgrade outcome=' + telemetry.outcome
            + ' from=' + telemetry.from
            + ' to=' + (telemetry.to.length > 0 ? telemetry.to : '—')
            + ' duration=' + telemetry.durationMs + 'ms'
            + ' relaySent=' + telemetry.relaySentBytes
            + ' relayReceived=' + telemetry.relayReceivedBytes
            + (telemetry.reason.length > 0 ? ' error=' + telemetry.reason : ''));
        };
        const upgrader: TransportUpgrader = new TransportUpgrader(upgraderOptions);
        createdUpgrader = upgrader;
        this.upgrader = upgrader;
        // 首屏还没铺开：第一轮（LAN-only）现在就跑；若它没接通，第二轮（带 STUN/TURN）
        // 推迟到首屏之后——否则 offer RPC 会排在大份 session/list 后面 8 秒超时
        // （实测手机连 MatePad Edge 时就是这样）。
        this.firstScreenLoaded = false;
        this.upgradeIceRetryPending = false;
        // 后台协商，绝不挡连接主链路；失败就当没升级，继续用中继。
        this.startTransportUpgrade(upgrader, preferLan, deviceId);
        // 给快的直连路径一个有界窗口：LAN/P2P 能在历史/目录大请求之前切过去，
        // 高延迟蜂窝网络最多等 250ms 就回落到中继，不乱拖连接速度。
        this.setConnectStage('尝试直连数据面…');
        await upgrader.waitForInitialWindow(waitMs);
        if (!this.isCurrentConnectAttempt(attempt)) {
          discardStaleAttempt();
          return;
        }
      } else if (HARMONY_LIVE_UPGRADE_ENABLED && plan !== undefined && plan.liveUpgrade && !serverWebRtcAllowed) {
        logInfo('server disabled WebRTC; skipping in-band upgrade');
      } else if (HARMONY_LIVE_UPGRADE_ENABLED && plan !== undefined && plan.liveUpgrade && !upgradeCapable) {
        // 老 Host 不认升级：relay-first 下没有 pre-auth 直连可回落，保持中继数据面。
        logInfo('host does not advertise ' + TRANSPORT_UPGRADE_CAPABILITY + '; staying on relay');
      } else if (HARMONY_LIVE_UPGRADE_ENABLED && plan !== undefined && !plan.liveUpgrade) {
        // 用户选了 TURN 优先或仅服务器中继：不做带内升级，别偷偷换掉用户指定的路径。
        logInfo('transport preference disables in-band upgrade');
      }
      const harness: HarnessAlphaClient =
        new HarnessAlphaClient(core, features.sessionFormat, (frame: HarnessClientFrame) => {
          this.handleFrame(frame);
        });
      attemptHarness = harness;
      if (!this.isCurrentConnectAttempt(attempt) || this.core !== core) {
        harness.close(false).catch(() => undefined);
        throw new Error('Connection cancelled');
      }
      this.harness = harness;
      // 0.6.8 起主机才会声明 workspace.git.read.v1：据此决定要不要露出「Git 审查」入口
      harness.setHostCapabilities(features.capabilities);
      this.setConnectStage('订阅会话事件…');
      await harness.start();
      const tHarness: number = Date.now();
      NetTrace.record('connect 分段', tHarness - t0,
        '设备信息 ' + (tDevice - t0) + 'ms · 中继+握手 ' + (tSecure - tRelay) + 'ms'
        + ' · 订阅 ' + (tHarness - tSecure) + 'ms', true);
      if (!this.isCurrentConnectAttempt(attempt)) {
        discardStaleAttempt();
        return;
      }
      // Enter the chat as soon as the secure harness channel is live: the session
      // list is loaded afterwards so a slow host never keeps the user locked out.
      this.connectedHostName = host.name.length > 0 ? host.name : '远程主机';
      this.connectedDeviceId = host.deviceId;
      // 换主机就把上一台的待答交互清掉：事件 id 只在那台主机上有意义
      if (this.pendingInteractionsHost !== host.deviceId) {
        this.pendingInteractions.clear();
        this.notifiedInteractions.clear();
        this.cancelAttentionNotices();
        this.pendingInteractionsHost = host.deviceId;
      }
      this.connectedHostHarness = host.harnessVersion;
      this.connectedHostClient = host.clientVersion;
      this.transportLabel = this.transportLabelFor(relay);
      this.applySlowLink(this.transportLabel);
      this.rememberCombo();
      LinkLog.write('conn', '已连接 · ' + this.transportLabel);
      logInfo('connected to host ' + host.deviceId + ' transport=' + this.transportLabel);
      const lanSkip: string = relay.lanSkipReason();
      this.pushLinkEvent('已连接 · ' + this.transportLabel
        + (lanSkip.length > 0 && this.transportLabel !== 'lan' ? '（' + lanSkip + '）' : ''));
      // 记住这台主机：下次启动自动连它
      this.store.saveLastHost(host.deviceId);
      this.store.saveHostInfo(JSON.stringify({
        'deviceId': host.deviceId,
        'name': host.name,
        'platform': host.platform,
        'identityKey': host.identityKey,
        'clientVersion': host.clientVersion,
        'harnessVersion': host.harnessVersion
      }));
      this.autoConnectSuppressed = false;
      // 连着主机时申请长时任务：熄屏/后台不再被系统冻结，心跳与直连都活着
      // 手机还会顺手把「胶囊」要轮播的几行字交给保活模块（PC 不启用）
      KeepAlive.setCapsuleProvider((): string[] => this.capsuleLines());
      // 中继（慢链路）下先别探测：Bot 自检 / 精简历史 与首屏会话列表抢同一条中继，
      // 挪到首屏之后的定时器里补（fast 链路保持现状）。
      const slowAtConnect: boolean = this.slowLink;
      if (!slowAtConnect) {
        this.probeBotTeam();
      }
      this.startBotAutoPoll();
      KeepAlive.start().catch(() => undefined);
      // 精简历史：主机侧把历史工具参数/输出转摘要（remote.history.configure）
      if (!slowAtConnect) {
        this.applyCompactHistory().catch(() => undefined);
      }
      this.connectCount += 1;
      this.connectedAt = Date.now();
      if (this.lastDisconnectAt > 0) {
        this.lastRecoveryMs = this.connectedAt - this.lastDisconnectAt;
      }
      const wasDown: boolean = this.linkDownNoted;
      this.linkDownNoted = false;
      if (wasDown && this.lastDisconnectAt > 0) {
        // 6 秒内界面上给一句「已恢复连接 · 用时 Xs」
        this.recoveredNoticeUntil = Date.now() + 6000;
      }
      LinkLog.write('stat', '连接 #' + this.connectCount
        + ' · transport=' + this.transportLabel
        + (this.lastRecoveryMs > 0 ? ' · 恢复耗时 ' + (Math.round(this.lastRecoveryMs / 100) / 10) + 's' : '')
        + ' · 本次运行断线 ' + this.disconnectCount + ' 次'
        + (lanSkip.length > 0 && this.transportLabel !== 'lan' ? ' · 没直连：' + lanSkip : ''));
      this.reconnectAttempt = 0;
      this.reconnectExhausted = false;
      this.autoRecovering = false;
      this.longRetryMode = false;
      this.offlineWaitSince = 0;
      this.reconnectStatus = '';
      this.clearReconnectTimer();
      this.connectStage = '';
      this.clearRetry();
      this.reconnecting = false;
      this.phase = PHASE_CHAT;
      this.notify();
      // 工作区快照一到，侧栏才能把会话分对组；别再多等 4 秒才发起请求。
      // 与会话列表并行拉，结果晚到期间的分组差异由侧栏 ForEach 的渲染键重建。
      this.loadWorkspaces().catch(() => undefined);
      await this.loadSessionsAfterConnect();
      if (!this.isCurrentConnectAttempt(attempt) || this.harness !== harness) {
        return;
      }
      // 首屏铺开了：此前被推迟的第二轮升级（带 STUN/TURN）现在补发，中继管道空出来
      // 了，offer/answer 不会再被大份 session/list 挡住。
      this.firstScreenLoaded = true;
      if (this.upgradeIceRetryPending) {
        this.upgradeIceRetryPending = false;
        const retryUpgrader: TransportUpgrader | undefined = this.upgrader;
        if (retryUpgrader !== undefined) {
          this.startTransportUpgrade(retryUpgrader, false, deviceId);
        }
      }
      // 慢链路下的 Bot 自检 / 精简历史仍然要避开首屏：挪到首屏之后再做。
      if (slowAtConnect) {
        setTimeout(() => {
          if (this.phase === PHASE_CHAT) {
            this.probeBotTeam();
            this.applyCompactHistory().catch(() => undefined);
          }
        }, 4000);
      }
      return;
    } catch (error) {
      if (!this.isCurrentConnectAttempt(attempt)) {
        discardStaleAttempt();
        return;
      }
      // 授权失败 / 连接被顶掉 / 未知关闭码：自动重连只会让用户以为在恢复（上游 355fa920）。
      const closeVerdict: CloseVerdict | undefined = routeRelay !== undefined ? routeRelay.closeVerdict : undefined;
      if (closeVerdict !== undefined && closeVerdict.stopAutoReconnect) {
        LinkLog.write('conn', '连接终止（不自动重连）：' + closeVerdict.message);
        this.errorMsg = closeVerdict.message;
        this.reconnectAttempt = 0;
        this.reconnectExhausted = false;
        this.autoRecovering = false;
        this.reconnecting = false;
        this.reconnectStatus = '';
        this.setRetry('重新连接', () => {
          this.connectDevice(deviceId);
        });
        this.teardownConnection(false, attempt);
        if (this.phase !== PHASE_DEVICES) {
          this.phase = PHASE_DEVICES;
        }
        this.notify();
        return;
      }
      const rediscover: boolean = routeRelay !== undefined && routeRelay.closeVerdict !== undefined
        && routeRelay.closeVerdict.rediscoverGateway;
      logError('connect failed');
      // 以前这里只写死「device」，真实原因永远查不到；现在带上主机的原话
      LinkLog.write('conn', '连接失败 (' + deviceId.slice(0, 8) + '): ' + errorMessage(error));
      // 「主机不在线」= 服务器已经回来了、只是主机插件还没重新注册：这不是连接失败，
      // 属于「等主机回来」的状态，不该消耗重连次数（否则 6 次很快烧完就彻底停了）。
      const failureText: string = errorMessage(error);
      const hostOffline: boolean = failureText.toLowerCase().indexOf('host is offline') >= 0
        || failureText.indexOf('设备不在线') >= 0;
      if (hostOffline && this.lastDeviceId === deviceId) {
        // 这台离线就别再当「上次主机」惦记着，回前台时不要反复撞它
        this.lastDeviceId = '';
        LinkLog.write('conn', '上次主机离线，清除自动重连目标 ' + deviceId.slice(0, 8));
      }
      // 线路作废的信号：
      // 1) 服务器明确喊 1013 `rediscover gateway`；
      // 2) 缓存命中的地址连不上（传输层直接失败或主机不在线）——缓存指向的那条线已经不承载这台主机；
      // 3) 刚才查线路就失败了，只按标准地址试了一次（主机不在线时值得再查一遍）。
      const routeBroken: boolean = hostOffline || isRouteFailure(error);
      // 缓存里记的是「非标准地址」（pro 线路）而它连不上 → 重试直接回退标准地址，
      // 不再去问 Server 要同一个答案；缓存里记的就是标准地址时，重试才需要重新查询。
      const cachedForeignFailed: boolean = usedCachedGateway && routeBroken && cachedGateway !== serverBase;
      staleRoute = rediscover || (usedCachedGateway && routeBroken) || (discoveryFailed && hostOffline);
      if (staleRoute) {
        this.clearHostGatewayCache(routeKey, rediscover ? '服务器要求重新选路'
          : (usedCachedGateway ? '缓存线路连不上（' + (hostOffline ? '主机不在线' : '传输失败') + '）'
            : '线路查询失败且标准地址连不上（主机不在线）'));
      }
      if (cachedForeignFailed && !rediscover) {
        this.gatewayFallbackDeviceId = deviceId;
        gatewayRetryToStandard = true;
      }
      // 换址重试只做一次：闸门按主机记，重试仍失败就落回普通失败/退避路径，不会热循环。
      gatewayRetry = staleRoute && this.isCurrentConnectAttempt(attempt) && deviceId === this.lastDeviceId
        && this.gatewayRetryDeviceId !== deviceId;
      if (gatewayRetry) {
        this.gatewayRetryDeviceId = deviceId;
      }
      if (hostOffline && this.isCurrentConnectAttempt(attempt)) {
        if (this.offlineWaitSince === 0) {
          this.offlineWaitSince = Date.now();
        }
        // 等主机回来的窗口最多 90 秒；超时后按普通失败处理（正常烧完退避并交回用户）
        if (Date.now() - this.offlineWaitSince < 90000) {
          this.reconnectAttempt = Math.min(this.reconnectAttempt, 1);
        } else {
          this.offlineWaitSince = 0;
        }
      }
      const autoRetry: boolean = this.isCurrentConnectAttempt(attempt) && deviceId === this.lastDeviceId
        && !gatewayRetry && (this.reconnectAttempt > 0 || this.autoRecovering);
      if (this.isCurrentConnectAttempt(attempt) && !autoRetry && !gatewayRetry) {
        this.errorMsg = errorMessage(error);
        this.setRetry('重新连接', () => {
          this.connectDevice(deviceId);
        });
      }
      this.teardownConnection(false, attempt);
      if (this.phase !== PHASE_DEVICES) {
        this.phase = PHASE_DEVICES;
      }
      if (autoRetry) {
        // 自动重连期间的单次失败不打断退避序列，继续按下一档重试（长退避也一直试）。
        // 例外：失败原因是「主机不在线」——说明服务器已经回来了，只是主机插件还没重新注册，
        // 这种通常几秒内就好，按 30 秒退避去等纯属浪费（实测恢复被拖到 34.8 秒）。
        const index: number = Math.min(this.reconnectAttempt, AppRuntime.RECONNECT_DELAYS_MS.length - 1);
        const delay: number = hostOffline
          ? Math.min(2000, AppRuntime.RECONNECT_DELAYS_MS[index])
          : AppRuntime.RECONNECT_DELAYS_MS[index];
        this.reconnectAttempt += 1;
        this.longRetryMode = !hostOffline
          && this.reconnectAttempt > AppRuntime.FAST_RECONNECT_ATTEMPTS;
        if (hostOffline) {
          // 主机侧还没回来时，说明「服务器通了、主机还没上线」，别用「重连失败」吓人
          const waited: number = this.offlineWaitSince > 0
            ? Math.round((Date.now() - this.offlineWaitSince) / 1000) : 0;
          this.reconnectStatus = '主机还没重新上线，' + Math.round(delay / 1000)
            + ' 秒后再试（已等 ' + waited + ' 秒）';
        } else {
          this.reconnectStatus = this.describeRetry('重连失败', delay);
        }
        LinkLog.write('conn', '自动重连失败，' + Math.round(delay / 1000) + 's 后第 '
          + this.reconnectAttempt + ' 次' + (this.longRetryMode ? '（长退避）' : ''));
        this.scheduleReconnect(deviceId, delay);
      }
    } finally {
      this.clearConnectDeadline(attempt);
    }
    if (gatewayRetry) {
      // 缓存已清掉：下一次 connectDevice 要么直接回退标准地址，要么重新向 Server 查询线路。
      LinkLog.write('gateway', '换址重试一次（'
        + (gatewayRetryToStandard ? '回退标准地址' : '重新查询线路') + '，host=' + deviceId + '）');
      this.scheduleReconnect(deviceId, AppRuntime.GATEWAY_RETRY_DELAY_MS);
    }
    this.notify();
  }

  private isCurrentConnectAttempt(attempt: number): boolean {
    return this.activeConnectAttempt === attempt && this.connectAttempts.isCurrent(attempt);
  }

  /** 起连接看门狗：不这么做的话，某条路径卡住会让界面永远停在「正在连接」。 */
  private armConnectDeadline(deviceId: string, attempt: number): void {
    this.clearConnectDeadline();
    this.connectDeadlineTimer = setTimeout(() => {
      if (!this.isCurrentConnectAttempt(attempt) || this.phase !== PHASE_CONNECTING) {
        return;
      }
      this.connectDeadlineTimer = -1;
      const seconds: number = Math.round(AppRuntime.CONNECT_DEADLINE_MS / 1000);
      logWarn('connect deadline hit after ' + seconds + 's');
      const stageNow: string = this.connectStage.length > 0 ? this.connectStage : '—';
      LinkLog.write('conn', '连接超过 ' + seconds + ' 秒没完成，判超时并放弃（stage='
        + stageNow + '）');
      if (stageNow.indexOf('读取主机能力') >= 0) {
        // 握手过了、能力请求没回来 = 数据面不通（常见于 TURN/P2P 被网络挡住）。
        // 落成真正的升级冷却：接下来 10 分钟该主机不再尝试直连升级，只走中继。
        // （旧代码只置了 relayFallback，从没有任何地方读它，日志承诺的降级从没发生。）
        this.relayFallback = true;
        this.markUpgradeFailure(deviceId);
        LinkLog.write('conn', '数据面疑似不通，10 分钟内该主机不再尝试直连升级（只走中继）');
      }
      this.connectCancelled = true;
      this.teardownConnection();
      this.connectStage = '';
      this.phase = PHASE_DEVICES;
      this.errorMsg = '连接超时（' + seconds + ' 秒没走完握手）：已主动断开。请检查网络后点「连接」重试。';
      this.setRetry('重新连接', () => {
        this.connectDevice(deviceId);
      });
      this.notify();
    }, AppRuntime.CONNECT_DEADLINE_MS);
  }

  private clearConnectDeadline(attempt?: number): void {
    if (attempt !== undefined && attempt !== this.activeConnectAttempt) {
      return;
    }
    if (this.connectDeadlineTimer !== -1) {
      clearTimeout(this.connectDeadlineTimer);
      this.connectDeadlineTimer = -1;
    }
  }

  /**
   * 网关缓存的 scope：Server + 账号 + 本机设备 + 目标主机。
   *
   * 换服务器/换账号后再连同一台主机（deviceId 不同账号间也可能撞上）不该复用旧缓存，
   * 所以这四件事都算进键里；SecureStore 再把整串哈希成 preferences 的键名。
   */
  private routeKeyFor(config: StoredServerConfig, clientDeviceId: string, hostDeviceId: string): string {
    return JSON.stringify([config.baseUrl, config.email, clientDeviceId, hostDeviceId]);
  }

  /**
   * 向 Server 查询这台主机该走哪个网关（上游 0.6.9 的分线路由，`/api/v1/routing/hosts/{hostId}`）。
   *
   * 三条硬规矩：
   * - 端点不存在（老 Server 回 404）= 静默按标准地址连，用户不该看到任何提示；
   * - 查询失败（网络/鉴权/响应不合法）也先按标准地址连，但记 `failed`，连不上时再查一次；
   * - 无论成功失败都要落一行 `[gateway]` 到 LinkLog，排障时能看出「为什么走了这条线」。
   */
  private async resolveHostGateway(deviceId: string, baseUrl: string): Promise<HostGatewayRoute> {
    const route: HostGatewayRoute = new HostGatewayRoute();
    route.origin = baseUrl;
    try {
      const api: RemoteServerApi = await this.ensureApi();
      const resolved: HostGatewayRoute = await api.discoverHostGateway(deviceId,
        AppRuntime.GATEWAY_DISCOVERY_BUDGET_MS);
      if (resolved.endpointMissing) {
        route.endpointMissing = true;
        LinkLog.write('gateway', '服务端没有路由发现端点（404），按标准地址连接 ' + baseUrl);
        return route;
      }
      route.lane = resolved.lane;
      route.origin = resolved.origin;
      LinkLog.write('gateway', '服务端线路 ' + (resolved.lane.length > 0 ? resolved.lane : '?')
        + ' → ' + resolved.origin + '（host=' + deviceId + '）');
      return route;
    } catch (error) {
      const reason: string = errorMessage(error);
      route.failed = true;
      route.origin = baseUrl;
      LinkLog.write('gateway', '线路查询失败（' + reason + '），先按标准地址连接 ' + baseUrl);
      logWarn('gateway discovery failed');
      return route;
    }
  }

  /** 清掉这台主机的网关缓存（失败路径与 1013 都要清，下一次建连才会重新查询）。 */
  private clearHostGatewayCache(routeKey: string, reason: string): void {
    if (routeKey.length === 0) {
      return;
    }
    LinkLog.write('gateway', '清除线路缓存：' + reason);
    try {
      this.store.saveHostGateway(routeKey, '').catch(() => undefined);
    } catch (error) {
      logWarn('gateway cache clear failed');
    }
  }

  /**
   * 复用连接后做一次真实体检：拉会话列表。
   * 拉不到（传输类失败）说明这条链路其实是死的——干净重连一次，
   * 而不是把「会话列表加载失败」甩给用户让他自己杀进程。
   */
  private reuseThenVerify(deviceId: string): void {
    this.loadSessionsAfterConnect().then(() => {
      if (!this.sessionsLoadFailed) {
        return;
      }
      const cause: Object | undefined = this.lastListError;
      if (cause !== undefined && !isTransportFailure(cause)) {
        // 主机拒绝（业务类）不是链路问题：重连也白搭，交给用户看红条
        LinkLog.write('conn', '复用后列表被主机拒绝（业务类），不重连');
        return;
      }
      LinkLog.write('conn', '复用后列表拉不到，判定链路已死 → 干净重连');
      this.pushLinkEvent('复用连接不可用，已自动重连');
      this.teardownConnection();
      this.keepAliveDeviceId = '';
      this.connectDevice(deviceId).catch((error: Error) => {
        logWarn('auto reconnect after failed reuse');
      });
    }).catch((error: Error) => {
      logWarn('reuse verify failed');
    });
  }

  cancelConnect(): void {
    if (this.phase !== PHASE_CONNECTING) {
      return;
    }
    this.connectCancelled = true;
    this.connectStage = '';
    this.teardownConnection();
    this.phase = PHASE_DEVICES;
    this.notify();
  }

  /**
   * 返回设备列表但**保持连接**：同一台主机再进去不重新认证、不重新握手。
   * 真正的断开走 disconnectAndClose()。
   */
  keepAliveToDevices(): void {
    if (this.phase !== PHASE_CHAT) {
      return;
    }
    this.phase = PHASE_DEVICES;
    this.keepAliveDeviceId = this.connectedDeviceId;
    this.errorMsg = '';
    this.notify();
  }

  /**
   * 会话里切换主机（顶栏胶囊 → 切换主机）。
   *
   * 不能直接调 connectDevice：它只在「设备页」或「聊天页但正在重连」时才干活，
   * 在正常聊天里会直接 return —— 表现就是点了没反应。
   * 这里先把当前连接拆掉退回设备页，再连新的那台。
   */
  async switchHost(deviceId: string): Promise<void> {
    if (deviceId.length === 0) {
      return;
    }
    if (deviceId === this.connectedDeviceId) {
      return;
    }
    LinkLog.write('conn', '切换主机 → ' + deviceId + '（原 ' + this.connectedDeviceId + '）');
    this.teardownConnection();
    this.keepAliveDeviceId = '';
    this.clearReconnectTimer();
    this.clearNetLossCheck();
    this.clearConnectDeadline();
    this.reconnectExhausted = false;
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.reconnectStatus = '';
    this.errorMsg = '';
    this.phase = PHASE_DEVICES;
    this.notify();
    await this.connectDevice(deviceId);
  }

  /** 设备列表里「断开连接」用：真的拆掉会话。 */
  disconnectAndClose(): void {
    if (this.phase !== PHASE_CHAT && this.phase !== PHASE_DEVICES) {
      return;
    }
    LinkLog.write('conn', '用户主动断开连接');
    this.autoConnectSuppressed = true;
    this.store.saveLastHost('');
    this.teardownConnection();
    this.keepAliveDeviceId = '';
    this.clearReconnectTimer();
    this.clearNetLossCheck();
    this.clearConnectDeadline();
    this.reconnectExhausted = false;
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.reconnectStatus = '';
    this.phase = PHASE_DEVICES;
    this.notify();
  }

  disconnectToDevices(): void {
    if (this.phase !== PHASE_CHAT) {
      return;
    }
    this.teardownConnection();
    this.clearReconnectTimer();
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.reconnectStatus = '';
    this.phase = PHASE_DEVICES;
    this.errorMsg = '';
    this.notify();
    this.refreshDevices();
  }

  /** 私钥已丢失时重置身份：清本地身份/凭据，重新生成，然后回到登录页。 */
  async resetIdentityAndRestart(context: common.Context): Promise<void> {
    await this.store.resetIdentity();
    this.identity = undefined;
    this.credentials = undefined;
    this.config = await this.store.loadConfig();
    this.identityBlocked = false;
    this.errorMsg = '';
    this.phase = PHASE_BOOT;
    this.notify();
    await this.bootstrap(context);
  }

  /** 解锁 / 回到前台后重试读取设备身份。 */
  retryBootstrap(context: common.Context): void {
    if (!this.identityBlocked) {
      return;
    }
    this.identityBlocked = false;
    this.errorMsg = '';
    this.phase = PHASE_BOOT;
    this.notify();
    this.bootstrap(context);
  }

  async logout(): Promise<void> {
    this.teardownConnection();
    this.autoConnectSuppressed = true;
    this.store.saveLastHost('');
    // 换账号/换服务器就把打点与抖动计数清零，别把上一台的数字带到下一台上看
    NetTrace.reset();
    this.sessionsSnapshot = [];
    this.sessionsSnapshotHost = '';
    // 退出前先把手上的登录态存成 profile：以后在设置里一键切回来，不用重输密码
    await this.rememberProfile();
    this.phase = PHASE_SETUP;
    this.setBusy(false);
    this.errorMsg = '';
    this.devices = [];
    this.credentials = undefined;
    await this.store.clearCredentials();
    this.notify();
  }

  /**
   * 把「主机不接受这条路径」的原始报错翻成人话。
   * 协议收紧后 workspaceFiles/read* 只允许 Session 工作区内、且拒绝越界符号链接，
   * 报错原文是英文的路径/权限描述，直接弹给用户等于没说。
   */
  private fileAccessHint(error: Object): Error {
    const text: string = errorMessage(error).toLowerCase();
    const denied: boolean = text.indexOf('outside') >= 0 || text.indexOf('escape') >= 0
      || text.indexOf('forbidden') >= 0 || text.indexOf('permission') >= 0
      || text.indexOf('denied') >= 0 || text.indexOf('not within') >= 0;
    if (!denied) {
      return asError(error);
    }
    return new Error('主机拒绝读取这个路径：新版主机只允许读取当前会话工作区内（cwd）的文件。'
      + '把文件放到该工作区，或让主机上的 agent 先复制过来。');
  }

  /** 取主机上一张图片的 base64（消息里的本地图片路径）。 */
  /**
   * 图片路径归一化：Markdown 可能给出 `<…>`、`file://`、百分号编码、`./` 相对路径。
   * 全部收敛到「主机上的绝对路径」再往下走 —— 以前每个调用点各自处理，
   * 于是每来一种新写法就挂一次（尖括号那类问题就是这么漏的）。
   */
  private normalizeImagePath(raw: string, cwd: string): string {
    let path: string = raw.trim();
    if (path.startsWith('<') && path.endsWith('>')) {
      path = path.substring(1, path.length - 1).trim();
    }
    if (path.startsWith('file://')) {
      path = path.substring('file://'.length);
    }
    if (path.indexOf('%') >= 0) {
      try {
        path = decodeURIComponent(path);
      } catch (error) {
        // 不是合法编码就按原样用
      }
    }
    if (path.startsWith('~/')) {
      path = '/storage/Users/currentUser/' + path.substring(2);
    }
    if (path.length > 0 && path.charAt(0) !== '/' && cwd.length > 0) {
      path = cwd.endsWith('/') ? cwd + path : cwd + '/' + path;
    }
    return path;
  }

  /**
   * **取主机图片的唯一入口**：所有图片（Markdown、Bot 附件、预览）都走这里，
   * 归一化 + 固定的四级阶梯，并在日志里写明用哪一级成功、失败原因是什么。
   * 阶梯：当前会话 → 工作区浏览器 scope → cwd 是路径前缀的其他会话 → DS-Bot markdown-image
   */
  async readHostImageBase64(rawPath: string): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    const normalized: string = this.normalizeImagePath(rawPath, this.currentSessionCwd());
    const attempts: string[] = [];
    const tryScope = async (scope: string, label: string): Promise<string> => {
      if (scope.length === 0) {
        return '';
      }
      try {
        const data: string = await harness.readFileBase64(scope, normalized);
        if (data.length > 0) {
          LinkLog.write('img', '读到 [' + label + '] ' + normalized);
          return data;
        }
      } catch (error) {
        attempts.push(label + ': ' + errorMessage(error));
      }
      return '';
    };

    // ① 当前会话
    let data: string = await tryScope(this.currentSessionId, '当前会话');
    if (data.length > 0) {
      return data;
    }
    // ② 工作区浏览器 scope
    if (this.browseScope.length > 0 && this.browseScope !== this.currentSessionId) {
      data = await tryScope(this.browseScope, '工作区scope');
      if (data.length > 0) {
        return data;
      }
    }
    // ③ cwd 是路径前缀的其他会话（父级工作区）
    data = await this.readImageViaOtherSession(harness, normalized, 'outside the workspace');
    if (data.length > 0) {
      LinkLog.write('img', '读到 [同工作区会话] ' + normalized);
      return data;
    }
    // ④ DS-Bot markdown-image（Bot 自己的目录）
    data = await this.readImageViaBotMarkdown(normalized);
    if (data.length > 0) {
      LinkLog.write('img', '读到 [DS-Bot] ' + normalized);
      return data;
    }
    LinkLog.write('img', '全部失败 ' + normalized + ' :: ' + attempts.join(' | '));
    throw new Error('这张图读不到（' + normalized + '）：' + (attempts.length > 0 ? attempts[0] : '主机拒绝'));
  }

  /** 当前会话的 cwd（取不到就用空串）。 */
  private currentSessionCwd(): string {
    for (const session of this.sessions) {
      if (session.sessionId === this.currentSessionId) {
        return session.cwd;
      }
    }
    return '';
  }

  /**
   * 把聊天里的本地文件链接补成主机上的绝对路径。
   * 相对路径按当前会话 cwd 解析；拿不到 cwd 时原样返回（不瞎猜），由上层沿用旧行为。
   */
  resolveLocalFilePath(raw: string): string {
    let path: string = raw.trim();
    if (path.startsWith('file://')) {
      path = path.substring('file://'.length);
    }
    if (path.length === 0) {
      return path;
    }
    // 已经是绝对路径（含 Windows 盘符）就别再拼 cwd。
    if (path.startsWith('/') || /^[A-Za-z]:[\\/]/.test(path)) {
      return path;
    }
    const cwd: string = this.currentSessionCwd();
    if (cwd.length === 0) {
      return path;
    }
    if (cwd.endsWith('/') || cwd.endsWith('\\')) {
      return cwd + path;
    }
    // Windows 主机给的是反斜杠 cwd，跟着它的分隔符走，别拼出 `C:\a/b`。
    const separator: string = cwd.indexOf('\\') >= 0 && cwd.indexOf('/') < 0 ? '\\' : '/';
    return cwd + separator + path;
  }

  async readImageBase64(path: string): Promise<string> {
    try {
      return await this.readHostImageBase64(path);
    } catch (error) {
      throw this.fileAccessHint(asError(error));
    }
  }

  /**
   * 经 Host loopback 白名单端口拉一张图片（base64）。
   * 用于把图片发布在 Host `127.0.0.1:<port>` 上的插件；端口不在 Host 的
   * `loopback.ports` 白名单里时，Host 会拒绝，这里原样抛出由界面显示失败原因。
   */
  async readHostImage(port: number, path: string, task: ImageLoad): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    try {
      const base64: string = await harness.loopbackHttpGet(port, path, task);
      LinkLog.write('img', 'loopback 读到 ' + port + path);
      return base64;
    } catch (error) {
      // 只留一行原因：给界面显示，也方便在日志里对上「为什么这张图没出来」。
      LinkLog.write('img', 'loopback 失败 ' + port + path + ' :: ' + errorMessage(error));
      // 单次 RPC 超时是最常见的一种「图一直转圈」，换成用户看得懂的话。
      if (error instanceof RemoteGatewayError && error.code === 'RPC_TIMEOUT') {
        throw new Error(t('加载超时（Host 无响应）'));
      }
      throw asError(error);
    }
  }

  /** 用 DS-Bot 的 markdown-image 读图（按 Bot 会话校验路径）；读不到返回空串。 */
  /**
   * 用「cwd 是这张图所在目录前缀」的其他会话去读。
   * 典型场景：会话 cwd 是 WorkBuddy/xxx，图片在 WorkBuddy/ 根目录。
   * 只按最长前缀挑 2 个候选，避免打出一堆 RPC。
   */
  private async readImageViaOtherSession(harness: HarnessAlphaClient, path: string,
    reason: string): Promise<string> {
    if (reason.indexOf('outside the workspace') < 0
      && reason.indexOf('unavailable') < 0 && reason.length > 0) {
      return '';
    }
    const candidates: HarnessRemoteSession[] = [];
    for (const session of this.sessions) {
      const cwd: string = session.cwd;
      if (cwd.length === 0 || session.sessionId === this.currentSessionId) {
        continue;
      }
      const prefix: string = cwd.endsWith('/') ? cwd : cwd + '/';
      if (path.startsWith(prefix)) {
        candidates.push(session);
      }
    }
    if (candidates.length === 0) {
      return '';
    }
    candidates.sort((a: HarnessRemoteSession, b: HarnessRemoteSession) => b.cwd.length - a.cwd.length);
    for (let i = 0; i < candidates.length && i < 2; i++) {
      try {
        return await harness.readFileBase64(candidates[i].sessionId, path);
      } catch (error) {
        // 换下一个候选
      }
    }
    return '';
  }

  private async readImageViaBotMarkdown(path: string): Promise<string> {
    const api: BotApi | undefined = this.botClient();
    if (api === undefined) {
      return '';
    }
    const sessions: string[] = [];
    if (this.botTargetKind === 'bot' && this.botTargetSession.length > 0) {
      sessions.push(this.botTargetSession);
    }
    for (const bot of this.botTeam.bots) {
      if (bot.sessionId.length > 0 && sessions.indexOf(bot.sessionId) < 0 && sessions.length < 3) {
        sessions.push(bot.sessionId);
      }
    }
    for (const sessionId of sessions) {
      try {
        const value: Record<string, Object> = await api.markdownImage(sessionId, path);
        const bytes: string = jsonStr(value, 'bytes', '');
        if (bytes.length > 0) {
          return bytes;
        }
      } catch (error) {
        // 这个会话不认，换下一个
      }
    }
    return '';
  }

  /**
   * 查一次系统层面的通知开关。用户手里那个「通知」开关只控制我们要不要发，
   * 系统里关掉的话 publish 会直接失败（PC 上就踩到过），诊断页得把两者分开显示。
   */
  async refreshNotificationState(): Promise<void> {
    try {
      this.systemNotificationEnabled = await notificationManager.isNotificationEnabled();
    } catch (error) {
      this.systemNotificationEnabled = false;
    }
    this.notificationStateChecked = true;
    this.notify();
  }

  /** 申请通知权限（用户第一次开启开关时调）。 */
  async requestNotificationPermission(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const granted: boolean = await notificationManager.isNotificationEnabled();
      if (granted) {
        return true;
      }
      await notificationManager.requestEnableNotification(context);
      return await notificationManager.isNotificationEnabled();
    } catch (error) {
      logWarn('notification permission failed');
      return false;
    }
  }

  /**
   * 需要用户动手的交互（审批 / 提问）在后台到达时提醒一次。
   * 这类卡片只在会话里可见，App 切到后台就完全静默 —— 用户回来只看到「没有反应」。
   * key 用于去重：重连补发会重放同一条审批，重复弹通知只会打扰人。
   * base 决定落在哪个区间：审批和提问各占一段，并发交互不会共用一个固定 id。
   */
  private publishAttentionNotice(title: string, text: string, key: string, base: number,
    sessionId: string = ''): void {
    if (!this.notificationsEnabled || !this.appBackground) {
      return;
    }
    // 没有 key 的调用（理论上不会有）也要给个不同 id，别都挤到区间起点。
    const noticeKey: string = key.length > 0 ? key : String(Date.now());
    if (key.length > 0) {
      if (this.notifiedInteractions.has(key)) {
        LinkLog.write('notify', '同一条交互已在后台提醒过，跳过 ' + key.slice(0, 8));
        return;
      }
      this.notifiedInteractions.add(key);
    }
    const id: number = noticeIdFor(base, noticeKey);
    if (key.length > 0) {
      this.attentionNoticeIds.set(key, id);
    }
    this.queueNotice(id, () => this.sendAttentionNotice(title, text, id, sessionId));
  }

  // 同一条通知的撤销必须等在途 WantAgent 和 publish 完成，否则清掉的通知会又冒出来。
  private queueNotice(id: number, operation: () => Promise<void>): void {
    const previous: Promise<void> = this.noticeOperations.get(id) ?? Promise.resolve();
    const pending: Promise<void> = previous.then(operation).catch(() => {
      logWarn('notification operation failed');
    });
    this.noticeOperations.set(id, pending);
    pending.then(() => {
      if (this.noticeOperations.get(id) === pending) {
        this.noticeOperations.delete(id);
      }
    });
  }

  private async sendAttentionNotice(title: string, text: string, id: number,
    sessionId: string): Promise<void> {
    // 默认渠道是「静默」级别：只进通知栏、不响不震。审批/提问要人立刻处理，
    // 注册成社交通信渠道（LEVEL_HIGH：状态栏图标 + 横幅 + 声音）。
    // 与 KeepAlive 的 LIVE_VIEW 槽位不冲突：两者的 notificationId 不同。
    notificationManager.addSlot(notificationManager.SlotType.SOCIAL_COMMUNICATION).catch(() => undefined);
    const request: notificationManager.NotificationRequest = {
      id: id,
      notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text
        }
      }
    };
    // 点通知能直接回到 App；拿不到 ability 身份就不绑 WantAgent（退化成不可点，通知照发）。
    const bundleName: string = this.notifyBundleName;
    const abilityName: string = this.notifyAbilityName;
    if (bundleName.length > 0 && abilityName.length > 0) {
      const info: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: bundleName,
          abilityName: abilityName,
          // 带上会话 id：点通知直接落到那条审批所在的会话，而不是回到上次停留的地方。
          parameters: { 'sessionId': sessionId }
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: id,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      try {
        request.wantAgent = await wantAgent.getWantAgent(info);
      } catch (error) {
        logWarn('attention notification wantAgent unavailable');
      }
    }
    // 排队期间用户可能已经回到前台或关掉开关，这时不该再发。
    if (!this.notificationsEnabled || !this.appBackground) {
      return;
    }
    try {
      await notificationManager.publish(request);
      this.notificationLastError = '';
      LinkLog.write('notify', '后台提醒已发出 #' + id + ' ' + title);
    } catch (error) {
      // 错误码要留下来：PC 上实测过 publish 直接失败，没有码就只能猜是权限还是配置。
      const failure: BusinessError = error as BusinessError;
      this.notificationLastError = 'code=' + failure.code;
      logWarn('publish attention notification failed code=' + failure.code);
      LinkLog.write('notify', '后台提醒发送失败 #' + id + ' code=' + failure.code);
    }
  }

  /** 撤销一条通知（按具体 id，不再共用固定 102）。 */
  private cancelNotice(id: number): void {
    this.queueNotice(id, async () => {
      try {
        await notificationManager.cancel(id);
        LinkLog.write('notify', '已撤销后台提醒 #' + id);
      } catch (error) {
        const failure: BusinessError = error as BusinessError;
        // 1600007 = 通知不存在：没发过通知时回前台会走到这里，属于正常情况，不该刷警告。
        if (failure.code === 1600007) {
          return;
        }
        logWarn('cancel attention notification failed code=' + failure.code);
      }
    });
  }

  /** 撤销某条交互对应的提醒（只撤这一条，别的并发交互不受影响）。 */
  private cancelAttentionNoticeFor(key: string): void {
    const id: number | undefined = this.attentionNoticeIds.get(key);
    if (id === undefined) {
      return;
    }
    this.attentionNoticeIds.delete(key);
    this.cancelNotice(id);
  }

  /** 撤销当前所有已发的交互提醒（回前台 / 换主机 / 断线）。 */
  private cancelAttentionNotices(): void {
    this.attentionNoticeIds.forEach((id: number) => {
      this.cancelNotice(id);
    });
    this.attentionNoticeIds.clear();
  }

  /** 发一条完成通知；App 在前台或开关关闭时什么也不做。 */
  private publishCompletionNotice(title: string, text: string): void {
    if (!this.notificationsEnabled || !this.appBackground) {
      return;
    }
    const request: notificationManager.NotificationRequest = {
      id: 101,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text
        }
      }
    };
    notificationManager.publish(request).then(() => {
      this.notificationLastError = '';
    }).catch((error: BusinessError) => {
      this.notificationLastError = 'code=' + error.code;
      logWarn('publish completion notification failed code=' + error.code);
      LinkLog.write('notify', '完成通知发送失败 code=' + error.code);
    });
  }

  /** 下载完成/失败的系统通知（通知栏）。不受「App 在后台」限制：用户明确要这条。 */
  async notifyDownloadFinished(ok: boolean, name: string, detail: string): Promise<void> {
    if (!this.notificationsEnabled) {
      return;
    }
    const title: string = (ok ? 'DSH 远程 · 下载完成' : 'DSH 远程 · 下载失败')
      + (name.length > 0 ? '：' + name : '');
    const request: notificationManager.NotificationRequest = {
      id: 3301,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: detail
        }
      }
    };
    if (this.notifyBundleName.length > 0 && this.notifyAbilityName.length > 0) {
      try {
        const info: wantAgent.WantAgentInfo = {
          wants: [{
            bundleName: this.notifyBundleName,
            abilityName: this.notifyAbilityName
          }],
          actionType: wantAgent.OperationType.START_ABILITY,
          requestCode: 3301,
          actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        };
        request.wantAgent = await wantAgent.getWantAgent(info);
      } catch (error) {
        logWarn('download notification wantAgent unavailable');
      }
    }
    try {
      await notificationManager.publish(request);
      LinkLog.write('download', 'notice sent ' + name);
    } catch (error) {
      const failure: BusinessError = error as BusinessError;
      LinkLog.write('download', 'notice failed code=' + failure.code);
    }
  }

  /** 读主机上的文件字节（不转文本），给 PDF 这类需要二进制的内容用。 */
  /** 这个扩展名是不是 Office 文档（主机侧渲染成 PDF 再看）。 */
  /** 文本预览最多读 512 KiB（超了只显示前缀）。 */
  static readonly PREVIEW_MAX_TEXT_BYTES: number = 512 * 1024;

  /** 能直接当文本看的扩展名（无扩展名也当文本）。 */
  private static readonly TEXT_EXTS: string[] = [
    'txt', 'log', 'md', 'json', 'yaml', 'yml', 'ini', 'conf', 'cfg', 'csv', 'tsv',
    'sh', 'bash', 'zsh', 'py', 'js', 'ts', 'ets', 'java', 'kt', 'c', 'cpp', 'h', 'hpp',
    'rs', 'go', 'rb', 'php', 'sql', 'html', 'css', 'xml', 'toml'
  ];

  /** 能直接当图片看的扩展名。 */
  private static readonly IMAGE_EXTS: string[] = ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'];

  /** 文件扩展名（小写，不含点）；无扩展名返回空串。 */
  static extOf(path: string): string {
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    const dot: number = name.lastIndexOf('.');
    return dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  static isTextPath(path: string): boolean {
    const ext: string = AppRuntime.extOf(path);
    return ext.length === 0 || AppRuntime.TEXT_EXTS.indexOf(ext) >= 0;
  }

  static isImagePath(path: string): boolean {
    return AppRuntime.IMAGE_EXTS.indexOf(AppRuntime.extOf(path)) >= 0;
  }

  /** 主机能不能把 Office 渲染成 PDF（officeKit/officeToPdf）；失败就按不支持处理。 */
  async officePreviewAvailable(): Promise<boolean> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return false;
    }
    try {
      await harness.officeGeneration();
      return true;
    } catch (error) {
      return false;
    }
  }

  /** 读一张工作区图片，拼成 data URL 交给现有图片预览。 */
  async readImagePreviewUrl(path: string): Promise<string> {
    const base64: string = await this.readHostImageBase64(path);
    const ext: string = AppRuntime.extOf(path);
    const mime: string = ext === 'png' ? 'image/png' : (ext === 'gif' ? 'image/gif'
      : (ext === 'webp' ? 'image/webp' : (ext === 'bmp' ? 'image/bmp' : 'image/jpeg')));
    return 'data:' + mime + ';base64,' + base64;
  }

  static isOfficePath(path: string): boolean {
    const lower: string = path.toLowerCase();
    return ['.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.odt', '.ods', '.odp', '.rtf', '.csv']
      .some((ext: string) => lower.endsWith(ext));
  }

  /**
   * 让主机把 Office 文档渲染成 PDF，返回 PDF 字节。
   * 走的是主机侧 officeKit（老主机 officeToPdf），客户端不需要任何 Office 解析能力。
   */
  async renderOfficePdfBuffer(path: string, scope: string = ''): Promise<ArrayBuffer> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = scope.length > 0 ? scope : this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    const base64: string = await harness.renderOfficePdf(sessionId, path);
    if (base64.length === 0) {
      throw new Error('主机没有返回渲染结果');
    }
    const helper: util.Base64Helper = new util.Base64Helper();
    const bytes: Uint8Array = helper.decodeSync(base64);
    return bytes.buffer as ArrayBuffer;
  }

  /**
   * 下载主机文件（带断点续传）：按 1 MiB 分块读，传输中途断开就等重连后从断点继续。
   * 中继下 5 MB 文件要跑好几分钟，期间连接被服务端踢掉是常态（code 1006），
   * 以前一断就整份失败；现在重连后接着读，不丢已下载的部分。
   */
  async downloadFileBuffer(path: string, onProgress?: (done: number, total: number) => void): Promise<ArrayBuffer> {
    const sessionId: string = this.currentSessionId;
    if (sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    const maxBytes: number = AppRuntime.FILE_PREVIEW_LIMIT;
    const fileName: string = path.substring(path.lastIndexOf('/') + 1);
    const directMode: boolean = this.transportLabel === 'lan' || this.transportLabel === 'p2p';
    const downloadCore: RemoteClientCore | undefined = this.core;
    if (directMode && downloadCore !== undefined
      && this.hostCapabilities.indexOf(WORKSPACE_DOWNLOAD_CAPABILITY) >= 0
      && streamDownloadSupported(this.hostCapabilities, true, downloadCore.isLargeMessagesNegotiated())) {
      // 直连 + Host 支持 workspace.download.binary.v1：走 2/4 MiB 块 + window 预取（上游 0.7.0）。
      // 中继/TURN 仍走下面 readBytes 分块（可断点续传、块也更大）。
      this.fileReadProgress = 0;
      this.notify();
      try {
        const bytes: Uint8Array = await fetchWorkspaceFile(downloadCore, sessionId, path,
          this.hostCapabilities, downloadCore.isLargeMessagesNegotiated(), true, maxBytes,
          (done: number, total: number): void => {
            this.fileReadProgress = total > 0 ? done / total : 0;
            KeepAlive.setDownloadProgress(fileName, this.fileReadProgress * 100);
            if (onProgress !== undefined) {
              onProgress(done, total);
            }
            this.notify();
          });
        return bytes.buffer as ArrayBuffer;
      } catch (error) {
        const streamError: Error = asError(error);
        logWarn('workspace download stream failed: ' + errorMessage(error));
        // 流式下载失败：只有传输类错误才回落到 readBytes（重连后续传）；业务错误（超限/被拒）直接抛。
        if (!isTransportFailure(error)) {
          throw streamError;
        }
      } finally {
        this.fileReadProgress = -1;
        KeepAlive.clearDownloadProgress();
        this.notify();
      }
    }
    const size: number = await this.downloadSizeWithReconnect(sessionId, path);
    if (size <= 0) {
      throw new Error('读不到文件大小（主机没返回 stat.bytes）');
    }
    if (size > maxBytes) {
      throw new Error('文件 ' + Math.round(size / 1024 / 1024) + ' MB，超过本机下载上限 '
        + Math.round(maxBytes / 1024 / 1024) + ' MB');
    }
    // 单次 workspaceFiles/readBytes 最多 MAX_READ_BYTES-1（客户端 2 MiB 上限；Host 内部允许 4 MiB）。
    // 对齐上游 0.7.0「更大的直连下载块」思路，先不动协议把块从 1 MiB 提到 2 MiB-1：
    // 同样 5.7 MB 文件 RPC 往返 6 次 → 3 次。
    const chunk: number = 2 * 1024 * 1024 - 1;
    const out: Uint8Array = new Uint8Array(size);
    let offset: number = 0;
    this.fileReadProgress = 0;
    this.notify();
    try {
      while (offset < size) {
        const length: number = Math.min(chunk, size - offset);
        const got: Uint8Array = await this.downloadRangeWithReconnect(sessionId, path, offset, length);
        out.set(got, offset);
        offset += got.length;
        this.fileReadProgress = offset / size;
        KeepAlive.setDownloadProgress(fileName,
          this.fileReadProgress * 100);
        if (onProgress !== undefined) {
          onProgress(offset, size);
        }
        this.notify();
      }
      return out.buffer as ArrayBuffer;
    } finally {
      this.fileReadProgress = -1;
      this.fileDownloadWaiting = false;
      KeepAlive.clearDownloadProgress();
      this.notify();
    }
  }

  private async downloadSizeWithReconnect(sessionId: string, path: string): Promise<number> {
    const deadline: number = Date.now() + 120000;
    for (;;) {
      const harness: HarnessAlphaClient | undefined = this.harness;
      if (harness !== undefined && this.phase === PHASE_CHAT) {
        try {
          return await harness.workspaceFileSize(sessionId, path);
        } catch (error) {
          if (!isTransportFailure(error)) {
            throw asError(error);
          }
        }
      }
      if (Date.now() >= deadline) {
        throw new Error('连接一直没恢复，下载已取消');
      }
      await delay(1000);
    }
  }

  private async downloadRangeWithReconnect(sessionId: string, path: string, offset: number,
    length: number): Promise<Uint8Array> {
    const deadline: number = Date.now() + 300000;
    for (;;) {
      const harness: HarnessAlphaClient | undefined = this.harness;
      if (harness !== undefined && this.phase === PHASE_CHAT) {
        this.fileDownloadWaiting = false;
        try {
          return await harness.readFileBytesRange(sessionId, path, offset, length);
        } catch (error) {
          if (!isTransportFailure(error)) {
            this.fileDownloadWaiting = false;
            this.notify();
            throw asError(error);
          }
          this.fileDownloadWaiting = true;
          this.notify();
        }
      } else {
        this.fileDownloadWaiting = true;
        this.notify();
      }
      if (Date.now() >= deadline) {
        this.fileDownloadWaiting = false;
        this.notify();
        throw new Error('传输反复中断，下载已取消');
      }
      await delay(1000);
    }
  }

  /** 预览用的文件读取上限（分块读，主机单块 2 MiB 不再限制我们）。 */
  static readonly FILE_PREVIEW_LIMIT: number = 64 * 1024 * 1024;
  /** 分块读取进度 0..1（-1 表示没在读）。 */
  fileReadProgress: number = -1;
  /** 下载时连接断了、正在等重连（进度条上要显示这句话）。 */
  fileDownloadWaiting: boolean = false;

  /**
   * 读主机文件的完整字节：走分块读取，大文件也能预览。
   * 超过上限直接报错，不把手机内存耗光。
   */
  async readFileBuffer(path: string, scope: string = '', prefixBytes: number = 0): Promise<ArrayBuffer> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = scope.length > 0 ? scope : this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    this.fileReadProgress = 0;
    this.notify();
    try {
      const bytes: Uint8Array = await harness.readFileBytesChunked(sessionId, path,
        AppRuntime.FILE_PREVIEW_LIMIT, (done: number, total: number) => {
          this.fileReadProgress = total > 0 ? done / total : 0;
          this.notify();
        }, prefixBytes);
      return bytes.buffer as ArrayBuffer;
    } finally {
      this.fileReadProgress = -1;
      this.notify();
    }
  }

  /** 预览主机上的文本文件：走 workspaceFiles/readBytes，base64 解码成 UTF-8。 */
  async previewFile(path: string, scope: string = ''): Promise<void> {
    this.filePreviewPath = path;
    this.filePreviewText = '';
    this.filePreviewError = '';
    this.filePreviewLoading = true;
    this.notify();
    try {
      // 文本预览也走分块读；超过 512 KiB 只读前缀，别等整份读完再截断
      const harness: HarnessAlphaClient | undefined = this.harness;
      const scopeId: string = scope.length > 0 ? scope : this.currentSessionId;
      let total: number = 0;
      if (harness !== undefined && scopeId.length > 0) {
        total = await harness.workspaceFileSize(scopeId, path);
      }
      const limit: number = AppRuntime.PREVIEW_MAX_TEXT_BYTES;
      const capped: boolean = total > limit;
      const bytes: Uint8Array = await this.readFileBuffer(path, scope, capped ? limit : 0)
        .then((buffer: ArrayBuffer) => {
          return new Uint8Array(buffer);
        });
      // 二进制文件会解出大量 NUL，直接给个提示，别把乱码糊到屏幕上
      let nulCount: number = 0;
      const probe: number = Math.min(bytes.length, 4096);
      for (let i = 0; i < probe; i++) {
        if (bytes[i] === 0) {
          nulCount++;
        }
      }
      if (probe > 0 && nulCount * 20 > probe) {
        this.filePreviewError = '这是一个二进制文件，暂不支持预览';
        this.filePreviewLoading = false;
        this.notify();
        return;
      }
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
      let text: string = decoder.decodeToString(bytes);
      if (text.length > 200000) {
        text = text.substring(0, 200000) + '\n\n…（内容超过 20 万字符，已截断）';
      }
      if (capped) {
        text = text + '\n\n……仅显示前 512 KB，完整文件请在电脑上查看';
      }
      this.filePreviewText = text;
    } catch (error) {
      this.filePreviewError = errorMessage(error);
      LinkLog.write('ws', 'preview failed path=' + path + ' ' + this.filePreviewError);
    }
    this.filePreviewLoading = false;
    this.notify();
  }

  /** 把一段录音（WAV base64）交给主机转写，返回文本；未连接或失败时抛错。 */
  async transcribeVoice(audioBase64: string): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    if (audioBase64.length === 0) {
      return '';
    }
    return harness.speechTranscribe(audioBase64, '');
  }

  /** busy 的写入统一走这里：同时记时间戳，泄漏时能自动解锁，不至于界面永远卡在「忙」。 */
  private setBusy(value: boolean): void {
    this.busy = value;
    if (!value) {
      this.busySince = 0;
      return;
    }
    this.busySince = Date.now();
    setTimeout(() => {
      if (this.busy && this.busySince > 0 && Date.now() - this.busySince >= 19000) {
        logWarn('busy flag leaked, auto-reset after 20s');
        this.setBusy(false);
        this.busySince = 0;
        this.notify();
      }
    }, 20000);
  }

  /** 清空本地偏好（草稿、提示词、收藏、最近访问），不动登录态与凭据。 */
  clearLocalPreferences(): void {
    this.promptAttempts.clear();
    this.drafts = {};
    this.prompts = [];
    this.favoriteSessions = [];
    this.recentSessions = [];
    this.store.saveDrafts({});
    this.store.savePrompts([]);
    this.store.saveSessionMeta([], []);
    this.notify();
  }

  /** 用户手动关掉错误提示。 */
  clearError(): void {
    if (this.errorMsg.length === 0) {
      return;
    }
    this.errorMsg = '';
    this.clearRetry();
    this.notify();
  }

  /** 登记一个「重试」动作；错误条据此显示按钮。 */
  private setRetry(text: string, action: () => void): void {
    this.retryText = text;
    this.retryAction = action;
  }

  private clearRetry(): void {
    this.retryText = '';
    this.retryAction = undefined;
  }

  /** 错误条上要不要显示「重试」：有错误条看它，没有错误条时还有失败消息也可重试。 */
  canRetry(): boolean {
    return this.errorMsg.length > 0 ? this.retryAction !== undefined : this.failedPrompts().length > 0;
  }

  /** 重试按钮文案；没有可重试动作时返回空串。 */
  retryLabel(): string {
    if (this.errorMsg.length === 0) {
      return this.failedPrompts().length > 0 ? t('重试') : '';
    }
    return this.retryAction === undefined ? '' : this.retryText;
  }

  /** 跑一次上次失败的动作；先清掉错误条，别让旧错误压着新结果。 */
  retryLastError(): void {
    if (this.errorMsg.length === 0) {
      const rows: FailedPromptRow[] = this.failedPrompts();
      if (rows.length > 0) {
        this.retryFailedPrompt(rows[rows.length - 1].key);
      }
      return;
    }
    const action: (() => void) | undefined = this.retryAction;
    if (action === undefined) {
      return;
    }
    this.clearRetry();
    this.errorMsg = '';
    this.notify();
    action();
  }

  /** 收藏/取消收藏一个会话。 */
  toggleFavoriteSession(sessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    if (this.favoriteSessions.includes(sessionId)) {
      this.favoriteSessions = this.favoriteSessions.filter(id => id !== sessionId);
    } else {
      this.favoriteSessions = this.favoriteSessions.concat([sessionId]);
    }
    this.store.saveSessionMeta(this.favoriteSessions, this.recentSessions);
    this.notify();
  }

  isFavoriteSession(sessionId: string): boolean {
    return this.favoriteSessions.includes(sessionId);
  }

  /** 打开会话时把它推到最近访问最前面（最多留 8 条）。 */
  private rememberRecentSession(sessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    const next: string[] = [sessionId];
    for (const id of this.recentSessions) {
      if (id !== sessionId && next.length < 8) {
        next.push(id);
      }
    }
    this.recentSessions = next;
    this.store.saveSessionMeta(this.favoriteSessions, this.recentSessions);
  }

  /** 读某会话的草稿（没有就空串）。 */
  draftOf(sessionId: string): string {
    const value: string | undefined = this.drafts[sessionId];
    return value === undefined ? '' : value;
  }

  /** 记一条草稿；空文本即删除，避免脏数据堆积。 */
  saveDraft(sessionId: string, text: string): void {
    if (sessionId.length === 0) {
      return;
    }
    const next: Record<string, string> = {};
    for (const key of Object.keys(this.drafts)) {
      if (key !== sessionId) {
        next[key] = this.drafts[key];
      }
    }
    if (text.trim().length > 0) {
      next[sessionId] = text;
    }
    this.drafts = next;
    this.store.saveDrafts(next);
  }

  /** 提示词库增删（纯本地）。 */
  addPrompt(text: string): void {
    const trimmed: string = text.trim();
    if (trimmed.length === 0 || this.prompts.includes(trimmed)) {
      return;
    }
    this.prompts = this.prompts.concat([trimmed]);
    this.store.savePrompts(this.prompts);
    this.notify();
  }

  removePrompt(text: string): void {
    this.prompts = this.prompts.filter(item => item !== text);
    this.store.savePrompts(this.prompts);
    this.notify();
  }

  async createNewSession(): Promise<void> {
    if (this.phase !== PHASE_CHAT) {
      return;
    }
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    // 当前会话还空着就顺手归档：否则连点几次「新建」会在列表里堆一串「新会话」。
    this.archiveBlankCurrentSession();
    this.setBusy(true);
    this.errorMsg = '';
    this.notify();
    try {
      // 空 cwd 会让主机把会话建到用户主目录（不是工程工作区），agent 起不来，
      // 表现就是「消息发出去了但永远没回复，切回来还消失」。
      const cwd: string = this.resolveNewSessionCwd();
      const workspaceId: string = this.selectedWorkspaceId;
      logInfo('session/create workspace=' + (workspaceId.length > 0 ? workspaceId : '(cwd)')
        + ' cwd=' + (cwd.length > 0 ? cwd : '(empty)'));
      // 借上游 0.6.10 的校验：工作区与 cwd 都空时不要再往主机发（会建出没有工作区的野会话），
      // 给用户一句能看懂的话，而不是把主机的英文错误弹出来
      if (cwd.trim().length === 0 && workspaceId.trim().length === 0) {
        this.errorMsg = '先选一个工作区，再新建会话';
        this.setBusy(false);
        this.notify();
        return;
      }
      const sessionId: string = await harness.sessionCreate(cwd, workspaceId);
      logInfo('session/create -> ' + sessionId);
      this.currentSessionId = sessionId;
      this.currentSessionTitle = '新会话';
      this.messages = [];
      this.historyHasMore = false;
      this.oldestHistorySeq = -1;
      this.generating = false;
      this.notify();
      const page: HistoryPage = await harness.sessionHistory(sessionId, -1, this.initialHistoryCount());
      if (this.currentSessionId === sessionId) {
        this.messages = foldHistory(page.entries);
        this.rememberHistory(sessionId, this.messages);
        this.notify();
      }
      this.refreshSessionsSoon();
      this.clearRetry();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.setRetry('新建会话', () => {
        this.createNewSession();
      });
    }
    this.setBusy(false);
    this.notify();
  }

  /** 子会话要先登记父会话：主机只接受 durable parent 寻址，否则 session/follow 会直接报错。 */
  private rememberSessionParentFor(harness: HarnessAlphaClient, sessionId: string): void {
    for (const session of this.sessions) {
      if (session.sessionId === sessionId) {
        harness.rememberSessionParent(sessionId,
          session.origin === 'subagent' ? session.parentSessionId : '');
        break;
      }
    }
  }

  /** 是不是某个父会话派生的子会话。 */
  private isSubagentSession(session: HarnessRemoteSession): boolean {
    return session.origin === 'subagent' || session.parentSessionId.length > 0;
  }

  async openSession(sessionId: string): Promise<void> {
    if (this.phase !== PHASE_CHAT || sessionId === this.currentSessionId) {
      return;
    }
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    const openGen: number = ++this.openGeneration;
    this.setBusy(true);
    this.errorMsg = '';
    this.notify();
    this.rememberSessionParentFor(harness, sessionId);
    try {
      let title: string = '';
      for (const session of this.sessions) {
        if (session.sessionId === sessionId) {
          title = sessionTitle(session);
          break;
        }
      }
      await this.openSessionInternal(harness, sessionId, title);
      this.rememberRecentSession(sessionId);
      this.hydrateHistoryImages().catch(() => undefined);
      this.clearRetry();
    } catch (error) {
      if (this.isSupersededOpen(error) || this.currentSessionId !== sessionId) {
        // 被后一次打开顶掉（用户连点/自动恢复抢先）：后一次会接管界面，这里安静退出；
        // busy 归最新那次打开管，不能替它清掉（否则新会话加载中会闪空态）。
        if (openGen === this.openGeneration) {
          this.setBusy(false);
          this.notify();
        }
        return;
      }
      this.errorMsg = this.sessionStreamHint(error);
      this.setRetry(isTransportFailure(error) ? '重连并重新打开' : '重新打开会话', () => {
        if (isTransportFailure(error)) {
          this.reconnectAndReopen(sessionId);
        } else {
          this.reopenCurrentSession(sessionId);
        }
      });
    }
    if (openGen === this.openGeneration) {
      this.setBusy(false);
      this.notify();
    }
  }

  /**
   * 「重新打开会话」：重开当前会话的 follow 流（不动连接）。
   * 注意不能用 openSession —— 它看到 sessionId === currentSessionId 会直接 return，
   * 这正是以前点「重新打开」毫无反应、只能重启 App 的原因。
   */
  async reopenCurrentSession(target?: string): Promise<void> {
    NetTrace.streamReopen();
    this.pushLinkEvent('重新打开会话流（累计 ' + NetTrace.stats().streamReopens + ' 次）');
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    const sessionId: string = target !== undefined && target.length > 0 ? target : this.currentSessionId;
    if (sessionId.length === 0) {
      // 连会话都没选中：重新拉一次列表并挑一个
      await this.loadSessionsAfterConnect();
      return;
    }
    if (this.busy) {
      return;
    }
    const openGen: number = ++this.openGeneration;
    this.setBusy(true);
    this.errorMsg = '';
    this.clearRetry();
    this.notify();
    try {
      let title: string = this.currentSessionTitle;
      for (const session of this.sessions) {
        if (session.sessionId === sessionId) {
          title = sessionTitle(session);
          break;
        }
      }
      await this.openSessionInternal(harness, sessionId, title);
      this.rememberRecentSession(sessionId);
      this.hydrateHistoryImages().catch(() => undefined);
      logInfo('session reopened -> ' + sessionId);
    } catch (error) {
      if (this.isSupersededOpen(error)) {
        logWarn('reopen superseded by a newer open');
        if (openGen === this.openGeneration) {
          this.setBusy(false);
          this.notify();
        }
        return;
      }
      const text: string = errorMessage(error);
      logWarn('reopen session failed: ' + text);
      this.nudgeLink();
      this.errorMsg = this.sessionStreamHint(error);
      this.setRetry(isTransportFailure(error) ? '重连并重新打开' : '重新打开会话', () => {
        if (isTransportFailure(error)) {
          this.reconnectAndReopen(sessionId);
        } else {
          this.reopenCurrentSession(sessionId);
        }
      });
    }
    if (openGen === this.openGeneration) {
      this.setBusy(false);
      this.notify();
    }
  }

  /**
   * 传输层已经不健康（TURN 半开、中继换节点、数据面 stall）时：
   * 直接换一条新连接，再用 pendingResumeSessionId 回到同一个会话。
   * 光重开流只会一遍遍失败，用户看到的就是「点了没用」。
   */
  async reconnectAndReopen(sessionId: string): Promise<void> {
    if (this.lastDeviceId.length === 0) {
      return;
    }
    this.pendingResumeSessionId = sessionId.length > 0 ? sessionId : this.currentSessionId;
    NetTrace.streamReopen();
    this.reconnecting = true;
    this.errorMsg = '';
    this.clearRetry();
    this.pushLinkEvent('会话流失败 → 重连并重新打开');
    this.teardownConnection();
    this.notify();
    await this.connectDevice(this.lastDeviceId);
  }

  /** 主动体检一次链路：会话流/RPC 失败时先用它把半开连接判死，别干等看门狗。 */
  private nudgeLink(): void {
    const relay: RelayTransport | undefined = this.activeRelay;
    if (relay === undefined) {
      return;
    }
    try {
      relay.recheckLink();
    } catch (error) {
      logWarn('recheck link failed');
    }
  }

  /**
   * 一次打开被后一次打开顶掉（session/follow 的 superseded/CANCELLED）：
   * 本机连续切会话时旧请求的正常取消，不是错误，不能糊用户一脸红条。
   */
  private isSupersededOpen(error: Object): boolean {
    if (error instanceof RemoteGatewayError && error.code === 'CANCELLED') {
      return true;
    }
    const text: string = (error instanceof Error ? error.message : String(error)).toLowerCase();
    return text.indexOf('superseded') >= 0;
  }

  /** 会话流失败时给用户看的文案：区分「传输断了」和「主机拒绝」。 */
  private sessionStreamHint(error: Object): string {
    const text: string = errorMessage(error);
    if (isTransportFailure(error)) {
      return '会话流断了（传输层已不可用）：点「重连并重新打开」换一条链路再进来，'
        + '不用退出 App。原始错误：' + text;
    }
    return '打开会话失败：' + text;
  }

  /**
   * 尝试把一行斜杠命令交给主机执行。
   * 返回 true 表示已被命令通道消费；false 表示应回退成普通 prompt。
   */
  private async trySlashCommand(harness: HarnessAlphaClient, sessionId: string,
    line: string): Promise<boolean> {
    try {
      const result: Record<string, Object> | undefined = await harness.commandsExecute(sessionId, line);
      const text: string = commandReplyText(result);
      if (text.length === 0) {
        // 有些命令（如 /permission）只产生副作用、没有文字回执。
        // 不能静默吞掉输入，否则用户会以为消息丢了。
        const note: ChatItem = new ChatItem();
        note.id = `cmd:${randomId()}`;
        note.kind = 'assistant';
        note.role = 'assistant';
        note.text = '已执行 ' + line.split(' ')[0];
        note.sessionId = sessionId;
        note.timestamp = Date.now();
        const noted: ChatItem[] = this.messages.slice();
        noted.push(note);
        this.messages = noted;
        this.notify();
        return true;
      }
      if (text.length > 0) {
        const item: ChatItem = new ChatItem();
        item.id = `cmd:${randomId()}`;
        item.kind = 'assistant';
        item.role = 'assistant';
        item.text = text;
        item.sessionId = sessionId;
        item.timestamp = Date.now();
        const next: ChatItem[] = this.messages.slice();
        next.push(item);
        this.messages = next;
        this.notify();
      }
      return true;
    } catch (error) {
      // 主机不认识这条命令（或该后端未实现）时静默回退成普通消息。
      logInfo('slash command not handled, falling back to prompt: ' + line.split(' ')[0]);
      return false;
    }
  }

  /** 把当前 config+credentials 记成一份 profile（同一 server+账号则覆盖）。 */
  private async rememberProfile(): Promise<void> {
    const config: StoredServerConfig | undefined = this.config;
    const credentials: TokenPair | undefined = this.credentials;
    const identity: DeviceIdentity | undefined = this.identity;
    if (config === undefined || credentials === undefined) {
      return;
    }
    const next: SavedProfile[] = [];
    for (const existing of this.profiles) {
      if (existing.baseUrl !== config.baseUrl || existing.email !== config.email) {
        next.push(existing);
      }
    }
    const profile: SavedProfile = new SavedProfile();
    profile.baseUrl = config.baseUrl;
    profile.email = config.email;
    profile.accessToken = credentials.accessToken;
    profile.accessTokenExpiresAt = credentials.accessTokenExpiresAt;
    profile.refreshToken = credentials.refreshToken;
    profile.refreshTokenExpiresAt = credentials.refreshTokenExpiresAt;
    profile.deviceId = identity !== undefined ? identity.deviceId : '';
    next.unshift(profile);
    this.profiles = next;
    try {
      await this.store.saveProfiles(next);
    } catch (error) {
      logWarn('save profiles failed');
    }
  }

  /** 切换到一个已保存的服务器/账号：不需要重新输密码。 */
  async switchProfile(profile: SavedProfile): Promise<void> {
    if (this.switchingServer) {
      return;
    }
    this.switchingServer = true;
    this.switchingTo = profile.baseUrl;
    this.errorMsg = '';
    // 先把内存状态切过去，界面立刻有反应；落盘、旧连接清理都放到后面
    const config: StoredServerConfig = new StoredServerConfig();
    config.baseUrl = profile.baseUrl;
    config.email = profile.email;
    const tokens: TokenPair = new TokenPair();
    tokens.accessToken = profile.accessToken;
    tokens.accessTokenExpiresAt = profile.accessTokenExpiresAt;
    tokens.refreshToken = profile.refreshToken;
    tokens.refreshTokenExpiresAt = profile.refreshTokenExpiresAt;
    this.config = config;
    this.credentials = tokens;
    this.serverUrl = config.baseUrl;
    this.email = config.email;
    this.phase = PHASE_DEVICES;
    this.devices = [];
    // 换到另一套服务器/账号：打点与抖动计数清零，否则数字会串到上一台头上
    NetTrace.reset();
    this.sessionsSnapshot = [];
    this.sessionsSnapshotHost = '';
    this.setBusy(true);
    this.notify();
    // 旧连接是同步拆的（关闭 WS、销毁 core），丢到下一帧别挡点击响应
    setTimeout(() => {
      try {
        this.teardownConnection();
        this.clearReconnectTimer();
      } catch (error) {
        logWarn('teardown on switch failed');
      }
    }, 0);
    try {
      await this.store.saveConfig(config);
      await this.store.saveCredentials(tokens);
      const identity: DeviceIdentity = await this.store.loadOrCreateIdentity();
      this.identity = identity;
      this.notify();
      await this.rememberProfile();
    } catch (error) {
      this.errorMsg = errorMessage(error);
    }
    this.switchingServer = false;
    this.switchingTo = '';
    this.notify();
    // 设备列表单独刷新：失败只影响列表，不会把整个切换判死
    this.refreshDevices().catch(() => undefined);
  }

  /** 删掉一套保存的登录态（不影响服务端注册）。 */
  async forgetProfile(profile: SavedProfile): Promise<void> {
    const next: SavedProfile[] = [];
    for (const existing of this.profiles) {
      if (existing.baseUrl !== profile.baseUrl || existing.email !== profile.email) {
        next.push(existing);
      }
    }
    this.profiles = next;
    await this.store.saveProfiles(next);
    this.notify();
  }

  /** 载入 Host 工作区列表。 */
  async loadWorkspaces(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    const host: string = this.lastDeviceId;
    try {
      const snapshot: HarnessWorkspaceSnapshot = await harness.workspaceList();
      // 晚到的响应可能来自已经切走/重连前的主机：既不覆盖当前列表，也不写进新主机的快照。
      if (this.harness !== harness || this.lastDeviceId !== host) {
        return;
      }
      this.workspaces = snapshot.items;
      this.persistWorkspaceSnapshot(host, snapshot.items);
      this.archivedSessionIds = snapshot.archivedSessionIds;
      this.pinnedSessionIds = snapshot.pinnedSessionIds;
      this.notify();
    } catch (error) {
      logWarn('workspace/list unavailable');
    }
  }

  /** 打开工作区根目录。 */
  async openWorkspace(workspaceId: string): Promise<void> {
    this.browseScope = '';
    this.browseScopeName = '';
    this.browsePath = '';
    this.browseAbsPath = '';
    this.canCreateDirectory = false;
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    let path: string = '';
    for (const workspace of this.workspaces) {
      if (workspace.workspaceId === workspaceId) {
        path = workspace.path;
        break;
      }
    }
    if (path.length === 0) {
      return;
    }
    await this.browseDirectory(path);
  }

  /** 文件浏览的作用域会话：DS-Bot 面板里浏览那个 Bot 的工作区时用；空表示当前会话。 */
  browseScope: string = '';

  /** 文件浏览作用域里的 Bot 名（空=普通工作区）；前缀文案由界面过 i18n。 */
  browseScopeName: string = '';

  /** 列表是否被主机截断（workspaceFiles/list 最多 500 项）。 */
  directoryTruncated: boolean = false;

  /**
   * 列出某个目录的内容。
   * 优先用 workspaceFiles/list（目录 + 文件都列，按会话作用域）；
   * 老路径（绝对路径、没有作用域）失败时退回 directoryPicker/list（只能列目录）。
   */
  async browseDirectory(path: string): Promise<void> {
    await this.browseDirectoryResult(path);
  }

  /**
   * 跳到指定目录；返回是否成功（工作区浮层的路径输入框据此 toast 失败）。
   * 先走 workspaceFiles/list（带文件与相对路径），失败再退 directoryPicker/list（绝对路径）。
   */
  async browseDirectoryResult(path: string): Promise<boolean> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || path.length === 0) {
      return false;
    }
    const scope: string = this.browseScope.length > 0 ? this.browseScope : this.currentSessionId;
    try {
      const listing: DirectoryListing = await harness.listWorkspaceFiles(path, scope);
      this.directoryEntries = listing.entries;
      this.directoryTruncated = listing.truncated;
      this.browsePath = listing.path.length > 0 ? listing.path : path;
      this.browseAbsPath = listing.path.startsWith('/') ? listing.path : '';
      this.notify();
      return true;
    } catch (error) {
      logWarn('workspaceFiles/list failed, falling back to directoryPicker');
    }
    try {
      const listing: DirectoryListing = await harness.listDirectory(path);
      this.directoryEntries = listing.entries;
      this.directoryTruncated = false;
      this.browsePath = listing.path.length > 0 ? listing.path : path;
      this.browseAbsPath = listing.path;
      this.canCreateDirectory = listing.canCreateDirectory;
      this.notify();
      return true;
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
      return false;
    }
  }

  /** 当前浏览目录的绝对路径（相对路径用会话 cwd 拼；拼不出来就空串）。 */
  absoluteBrowsePath(): string {
    if (this.browseAbsPath.length > 0) {
      return this.browseAbsPath;
    }
    const current: string = this.browsePath;
    if (current.startsWith('/')) {
      return current;
    }
    const cwd: string = this.browseScopeCwd();
    if (cwd.length === 0) {
      return '';
    }
    if (current.length === 0 || current === '.') {
      return cwd;
    }
    return cwd.endsWith('/') ? cwd + current : cwd + '/' + current;
  }

  /** 浏览作用域对应会话的工作区根目录。 */
  private browseScopeCwd(): string {
    const scopeId: string = this.browseScope.length > 0 ? this.browseScope : this.currentSessionId;
    for (const session of this.sessions) {
      if (session.sessionId === scopeId && session.cwd.length > 0) {
        return session.cwd;
      }
    }
    return this.lastSessionCwd;
  }

  /**
   * 探测主机能不能在浏览目录下新建子目录（directoryPicker/list 的 canCreateDirectory）。
   * 老 Host 没有这个字段 → false，界面禁用「新建文件夹」并写明「主机不支持」。
   */
  async probeCreateDirectorySupport(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      this.canCreateDirectory = false;
      this.notify();
      return;
    }
    const parent: string = this.absoluteBrowsePath();
    try {
      const listing: DirectoryListing = await harness.listDirectory(parent.length > 0 ? parent : '.');
      this.canCreateDirectory = listing.canCreateDirectory && listing.path.length > 0;
    } catch (error) {
      this.canCreateDirectory = false;
    }
    this.notify();
  }

  /**
   * 在浏览目录下新建文件夹。
   * 成功返回新建目录的绝对路径（空串表示失败）；失败时把原因写进 errorMsg 交给界面 toast。
   */
  async createBrowseDirectory(name: string): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const folder: string = name.trim();
    if (harness === undefined) {
      this.errorMsg = '尚未连接主机';
      this.notify();
      return '';
    }
    if (folder.length === 0) {
      return '';
    }
    const parent: string = this.absoluteBrowsePath();
    if (parent.length === 0) {
      this.errorMsg = '无法确定当前目录的绝对路径';
      this.notify();
      return '';
    }
    try {
      const created: string = await harness.createDirectory(parent, folder);
      if (created.length === 0) {
        this.errorMsg = '主机没有返回新目录路径';
        this.notify();
        return '';
      }
      await this.browseDirectoryResult(created);
      return created;
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
      return '';
    }
  }

  /** 打开 DS-Bot 会话所属工作区的文件浏览（作用域=那个 Bot 的会话）。 */
  async openBotWorkspaceBrowser(): Promise<void> {
    const scope: string = this.botTargetSession.length > 0 ? this.botTargetSession : this.currentSessionId;
    if (scope.length === 0) {
      throw new Error('还没连上会话');
    }
    this.browseScope = scope;
    this.browseScopeName = this.botTargetName;
    await this.browseDirectory('.');
  }

  /** 返回上一级目录。 */
  async browseUp(): Promise<void> {
    const current: string = this.browsePath;
    if (current.length === 0) {
      return;
    }
    const cut: number = current.lastIndexOf('/');
    if (cut <= 0) {
      return;
    }
    await this.browseDirectory(current.substring(0, cut));
  }

  /** 新建工作区并刷新列表。 */
  async createWorkspace(path: string, title: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || path.trim().length === 0) {
      return;
    }
    try {
      await harness.workspaceCreate(path.trim(), title.trim());
      await this.loadWorkspaces();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 工作区重命名。 */
  async renameWorkspace(workspaceId: string, title: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || title.trim().length === 0) {
      return;
    }
    try {
      await harness.workspaceRename(workspaceId, title.trim());
      await this.loadWorkspaces();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 删除工作区。 */
  async deleteWorkspace(workspaceId: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || workspaceId.length === 0) {
      return;
    }
    try {
      await harness.workspaceDelete(workspaceId);
      if (this.selectedWorkspaceId === workspaceId) {
        this.selectedWorkspaceId = '';
      }
      await this.loadWorkspaces();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 选择新建会话使用的工作区；空字符串表示跟随当前会话。 */
  setSelectedWorkspace(workspaceId: string): void {
    this.selectedWorkspaceId = workspaceId;
    this.notify();
  }

  /** 载入斜杠命令清单；主机返回空则用内置兜底清单。 */
  async loadSlashCommands(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    const collected: SlashCommand[] = [];
    if (harness !== undefined) {
      try {
        const items: Record<string, Object>[] = await harness.commandsList(sessionId);
        for (const item of items) {
          const name: string = jsonStr(item, 'name', '');
          const command: string = name.length > 0 ? name : jsonStr(item, 'command', '');
          if (command.length === 0) {
            continue;
          }
          const entry: SlashCommand = new SlashCommand();
          entry.name = command.startsWith('/') ? command : '/' + command;
          entry.description = jsonStr(item, 'description', jsonStr(item, 'title', ''));
          collected.push(entry);
        }
      } catch (error) {
        logWarn('commands/list unavailable');
      }
    }
    if (collected.length === 0) {
      collected.push(...builtinSlashCommands());
    }
    this.slashCommands = collected;
    this.notify();
  }

  /** 切换「排队 / 插话」发送模式。 */
  setSteerMode(enabled: boolean): void {
    this.steerMode = enabled;
    this.notify();
  }

  /** 中断当前轮。 */
  async stopGeneration(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      await harness.sessionCancel(sessionId);
      this.generating = false;
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 重命名当前会话。 */
  async renameCurrentSession(title: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    const trimmed: string = title.trim();
    if (harness === undefined || sessionId.length === 0 || trimmed.length === 0) {
      return;
    }
    try {
      await harness.sessionRename(sessionId, trimmed);
      this.currentSessionTitle = trimmed;
      const next: HarnessRemoteSession[] = this.sessions.slice();
      for (const session of next) {
        if (session.sessionId === sessionId) {
          session.title = trimmed;
        }
      }
      this.sessions = next;
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /**
   * 新建会话前收尾：当前会话一条消息都没有、也没在跑，就先归档，
   * 免得「新建」点几次就堆出一串空会话（主机列表会越来越难找）。
   */
  private archiveBlankCurrentSession(): void {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    if (this.messages.length > 0 || this.generating) {
      return;
    }
    let blank: boolean = false;
    let running: boolean = false;
    for (const session of this.sessions) {
      if (session.sessionId === sessionId) {
        blank = session.blank;
        running = session.running;
        break;
      }
    }
    if (!blank || running) {
      return;
    }
    logInfo('archive blank session before create: ' + sessionId);
    harness.sessionArchive(sessionId).then((ids: string[]) => {
      this.archivedSessionIds = ids;
      this.pinnedSessionIds = this.pinnedSessionIds.filter((id: string) => id !== sessionId);
      this.notify();
    }).catch((error: Error) => {
      logWarn('archive blank session failed');
    });
  }

  /**
   * 往更早翻一页历史（首屏只拉最近 30 条）。
   * 主机按 beforeSeq 返回，返回的条目拼到最前面；同一 seq 的重复条目会被丢掉。
   */
  async loadOlderHistory(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    if (!this.historyHasMore || this.loadingOlderHistory) {
      return;
    }
    const before: number = this.oldestHistorySeq;
    if (before < 0) {
      // 首屏没给出可用 seq（空会话、主机未回游标）：没有翻页锚点，收手
      this.historyHasMore = false;
      return;
    }
    this.loadingOlderHistory = true;
    this.notify();
    try {
      const page: HistoryPage = await harness.sessionPage(sessionId, before, HISTORY_PAGE_SIZE);
      if (this.currentSessionId !== sessionId) {
        return;
      }
      const older: ChatItem[] = foldHistory(page.entries);
      if (older.length > 0) {
        const cut: number = oldestSeqOf(page.entries);
        // 已经有的 seq 不再插一遍（翻页边界偶尔会重叠一两条）
        const seen: number[] = [];
        for (const item of this.messages) {
          if (item.seq > 0) {
            seen.push(item.seq);
          }
        }
        const kept: ChatItem[] = [];
        for (const item of older) {
          if (item.seq > 0 && seen.includes(item.seq)) {
            continue;
          }
          kept.push(item);
        }
        const merged: ChatItem[] = kept.concat(this.messages);
        this.messages = merged;
        this.rememberHistory(sessionId, merged);
        if (cut >= 0) {
          this.oldestHistorySeq = cut;
        }
        this.scheduleImageHydration();
      }
      this.historyHasMore = page.hasMore;
      this.clearRetry();
      logInfo('session/page before=' + before + ' -> ' + older.length + ' item(s), hasMore=' + page.hasMore);
    } catch (error) {
      const text: string = errorMessage(error);
      logWarn('session/page failed: ' + text);
      if (text.indexOf('cursor') >= 0) {
        // 游标已经对不上（换会话 / 主机重放）：这次不翻，也不再拿错误条打扰用户
        this.historyHasMore = false;
      } else {
        this.errorMsg = text;
        this.setRetry('重新加载更早', () => {
          this.loadOlderHistory();
        });
      }
    }
    this.loadingOlderHistory = false;
    this.notify();
  }

  /**
   * 把当前会话拼成 Markdown（复制到剪贴板用）。
   * 只取已加载的部分：首屏 30 条 + 手动翻的更早历史；工具调用压成一行，不铺长参数。
   */
  sessionMarkdown(): string {
    const lines: string[] = [];
    const title: string = this.currentSessionTitle.length > 0 ? this.currentSessionTitle : '会话';
    lines.push('# ' + title);
    const meta: string[] = [];
    if (this.connectedHostName.length > 0) {
      meta.push('主机：' + this.connectedHostDisplayName());
    }
    if (this.currentSessionId.length > 0) {
      meta.push('会话：' + this.currentSessionId);
    }
    meta.push('导出：' + formatStamp(Date.now()));
    lines.push('');
    lines.push('> ' + meta.join(' · '));
    lines.push('');
    const out: string[] = [];
    for (const item of this.messages) {
      if (item.kind === 'user') {
        if (item.text.length === 0) {
          continue;
        }
        out.push('## 我 · ' + formatStamp(item.timestamp));
        out.push('');
        out.push(item.text);
        out.push('');
      } else if (item.kind === 'assistant') {
        if (item.text.length === 0) {
          continue;
        }
        out.push('## 助手 · ' + formatStamp(item.timestamp));
        out.push('');
        out.push(item.text);
        out.push('');
      } else if (item.kind === 'tool' || item.kind === 'toolrun') {
        const name: string = item.toolName.length > 0 ? item.toolName : 'tool';
        const state: string = item.toolState.length > 0 ? item.toolState : '';
        out.push('- `' + name + '`' + (state.length > 0 ? '（' + state + '）' : '')
          + (item.summary.length > 0 ? '：' + firstLineOf(item.summary) : ''));
      } else if (item.kind === 'notice') {
        if (item.text.length > 0) {
          out.push('> ⚠ ' + firstLineOf(item.text));
        }
      }
    }
    const body: string = out.join('\n').trim();
    lines.push(body.length > 0 ? body : '_（这段历史里没有可导出的正文）_');
    lines.push('');
    const markdown: string = lines.join('\n');
    logInfo('session markdown -> ' + markdown.length + ' chars');
    return markdown;
  }

  /**
   * 指定会话的 Markdown（会话行菜单用）。
   * 不是当前会话就先切过去——导出要靠已加载的历史，换会话再拼最稳。
   */
  async sessionMarkdownFor(sessionId: string): Promise<string> {
    if (sessionId.length === 0) {
      return '';
    }
    if (sessionId !== this.currentSessionId) {
      await this.openSession(sessionId);
    }
    return this.sessionMarkdown();
  }

  /** 会话列表密度。 */
  setLayoutDensity(value: number): void {
    this.layoutDensity = value;
    this.store.saveLayoutDensity(value).catch((error: Error) => {
      logWarn('save layout density failed');
    });
    this.notify();
  }

  /** 右侧详情栏开关。 */
  setShowInspector(value: boolean): void {
    this.showInspector = value;
    this.store.saveShowInspector(value).catch((error: Error) => {
      logWarn('save inspector pref failed');
    });
    this.notify();
  }

  /** 记住分栏宽度（拖完分隔条调用）。 */
  setSplitWidth(width: number): void {
    const clamped: number = Math.max(240, Math.min(460, Math.round(width)));
    this.splitWidth = clamped;
    this.store.saveSplitWidth(clamped).catch((error: Error) => {
      logWarn('save split width failed');
    });
    this.notify();
  }

  /** 归档指定会话（会话列表长按触发）。归档集合以主机回执为准。 */
  async archiveSession(sessionId: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      this.archivedSessionIds = await harness.sessionArchive(sessionId);
      // 归档同时会取消置顶，别让旧置顶留在本地
      this.pinnedSessionIds = this.pinnedSessionIds.filter((id: string) => id !== sessionId);
      if (this.currentSessionId === sessionId) {
        this.currentSessionId = '';
        this.currentSessionTitle = '';
        this.messages = [];
      }
      this.clearRetry();
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.setRetry('重新归档', () => {
        this.archiveSession(sessionId);
      });
      this.notify();
    }
  }

  /** 取消归档：把会话从归档集合里放回列表。 */
  async unarchiveSession(sessionId: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      this.archivedSessionIds = await harness.sessionUnarchive(sessionId);
      this.clearRetry();
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.setRetry('重新取消归档', () => {
        this.unarchiveSession(sessionId);
      });
      this.notify();
    }
  }

  /** 置顶 / 取消置顶会话。 */
  async togglePinSession(sessionId: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    const pinned: boolean = this.isPinnedSession(sessionId);
    try {
      this.pinnedSessionIds = pinned
        ? await harness.sessionUnpin(sessionId)
        : await harness.sessionPin(sessionId);
      this.clearRetry();
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.setRetry(pinned ? '重新取消置顶' : '重新置顶', () => {
        this.togglePinSession(sessionId);
      });
      this.notify();
    }
  }

  isArchivedSession(sessionId: string): boolean {
    return this.archivedSessionIds.includes(sessionId);
  }

  isPinnedSession(sessionId: string): boolean {
    return this.pinnedSessionIds.includes(sessionId);
  }

  /** 归档当前会话并回到会话列表。 */
  async archiveCurrentSession(): Promise<void> {
    const sessionId: string = this.currentSessionId;
    if (sessionId.length === 0) {
      return;
    }
    await this.archiveSession(sessionId);
  }

  /** 全文搜索会话；空字符串表示退出搜索。 */
  /** 主机是否明确不支持会话索引（session-query disabled）；不支持就不再反复试探。 */
  sessionSearchHostDisabled: boolean = false;

  async searchSessions(query: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const trimmed: string = query.trim();
    if (trimmed.length === 0) {
      this.searchResults = undefined;
      this.notify();
      return;
    }
    if (harness === undefined || this.sessionSearchHostDisabled) {
      // 主机没开索引时不必再发 RPC：客户端按标题/工作区本地过滤即可
      this.searchResults = [];
      this.notify();
      return;
    }
    try {
      const found: HarnessRemoteSession[] = await harness.sessionSearch(trimmed);
      this.searchResults = found;
      LinkLog.write('search', '主机搜索「' + trimmed + '」→ ' + found.length + ' 条');
    } catch (error) {
      this.searchResults = [];
      const text: string = errorMessage(error);
      // 主机把索引关掉时（openAt: never）错误是固定的：记一次日志、之后安安静静走本地
      if (text.indexOf('session search is disabled') >= 0) {
        this.sessionSearchHostDisabled = true;
        LinkLog.write('search', '主机未开启会话索引，改为本地按标题搜索');
      } else {
        this.errorMsg = text;
        LinkLog.write('search', '主机搜索「' + trimmed + '」失败: ' + text);
      }
    }
    this.notify();
  }

  /** 读取当前会话的上下文占用与用量。 */
  async refreshProjections(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      // 主机返回 { asOfSeq, values }；上下文占用在 values 里，键名随版本可能不同，
      // 因此这里按「任何带 percent 的对象」扫描，取第一个有效值。
      const raw: Record<string, Object> = await harness.sessionProjections(sessionId);
      if (this.currentSessionId !== sessionId) {
        return;
      }
      const values: Record<string, Object> | undefined = asRecord(raw['values']);
      const percent: number = values !== undefined ? findPercent(values) : findPercent(raw);
      this.contextPercent = percent > 0 ? percent : 0;
      // 智能体团队状态和上下文同一份投影：支持时读回 enabled，老 Host 只有「不支持」。
      this.applyAgentTeamState(parseAgentTeamState(raw));
      this.notify();
    } catch (error) {
      // 投影是锦上添花，失败不打扰用户；但别让团队协作行永远停在「读取中…」：
      // 第一次就读不到时按「不支持」显示，下次开面板/下一轮结束会再试。
      if (!this.agentTeamChecked) {
        this.agentTeamChecked = true;
        this.agentTeamSupported = false;
        this.notify();
      }
      logWarn('projections unavailable');
    }
  }

  /** 把 Host 的 agentTeam 投影落到运行时状态（UI 从这里镜像）。 */
  private applyAgentTeamState(state: HostAgentTeamState): void {
    LinkLog.write('team', 'agentTeam supported=' + (state.supported ? 1 : 0)
      + ' enabled=' + (state.enabled ? 1 : 0) + ' members=' + state.members
      + ' tasks=' + state.tasks);
    this.agentTeamChecked = true;
    this.agentTeamSupported = state.supported;
    if (!state.supported) {
      this.agentTeamEnabled = false;
    } else if (state.hasEnabled) {
      this.agentTeamEnabled = state.enabled;
    }
    // 投影没带 enabled 时保留客户端刚切出来的值（Host 只推名册/任务板，不推开关）。
    this.agentTeamMembers = state.members;
    this.agentTeamTasks = state.tasks;
  }

  /** 会话切换/断线时清空团队协作状态，避免把上一台主机的开关带到下一个会话。 */
  private resetAgentTeamState(): void {
    this.agentTeamChecked = false;
    this.agentTeamSupported = false;
    this.agentTeamEnabled = false;
    this.agentTeamMembers = 0;
    this.agentTeamTasks = 0;
    this.agentTeamToggling = false;
  }

  /**
   * 切换当前会话的智能体团队协作（上游 0.6.9 的 `agentTeams/setEnabled`）。
   * 成功返回空串；失败返回 Host 的真实原因，由界面直接 toast。
   */
  async setAgentTeamEnabled(enabled: boolean): Promise<string> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return '尚未连接主机';
    }
    if (this.agentTeamToggling) {
      return '正在切换，稍等';
    }
    if (!this.agentTeamSupported) {
      return '主机不支持智能体团队协作';
    }
    const previous: boolean = this.agentTeamEnabled;
    this.agentTeamToggling = true;
    this.notify();
    try {
      await harness.setAgentTeamEnabled(sessionId, enabled);
      if (this.currentSessionId !== sessionId) {
        this.agentTeamToggling = false;
        return '';
      }
      // 先乐观落到界面，再以 Host 投影为准重新读一次（重连/重开面板也会读）。
      this.agentTeamEnabled = enabled;
      this.agentTeamToggling = false;
      this.errorMsg = '';
      this.notify();
      this.refreshProjections().catch(() => undefined);
      return '';
    } catch (error) {
      // 主机没有这条 RPC（旧版插件/旧版 dsh）：降级成「主机不支持」，别再让人点。
      const endpointMissing: boolean = agentTeamEndpointMissing(error);
      // 「主机不支持」这类错误优先展示 Host 原文，别被通用文案盖掉真实原因。
      const reason: string = endpointMissing && error instanceof RemoteGatewayError
        ? error.message
        : errorMessage(error);
      this.agentTeamToggling = false;
      this.agentTeamEnabled = previous;
      this.errorMsg = reason;
      if (endpointMissing) {
        this.agentTeamChecked = true;
        this.agentTeamSupported = false;
      }
      this.notify();
      return reason;
    }
  }

  /** 拉取模型目录并解析成可选列表。 */
  async refreshModelCatalog(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      return;
    }
    try {
      const raw: Record<string, Object> = await harness.modelCatalog();
      this.modelCatalogRaw = raw;
      const options: ModelOption[] = [];
      const groups: Object[] | undefined = asArray(raw['groups']);
      if (groups !== undefined) {
        for (const groupValue of groups) {
          const group: Record<string, Object> | undefined = asRecord(groupValue);
          if (group === undefined) {
            continue;
          }
          const providerId: string = jsonStr(group, 'id', '');
          const models: Object[] | undefined = asArray(group['models']);
          if (models === undefined) {
            continue;
          }
          for (const modelValue of models) {
            const model: Record<string, Object> | undefined = asRecord(modelValue);
            if (model === undefined) {
              continue;
            }
            const option: ModelOption = new ModelOption();
            option.provider = providerId;
            option.model = jsonStr(model, 'id', '');
            option.name = jsonStr(model, 'name', option.model);
            option.description = jsonStr(model, 'description', '');
            const reasoning: Record<string, Object> | undefined = asRecord(model['reasoning']);
            if (reasoning !== undefined) {
              const efforts: Object[] | undefined = asArray(reasoning['efforts']);
              if (efforts !== undefined) {
                for (const effortValue of efforts) {
                  const effort: Record<string, Object> | undefined = asRecord(effortValue);
                  if (effort !== undefined) {
                    const id: string = jsonStr(effort, 'id', '');
                    if (id.length > 0) {
                      option.efforts.push(id);
                    }
                  }
                }
              }
            }
            if (option.model.length > 0) {
              options.push(option);
            }
          }
        }
      }
      this.modelOptions = options;
      const fallback: Record<string, Object> | undefined = asRecord(raw['default']);
      if (fallback !== undefined) {
        const defaultModel: string = jsonStr(fallback, 'model', '');
        if (defaultModel.length > 0) {
          this.currentModelLabel = defaultModel;
          this.currentModelProvider = jsonStr(fallback, 'provider', '');
          this.currentModelEffort = jsonStr(fallback, 'reasoningEffort', '');
        }
      }
      const failures: Object[] | undefined = asArray(raw['failures']);
      if (failures !== undefined) {
        for (const failureValue of failures) {
          const failure: Record<string, Object> | undefined = asRecord(failureValue);
          if (failure !== undefined) {
            logWarn('model catalog provider failed');
          }
        }
      }
      logInfo('model catalog: options=' + options.length
        + ' current=' + this.currentModelProvider + '/' + this.currentModelLabel
        + (this.currentModelEffort.length > 0 ? ' @' + this.currentModelEffort : ''));
      this.modelCatalogLoaded = options.length > 0;
      this.notify();
    } catch (error) {
      logWarn('model catalog unavailable');
    }
  }

  /** 切换当前会话的权限预设。 */
  async selectPermission(preset: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      // DSH 的 session API 没有 selectPermission（只在 create 时能指定），运行期切换走内置命令
      const result: Record<string, Object> | undefined =
        await harness.commandsExecute(sessionId, '/permission ' + preset);
      const text: string = commandReplyText(result);
      logInfo('permission switch completed');
      if (text.indexOf('unknown preset') >= 0) {
        this.errorMsg = text;
        this.parsePermissionOptions(text);
        this.notify();
        return;
      }
      this.permissionPreset = preset;
      this.errorMsg = '';
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 取当前会话的附件缓存；换会话时整批丢弃，避免把 A 会话的图片挂到 B 会话。 */
  private sessionAttachments(): Map<string, string> {
    const key: string = this.currentSessionId;
    if (this.attachmentScope !== key) {
      this.attachmentScope = key;
      this.attachmentCache = new Map<string, string>();
    }
    return this.attachmentCache;
  }

  /**
   * 取某张历史图片的字节（base64）；没拉到时返回空串。
   *
   * 之前是把字节塞进 ChatItem，一旦会话重新折叠历史（openSession / follow 快照）
   * 就被冲掉，界面上只剩一条空消息。改成「消息只记 attachmentId，渲染时查缓存」。
   * 缓存按会话隔离，图片回填也只会写当前会话。
   */
  imageFor(attachmentId: string): string {
    return this.sessionAttachments().get(attachmentId) ?? '';
  }

  /** 读一次 `/permission`（不带参数）：回执带当前值与可选项，用来把面板铺对。 */
  async refreshPermissionState(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      const result: Record<string, Object> | undefined =
        await harness.commandsExecute(sessionId, '/permission');
      const text: string = commandReplyText(result);
      logInfo('permission state received');
      const at: number = text.indexOf('current preset ');
      if (at >= 0) {
        const tail: string = text.substring(at + 'current preset '.length);
        const space: number = tail.indexOf(' ');
        const current: string = space >= 0 ? tail.substring(0, space) : tail;
        if (current.length > 0) {
          this.permissionPreset = current;
        }
      }
      this.parsePermissionOptions(text);
      this.notify();
    } catch (error) {
      logWarn('permission state unavailable');
    }
  }

    /** 从 `(available: a, b, c)` 里取可选项。 */
  private parsePermissionOptions(text: string): void {
    const at: number = text.indexOf('(available: ');
    if (at < 0) {
      return;
    }
    const tail: string = text.substring(at + '(available: '.length);
    const close: number = tail.indexOf(')');
    const body: string = close >= 0 ? tail.substring(0, close) : tail;
    const names: string[] = [];
    for (const piece of body.split(',')) {
      const name: string = piece.trim();
      if (name.length > 0 && !names.includes(name)) {
        names.push(name);
      }
    }
    if (names.length > 0) {
      this.permissionOptions = names;
    }
  }

  /** 切换当前会话的模型。 */
  async selectModel(provider: string, model: string, reasoningEffort: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      await harness.selectModel(sessionId, provider, model, reasoningEffort);
      this.currentModelLabel = model;
      this.currentModelProvider = provider;
      this.currentModelEffort = reasoningEffort;
      logInfo('model selected: ' + provider + '/' + model
        + (reasoningEffort.length > 0 ? ' @' + reasoningEffort : ''));
      this.notify();
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 从当前会话的某条消息处分叉出新会话并切过去。 */
  async forkCurrentSession(atSeq: number): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    try {
      const forkedId: string = await harness.sessionFork(sessionId, atSeq);
      await this.refreshSessionsSoon();
      await this.openSession(forkedId);
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  async sendPrompt(text: string, images: PromptImagePart[] = [],
    files: PromptFilePart[] = [], fileNames: string[] = [],
    requestIdOverride: string = ''): Promise<void> {
    const trimmed: string = text.trim();
    if (trimmed.length === 0 && images.length === 0 && files.length === 0) {
      return;
    }
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      // 断线/还在重连：与其让文字消失，不如排队，重连回到这条会话后自动补发。
      if (sessionId.length > 0 && !trimmed.startsWith('/')) {
        this.enqueueSend(sessionId, trimmed, images, files, fileNames);
        return;
      }
      if (sessionId.length > 0) {
        this.errorMsg = '断线时无法执行斜杠命令，等重连后再发';
        this.notify();
        return;
      }
      return;
    }
    // 补发队列项时沿用入队时的 id（主机按 rpcId 去重）；普通发送仍然每次新生成。
    const requestId: string = requestIdOverride.length > 0 ? requestIdOverride : randomId();
    const item: ChatItem = new ChatItem();
    item.id = `local:${requestId}`;
    item.kind = 'user';
    item.role = 'user';
    item.text = trimmed;
    item.requestRpcId = requestId;
    item.sessionId = sessionId;
    item.timestamp = Date.now();
    if (images.length > 0) {
      const previews: string[] = [];
      for (const image of images) {
        previews.push(image.base64);
      }
      item.images = previews;
    }
    if (fileNames.length > 0) {
      item.fileNames = fileNames.slice();
    }
    // 以 / 开头且未生成中的单行输入，先按斜杠命令交给主机执行。
    if (images.length === 0 && trimmed.startsWith('/') && !trimmed.includes('\n') && !this.generating) {
      this.messages = this.messages.concat([item]);
      const handled: boolean = await this.trySlashCommand(harness, sessionId, trimmed);
      if (handled) {
        return;
      }
      // 主机不认这条命令，按普通消息发送：先撤掉刚才用于显示命令回执的占位行。
      this.messages = this.messages.filter((row: ChatItem) => row.id !== item.id);
    }
    // 本轮还在跑、又是排队模式：这条只是排进主机队列，尚未送出去。
    // 判据不能只看本地的 generating：上一轮刚结束时它可能已经回落，而主机那边
    // 还在收尾。会话自己的 running 才是权威。
    let sessionRunning: boolean = this.generating;
    for (const candidate of this.sessions) {
      if (candidate.sessionId === sessionId && candidate.running) {
        sessionRunning = true;
        break;
      }
    }
    item.queued = !this.steerMode && sessionRunning;
    await this.submitPrompt(harness, item, images, files, fileNames, this.steerMode ? 'steer' : 'queue');
  }

  /** 主机回执/队列投影已经确认这条请求：以后不再当作失败可重试。 */
  private confirmPrompt(sessionId: string, rpcId: string): void {
    const attempt: PromptAttempt | undefined = this.promptAttempts.get(rpcId);
    if (attempt && attempt.item.sessionId === sessionId && attempt.harness === this.harness) {
      this.promptAttempts.delete(rpcId);
    }
  }

  private promptConfirmed(item: ChatItem): boolean {
    // 会话事件或主机队列投影，任一个承认这条 rpcId 就算送达过。
    return (this.currentSessionId === item.sessionId && this.messages.some((row: ChatItem) =>
      row.kind === 'user' && row.requestRpcId === item.requestRpcId && row.id !== item.id))
      || this.sessions.some((session: HarnessRemoteSession) => session.sessionId === item.sessionId
        && session.queued.some(prompt => prompt.rpcId === item.requestRpcId));
  }

  private visibleFailures(): PromptAttempt[] {
    const attempts: PromptAttempt[] = [];
    if (this.promptAttempts.size === 0 || this.phase !== PHASE_CHAT || this.reconnecting) {
      return attempts;
    }
    this.promptAttempts.forEach((attempt: PromptAttempt) => {
      if (attempt.failure !== undefined && attempt.harness === this.harness
        && attempt.item.sessionId === this.currentSessionId) {
        attempts.push(attempt);
      }
    });
    return attempts;
  }

  failedPrompts(): FailedPromptRow[] {
    const rows: FailedPromptRow[] = [];
    for (const attempt of this.visibleFailures()) {
      if (attempt.failure !== undefined) {
        rows.push(attempt.failure);
      }
    }
    return rows;
  }

  discardFailedPrompt(key: string): void {
    if (this.takePromptFailure(key) !== undefined) {
      this.notify();
    }
  }

  retryFailedPrompt(key: string): void {
    const attempt: PromptAttempt | undefined = this.takePromptFailure(key);
    if (attempt === undefined) {
      return;
    }
    // 失败时这条并不在主机队列里；重试时按当前回合状态重新决定它算不算排队。
    let sessionRunning: boolean = this.generating;
    for (const session of this.sessions) {
      if (session.sessionId === attempt.item.sessionId && session.running) {
        sessionRunning = true;
        break;
      }
    }
    attempt.item.queued = attempt.mode !== 'steer' && sessionRunning;
    attempt.item.queueItemId = '';
    this.submitPrompt(attempt.harness, attempt.item, attempt.images, attempt.files,
      attempt.fileNames, attempt.mode);
  }

  private takePromptFailure(key: string): PromptAttempt | undefined {
    let found: PromptAttempt | undefined = undefined;
    for (const attempt of this.visibleFailures()) {
      if (attempt.failure !== undefined && attempt.failure.key === key) {
        found = attempt;
        break;
      }
    }
    // 先消费再发送：连点两次不会把同一条失败按新的失败 key 再提交一次。
    if (found !== undefined) {
      this.promptAttempts.delete(found.item.requestRpcId);
    }
    return found;
  }

  private async submitPrompt(harness: HarnessAlphaClient, item: ChatItem, images: PromptImagePart[],
    files: PromptFilePart[], fileNames: string[], mode: string): Promise<void> {
    const owner = (): boolean => this.harness === harness;
    const current = (): boolean => owner() && this.currentSessionId === item.sessionId;
    if (!current() || this.phase !== PHASE_CHAT || this.reconnecting || this.promptConfirmed(item)) {
      return;
    }
    const attempt: PromptAttempt = {
      harness: harness,
      sessionId: item.sessionId,
      item: item,
      images: images,
      files: files,
      fileNames: fileNames,
      mode: mode
    };
    this.promptAttempts.set(item.requestRpcId, attempt);
    this.messages = this.messages.concat([item]);
    this.generating = true;
    this.errorMsg = '';
    this.clearRetry();
    this.notify();
    try {
      await harness.sessionPrompt(item.sessionId, item.text, item.requestRpcId, mode, images, files);
      if (this.promptAttempts.get(item.requestRpcId) === attempt) {
        this.promptAttempts.delete(item.requestRpcId);
      }
      if (current()) {
        this.refreshSessionsSoon();
      }
    } catch (error) {
      // 队列快照或 user/message 可能已经确认过这条 rpcId，别把已送达的请求再报成失败。
      if (this.promptAttempts.get(item.requestRpcId) !== attempt) {
        return;
      }
      this.promptAttempts.delete(item.requestRpcId);
      if (!owner() || this.promptConfirmed(item)) {
        return;
      }
      const row: FailedPromptRow = new FailedPromptRow();
      row.key = item.requestRpcId + ':' + (++this.failureSequence);
      row.text = item.text;
      row.imageCount = images.length;
      const explained: ErrorExplanation = explainError(errorMessage(error));
      row.error = explained.text.length > 0 ? explained.text : t('发送失败');
      attempt.failure = row;
      this.promptAttempts.set(item.requestRpcId, attempt);
      if (!current()) {
        return;
      }
      this.generating = false;
      this.messages = this.messages.filter((saved: ChatItem) => saved.id !== item.id);
      this.notify();
    }
  }

  /**
   * 当前会话的排队消息。主机的 `inbox` 投影是权威来源；本地刚排进去、主机还没
   * 采纳的那几条按 rpcId 补上，否则点完发送要等一次投影刷新才看得到。
   */
  queuedPrompts(): ChatItem[] {
    const out: ChatItem[] = [];
    const seen: Set<string> = new Set<string>();
    const settled: Set<string> = new Set<string>();
    for (const row of this.messages) {
      if (row.kind === 'user' && !row.id.startsWith('local:') && row.requestRpcId.length > 0) {
        settled.add(row.requestRpcId);
      }
    }
    let session: HarnessRemoteSession | undefined = undefined;
    for (const candidate of this.sessions) {
      if (candidate.sessionId === this.currentSessionId) {
        session = candidate;
        break;
      }
    }
    if (session !== undefined) {
      for (const prompt of session.queued) {
        if (settled.has(prompt.rpcId)) {
          continue;
        }
        if (prompt.rpcId.length > 0) {
          seen.add(prompt.rpcId);
        }
        const item: ChatItem = new ChatItem();
        item.queueItemId = prompt.id;
        item.id = prompt.id.length > 0 ? prompt.id : 'queued:' + prompt.rpcId;
        item.kind = 'user';
        item.role = 'user';
        item.text = prompt.preview;
        item.requestRpcId = prompt.rpcId;
        item.sessionId = this.currentSessionId;
        item.queued = true;
        out.push(item);
      }
    }
    for (const item of this.messages) {
      if (item.queued && (item.requestRpcId.length === 0 || !seen.has(item.requestRpcId))) {
        out.push(item);
      }
    }
    return out;
  }

  /** 把一条排队消息插队、立刻发出去。 */
  async steerQueued(item: ChatItem): Promise<void> {
    await this.updateQueued(item, 'steer');
  }

  /** 把一条排队消息从队列里撤掉。 */
  async removeQueued(item: ChatItem): Promise<void> {
    await this.updateQueued(item, 'remove');
  }

  private async updateQueued(item: ChatItem, kind: string): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    const itemId: string = item.queueItemId;
    if (harness === undefined || sessionId.length === 0 || sessionId !== item.sessionId
      || itemId.length === 0 || this.reconnecting || this.queueMutationPending) {
      return;
    }
    const session = this.sessions.find((entry: HarnessRemoteSession) => entry.sessionId === sessionId);
    if (session === undefined || !session.queued.some(prompt => prompt.id === itemId)) {
      return;
    }
    this.queueMutationPending = true;
    try {
      await harness.updateQueue(sessionId, itemId, kind);
    } catch (error) {
      if (this.harness === harness && this.currentSessionId === sessionId) {
        this.errorMsg = kind === 'steer' ? t('插队失败') : t('移出队列失败');
        this.refreshSessionsSoon();
        this.notify();
      }
      return;
    } finally {
      this.queueMutationPending = false;
    }
    if (this.harness !== harness) {
      return;
    }
    this.queueRevision += 1;
    for (const current of this.sessions) {
      if (current.sessionId === sessionId) {
        current.queued = current.queued.filter(prompt => prompt.id !== itemId);
      }
    }
    this.refreshSessionsSoon();
    if (this.currentSessionId !== sessionId) {
      return;
    }
    const next: ChatItem[] = [];
    for (const current of this.messages) {
      const sameRow: boolean = current.queued && current.id.startsWith('local:')
        && item.requestRpcId.length > 0 && current.requestRpcId === item.requestRpcId;
      if (!sameRow) {
        next.push(current);
        continue;
      }
      // 插队后这条会作为正常消息发出去，撤掉排队标记；移出则整条丢弃。
      if (kind === 'steer') {
        const updated: ChatItem = cloneItem(current);
        updated.queued = false;
        updated.queueItemId = '';
        updated.rev += 1;
        next.push(updated);
      }
    }
    this.messages = next;
    this.notify();
  }

  /**
   * 用主机的队列投影纠正本地乐观行。
   *
   * `item.queued` 发出去那一刻按「本轮在不在跑」算，在别人的轮次上并不可靠：
   * 桌面上先开跑的任务，手机这边的 `running` 可能还没收到。主机 `inbox.next-turn`
   * 才是「是否还在队列里」的权威，每次拿到会话列表就按 rpcId 对一次账。
   */
  private reconcileQueuedWithInbox(): void {
    if (this.promptAttempts.size > 0) {
      for (const session of this.sessions) {
        for (const prompt of session.queued) {
          this.confirmPrompt(session.sessionId, prompt.rpcId);
        }
      }
    }
    if (this.messages.length === 0) {
      return;
    }
    const occurrences: Map<string, string> = new Map<string, string>();
    let queuedIds: Set<string> | undefined = undefined;
    for (const session of this.sessions) {
      if (session.sessionId !== this.currentSessionId) {
        continue;
      }
      if (!session.hasQueueSnapshot) {
        return;
      }
      queuedIds = new Set<string>();
      for (const prompt of session.queued) {
        if (prompt.rpcId.length > 0) {
          queuedIds.add(prompt.rpcId);
          occurrences.set(prompt.rpcId, prompt.id);
        }
      }
      break;
    }
    // 拿不到这台会话的投影就不动：没有依据的「清标记」会让消息在排队条和
    // 内容区之间来回跳。
    if (queuedIds === undefined) {
      return;
    }
    let changed: boolean = false;
    const next: ChatItem[] = [];
    for (const item of this.messages) {
      if (item.kind !== 'user' || !item.id.startsWith('local:') || item.requestRpcId.length === 0) {
        next.push(item);
        continue;
      }
      // 已经采纳过的队列项消失即丢弃乐观行。若主机已执行，user/message 会补回正式消息。
      const occurrence: string = occurrences.get(item.requestRpcId) ?? '';
      if (item.queueItemId.length > 0 && !queuedIds.has(item.requestRpcId)) {
        changed = true;
        continue;
      }
      const target: boolean = keepQueuedUnlessHostSaysIn(queuedIds, item.requestRpcId, item.queued);
      if (target === item.queued && item.queueItemId === occurrence) {
        next.push(item);
        continue;
      }
      const updated: ChatItem = cloneItem(item);
      updated.queued = target;
      updated.queueItemId = occurrence;
      updated.rev += 1;
      next.push(updated);
      changed = true;
    }
    if (changed) {
      this.messages = next;
    }
  }

  /** 排队一条断线期间的消息，并在聊天里先摆一条「已排队」的气泡。 */
  private enqueueSend(sessionId: string, text: string, images: PromptImagePart[],
    files: PromptFilePart[], fileNames: string[]): void {
    const requestId: string = randomId();
    const queued: QueuedSend = new QueuedSend();
    queued.sessionId = sessionId;
    queued.itemId = `local:${requestId}`;
    queued.requestId = requestId;
    queued.text = text;
    queued.images = images;
    queued.files = files;
    queued.fileNames = fileNames;
    queued.at = Date.now();
    this.queuedSends.push(queued);

    const item: ChatItem = new ChatItem();
    item.id = queued.itemId;
    item.kind = 'user';
    item.role = 'user';
    item.text = text;
    item.requestRpcId = requestId;
    item.sessionId = sessionId;
    item.timestamp = queued.at;
    item.sendState = 'queued';
    if (images.length > 0) {
      const previews: string[] = [];
      for (const image of images) {
        previews.push(image.base64);
      }
      item.images = previews;
    }
    if (fileNames.length > 0) {
      item.fileNames = fileNames.slice();
    }
    const next: ChatItem[] = this.messages.slice();
    next.push(item);
    this.messages = next;
    LinkLog.write('queue', '断线排队 1 条（会话 ' + sessionId.slice(0, 8) + '），共 ' + this.queuedSends.length + ' 条');
    this.notify();
  }

  /** 回到某条会话时把排队消息补发出去（连接已恢复才调用）。 */
  private async drainQueuedSends(sessionId: string): Promise<void> {
    if (this.queuedSends.length === 0 || this.harness === undefined) {
      return;
    }
    const sending: QueuedSend[] = [];
    const rest: QueuedSend[] = [];
    for (const queued of this.queuedSends) {
      if (queued.sessionId === sessionId) {
        sending.push(queued);
      } else {
        rest.push(queued);
      }
    }
    if (sending.length === 0) {
      return;
    }
    this.queuedSends = rest;
    // 先把占位的「已排队」气泡撤掉，交给 sendPrompt 重新插入并真正发送
    const keep: ChatItem[] = [];
    for (const row of this.messages) {
      let queuedItem: boolean = false;
      for (const item of sending) {
        if (row.id === item.itemId) {
          queuedItem = true;
          break;
        }
      }
      if (!queuedItem) {
        keep.push(row);
      }
    }
    this.messages = keep;
    LinkLog.write('queue', '补发排队消息 ' + sending.length + ' 条（会话 ' + sessionId.slice(0, 8) + '）');
    for (const item of sending) {
      await this.sendPrompt(item.text, item.images, item.files, item.fileNames, item.requestId);
    }
    this.notify();
  }

  /** 下一个 tick 再补水，避免每个事件都触发一轮 RPC。 */
  private scheduleImageHydration(): void {
    if (this.imageHydrateScheduled) {
      return;
    }
    const cache: Map<string, string> = this.sessionAttachments();
    let needed: boolean = false;
    for (const item of this.messages) {
      if (item.kind !== 'user') {
        continue;
      }
      for (const id of item.imageAttachmentIds) {
        if (!cache.has(id)) {
          needed = true;
          break;
        }
      }
      if (needed) {
        break;
      }
    }
    if (!needed) {
      return;
    }
    this.imageHydrateScheduled = true;
    setTimeout(() => {
      this.imageHydrateScheduled = false;
      this.hydrateHistoryImages().catch(() => undefined);
    }, 60);
  }

  /**
   * 历史图片按需补字节：`user/message` 只带 attachmentId，
   * 逐张调 `session/attachment` 拉回 base64 放进当前会话的缓存（失败就标记，别反复问主机）。
   * 注意只写缓存、不再追加到 ChatItem.images：主机字节和本地预览不是同一份，
   * 追加进去会在同一个气泡里出现两张（本地预览 + 主机回显）。
   */
  private async hydrateHistoryImages(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      return;
    }
    const cache: Map<string, string> = this.sessionAttachments();
    const current = (): boolean => this.harness === harness && cache === this.sessionAttachments();
    for (let guard = 0; guard < 24 && current(); guard += 1) {
      let attachmentId: string = '';
      let attachmentRef: Record<string, Object> | undefined = undefined;
      for (const item of this.messages) {
        if (item.kind !== 'user' || item.imageAttachmentIds.length === 0) {
          continue;
        }
        for (let i = 0; i < item.imageAttachmentIds.length; i += 1) {
          const id: string = item.imageAttachmentIds[i];
          if (cache.has(id)) {
            continue;
          }
          attachmentId = id;
          attachmentRef = parseAttachmentRef(i < item.imageRefs.length ? item.imageRefs[i] : '');
          break;
        }
        if (attachmentId.length > 0) {
          break;
        }
      }
      if (attachmentId.length === 0) {
        return;
      }
      cache.set(attachmentId, '');
      let body: string = '';
      try {
        body = await harness.sessionAttachment(sessionId, attachmentId, attachmentRef);
        if (!current()) {
          return;
        }
        cache.set(attachmentId, body);
      } catch (error) {
        if (!current()) {
          return;
        }
        const text: string = errorMessage(error);
        logWarn('history image fetch failed');
        // 0.2.2+ 的 Host 要完整 ImageAttachmentRef；只报日志的话用户只会看到图片空着
        if (text.toLowerCase().indexOf('attachment') >= 0) {
          this.pushLinkEvent('图片附件读取失败（可能是 Host 版本要求完整引用）');
        }
        continue;
      }
      if (!current()) {
        return;
      }
      logInfo('history image ok ' + attachmentId.substring(0, 20) + ' base64=' + body.length +
        ' ref=' + (attachmentRef === undefined ? 'no' : 'yes'));
      this.notify();
    }
  }

  async cancel(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0 || !this.generating) {
      return;
    }
    try {
      await harness.sessionCancel(sessionId);
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  /** 把选好的文件交给主机暂存，拿到 prompt 用的 receipt。 */
  async uploadFile(file: PickedFile): Promise<PromptFilePart> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined || sessionId.length === 0) {
      throw new Error('还没连上会话');
    }
    let receiptId: string = '';
    try {
      receiptId = await harness.sessionUploadFile(sessionId, file.base64, file.name);
    } catch (error) {
      // 主机侧 allowlist 是 0.6.5 才加入 fileUploads/upload 的：旧主机只会回「endpoint not allowed」。
      // 统一走 ErrorText 的规则，别让用户对着网关英文发愣。
      const explained: ErrorExplanation = explainError(errorMessage(error));
      throw new Error(explained.text);
    }
    const part: PromptFilePart = new PromptFilePart();
    part.receiptId = receiptId;
    part.name = file.name;
    part.bytes = file.bytes;
    return part;
  }

  async respondApproval(item: ChatItem, allowed: boolean): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || item.kind !== 'approval' || item.approvalOutcome.length > 0) {
      logWarn('respondApproval 忽略：harness=' + (harness !== undefined ? '有' : '无')
        + ' kind=' + item.kind + ' outcome=' + item.approvalOutcome);
      return;
    }
    const outcome: string = allowed ? 'allowed-once' : 'rejected';
    logInfo('respondApproval 点击 approvalId=' + item.approvalId + ' -> ' + outcome
      + ' 卡片还在列表里=' + (this.messages.indexOf(item) >= 0));
    this.busyAction = `approval:${item.id}`;
    this.errorMsg = '';
    this.notify();
    try {
      await harness.respondApproval(item.frameRpcId, item.sessionId, item.approvalId, outcome);
    } catch (error) {
      this.errorMsg = errorMessage(error);
      logWarn('respondApproval 失败 approvalId=' + item.approvalId + ' : ' + this.errorMsg);
      // 补发出来的审批可能早在断线期间被主机撤销/超时了：别再留一张点不动的卡
      this.forgetInteraction(item.approvalId);
      const expired: Record<string, Object> = {
        'approvalId': item.approvalId,
        'outcome': 'expired'
      };
      this.messages = resolveApproval(this.messages, expired);
    }
    this.busyAction = '';
    this.notify();
  }

  toggleQuestionOption(item: ChatItem, question: ChatQuestion, label: string): void {
    if (item.kind !== 'question' || item.questionOutcome.length > 0) {
      return;
    }
    const next: ChatItem[] = this.messages.slice();
    const index: number = next.indexOf(item);
    if (index < 0) {
      return;
    }
    let selectedNow: boolean = false;
    const updated: ChatItem = cloneItem(item);
    const clonedQuestions: ChatQuestion[] = [];
    for (const source of updated.questions) {
      const copy: ChatQuestion = new ChatQuestion();
      copy.id = source.id;
      copy.question = source.question;
      copy.detail = source.detail;
      copy.header = source.header;
      copy.options = source.options.slice();
      copy.multiSelect = source.multiSelect;
      copy.selectedLabels = source.selectedLabels.slice();
      clonedQuestions.push(copy);
    }
    for (const copy of clonedQuestions) {
      if (copy.id !== question.id) {
        continue;
      }
      const position: number = copy.selectedLabels.indexOf(label);
      if (copy.multiSelect) {
        if (position >= 0) {
          copy.selectedLabels.splice(position, 1);
        } else {
          copy.selectedLabels.push(label);
        }
      } else {
        if (position >= 0) {
          copy.selectedLabels = [];
        } else {
          copy.selectedLabels = [label];
          selectedNow = true;
        }
      }
      break;
    }
    // 单选：选中选项后自动翻到下一题（对齐上游 0.7.0）；再点一次取消选中时不翻页。
    if (selectedNow) {
      const maxPage: number = clonedQuestions.length > 1 ? clonedQuestions.length - 1 : 0;
      if (updated.questionPage < maxPage) {
        updated.questionPage = updated.questionPage + 1;
      }
    }
    updated.questions = clonedQuestions;
    updated.rev += 1;
    next[index] = updated;
    this.messages = next;
    this.notify();
  }

  /** 问答卡翻页（上一题/下一题/下一步）。改页必须 clone + bump rev，界面才会重建这一条。 */
  setQuestionPage(item: ChatItem, page: number): void {
    if (item.kind !== 'question' || item.questionOutcome.length > 0) {
      return;
    }
    const maxPage: number = item.questions.length > 1 ? item.questions.length - 1 : 0;
    const clamped: number = page < 0 ? 0 : (page > maxPage ? maxPage : page);
    if (clamped === item.questionPage) {
      return;
    }
    const next: ChatItem[] = this.messages.slice();
    const index: number = next.indexOf(item);
    if (index < 0) {
      return;
    }
    const updated: ChatItem = cloneItem(item);
    updated.questionPage = clamped;
    updated.rev += 1;
    next[index] = updated;
    this.messages = next;
    this.notify();
  }

  /** 某道原生问题的自由文本答案（来自 Index 的输入草稿，按 "itemId:questionId" 存）。 */
  private static questionCustomKey(itemId: string, questionId: string): string {
    return itemId + ':' + questionId;
  }

  /**
   * 提交原生问答卡片。customs 是可选的自由文本（对齐上游 0.7.0：单选的 custom 与选项互斥，
   * 多选可同时存在）；空的不带，避免主机把空串当成已回答。
   */
  /** 自由文本输入后清掉这一题已选的选项（单选语义：文本与选项互斥）。 */
  clearQuestionSelection(item: ChatItem, question: ChatQuestion): void {
    if (item.kind !== 'question' || item.questionOutcome.length > 0 || question.selectedLabels.length === 0) {
      return;
    }
    const next: ChatItem[] = this.messages.slice();
    const index: number = next.indexOf(item);
    if (index < 0) {
      return;
    }
    const updated: ChatItem = cloneItem(item);
    const clonedQuestions: ChatQuestion[] = [];
    for (const source of updated.questions) {
      const copy: ChatQuestion = new ChatQuestion();
      copy.id = source.id;
      copy.question = source.question;
      copy.detail = source.detail;
      copy.header = source.header;
      copy.options = source.options.slice();
      copy.multiSelect = source.multiSelect;
      copy.selectedLabels = source.id === question.id ? [] : source.selectedLabels.slice();
      clonedQuestions.push(copy);
    }
    updated.questions = clonedQuestions;
    updated.rev += 1;
    next[index] = updated;
    this.messages = next;
    this.notify();
  }

  async submitQuestion(item: ChatItem, customs?: Record<string, string>): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || item.kind !== 'question' || item.questionOutcome.length > 0) {
      return;
    }
    const answers: Object[] = [];
    for (const question of item.questions) {
      const selected: Object[] = [];
      for (const label of question.selectedLabels) {
        selected.push(label);
      }
      const answer: Record<string, Object> = {
        'id': question.id,
        'selected': selected
      };
      if (customs !== undefined) {
        const raw: string = customs[AppRuntime.questionCustomKey(item.id, question.id)] ?? '';
        const trimmed: string = raw.trim();
        if (trimmed.length > 0) {
          answer['custom'] = trimmed;
        }
      }
      answers.push(answer);
    }
    const value: Record<string, Object> = { 'answers': answers };
    this.busyAction = `question:${item.id}`;
    this.errorMsg = '';
    this.notify();
    try {
      await harness.respondQuestion(item.frameRpcId, item.sessionId, value);
    } catch (error) {
      this.errorMsg = errorMessage(error);
      this.forgetInteraction(item.frameRpcId);
      const expired: Record<string, Object> = {
        'questionRpcId': item.frameRpcId,
        'outcome': 'cancelled'
      };
      this.messages = resolveQuestion(this.messages, expired);
    }
    this.busyAction = '';
    this.notify();
  }

  refreshSessionsSoon(): void {
    if (this.refreshTimer >= 0) {
      clearTimeout(this.refreshTimer);
    }
    this.refreshTimer = setTimeout(() => {
      this.refreshTimer = -1;
      this.refreshSessions();
    }, 300);
  }

  /**
   * Trust-on-first-use pin of the Host identity key (protocol §2 / §12.1): the Client must
   * keep a local Pinned Key record per Host, and a changed key for the same Host deviceId
   * aborts the connection to block man-in-the-middle attacks. The Noise IK handshake then
   * proves the pinned Host actually holds the matching private key. Returns the effective
   * pinned key so the secure handshake can enforce it as well.
   */
  private async enforceHostPin(host: AuthorizedPeerDevice): Promise<string> {
    const pins: Record<string, string> = this.store.loadHostPins();
    const pinned: string | undefined = pins[host.deviceId];
    if (pinned !== undefined) {
      if (pinned !== host.identityKey) {
        logError(`host identity key mismatch for ${host.deviceId}; aborting to prevent MITM`);
        throw new Error('主机身份公钥与本地固定记录不一致，为防中间人攻击已中断连接。若主机确已重置，请先清除本机固定记录后重试');
      }
      return pinned;
    }
    pins[host.deviceId] = host.identityKey;
    await this.store.saveHostPins(pins);
    logInfo(`pinned host identity key for ${host.deviceId}`);
    return host.identityKey;
  }

  /**
   * 记住上一次成功拉到的会话列表，并绑定当时的主机。
   * 用途：抖动导致列表拉不到时，侧栏还能显示上次的结果，
   * 而不是「会话列表加载失败 + 空白侧栏」让人以为会话没了。
   */
  private rememberSessions(sessions: HarnessRemoteSession[]): void {
    this.sessionsSnapshot = sessions;
    this.sessionsSnapshotHost = this.lastDeviceId;
  }

  /**
   * 把会话列表存成本地快照（只存侧栏要用的字段）。
   * 目的：启动或重连时列表能先画出来，不用干等主机那 3~9 秒的 session/list。
   */
  private persistSessionSnapshot(sessions: HarnessRemoteSession[]): void {
    const host: string = this.lastDeviceId;
    if (host.length === 0) {
      return;
    }
    const rows: Record<string, Object>[] = [];
    for (const item of sessions) {
      rows.push({
        'sessionId': item.sessionId,
        'title': item.title,
        'updatedAt': item.updatedAt,
        'running': item.running,
        'blank': item.blank,
        'cwd': item.cwd,
        'turns': item.turns,
        'contextPercent': item.contextPercent
      });
    }
    try {
      this.store.saveSessionSnapshot(JSON.stringify({ 'host': host, 'at': Date.now(), 'items': rows }));
    } catch (error) {
      logWarn('snapshot save failed');
    }
  }

  /** 把工作区列表存成本地快照（只存侧栏分组要用的字段），首屏先画对分组。 */
  private persistWorkspaceSnapshot(host: string, workspaces: HarnessWorkspace[]): void {
    if (host.length === 0) {
      return;
    }
    const rows: Record<string, Object>[] = [];
    for (const item of workspaces) {
      rows.push({
        'workspaceId': item.workspaceId,
        'path': item.path,
        'title': item.title,
        'sessionIds': item.sessionIds.slice(),
        'updatedAt': item.updatedAt
      });
    }
    try {
      this.store.saveWorkspaceSnapshot(JSON.stringify({ 'host': host, 'at': Date.now(), 'items': rows }));
    } catch (error) {
      logWarn('workspace snapshot save failed');
    }
  }

  /** 读本地工作区快照（启动预热用）；没有快照、主机不一致或解析失败返回 undefined。 */
  private loadWorkspaceSnapshot(host: string): HarnessWorkspace[] | undefined {
    const raw: string = this.store.loadWorkspaceSnapshot(host);
    if (raw.length === 0) {
      return undefined;
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const items: Object | undefined = parsed['items'];
      if (items === undefined || !Array.isArray(items)) {
        return undefined;
      }
      const out: HarnessWorkspace[] = [];
      for (const entry of items as Object[]) {
        const row: Record<string, Object> = entry as Record<string, Object>;
        const id: Object | undefined = row['workspaceId'];
        if (typeof id !== 'string' || id.length === 0) {
          continue;
        }
        const workspace: HarnessWorkspace = new HarnessWorkspace();
        workspace.workspaceId = id;
        const title: Object | undefined = row['title'];
        workspace.title = typeof title === 'string' ? title : '';
        const path: Object | undefined = row['path'];
        workspace.path = typeof path === 'string' ? path : '';
        const sessionIds: Object | undefined = row['sessionIds'];
        if (Array.isArray(sessionIds)) {
          for (const sessionId of sessionIds as Object[]) {
            if (typeof sessionId === 'string' && sessionId.length > 0) {
              workspace.sessionIds.push(sessionId);
            }
          }
        }
        const updatedAt: Object | undefined = row['updatedAt'];
        workspace.updatedAt = typeof updatedAt === 'number' ? updatedAt : 0;
        out.push(workspace);
      }
      return out;
    } catch (error) {
      return undefined;
    }
  }

  /** 读本地会话列表快照（启动预热用）；主机不一致或解析失败返回空数组。 */
  private loadSessionSnapshot(host: string): HarnessRemoteSession[] {
    const raw: string = this.store.loadSessionSnapshot(host);
    if (raw.length === 0) {
      return [];
    }
    const out: HarnessRemoteSession[] = [];
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const items: Object | undefined = parsed['items'];
      if (items === undefined || !Array.isArray(items)) {
        return [];
      }
      for (const entry of items as Object[]) {
        const row: Record<string, Object> = entry as Record<string, Object>;
        const session: HarnessRemoteSession = new HarnessRemoteSession();
        const id: Object | undefined = row['sessionId'];
        if (typeof id !== 'string' || id.length === 0) {
          continue;
        }
        session.sessionId = id;
        const title: Object | undefined = row['title'];
        session.title = typeof title === 'string' ? title : '';
        const updatedAt: Object | undefined = row['updatedAt'];
        session.updatedAt = typeof updatedAt === 'number' ? updatedAt : 0;
        session.running = row['running'] === true;
        session.blank = row['blank'] === true;
        const cwd: Object | undefined = row['cwd'];
        session.cwd = typeof cwd === 'string' ? cwd : '';
        const turns: Object | undefined = row['turns'];
        session.turns = typeof turns === 'number' ? turns : 0;
        const percent: Object | undefined = row['contextPercent'];
        session.contextPercent = typeof percent === 'number' ? percent : 0;
        out.push(session);
      }
    } catch (error) {
      return [];
    }
    return out;
  }

  private async refreshSessions(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || this.phase !== PHASE_CHAT) {
      return;
    }
    try {
      const revision: number = ++this.queueRevision;
      const budget: number = this.slowLink ? AppRuntime.SLOW_SESSION_LIST_BUDGET_MS : 12000;
      const sessions: HarnessRemoteSession[] = await this.requestSessionList(harness, budget);
      if (this.harness === harness && this.phase === PHASE_CHAT && revision === this.queueRevision) {
        this.sessions = sortSessions(sessions);
        this.rememberSessions(this.sessions);
        // 每次拿到会话列表就顺手对一次排队账：主机的 inbox 才是权威。
        this.reconcileQueuedWithInbox();
        this.notify();
      }
    } catch (error) {
      return;
    }
  }

  /** The device list does not always carry presence, so ask per host before showing offline. */
  private async fillPresence(devices: RemoteHostDevice[]): Promise<void> {
    for (const device of devices) {
      if (device.presenceKnown) {
        continue;
      }
      try {
        const presence: HostPresence = await this.presenceWithRetry(device.deviceId);
        device.online = presence.online;
        device.presenceKnown = true;
        if (presence.lastSeenAt > 0) {
          device.lastSeenAt = presence.lastSeenAt;
        }
      } catch (error) {
        // keep the value from the list response
      }
    }
  }

  /**
   * 在线状态判断：给 4 秒预算（一次请求 + 一次仅针对鉴权失败的重试）。
   * 这只是决定「能不能连」，超时就当未知，交给后续握手去暴露真实原因，
   * 而不是在这里把连接失败拖到 30 秒（上游 #326 的 HOST_DESCRIBE_TIMEOUT_MS 同一思路）。
   */
  private async presenceWithRetry(deviceId: string): Promise<HostPresence> {
    const api: RemoteServerApi = await this.ensureApi();
    const probe: Promise<HostPresence> = (async (): Promise<HostPresence> => {
      try {
        return await api.presenceFor(deviceId);
      } catch (error) {
        if (!isAuthError(error)) {
          throw asError(error);
        }
        this.dropAccessToken();
        const retried: RemoteServerApi = await this.ensureApi();
        return await retried.presenceFor(deviceId);
      }
    })();
    // 4 秒预算：在线状态只是「要不要连」的前置判断，超时就当未知（不拦连接），
    // 让 Noise 握手去暴露真实原因，而不是把失败拖到 30 秒。
    const timeout: Promise<HostPresence> = new Promise<HostPresence>((resolve) => {
      setTimeout(() => {
        const unknown: HostPresence = new HostPresence();
        unknown.online = true;
        unknown.lastSeenAt = 0;
        resolve(unknown);
      }, AppRuntime.PRESENCE_BUDGET_MS);
    });
    return Promise.race([probe, timeout]);
  }

  /** Start QR login against `baseUrl`; the UI renders `qrUrl` and polling runs by itself. */
  /** Load the provider list once so the login screen can offer Google / Zhihu / GitHub. */
  async loadProviders(baseUrl: string): Promise<void> {
    try {
      const raw: string = baseUrl.trim().length > 0 ? baseUrl.trim() : DEFAULT_SERVER_URL;
      const api: RemoteServerApi = new RemoteServerApi(normalizeServerUrl(raw));
      const items: OAuthProvider[] = await api.oauthProviders();
      if (items.length > 0) {
        this.providers = items;
        let stillValid: boolean = false;
        for (const item of items) {
          if (item.id === this.providerId) {
            stillValid = true;
          }
        }
        if (!stillValid) {
          this.providerId = items[0].id;
        }
        this.notify();
        return;
      }
    } catch (error) {
      // 自建 server 不一定实现 /auth/oauth/providers；这只是「能不能扫码登录」的探测，
      // 失败不该在登录页糊一条红字（METHOD_NOT_FOUND 之类），记日志就够。
      logWarn('oauth providers unavailable');
    }
    this.providers = [];
    this.notify();
  }

  selectProvider(id: string): void {
    this.providerId = id;
    this.notify();
  }

  async startQrLogin(baseUrl: string): Promise<void> {
    this.errorMsg = '';
    this.stopQrPolling();
    try {
      const raw: string = baseUrl.trim().length > 0 ? baseUrl.trim() : DEFAULT_SERVER_URL;
      const normalized: string = normalizeServerUrl(raw);
      const api: RemoteServerApi = new RemoteServerApi(normalized);
      const session: QrLoginSession = await api.startQrLogin(this.providerId);
      this.qrBaseUrl = normalized;
      this.qrId = session.qrId;
      this.qrUrl = session.scanUrl;
      this.qrDeadline = Date.now() + session.expiresIn * 1000;
      this.notify();
      this.scheduleQrPoll();
      return;
    } catch (error) {
      this.errorMsg = errorMessage(error);
    }
    this.qrUrl = '';
    this.qrId = '';
    this.notify();
  }

  cancelQrLogin(): void {
    this.stopQrPolling();
    this.qrId = '';
    this.qrUrl = '';
    this.notify();
  }

  private stopQrPolling(): void {
    if (this.qrTimer >= 0) {
      clearTimeout(this.qrTimer);
      this.qrTimer = -1;
    }
  }

  private scheduleQrPoll(): void {
    this.stopQrPolling();
    this.qrTimer = setTimeout(() => {
      this.qrTimer = -1;
      this.pollQrLogin();
    }, 2000);
  }

  private async pollQrLogin(): Promise<void> {
    const qrId: string = this.qrId;
    if (qrId.length === 0) {
      return;
    }
    if (Date.now() > this.qrDeadline) {
      this.qrId = '';
      this.qrUrl = '';
      this.errorMsg = '二维码已过期，请重新获取';
      this.notify();
      return;
    }
    try {
      const api: RemoteServerApi = new RemoteServerApi(this.qrBaseUrl);
      const poll: QrLoginPoll = await api.pollQrLogin(qrId);
      if (poll.status === 'expired') {
        this.qrId = '';
        this.qrUrl = '';
        this.errorMsg = '二维码已过期，请重新获取';
        this.notify();
        return;
      }
      if (poll.status !== 'complete') {
        this.scheduleQrPoll();
        return;
      }
      const account: string = await api.accountProfile(poll.token);
      const identity: DeviceIdentity = await this.store.loadOrCreateIdentity();
      const tokens: TokenPair = await api.registerDevice(identity, poll.token);
      const config: StoredServerConfig = new StoredServerConfig();
      config.baseUrl = this.qrBaseUrl;
      config.email = account;
      await this.store.saveConfig(config);
      await this.store.saveCredentials(tokens);
      this.config = config;
      this.identity = identity;
      this.credentials = tokens;
      this.serverUrl = config.baseUrl;
      this.email = config.email;
      this.qrId = '';
      this.qrUrl = '';
      this.phase = PHASE_DEVICES;
      this.notify();
      await this.refreshDevices();
      return;
    } catch (error) {
      this.errorMsg = errorMessage(error);
    }
    this.qrId = '';
    this.qrUrl = '';
    this.notify();
  }

  /** 更新连接阶段文案并推给界面。 */
  private setConnectStage(text: string): void {
    this.connectStage = text;
    logInfo('connect stage: ' + text);
    this.notify();
  }

  /** 探测服务端是否给本连接下发 TURN/STUN 配置，供后续 WebRTC 直连使用。 */
  private async probeIceConfig(relay: RelayTransport, gatewayOrigin: string, attempt: number): Promise<void> {
    try {
      const info: RelayConnectionInfo = relay.connectionInfo();
      const api: RemoteServerApi = await this.ensureApi();
      // 连接专属的 TURN 凭据跟控制通道走同一条线路（pro 线路的主机只认 pro 的接口）。
      const ice: string = await api.iceServersJson(info.connectionId, gatewayOrigin);
      if (!this.isCurrentConnectAttempt(attempt) || this.activeRelay !== relay) {
        return;
      }
      if (ice.length === 0) {
        logInfo('turn/credentials -> empty（服务端未配置 TURN/STUN，直连不可用）');
        return;
      }
      logInfo('turn/credentials received');
      this.iceServersJson = ice;
    } catch (error) {
      logWarn('turn/credentials failed');
    }
  }

  private async ensureApi(): Promise<RemoteServerApi> {
    const config: StoredServerConfig | undefined = this.config;
    const credentials: TokenPair | undefined = this.credentials;
    const identity: DeviceIdentity | undefined = this.identity;
    if (config === undefined || credentials === undefined || identity === undefined) {
      throw new Error('尚未登录');
    }
    if (this.hasFreshAccessToken(credentials)) {
      return new RemoteServerApi(config.baseUrl, credentials.accessToken);
    }
    const inflight: Promise<RemoteServerApi> | undefined = this.authPromise;
    if (inflight !== undefined) {
      return inflight;
    }
    const task: Promise<RemoteServerApi> = this.renewApi(config.baseUrl, credentials, identity);
    this.authPromise = task;
    try {
      return await task;
    } finally {
      this.authPromise = undefined;
    }
  }

  private hasFreshAccessToken(credentials: TokenPair): boolean {
    return credentials.accessTokenExpiresAt > Date.now() + 60000;
  }

  /**
   * Renew credentials exactly once at a time.
   * Order of recovery: refresh -> reuse whatever another caller already stored ->
   * re-register this device (the Server binds it by identity key, so an already
   * owned device gets fresh tokens without asking the user to log in again).
   */
  private async renewApi(baseUrl: string, stale: TokenPair, identity: DeviceIdentity): Promise<RemoteServerApi> {
    const refreshSpent: boolean = stale.refreshTokenExpiresAt > 0
      && stale.refreshTokenExpiresAt <= Date.now() + 600000;
    if (!refreshSpent) {
      try {
        const tokens: TokenPair = await new RemoteServerApi(baseUrl).refreshToken(identity.deviceId, stale.refreshToken);
        await this.adoptCredentials(tokens);
        return new RemoteServerApi(baseUrl, tokens.accessToken);
      } catch (error) {
        if (!isAuthError(error)) {
          throw asError(error);
        }
        // fall through: another caller may already have rotated the token
      }
    }
    const saved: TokenPair | undefined = await this.readStoredCredentials();
    if (saved !== undefined && saved.accessToken !== stale.accessToken && this.hasFreshAccessToken(saved)) {
      await this.adoptCredentials(saved);
      return new RemoteServerApi(baseUrl, saved.accessToken);
    }
    const recovered: TokenPair = await this.recoverDevice(baseUrl, identity);
    await this.adoptCredentials(recovered);
    return new RemoteServerApi(baseUrl, recovered.accessToken);
  }

  private async recoverDevice(baseUrl: string, identity: DeviceIdentity): Promise<TokenPair> {
    try {
      return await new RemoteServerApi(baseUrl).recoverDevice(identity);
    } catch (error) {
      if (isAuthError(error)) {
        throw new RemoteApiError('AUTH_REQUIRED', 'This device must sign in again.', 401);
      }
      throw asError(error);
    }
  }

  private async adoptCredentials(tokens: TokenPair): Promise<void> {
    this.credentials = tokens;
    try {
      await this.store.saveCredentials(tokens);
    } catch (error) {
      // 安全存储暂时不可用（多见于设备刚锁上）：新 token 只留在内存里，界面明确提示。
      // 这里不能抛 —— 旧 refresh token 服务器已经消费掉，抛出去只会让本次重连直接失败。
      logWarn('credentials not persisted');
      this.errorMsg = errorMessage(error);
      this.notify();
    }
  }

  private async readStoredCredentials(): Promise<TokenPair | undefined> {
    try {
      return await this.store.loadCredentials();
    } catch (error) {
      return undefined;
    }
  }

  /** Force the next ensureApi() to renew, after the Server rejected our access token. */
  private dropAccessToken(): void {
    const credentials: TokenPair | undefined = this.credentials;
    if (credentials !== undefined) {
      credentials.accessTokenExpiresAt = 0;
    }
  }

  private async listDevicesWithRetry(): Promise<RemoteHostDevice[]> {
    const api: RemoteServerApi = await this.ensureApi();
    try {
      return await api.listDevices();
    } catch (error) {
      if (!isAuthError(error)) {
        throw asError(error);
      }
      this.dropAccessToken();
      const retried: RemoteServerApi = await this.ensureApi();
      return await retried.listDevices();
    }
  }

  /**
   * 读缓存的主机信息（恢复场景用）。只有本地 pin 与缓存公钥一致才返回，
   * 否则视为缓存失效（主机可能重置过），回退到正常查询路径。
   */
  private async cachedHostFor(deviceId: string): Promise<AuthorizedPeerDevice | undefined> {
    const raw: string = this.store.loadHostInfo(deviceId);
    if (raw.length === 0) {
      return undefined;
    }
    let record: Record<string, Object>;
    try {
      record = JSON.parse(raw) as Record<string, Object>;
    } catch (error) {
      return undefined;
    }
    const key: Object | undefined = record['identityKey'];
    const identityKey: string = typeof key === 'string' ? key : '';
    if (identityKey.length === 0) {
      return undefined;
    }
    const pins: Record<string, string> = this.store.loadHostPins();
    const pinned: string | undefined = pins[deviceId];
    if (pinned !== undefined && pinned !== identityKey) {
      LinkLog.write('conn', '缓存的主机公钥与本地固定记录不一致，改走正常查询');
      return undefined;
    }
    const host: AuthorizedPeerDevice = new AuthorizedPeerDevice();
    host.deviceId = deviceId;
    host.identityKey = identityKey;
    const name: Object | undefined = record['name'];
    host.name = typeof name === 'string' ? name : '';
    const platform: Object | undefined = record['platform'];
    host.platform = typeof platform === 'string' ? platform : '';
    const clientVersion: Object | undefined = record['clientVersion'];
    host.clientVersion = typeof clientVersion === 'string' ? clientVersion : '';
    const harnessVersion: Object | undefined = record['harnessVersion'];
    host.harnessVersion = typeof harnessVersion === 'string' ? harnessVersion : '';
    host.online = true;
    host.presenceKnown = true;
    return host;
  }

  private async deviceForWithRetry(deviceId: string): Promise<AuthorizedPeerDevice> {
    const api: RemoteServerApi = await this.ensureApi();
    try {
      return await api.deviceFor(deviceId);
    } catch (error) {
      if (!isAuthError(error)) {
        throw asError(error);
      }
      this.dropAccessToken();
      const retried: RemoteServerApi = await this.ensureApi();
      return await retried.deviceFor(deviceId);
    }
  }

  /**
   * 自动选中的首个会话：历史还没回来时先显示「正在加载会话…」。
   * 原来这里不置 busy，`messages` 为空又会渲染成「发送第一条消息开始对话」的空态，
   * 中继慢的时候看着像会话是空的（其实第一帧还在路上）。
   */
  private async openInitialSession(harness: HarnessAlphaClient, sessionId: string,
    title: string): Promise<void> {
    const openGen: number = ++this.openGeneration;
    this.setBusy(true);
    this.notify();
    try {
      await this.openSessionInternal(harness, sessionId, title);
    } finally {
      if (openGen === this.openGeneration) {
        this.setBusy(false);
        this.notify();
      }
    }
  }

  private async pickInitialSession(): Promise<void> {
    // 断线重连回来的：直接回原来那个会话，别按更新时间另挑一个
    const resume: string = this.pendingResumeSessionId;
    this.pendingResumeSessionId = '';
    if (resume.length > 0) {
      for (const session of this.sessions) {
        if (session.sessionId === resume) {
          await this.openInitialSession(this.requireHarness(), resume, sessionTitle(session));
          return;
        }
      }
    }
    // 自动选中的会话必须优先挑根会话：子会话要带父会话寻址，自动打开失败会停在
    // 「请选择会话」空态，用户还得手动点一下才能进。全是子会话时才退回原行为。
    let bestRoot: HarnessRemoteSession | undefined = undefined;
    let bestAny: HarnessRemoteSession | undefined = undefined;
    for (const session of this.sessions) {
      if (session.blank) {
        continue;
      }
      if (bestAny === undefined || session.updatedAt > bestAny.updatedAt) {
        bestAny = session;
      }
      if (this.isSubagentSession(session)) {
        continue;
      }
      if (bestRoot === undefined || session.updatedAt > bestRoot.updatedAt) {
        bestRoot = session;
      }
    }
    const best: HarnessRemoteSession | undefined = bestRoot !== undefined ? bestRoot : bestAny;
    if (best === undefined) {
      await this.createNewSession();
      return;
    }
    try {
      await this.openInitialSession(this.requireHarness(), best.sessionId, sessionTitle(best));
    } catch (error) {
      if (this.isSupersededOpen(error)) {
        // 自动挑的会话被用户的点击（或另一次自动打开）顶掉：不是失败
        logWarn('initial session open superseded');
        return;
      }
      logError('open initial session failed');
      this.currentSessionId = '';
      this.currentSessionTitle = '请选择会话';
      this.messages = [];
      this.generating = false;
      this.setBusy(false);
      this.errorMsg = '打开会话失败：' + errorMessage(error);
      this.notify();
    }
  }

  /**
   * 重连后立刻回到原会话，不等会话列表。
   * 失败时按「传输类 / 业务类」决定按钮文案，跟 openSession 一致，不再静默。
   */
  private async resumeSessionEarly(harness: HarnessAlphaClient, sessionId: string,
    title: string): Promise<void> {
    try {
      await this.openSessionInternal(harness, sessionId, title);
      this.rememberRecentSession(sessionId);
      this.hydrateHistoryImages().catch(() => undefined);
      logInfo('resumed early -> ' + sessionId);
    } catch (error) {
      if (this.isSupersededOpen(error)) {
        logWarn('early resume superseded');
        return;
      }
      logWarn('early resume failed');
      this.errorMsg = this.sessionStreamHint(error);
      this.setRetry(isTransportFailure(error) ? '重连并重新打开' : '重新打开会话', () => {
        if (isTransportFailure(error)) {
          this.reconnectAndReopen(sessionId);
        } else {
          this.reopenCurrentSession(sessionId);
        }
      });
      this.notify();
    }
  }

  /**
   * Load the session list right after entering the chat phase. A slow or stuck
   * Host must not fail the whole connection: on failure the chat stays usable
   * and the user can retry from the empty-state entry point.
   */
  private async loadSessionsAfterConnect(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || this.phase !== PHASE_CHAT) {
      return;
    }
    // 先把上次的列表画出来：主机的 session/list 实测 3~9 秒，
    // 让用户立刻看到侧栏有东西，比空着等强得多（拉到新列表会覆盖它）。
    if (this.sessions.length === 0) {
      const snapshot: HarnessRemoteSession[] = this.loadSessionSnapshot(this.lastDeviceId);
      if (snapshot.length > 0) {
        this.sessions = sortSessions(snapshot);
        LinkLog.write('conn', '先用本地快照铺开 ' + snapshot.length + ' 个会话（随后静默刷新）');
      }
    }
    // 工作区也先用上次成功的快照（按主机校验）铺开，避免首屏只有「默认」分组；
    // 随后的 workspaceList 会用最新结果覆盖它。
    if (this.workspaces.length === 0) {
      const cachedWorkspaces: HarnessWorkspace[] | undefined = this.loadWorkspaceSnapshot(this.lastDeviceId);
      if (cachedWorkspaces !== undefined) {
        this.workspaces = cachedWorkspaces;
      }
    }
    this.setBusy(true);
    this.sessionsLoadFailed = false;
    this.notify();
    // 重连回来的场景已经知道要回哪个会话：不要先干等会话列表
    // （中继下实测 session/list 要 9 秒，而 session/follow 打开只要 0.3 秒）。
    // 两件事并行跑：内容先出来，侧栏列表随后补上。
    const resume: string = this.pendingResumeSessionId;
    this.pendingResumeSessionId = '';
    let earlyResume: Promise<void> | undefined = undefined;
    if (resume.length > 0) {
      const resumeTitle: string = this.currentSessionTitle.length > 0
        ? this.currentSessionTitle : '正在恢复会话';
      earlyResume = this.resumeSessionEarly(harness, resume, resumeTitle);
    }
    try {
      const sessions: HarnessRemoteSession[] = await this.sessionListWithRetry(harness);
      if (this.harness !== harness || this.phase !== PHASE_CHAT) {
        return;
      }
      this.sessions = sortSessions(sessions);
      this.rememberSessions(this.sessions);
      this.persistSessionSnapshot(this.sessions);
      this.lastListError = undefined;
      this.setBusy(false);
      this.sessionsLoadFailed = false;
      this.reconcileQueuedWithInbox();
      this.notify();
      if (earlyResume !== undefined) {
        // 已经在原会话里了，不再按更新时间另挑一个（那会把用户切到别的会话）
        await earlyResume;
        return;
      }
      await this.pickInitialSession();
    } catch (error) {
      this.lastListError = error;
      logError('session list failed after connect');
      if (this.harness !== harness || this.phase !== PHASE_CHAT) {
        return;
      }
      // 同一台主机的上一次结果还留着：显示它并标成「待刷新」，
      // 别把侧栏清空——抖动几秒就恢复的情况下，清空比不动更吓人。
      const memorySnapshot: boolean = this.sessionsSnapshot.length > 0
        && this.sessionsSnapshotHost === this.lastDeviceId;
      const diskSnapshot: HarnessRemoteSession[] = memorySnapshot ? []
        : this.loadSessionSnapshot(this.lastDeviceId);
      const keepSnapshot: boolean = memorySnapshot || diskSnapshot.length > 0;
      this.sessions = memorySnapshot ? this.sessionsSnapshot : diskSnapshot;
      this.sessionsLoadFailed = true;
      this.currentSessionId = '';
      this.currentSessionTitle = keepSnapshot ? '会话列表待刷新' : '会话列表加载失败';
      this.messages = [];
      this.generating = false;
      this.setBusy(false);
      if (isTransportFailure(error)) {
        // 加密通道还没就绪/已经断了：先体检链路，3 秒后自动重拉一次（用户不用手点）
        this.nudgeLink();
        NetTrace.listAutoRetry();
        this.errorMsg = '会话列表没拉到：与主机的加密通道还没就绪或已断开，正在自动重试…'
          + '（本机累计自动重拉 ' + NetTrace.stats().listAutoRetries + ' 次）';
        this.setRetry('重连并重试', () => {
          this.reconnectAndReopen('');
        });
        this.pushLinkEvent('会话列表没拉到 · 3 秒后自动重拉（第 '
          + NetTrace.stats().listAutoRetries + ' 次）');
        if (!this.sessionListAutoRetried) {
          this.sessionListAutoRetried = true;
          setTimeout(() => {
            this.sessionListAutoRetried = false;
            const harnessNow: HarnessAlphaClient | undefined = this.harness;
            if (harnessNow !== undefined && this.phase === PHASE_CHAT) {
              this.retrySessionLoad(true).catch(() => undefined);
            }
          }, 3000);
        }
      } else {
        this.errorMsg = '会话列表加载失败：' + errorMessage(error);
      }
      this.notify();
    }
  }

  /**
   * Retry a failed session-list load; keeps the live connection.
   * `auto` = 由「3 秒后自动重拉」发起，成功时要记一条「已自动恢复」事件。
   */
  async retrySessionLoad(auto: boolean = false): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || this.phase !== PHASE_CHAT || this.busy) {
      return;
    }
    this.setBusy(true);
    this.sessionsLoadFailed = false;
    this.errorMsg = '';
    this.notify();
    try {
      const sessions: HarnessRemoteSession[] = await this.sessionListWithRetry(harness);
      if (this.harness !== harness || this.phase !== PHASE_CHAT) {
        return;
      }
      this.sessions = sortSessions(sessions);
      this.rememberSessions(this.sessions);
      this.persistSessionSnapshot(this.sessions);
      this.setBusy(false);
      this.reconcileQueuedWithInbox();
      if (auto) {
        // 抖一下自己好了：明确告诉用户「抖过、已恢复」，方便判断链路质量
        NetTrace.listAutoRecovered();
        this.pushLinkEvent('会话列表已自动恢复（累计 ' + NetTrace.stats().listAutoRecovered + ' 次）');
      }
      this.notify();
      await this.pickInitialSession();
    } catch (error) {
      if (this.harness !== harness || this.phase !== PHASE_CHAT) {
        return;
      }
      this.sessionsLoadFailed = true;
      this.setBusy(false);
      this.errorMsg = '会话列表加载失败：' + errorMessage(error);
      this.notify();
    }
  }

  private requestSessionList(harness: HarnessAlphaClient, budget: number): Promise<HarnessRemoteSession[]> {
    const inFlight: Promise<HarnessRemoteSession[]> | undefined = this.sessionListInFlight;
    if (inFlight !== undefined) {
      return inFlight;
    }
    const run: Promise<HarnessRemoteSession[]> = harness.sessionList(budget);
    this.sessionListInFlight = run;
    const clear = (): void => {
      if (this.sessionListInFlight === run) {
        this.sessionListInFlight = undefined;
      }
    };
    run.then(clear, clear);
    return run;
  }

  private async sessionListWithRetry(harness: HarnessAlphaClient): Promise<HarnessRemoteSession[]> {
    // 预算：局域网 20 秒；中继只有十几 KB/s，给 45 秒并且不再自动重试
    // （原来超时后重试一次，中继下最坏要等 12+12 秒才把错误摆到用户面前）。
    const budget: number = this.slowLink
      ? AppRuntime.SLOW_SESSION_LIST_BUDGET_MS : AppRuntime.SESSION_LIST_BUDGET_MS;
    try {
      return await this.requestSessionList(harness, budget);
    } catch (error) {
      const wrapped: Error = asError(error);
      if (!(wrapped instanceof RemoteGatewayError) || wrapped.code !== 'RPC_TIMEOUT') {
        throw wrapped;
      }
      if (this.slowLink) {
        // 中继下再等一轮 45 秒没有意义：把错误交回界面，同时用户手里还有本地快照。
        throw wrapped;
      }
      logWarn('session/list timed out, retrying once');
      await delay(1500);
      return await this.requestSessionList(harness, budget);
    }
  }

  private requireHarness(): HarnessAlphaClient {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined) {
      throw new Error('尚未连接主机');
    }
    return harness;
  }

  /** 新建会话必须带一个真实工作区：当前会话 → 最近会话 → 上次记住的。 */
  private resolveNewSessionCwd(): string {
    const current: string = this.currentSessionId;
    if (current.length > 0) {
      for (const session of this.sessions) {
        if (session.sessionId === current && session.cwd.length > 0) {
          this.lastSessionCwd = session.cwd;
          return session.cwd;
        }
      }
    }
    for (const session of this.sessions) {
      if (session.cwd.length > 0) {
        this.lastSessionCwd = session.cwd;
        return session.cwd;
      }
    }
    return this.lastSessionCwd;
  }

  /** 记住一个会话的最新历史，按最近使用淘汰最旧的几份。 */
  private rememberHistory(sessionId: string, items: ChatItem[]): void {
    if (sessionId.length === 0) {
      return;
    }
    this.historyCache.set(sessionId, items.slice());
    const at: number = this.historyOrder.indexOf(sessionId);
    if (at >= 0) {
      this.historyOrder.splice(at, 1);
    }
    this.historyOrder.push(sessionId);
    while (this.historyOrder.length > HISTORY_CACHE_LIMIT) {
      const evicted: string | undefined = this.historyOrder.shift();
      if (evicted !== undefined) {
        this.historyCache.delete(evicted);
      }
    }
  }

  private async openSessionInternal(harness: HarnessAlphaClient, sessionId: string,
    title: string): Promise<void> {
    // pickInitialSession / resumeSessionEarly 等自动路径也会走到这里，必须补上父会话登记。
    this.rememberSessionParentFor(harness, sessionId);
    this.currentSessionId = sessionId;
    // 换会话立刻把附件缓存切到新会话（旧会话的图片字节不能挂到新会话的气泡上）。
    this.sessionAttachments();
    this.currentSessionTitle = title;
    // 换会话先清掉上一个会话的团队协作状态，等新会话的投影回来再填。
    this.resetAgentTeamState();
    // 换会话先清翻页游标：列表刚重建时可能触发 onReachStart，拿着上一个会话的 seq 去翻页
    // 会被主机拒（session/page ... is past cursor）——那是最典型的串会话。
    this.historyHasMore = false;
    this.oldestHistorySeq = -1;
    // 记住这个会话的工作区，下一次新建会话直接复用
    for (const session of this.sessions) {
      if (session.sessionId === sessionId && session.cwd.length > 0) {
        this.lastSessionCwd = session.cwd;
        break;
      }
    }
    // 切回看过的会话先用缓存立刻出内容，再向主机同步（原来每次先清空再等中继回放）
    const cached: ChatItem[] | undefined = this.historyCache.get(sessionId);
    this.generating = false;
    this.messages = cached !== undefined ? cached.slice() : [];
    this.notify();
    const page: HistoryPage = await harness.sessionHistory(sessionId, -1, this.initialHistoryCount());
    if (this.currentSessionId !== sessionId) {
      return;
    }
    this.messages = foldHistory(page.entries);
    // 必须在历史落到 this.messages 之后再补发：补发是同步回调，早了会被这行覆盖掉。
    this.replayPendingInteractions(harness, sessionId);
    // 断线期间排队的消息，回到这条会话就补发（不 await：别让历史渲染等消息发送）
    this.drainQueuedSends(sessionId).catch(() => undefined);
    this.historyHasMore = page.hasMore;
    this.oldestHistorySeq = oldestSeqOf(page.entries);
    this.rememberHistory(sessionId, this.messages);
    // 历史里的图片只有 attachmentId，这里排程补水（自动打开的会话也走这条）
    this.scheduleImageHydration();
    let turnOpen: boolean = false;
    let sawTurnMarker: boolean = false;
    for (const entry of page.entries) {
      if (entry.event.type === 'turn/start') {
        turnOpen = true;
        sawTurnMarker = true;
      } else if (entry.event.type === 'turn/end') {
        turnOpen = false;
        sawTurnMarker = true;
      }
    }
    // 历史里已有明确的 turn 边界时，以历史为准：会话列表的 running 可能是旧的
    // （Codex/ACP 回合完成后手机端拿不到 thread/status/changed，会一直显示「运行中」，
    // 直到电脑端再发一条新 turn 才自愈 —— 上游 #655 / #1132）。只有这一页完全没有
    // turn 事件（例如刚翻到纯消息页）才回退用 session.running。
    let running: boolean = turnOpen;
    if (!running && !sawTurnMarker) {
      for (const session of this.sessions) {
        if (session.sessionId === sessionId && session.running) {
          running = true;
          break;
        }
      }
    }
    this.generating = running;
    this.notify();
    this.refreshProjections().catch(() => undefined);
  }

  private teardownConnection(cancelAttempt: boolean = true, ownerAttempt?: number): void {
    if (ownerAttempt !== undefined && !this.isCurrentConnectAttempt(ownerAttempt)) {
      return;
    }
    // 先清当前代的看门狗，再使旧异步尝试失效；其 finally 不能清理后来者的 deadline。
    this.clearConnectDeadline();
    if (cancelAttempt) {
      this.connectCancelled = true;
      this.connectAttempts.invalidate();
      this.activeConnectAttempt = 0;
    }
    // 连接没了就别再占着长时任务（通知栏那条也会跟着消失）
    KeepAlive.stop().catch(() => undefined);
    const unsubscribe: (() => void) | undefined = this.unsubscribeClose;
    this.unsubscribeClose = undefined;
    if (unsubscribe !== undefined) {
      unsubscribe();
    }
    const core: RemoteClientCore | undefined = this.core;
    this.core = undefined;
    const pending: RelayTransport | undefined = this.pendingRelay;
    this.pendingRelay = undefined;
    this.activeRelay = undefined;
    if (pending !== undefined) {
      pending.close();
    }
    // 升级腿/升级协商先收掉：关掉隐藏 Web 里的 peer，别把一次连接的 DataChannel 留到下一次。
    const upgrader: TransportUpgrader | undefined = this.upgrader;
    this.upgrader = undefined;
    this.upgradeIceRetryPending = false;
    if (upgrader !== undefined) {
      upgrader.close().catch(() => {
        return;
      });
    }
    this.sessionListInFlight = undefined;
    const harness: HarnessAlphaClient | undefined = this.harness;
    this.harness = undefined;
    this.connectedHostName = '';
    this.connectedDeviceId = '';
    this.hostCapabilities = [];
    this.keepAliveDeviceId = '';
    this.transportLabel = '';
    this.currentSessionId = '';
    this.currentSessionTitle = '';
    this.sessions = [];
    // 工作区分组属于当前这台主机；断线/切主机后必须一起清掉，否则新主机会沿用旧列表，
    // 并且跳过下面的本地工作区快照预热。
    this.workspaces = [];
    // 图片缓存同样只属于一条会话；断开后清空，重连时重新按需读取。
    this.attachmentScope = '';
    this.attachmentCache = new Map<string, string>();
    this.messages = [];
    this.generating = false;
    // 连接没了，失败消息保留的原始请求也一起失效，别把上一台主机的失败重试到这里。
    this.promptAttempts.clear();
    this.resetAgentTeamState();
    if (harness !== undefined) {
      const closing: Promise<void> = harness.close(false);
      closing.catch((error: Error) => {
        return;
      });
    }
    if (core !== undefined) {
      core.close();
    }
  }

  /**
   * 链路确实断了：断线次数与时刻在这里记账，**与当前停在哪个页面无关**。
   *
   * 以前这段记在 handleDisconnect() 里，而它开头 `phase !== PHASE_CHAT` 就直接
   * return——用户在设备列表页断线时一次都记不到（实测断了 100 秒，[stat] 仍显示
   * 「断线 0 次」，恢复耗时也没有）。现在记账只在「断」这个事实上发生，
   * handleDisconnect 只负责「要不要在会话页里自动回连」。
   */
  private noteLinkDown(reason: string): void {
    if (this.linkDownNoted) {
      return;
    }
    this.linkDownNoted = true;
    this.disconnectCount += 1;
    this.lastDisconnectAt = Date.now();
    const reasonKey: string = reason.length > 0 ? reason : 'unknown';
    this.disconnectReasons.set(reasonKey, (this.disconnectReasons.get(reasonKey) ?? 0) + 1);
    LinkLog.write('disc', '登记断线 #' + this.disconnectCount + ' · phase=' + this.phase
      + ' · 原因=' + reasonKey);
  }

  private handleDisconnect(): void {
    // 关闭判词必须在 teardown 之前取：teardown 会把 activeRelay 清掉。
    const verdict: CloseVerdict | undefined = this.activeRelay !== undefined
      ? this.activeRelay.closeVerdict : undefined;
    this.noteLinkDown(verdict !== undefined && verdict.reason.length > 0
      ? verdict.reason : ('code-' + (verdict !== undefined ? verdict.code : -1)));
    if (this.phase !== PHASE_CHAT) {
      LinkLog.write('disc', '链路断开但当前不在会话页（phase=' + this.phase + '），不回连');
      return;
    }
    const uptimeMs: number = this.connectedAt > 0 ? this.lastDisconnectAt - this.connectedAt : -1;
    const relayNow: RelayTransport | undefined = this.activeRelay;
    const silenceNow: number = relayNow !== undefined ? relayNow.linkSilenceMs() : -1;
    LinkLog.write('disc', '链路断开 #' + this.disconnectCount
      + ' code=' + (verdict !== undefined ? verdict.code : -1)
      + (uptimeMs >= 0 ? ' · 本次在线 ' + (Math.round(uptimeMs / 100) / 10) + 's' : '')
      + (silenceNow >= 0 ? ' · 断开前静默 ' + silenceNow + 'ms' : '')
      + ' transport=' + (this.transportLabel.length > 0 ? this.transportLabel : '—')
      + ' attempt=' + this.reconnectAttempt);
    this.teardownConnection();
    // teardown 会把 connectCancelled 置 true（作用是让在途尝试失效）。但这里紧接着就要重连，
    // 不清掉的话 scheduleReconnect 的守卫会直接 return —— 界面永远停在「正在重连（第 1 次）」。
    this.connectCancelled = false;
    const target: string = this.lastDeviceId;
    if (verdict !== undefined && verdict.reason === 'link-silent') {
      NetTrace.linkDeath();
    }
    if (verdict !== undefined && verdict.stopAutoReconnect) {
      // 4003 连接被顶掉 / 4001 授权失败 / 未知关闭码：自动重连只会让用户以为在恢复。
      this.clearReconnectTimer();
      this.reconnectAttempt = 0;
      this.phase = PHASE_DEVICES;
      this.reconnectStatus = '';
      this.errorMsg = verdict.message;
      logWarn('disconnect without auto-reconnect');
      this.pushLinkEvent('断线（不重连）：' + verdict.message);
      this.notify();
      return;
    }
    if (target.length === 0) {
      // 没有目标主机就无从重连：交回用户
      this.reconnecting = false;
      this.reconnectExhausted = false;
      this.pendingResumeSessionId = '';
      this.phase = PHASE_DEVICES;
      this.reconnectStatus = '';
      this.errorMsg = '与主机的连接已断开，点「连接」可以重试。';
      this.pushLinkEvent('断线：没有可重连的目标主机');
      this.notify();
      return;
    }
    // 退避**永不耗尽**：前 6 档 1→30 秒快速重试，之后 60/120/240/300 秒长退避一直试下去。
    // 只有授权类错误（verdict.stopAutoReconnect，上面已 return）才停。
    // 「服务器要求重新选路」不是链路出问题：缓存已在 onClose 里清掉，下一枪就是新线路，
    // 所以不消耗退避档位，退回 1 秒快速重连。
    if (verdict !== undefined && verdict.rediscoverGateway && this.reconnectAttempt > 0) {
      this.reconnectAttempt = 0;
    }
    const index: number = Math.min(this.reconnectAttempt, AppRuntime.RECONNECT_DELAYS_MS.length - 1);
    const delay: number = AppRuntime.RECONNECT_DELAYS_MS[index];
    this.reconnectAttempt += 1;
    this.longRetryMode = this.reconnectAttempt > AppRuntime.FAST_RECONNECT_ATTEMPTS;
    this.errorMsg = '';
    // 短抖动不把用户踢回设备列表：留在会话页，消息和滚动位置都还在，
    // 连上后直接回到这个会话（pendingResumeSessionId）。
    this.reconnecting = true;
    this.reconnectExhausted = false;
    if (this.currentSessionId.length > 0) {
      this.pendingResumeSessionId = this.currentSessionId;
    }
    const cause: string = verdict !== undefined && verdict.message.length > 0
      ? verdict.message : '与主机的连接已断开';
    this.reconnectStatus = this.describeRetry(cause, delay);
    NetTrace.autoReconnect();
    this.pushLinkEvent('断线：' + cause + ' → ' + Math.round(delay / 1000) + 's 后第 '
      + this.reconnectAttempt + ' 次重连（累计 ' + NetTrace.stats().autoReconnects + ' 次）');
    this.notify();
    this.scheduleReconnect(target, delay);
  }

  /** 重连状态文案：快速档与长退避档分开说，长退避要明确写出「还在试」。 */
  private describeRetry(cause: string, delayMs: number): string {
    const seconds: number = Math.round(delayMs / 1000);
    if (this.reconnectAttempt <= AppRuntime.FAST_RECONNECT_ATTEMPTS) {
      return cause + '，' + seconds + ' 秒后自动重连（第 ' + this.reconnectAttempt + ' 次）';
    }
    return cause + '，' + seconds + ' 秒后再试（第 ' + this.reconnectAttempt
      + ' 次 · 长退避，最长 5 分钟一次）';
  }

  private scheduleReconnect(deviceId: string, delay: number): void {
    this.clearReconnectTimer();
    // 长退避封顶 5 分钟：数组里已经封顶，这里再兜一层，防以后加档位忘了
    const capped: number = Math.min(delay, AppRuntime.LONG_RETRY_CAP_MS);
    this.nextRetryAt = Date.now() + capped;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = -1;
      this.nextRetryAt = 0;
      const allowed: boolean = this.phase === PHASE_DEVICES
        || (this.phase === PHASE_CHAT && this.reconnecting);
      if (!allowed || this.connectCancelled) {
        return;
      }
      this.connectDevice(deviceId).catch((error: Error) => {
        logWarn('reconnect attempt failed');
      });
    }, capped);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== -1) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
    this.nextRetryAt = 0;
  }

  /** 下次重试倒计时文案（诊断面板用）：'未安排' / '23 秒后（19:42:10）'。 */
  private nextRetryText(): string {
    if (this.reconnectTimer === -1 || this.nextRetryAt <= 0) {
      return '未安排';
    }
    const remain: number = Math.max(0, this.nextRetryAt - Date.now());
    const clock: Date = new Date(this.nextRetryAt);
    const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
    const at: string = pad(clock.getHours()) + ':' + pad(clock.getMinutes()) + ':'
      + pad(clock.getSeconds());
    return Math.ceil(remain / 1000) + ' 秒后（' + at + '）';
  }

  /**
   * 系统网络事件：这里只反映状态 + 该立刻重试时立刻重试，
   * 什么时候判死仍归 RelayTransport 的静默看门狗（两个地方别都下结论）。
   */
  private startNetworkMonitor(): void {
    if (this.netMonitor !== undefined) {
      return;
    }
    const monitor: NetworkMonitor = new NetworkMonitor();
    monitor.onLost = () => {
      this.networkOnline = false;
      this.awaitingNetwork = true;
      NetTrace.netFlap();
      this.pushLinkEvent('网络断开');
      this.networkType = '无网络';
      logWarn('runtime: 网络已断开');
      LinkLog.write('net', '网络断开（phase=' + this.phase + ' transport='
        + (this.transportLabel.length > 0 ? this.transportLabel : '—') + '）');
      if (this.phase === PHASE_CHAT && this.reconnectStatus.length === 0) {
        // 先给提示，不立刻拆连接（用户切一下 Wi-Fi 就回来的情况别吓人）；
        // 但 WebSocket 在半开状态下往往不报 close，所以 8 秒还没回来就主动判死。
        this.reconnectStatus = '网络已断开，恢复后自动重连';
      }
      this.scheduleNetLossCheck();
      this.notify();
    };
    monitor.onAvailable = () => {
      const wasOffline: boolean = !this.networkOnline;
      this.networkOnline = true;
      this.awaitingNetwork = false;
      this.clearNetLossCheck();
      // 网络条件变了：退避从头算，否则「6 次用尽」之后永远轮不到自动重连
      this.reconnectAttempt = 0;
      this.reconnectExhausted = false;
      this.pushLinkEvent('网络已恢复');
      this.networkType = networkTypeLabel(monitor.type);
      logInfo('runtime: 网络已恢复 type=' + this.networkType);
      const typeText: string = networkTypeLabel(monitor.type);
      LinkLog.write('net', '网络恢复 type=' + (typeText.length > 0 ? typeText
        : (monitor.type.length > 0 ? monitor.type : '未知'))
        + ' phase=' + this.phase + ' reconnecting=' + this.reconnecting
        + ' wasOffline=' + wasOffline);
      if (this.reconnectStatus.indexOf('网络已断开') >= 0) {
        this.reconnectStatus = '';
      }
      this.notify();
      this.recoverAfterNetwork();
    };
    monitor.onTypeChange = (type: string) => {
      const previous: string = this.networkType;
      const nextLabel: string = networkTypeLabel(type);
      this.networkOnline = type !== 'none';
      this.networkType = nextLabel;
      logInfo('runtime: 网络类型 ' + (this.networkType.length > 0 ? this.networkType : type));
      LinkLog.write('net', '承载变化 ' + (previous.length > 0 ? previous : '—') + ' → '
        + (nextLabel.length > 0 ? nextLabel : type));
      // Wi-Fi ↔ 移动数据这类**真实承载**切换：旧 socket 的源地址已经不存在，连接基本必死，
      // 直接判死比等看门狗快得多（看门狗要 90 秒才认定）。
      // 注意别把「无网络 → Wi-Fi」这种「重新出现」当成切换：那不是换承载，是刚恢复。
      if (isRealBearer(previous) && isRealBearer(nextLabel) && previous !== nextLabel) {
        // 换承载后网络路径变了：之前「升级失败」的冷却记录作废，下次连接重新试直连。
        this.upgradeFailedAt.clear();
        if (this.phase === PHASE_CHAT) {
          this.markLinkSuspect('网络从 ' + previous + ' 切到 ' + nextLabel);
        } else if (this.phase === PHASE_CONNECTING) {
          // 在途建连用的还是旧承载的地址：不取消的话它的失败结果会盖掉新尝试
          this.abortInFlightConnect('承载从 ' + previous + ' 切到 ' + nextLabel);
        }
      }
      // 还没连上时换到了一条真实承载（典型：Wi-Fi 刚关联上、移动数据让位）：
      // NetworkMonitor 已经「online」，不会再发 onAvailable，这里必须自己补一次重试，
      // 否则刚才那次在旧承载上的失败之后没人再试。
      if (isRealBearer(nextLabel) && this.phase !== PHASE_CHAT
        && (this.reconnecting || this.reconnectExhausted || this.autoRecovering
          || this.reconnectTimer !== -1)) {
        this.retryNow('bearer-switch:' + nextLabel);
      }
      this.notify();
    };
    this.netMonitor = monitor;
    monitor.start();
  }

  /**
   * 应用层心跳探测（稳定性核心）：空闲 20 秒就主动要一个回包。
   *
   * 为什么必须有：服务端心跳 25 秒一跳，但链路半开时**收不到就是收不到**，
   * 我们只能靠"多久没消息"来推断。不做探测的话只能等看门狗（45/90 秒），
   * 用户早就以为卡死了。探测有回应 = 链路活着；探测超时 = 立刻判死走已验证的重连。
   * 代价是每 20 秒一个极小的 RPC，换来的是「断了 20 秒内必被发现」。
   */
  private startLinkProbe(): void {
    if (this.probeTimer !== -1) {
      return;
    }
    this.probeTimer = setInterval(() => {
      this.onProbeTick();
    }, AppRuntime.PROBE_TICK_MS);
  }

  private stopLinkProbe(): void {
    if (this.probeTimer !== -1) {
      clearInterval(this.probeTimer);
      this.probeTimer = -1;
    }
  }

  /** 探测拿到「主机不认识这个 RPC」也算活着：有回包就说明链路是通的。 */
  private probeSaysLinkAlive(text: string): boolean {
    const lower: string = text.toLowerCase();
    return lower.indexOf('method') >= 0 || lower.indexOf('unknown') >= 0
      || text.indexOf('不支持') >= 0 || lower.indexOf('not allowed') >= 0;
  }

  private onProbeTick(): void {
    // 会话页和设备列表页都要探：从会话页退回列表时连接是**保持**的，
    // 那边没有下行流量，一旦半开就是「看着连着、其实点不动」。
    const onChat: boolean = this.phase === PHASE_CHAT;
    const onDevices: boolean = this.phase === PHASE_DEVICES;
    if ((!onChat && !onDevices) || this.appBackground) {
      return;
    }
    const relay: RelayTransport | undefined = this.activeRelay;
    const core: RemoteClientCore | undefined = this.core;
    if (relay === undefined || core === undefined || this.probeInFlight) {
      return;
    }
    const idleMs: number = onChat ? AppRuntime.PROBE_IDLE_MS : AppRuntime.DEVICE_PROBE_IDLE_MS;
    const silence: number = relay.linkSilenceMs();
    if (silence >= 0 && silence < idleMs) {
      return;
    }
    this.probeInFlight = true;
    const startedAt: number = Date.now();
    // 用一个只读、便宜的传输层 RPC 当探针；老主机不认识也没关系——
    // 「主机回了错误」同样证明链路活着。
    core.rpc('harness.transport.describe', {}, this.slowLink ? 18000 : 6000, 'probe').then(() => {
      this.probeInFlight = false;
      LinkLog.write('probe', (onChat ? '会话页' : '设备页') + '空闲 ' + silence
        + 'ms，探测成功（' + (Date.now() - startedAt) + 'ms）');
    }).catch((error: Object) => {
      this.probeInFlight = false;
      const text: string = errorMessage(error);
      if (this.probeSaysLinkAlive(text)) {
        LinkLog.write('probe', '探测得到主机回包，链路正常');
        return;
      }
      LinkLog.write('probe', '探测失败，判死链路（phase=' + this.phase + '）：' + text);
      NetTrace.linkDeath();
      this.rebuildAfterProbeDeath('心跳探测无响应（静默 ' + Math.round(silence / 1000) + ' 秒）');
    });
  }

  /**
   * 探针判定链路死了之后的重建动作。
   * 会话页有 relay 就走正常判死路径（会保住待恢复的会话）；没有 relay（设备页/半开）就直接重建。
   */
  private rebuildAfterProbeDeath(reason: string): void {
    const relay: RelayTransport | undefined = this.activeRelay;
    if (this.phase === PHASE_CHAT && relay !== undefined) {
      this.markLinkSuspect(reason);
      return;
    }
    this.forceReconnectNow(reason);
  }

  /**
   * 不等退避，直接推倒重连（探针确认链路已死时用）。
   * 与 retryNow 的区别：这里不看「用户是不是停在主机列表」——那条连接已经是假的，
   * 继续留着一个死 core 只会让人以为还连着。
   */
  private forceReconnectNow(reason: string): void {
    const target: string = this.lastDeviceId;
    const wasChat: boolean = this.phase === PHASE_CHAT;
    if (wasChat && this.currentSessionId.length > 0) {
      this.pendingResumeSessionId = this.currentSessionId;
    }
    this.noteLinkDown(reason);
    LinkLog.write('retry', '强制重建（' + reason + '）phase=' + this.phase
      + ' target=' + (target.length > 0 ? target : '—'));
    this.pushLinkEvent('链路已死，重建连接：' + reason);
    this.teardownConnection();
    if (target.length === 0) {
      this.phase = PHASE_DEVICES;
      this.reconnecting = false;
      this.reconnectStatus = '';
      this.errorMsg = '连接已失效，请重新选择主机连接。';
      this.notify();
      return;
    }
    if (wasChat) {
      this.phase = PHASE_CHAT;
      this.reconnecting = true;
    }
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.autoRecovering = true;
    this.reconnecting = true;
    this.errorMsg = '';
    this.reconnectStatus = '链路已失效，正在重建连接…';
    this.notify();
    this.connectDevice(target).catch((error: Error) => {
      LinkLog.write('retry', '强制重建失败');
    });
  }

  /**
   * 掉网 8 秒还没回来：不再指望 WebSocket 自己报 close（半开时它不会报），
   * 主动把链路判死，让状态机进入「重连中」。这样网络一回来就能立刻连上。
   */
  private scheduleNetLossCheck(): void {
    this.clearNetLossCheck();
    this.netLossTimer = setTimeout(() => {
      this.netLossTimer = -1;
      if (this.networkOnline) {
        return;
      }
      LinkLog.write('net', '掉网 8 秒仍未恢复，主动判死链路（不等 WebSocket close）');
      this.markLinkSuspect('网络已断开 8 秒');
    }, 8000);
  }

  private clearNetLossCheck(): void {
    if (this.netLossTimer !== -1) {
      clearTimeout(this.netLossTimer);
      this.netLossTimer = -1;
    }
  }

  /**
   * 链路可疑（切网、长时间静默、复用时体检不过）：能判死就判死，
   * 走统一的断线 + 自动重连；没连接就只把状态提示出来。
   */
  private markLinkSuspect(reason: string): void {
    const relay: RelayTransport | undefined = this.activeRelay;
    if (relay === undefined || this.phase !== PHASE_CHAT) {
      return;
    }
    if (this.reconnecting) {
      return;
    }
    LinkLog.write('link', '判死链路：' + reason);
    // 判死也是「断了」：这里先记账，免得 onClose 不来时统计漏一次
    this.noteLinkDown(reason);
    this.pushLinkEvent('链路判定不可用：' + reason);
    relay.failStale(reason);
  }

  /** 网络恢复之后：能立刻连就连，会话页则先确认旧链路真死了再换。 */
  private recoverAfterNetwork(): void {
    if (this.phase === PHASE_CHAT && !this.reconnecting) {
      const relay: RelayTransport | undefined = this.activeRelay;
      const silence: number = relay !== undefined ? relay.linkSilenceMs() : -1;
      LinkLog.write('net', '网络恢复，链路静默 ' + silence + 'ms（阈值 '
        + AppRuntime.LINK_STALE_MS + 'ms）');
      if (relay !== undefined && silence < AppRuntime.LINK_STALE_MS) {
        // 看起来很新鲜：先体检，不折腾用户
        relay.recheckLink();
        return;
      }
      if (relay !== undefined) {
        this.markLinkSuspect('网络恢复但链路已静默 ' + Math.round(silence / 1000) + ' 秒');
        return;
      }
    }
    this.probeThenRetry('net-available');
  }

  /**
   * 网络刚恢复时：先做一次 3 秒的可达性探测，通了再建连。
   * 实测断网恢复瞬间连撞 6 次高成本建连（都撞在还没就绪的主机上），
   * 轻量探一次 /health 便宜得多，不通过就等下一档退避，不硬撞。
   */
  private probeThenRetry(reason: string): void {
    if (this.netProbeInFlight) {
      return;
    }
    this.netProbeInFlight = true;
    const startedAt: number = Date.now();
    this.ensureApi().then((api: RemoteServerApi) => {
      return api.probeReachable(3000);
    }).then(() => {
      this.netProbeInFlight = false;
      LinkLog.write('retry', '可达性探测通过（' + (Date.now() - startedAt) + 'ms，' + reason + '）→ 立即建连');
      this.retryNow(reason);
    }).catch((error: Object) => {
      this.netProbeInFlight = false;
      LinkLog.write('retry', '可达性探测失败（' + reason + '）→ 等下一档退避：' + errorMessage(error));
    });
  }

  /** 回前台：补一次网络状态查询，并**无条件**对已有连接做一次探针体检。 */
  onAppForeground(): void {
    this.appBackground = false;
    // 人已经回来了，通知栏那些提醒就没用了；卡片本身还在会话里。
    this.cancelAttentionNotices();
    LinkLog.write('life', '回前台（phase=' + this.phase + ' reconnecting=' + this.reconnecting
      + ' transport=' + (this.transportLabel.length > 0 ? this.transportLabel : '—') + '）');
    const monitor: NetworkMonitor | undefined = this.netMonitor;
    if (monitor !== undefined) {
      monitor.refreshDefaultNet();
    }
    this.probeLinkOnForeground();
    // 断在设备列表（主机重启/临时离线）时，回前台自动再试一次：
    // 以前必须手动点「连接」或杀掉重开，体验上就是「都连不上」。
    this.retryConnectOnForeground();
  }

  /** 回前台自动重连：仅在「停在设备列表、有上次主机、当前没连接」时试一次，10 秒内不重复。 */
  private foregroundRetryAt: number = 0;

  private retryConnectOnForeground(): void {
    if (this.phase !== PHASE_DEVICES || this.connectedDeviceId.length > 0
      || this.reconnecting || this.core !== undefined) {
      return;
    }
    const target: string = this.lastHostDeviceId();
    if (target.length === 0) {
      return;
    }
    if (Date.now() - this.foregroundRetryAt < 10000) {
      return;
    }
    // 上次那台主机在列表里已标离线：别再去空撞一次 12 秒超时（用户会以为「都连不上」）
    for (const device of this.devices) {
      if (device.deviceId === target) {
        if (!device.online) {
          LinkLog.write('conn', '回前台跳过离线主机 ' + target.slice(0, 8));
          return;
        }
        break;
      }
    }
    this.foregroundRetryAt = Date.now();
    LinkLog.write('conn', '回前台自动重连 ' + target.slice(0, 8));
    this.connectDevice(target).catch(() => undefined);
  }

  /** 上次连接的主机 id（没有就是空）。 */
  private lastHostDeviceId(): string {
    return this.lastDeviceId;
  }

  /**
   * 回前台无条件探针：只要有 core 就发一次 `harness.transport.describe`（6 秒超时）。
   *
   * 为什么必须无条件：以前这里只在「phase===CHAT 且静默超 45 秒」时判死，其余情况靠
   * `relay.recheckLink()`；而 recheckLink 依赖 socket 自己报错，半开时它永远不报，
   * App 就停在「看着连着、其实点不动」的假连接上——线上「得杀掉重开才能恢复」就是它。
   */
  private probeLinkOnForeground(): void {
    if (this.foregroundProbeInFlight) {
      return;
    }
    const core: RemoteClientCore | undefined = this.core;
    if (core === undefined) {
      // 没有 core 就没什么可探的：补一次「立即重连」（用户可能停在会话页看着「重连中」）
      this.retryNow('foreground');
      return;
    }
    if (Date.now() - this.lastForegroundProbeAt < 3000) {
      return;   // onPageShow 可能连发，3 秒内只探一次
    }
    this.lastForegroundProbeAt = Date.now();
    const relay: RelayTransport | undefined = this.activeRelay;
    const silence: number = relay !== undefined ? relay.linkSilenceMs() : -1;
    // 已经静默超阈值的旧链路别让它白等 6 秒：给 3 秒，超时立刻判死
    // 中继（慢链路）下 `harness.transport.describe` 一个来回可能要好几秒，
    // 3/6 秒的探针会把正常慢链路误判成死链，进而断开重连；按慢链路放宽 3 倍。
    let timeoutMs: number = silence >= AppRuntime.LINK_STALE_MS ? 3000 : 6000;
    if (this.slowLink) {
      timeoutMs = timeoutMs * 3;
    }
    this.foregroundProbeInFlight = true;
    const startedAt: number = Date.now();
    core.rpc('harness.transport.describe', {}, timeoutMs, 'probe-fg').then(() => {
      this.foregroundProbeInFlight = false;
      LinkLog.write('probe', '回前台探针成功（' + (Date.now() - startedAt) + 'ms，静默 ' + silence
        + 'ms，phase=' + this.phase + '）');
    }).catch((error: Object) => {
      this.foregroundProbeInFlight = false;
      const text: string = errorMessage(error);
      if (this.probeSaysLinkAlive(text)) {
        LinkLog.write('probe', '回前台探针得到主机回包，链路正常');
        return;
      }
      LinkLog.write('probe', '回前台探针失败（' + (Date.now() - startedAt) + 'ms），判死重建：' + text);
      NetTrace.linkDeath();
      this.pushLinkEvent('回前台探针无响应，重建连接');
      this.rebuildAfterProbeDeath('回前台探针无响应（' + text + '）');
    });
  }

  /**
   * 不等退避档位，立刻按原目标重试一次。
   * 网络刚恢复、刚回前台这类「外部条件已经变好」的时机用它，用户不用干等 30 秒。
   *
   * 这里放宽了三处以前把恢复卡死的限制（飞行模式恢复不了的主因）：
   * - 以前只认 PHASE_DEVICES：会话页里「重连中」的那次永远等不到立刻重连；
   * - 以前要求 reconnectTimer !== -1：退避耗尽（timer 已清）之后就再也不会自动试；
   * - 以前不重置退避计数：6 次用尽后即使网络恢复也没有下一轮。
   */
  /** 承载切换时主动取消在途建连，然后按新承载重排一次。 */
  private abortInFlightConnect(reason: string): void {
    if (this.phase !== PHASE_CONNECTING) {
      return;
    }
    LinkLog.write('conn', '取消在途连接：' + reason);
    this.connectCancelled = true;
    this.clearConnectDeadline();
    this.teardownConnection();
    this.connectStage = '';
    this.phase = PHASE_DEVICES;
    this.reconnectStatus = '网络切换，正在重连…';
    this.notify();
    if (this.lastDeviceId.length > 0) {
      this.autoRecovering = true;
      this.reconnectAttempt = Math.max(this.reconnectAttempt, 1);
      this.scheduleReconnect(this.lastDeviceId, 1000);
    }
  }

  /** 下次自动重试还剩多少毫秒（0 = 没有安排）；界面倒计时用。 */
  nextRetryRemainMs(): number {
    return this.nextRetryAt > 0 ? Math.max(0, this.nextRetryAt - Date.now()) : 0;
  }

  /** 本次断线以来第几次重连（1 起）；界面文案用。 */
  reconnectAttemptNumber(): number {
    return this.reconnectAttempt > 0 ? this.reconnectAttempt : 1;
  }

  /** 上次恢复用了多久（毫秒，-1 表示没有记录）。 */
  recoveredMs(): number {
    return this.lastRecoveryMs;
  }

  private retryNow(reason: string): void {
    if (this.connectCancelled || !this.networkOnline) {
      return;
    }
    const target: string = this.lastDeviceId;
    if (target.length === 0) {
      return;
    }
    // 会话页「重连中」，或者会话页但已经没有传输对象（链路已判死）——两种都必须重连。
    // 后者是 0.17.65 的新坑：判死链路后如果 onClose 没到上层，reconnecting 还是 false，
    // 恢复事件来了却什么都不做，用户就卡在「看着连着、其实没有连接」。
    const inChatRetrying: boolean = this.phase === PHASE_CHAT
      && (this.reconnecting || this.activeRelay === undefined);
    const onDeviceList: boolean = this.phase === PHASE_DEVICES;
    if (this.phase === PHASE_CONNECTING) {
      // 已经在连了，别重入
      return;
    }
    if (!inChatRetrying && !onDeviceList) {
      return;
    }
    if (onDeviceList && !this.reconnecting && !this.reconnectExhausted && this.reconnectTimer === -1) {
      // 用户自己停在主机列表、也没在重连：不要擅自替他连
      return;
    }
    this.clearReconnectTimer();
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.reconnectExhausted = false;
    this.longRetryMode = false;
    // 网络条件刚变好时的这一次叫「恢复尝试」：失败也要继续退避，不能一发定生死
    this.autoRecovering = true;
    LinkLog.write('retry', '立即重连（' + reason + '）phase=' + this.phase + ' target=' + target);
    logInfo('runtime: 立即重连（' + reason + '）target=' + target);
    this.connectDevice(target).catch((error: Error) => {
      logWarn('retryNow failed');
      LinkLog.write('retry', '立即重连失败');
    });
  }

  /** 用户主动取消自动重连（例如要切换到另一台主机）。 */
  /** 记一条链路事件（界面上 20 条 + 落盘的链路日志）。 */
  private pushLinkEvent(text: string): void {
    const clock: Date = new Date();
    const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
    const stamp: string = pad(clock.getHours()) + ':' + pad(clock.getMinutes()) + ':' + pad(clock.getSeconds());
    const next: string[] = this.linkEvents.slice();
    next.push(stamp + '  ' + text);
    while (next.length > 20) {
      next.shift();
    }
    this.linkEvents = next;
    // 同一句也进落盘日志：重启 App 之后还能看到这次断线发生过什么
    LinkLog.write('event', '链路事件已更新');
  }

  /** 把「精简历史」设置同步给主机；失败不打扰用户，只记日志。 */
  async applyCompactHistory(): Promise<void> {
    const core: RemoteClientCore | undefined = this.core;
    if (core === undefined) {
      return;
    }
    try {
      await core.rpc('remote.history.configure', { 'compact': this.compactHistory }, 6000,
        'remote.history.configure');
      LinkLog.write('conn', '精简历史=' + (this.compactHistory ? '开' : '关') + ' 已同步给主机');
    } catch (error) {
      LinkLog.write('conn', '精简历史设置失败');
    }
  }

  /** 「第 i / n 轮」文本；没有用户消息时返回空串。 */
  turnPositionText(): string {
    const turns: number[] = this.userTurnIndexes();
    if (turns.length === 0) {
      return '';
    }
    return '1/' + turns.length;
  }

  /** 所有用户消息在 messages 里的下标（轮次导航用）。 */
  userTurnIndexes(): number[] {
    const out: number[] = [];
    for (let i = 0; i < this.messages.length; i++) {
      const item: ChatItem = this.messages[i];
      if (item.kind === 'user') {
        out.push(i);
      }
    }
    return out;
  }

  /** 当前看到的轮次位置（从 1 开始）；找不到就返回 0。 */
  currentTurnPosition(scrollTopIndex: number): number {
    const turns: number[] = this.userTurnIndexes();
    let position: number = 0;
    for (let i = 0; i < turns.length; i++) {
      if (turns[i] <= scrollTopIndex) {
        position = i + 1;
      }
    }
    return position;
  }

  /**
   * 后台胶囊（手机状态栏实况窗）要轮播的几行字。
   * 一行进胶囊、下一行进副标题，所以只放「这一眼有用」的信息，别写句子。
   */
  capsuleLines(): string[] {
    const lines: string[] = [];
    const title: string = this.currentSessionTitle.length > 0 ? this.currentSessionTitle : 'DSH 远程';
    lines.push(title.length > 16 ? title.slice(0, 16) + '…' : title);
    if (this.generating) {
      const elapsed: string = this.turnStartedAt > 0
        ? AppRuntime.durationText(Date.now() - this.turnStartedAt) : '';
      let running: string = '生成中';
      if (elapsed.length > 0) {
        running += ' · ' + elapsed;
      }
      if (this.turnSteps > 0) {
        running += ' · ' + this.turnSteps + ' 步';
      }
      lines.push(running);
    } else {
      lines.push(this.pendingInteractions.size > 0
        ? '等你确认 · ' + this.pendingInteractions.size + ' 条'
        : '空闲 · 等你发指令');
    }
    lines.push(this.transportLabel.length > 0 ? '链路 ' + this.transportLabel : '未连接');
    const host: string = this.connectedHostDisplayName();
    if (host.length > 0) {
      lines.push('主机 ' + (host.length > 14 ? host.slice(0, 14) + '…' : host));
    }
    return lines;
  }

  /** 让胶囊立刻换成最新一行（切后台、发消息、回合结束时各叫一次）。 */
  refreshCapsule(): void {
    KeepAlive.setCapsuleProvider((): string[] => this.capsuleLines());
  }

  static durationText(ms: number): string {
    const seconds: number = Math.round(ms / 1000);
    if (seconds < 60) {
      return seconds + 's';
    }
    const minutes: number = Math.floor(seconds / 60);
    const rest: number = seconds % 60;
    return minutes + 'm' + (rest > 0 ? rest + 's' : '');
  }

  /** 从 turn/end 的 data 里尽力取用量（不同主机版本字段名不一样，取不到就返回空串）。 */
  private turnUsageText(data: Object | undefined): string {
    const record: Record<string, Object> | undefined = asRecord(data);
    if (record === undefined) {
      return '';
    }
    const usage: Record<string, Object> | undefined = asRecord(record['usage']);
    const source: Record<string, Object> = usage !== undefined ? usage : record;
    const candidates: string[] = ['totalTokens', 'tokens', 'outputTokens', 'completionTokens'];
    for (const key of candidates) {
      const value: Object | undefined = source[key];
      if (typeof value === 'number' && value > 0) {
        return AppRuntime.tokensText(value);
      }
    }
    return '';
  }

  static tokensText(count: number): string {
    if (count < 1000) {
      return count + ' tok';
    }
    return (Math.round(count / 100) / 10) + 'k tok';
  }

  /**
   * 把一条消息做成可分享的卡片文本（对齐 dsh-Go 的分享卡；这里先出文本版，
   * 走系统分享面板，不依赖任何服务端）。
   */
  shareCardText(item: ChatItem): string {
    const title: string = this.currentSessionTitle.length > 0 ? this.currentSessionTitle : '会话';
    const clock: Date = new Date(item.timestamp > 0 ? item.timestamp : Date.now());
    const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
    const stamp: string = pad(clock.getMonth() + 1) + '-' + pad(clock.getDate())
      + ' ' + pad(clock.getHours()) + ':' + pad(clock.getMinutes());
    const body: string = this.secretMask ? maskSecrets(item.text) : item.text;
    const trimmed: string = body.length > 1200 ? body.slice(0, 1200) + '\n…（已截断）' : body;
    const host: string = this.connectedHostDisplayName().length > 0 ? this.connectedHostDisplayName() : '远程主机';
    const lines: string[] = [];
    lines.push('《' + title + '》· ' + stamp);
    lines.push('────────────');
    lines.push(trimmed);
    lines.push('────────────');
    lines.push('来自 DSH 远程 · ' + host + (this.transportLabel.length > 0 ? ' · ' + this.transportLabel : ''));
    return lines.join('\n');
  }

  /** 开关「敏感内容打码」。 */
  /** 当前连上的 Host 的版本信息（诊断用；断线后保留上次值）。 */
  connectedHostHarness: string = '';
  connectedHostClient: string = '';
  /** 最近一次成功连接时的「客户端 + Host + 关键开关」指纹，用于排查「昨天还好」。 */
  private lastCombo: string = '';

  /** 组合指纹：客户端版本 + Host 版本 + 传输 + 关键开关。 */
  comboFingerprint(): string {
    const switches: string = [
      this.compactHistory ? 'compact' : 'full',
      this.secretMask ? 'mask' : 'plain',
      this.wallpaper.length > 0 ? 'wallpaper:' + this.wallpaperDim : 'nowall',
      (this.petEnabled ? 'pet' : 'nopet') + (this.homeMascotEnabled ? '+mascot' : '')
    ].join(',');
    return 'client=' + clientVersion() + '|host=' + this.connectedHostHarness
      + '|transport=' + this.transportLabel + '|' + switches;
  }

  /** 连接成功后调用：指纹变了就记一条链路事件，方便回溯「昨天还好」。 */
  private rememberCombo(): void {
    const combo: string = this.comboFingerprint();
    const previous: string = this.lastCombo.length > 0 ? this.lastCombo : this.store.loadLastCombo();
    if (previous.length > 0 && previous !== combo) {
      LinkLog.write('combo', '组合变化 → ' + combo + '（上次 ' + previous + '）');
      this.pushLinkEvent('本次组合与上次不同（Host/传输/开关有变），如遇异常可对照诊断里的指纹');
    }
    this.lastCombo = combo;
    this.store.saveLastCombo(combo);
  }

  /** 会话壁纸：压缩后的 JPEG base64，空串表示不使用。 */
  /** 应用内 Web 控制台地址（宿主机 dsh web 的局域网地址，用户填一次记住）。 */
  webConsoleUrl: string = '';
  wallpaper: string = '';

  /** 壁纸压暗强度：0 淡 / 1 中 / 2 浓。 */
  wallpaperDim: number = 1;

  setWallpaperDim(level: number): void {
    this.wallpaperDim = level;
    this.store.saveWallpaperDim(level);
    this.notify();
  }

  /** 局域网直连 DSH Web 的授权（用完要 close）。 */
  private lanWebLease: DshWebLan | undefined = undefined;

  /** 能不能直接向主机要局域网 Web 地址（只有 LAN 直连时才行）。 */
  canOpenLanWeb(): boolean {
    return this.transportLabel === 'lan' && this.core !== undefined;
  }

  /**
   * 向主机要一份 DSH Web 的局域网授权。
   * 失败（不支持 / 不是 LAN / 形状不对）就抛错，调用方退回手动填地址。
   */
  async openLanWeb(): Promise<DshWebGrant> {
    const core: RemoteClientCore | undefined = this.core;
    if (core === undefined) {
      throw new Error('还没连上主机');
    }
    if (this.transportLabel !== 'lan') {
      throw new Error('当前不是局域网直连，无法直接打开网页版');
    }
    await this.closeLanWeb();
    const lease: DshWebLan = new DshWebLan(core, (): boolean => this.transportLabel === 'lan'
      && this.core === core);
    this.lanWebLease = lease;
    const grant: DshWebGrant = await lease.open();
    LinkLog.write('web', '拿到局域网 Web 授权 ' + grant.origin);
    return grant;
  }

  async closeLanWeb(): Promise<void> {
    const lease: DshWebLan | undefined = this.lanWebLease;
    this.lanWebLease = undefined;
    if (lease !== undefined) {
      await lease.close().catch(() => undefined);
    }
  }

  setWebConsoleUrl(url: string): void {
    this.webConsoleUrl = url;
    this.store.saveWebConsoleUrl(url);
    this.notify();
  }

  setWallpaper(base64: string): void {
    this.wallpaper = base64;
    this.store.saveWallpaper(base64);
    this.notify();
  }

  setSecretMask(enabled: boolean): void {
    this.secretMask = enabled;
    this.store.saveSecretMask(enabled);
    this.notify();
  }

  /**
   * 切换连接方式（0 自动 / 1 TURN 优先 / 2 仅服务器中继）。
   *
   * 只落盘并更新偏好，**不动当前连接**：下次 connectDevice 才按新档位建连，
   * 用户不需要为了改一个设置被强制断线重连。
   */
  async setTransportPreference(value: number): Promise<void> {
    const next: number = normalizeTransportPreference(value);
    if (next === this.transportPreference) {
      return;
    }
    this.transportPreference = next;
    this.store.saveTransportPreference(next);
    this.notify();
  }

  /** 切换精简历史（下次打开会话生效，和主机约定一致）。 */
  async setCompactHistory(enabled: boolean): Promise<void> {
    this.compactHistory = enabled;
    this.store.saveCompactHistory(enabled);
    this.notify();
    await this.applyCompactHistory();
  }

  /**
   * 测延迟：连发 3 个便宜 RPC，取最小/平均往返。
   * 只用于「这条链路现在到底多快」，失败就当链路有问题直接报出来。
   */
  async measureLatency(): Promise<void> {
    const core: RemoteClientCore | undefined = this.core;
    if (core === undefined || this.latencyTesting) {
      return;
    }
    this.latencyTesting = true;
    this.notify();
    const samples: number[] = [];
    try {
      for (let i = 0; i < 3; i++) {
        const started: number = Date.now();
        await core.rpc('harness.transport.describe', {}, this.slowLink ? 15000 : 6000, 'latency');
        samples.push(Date.now() - started);
      }
      let total: number = 0;
      for (const value of samples) {
        total += value;
      }
      this.latencyMs = Math.round(total / samples.length);
      this.latencyAt = Date.now();
      LinkLog.write('probe', '测延迟：' + samples.join('/') + 'ms → 平均 ' + this.latencyMs + 'ms'
        + ' transport=' + (this.transportLabel.length > 0 ? this.transportLabel : '—'));
    } catch (error) {
      this.latencyMs = -1;
      this.latencyAt = Date.now();
      LinkLog.write('probe', '测延迟失败');
      this.errorMsg = '测延迟失败：' + errorMessage(error);
      this.nudgeLink();
    }
    this.latencyTesting = false;
    this.notify();
  }

  /** 「连接详情」的行内容：传输、路径、耗时、延迟、回落原因。 */
  connectionDetailLines(): string[] {
    const relay: RelayTransport | undefined = this.activeRelay;
    const rows: string[] = [];
    rows.push('传输：' + (this.transportLabel.length > 0 ? this.transportLabel : '—'));
    if (relay !== undefined) {
      const path: string = relay.rtcPathText();
      if (path.length > 0) {
        rows.push('路径：' + path);
      } else if (this.transportLabel !== 'relay') {
        // 页面没上报选中候选对时也别空着：至少说明直连已经用上了
        rows.push('路径：直连（' + this.transportLabel + '），浏览器未给出选中候选对');
      }
      const skip: string = relay.lanSkipReason();
      if (skip.length > 0 && this.transportLabel !== 'lan') {
        rows.push('没直连：' + skip);
      }
    }
    const staged: TraceSample | undefined = NetTrace.latest('connect 分段');
    if (staged !== undefined) {
      rows.push('握手：' + NetTrace.msText(staged.totalMs) + '（' + staged.detail + '）');
    }
    if (this.latencyMs >= 0) {
      rows.push('延迟：' + this.latencyMs + 'ms（测于 ' + this.clockText(this.latencyAt) + '）');
    } else {
      rows.push('延迟：未测');
    }
    const silence: number = relay !== undefined ? relay.silenceMs() : -1;
    rows.push('链路：' + (silence < 0 ? '未知'
      : (Math.round(silence / 100) / 10) + ' 秒前收到过数据'));
    rows.push('精简历史：' + (this.compactHistory ? '开（历史工具输出转摘要）' : '关'));
    return rows;
  }

  private clockText(at: number): string {
    const d: Date = new Date(at);
    const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
    return pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
  }

  /** 诊断面板展示的链路日志尾行（落盘日志的内存镜像）。 */
  linkLogTail(): string[] {
    return LinkLog.tail(12);
  }

  /** 链路日志文件路径（面板「复制」里带上，方便一条命令拉走）。 */
  linkLogPath(): string {
    return LinkLog.pathText();
  }

  /** 诊断面板的行内容（也用于「复制全部」）。 */
  /**
   * 当前走中继时的路径细节：是独立中继还是控制通道转发、节点地址与节点 ID。
   * 连接详情里直接显示，用户回报「走的是哪条中继」不用再翻日志。
   */
  relayDetailLines(): string[] {
    const relay: RelayTransport | undefined = this.activeRelay;
    const rows: string[] = [];
    if (relay === undefined || this.transportLabel !== 'relay') {
      return rows;
    }
    if (relay.hasActiveRelayNode()) {
      rows.push('中继路径：已连接独立中继');
      const nodeHost: string = relay.relayNodeHost();
      const nodeId: string = relay.relayNodeId();
      if (nodeHost.length > 0) {
        rows.push('节点地址：' + nodeHost);
      }
      if (nodeId.length > 0) {
        rows.push('节点 ID：' + nodeId);
      }
    } else if (relay.usesControlRelay()) {
      rows.push('中继路径：控制通道转发');
    }
    return rows;
  }

  diagnosticsLines(): string[] {
    const relay: RelayTransport | undefined = this.activeRelay;
    const silence: string = relay !== undefined
      ? ((): string => {
        const ms: number = relay.silenceMs();
        return ms < 0 ? '未知' : (Math.round(ms / 100) / 10) + ' 秒前收到过数据';
      })()
      : '未连接';
    const rows: string[] = [];
    rows.push('主机：' + (this.connectedHostDisplayName().length > 0 ? this.connectedHostDisplayName() : '—'));
    const compat: HostCompatReport = HostCompat.report(this.connectedHostHarness);
    rows.push('Host 车道：' + compat.summary());
    if (compat.notes.length > 0) {
      rows.push('车道提示：' + compat.notes);
    }
    rows.push('组合指纹：' + this.comboFingerprint());
    const lastCombo: string = this.lastCombo.length > 0 ? this.lastCombo : this.store.loadLastCombo();
    if (lastCombo.length > 0 && lastCombo !== this.comboFingerprint()) {
      rows.push('上次组合：' + lastCombo);
    }
    rows.push('传输：' + (this.transportLabel.length > 0 ? this.transportLabel : '—'));
    if (relay !== undefined) {
      const skip: string = relay.lanSkipReason();
      rows.push('直连：' + (this.transportLabel === 'lan' || this.transportLabel === 'p2p'
        ? '已直连' : (skip.length > 0 ? skip : '未尝试')));
    }
    for (const row of this.relayDetailLines()) {
      rows.push(row);
    }
    rows.push('链路：' + silence);
    const heartbeat: string = relay !== undefined && relay.heartbeatIntervalMs() > 0
      ? Math.round(relay.heartbeatIntervalMs() / 1000) + ' 秒（服务端心跳）'
      : '未读到';
    rows.push('心跳：' + heartbeat);
    rows.push('网络：' + (this.networkOnline
      ? (this.networkType.length > 0 ? this.networkType : '在线')
      : '已断开' + (this.awaitingNetwork ? '（等待恢复，恢复后自动重连）' : '')));
    rows.push('重连：' + (this.reconnecting
      ? (this.reconnectStatus.length > 0 ? this.reconnectStatus : '进行中')
      : '无'));
    // 假连接体检：一眼看出「是不是看着连着、其实一条帧都没收到」
    const silenceSec: number = relay !== undefined ? Math.round(relay.silenceMs() / 1000) : -1;
    rows.push('体检：' + (silenceSec < 0 ? '没有下行帧记录' : silenceSec + ' 秒前收到下行帧')
      + ' · 本轮重连 ' + this.reconnectAttempt + ' 次'
      + (this.longRetryMode ? '（长退避）' : '')
      + ' · 累计 ' + NetTrace.stats().autoReconnects + ' 次'
      + ' · 下次重试 ' + this.nextRetryText());
    // 打点：把「慢在哪一段」量化，用户复现时直接读这两行回报，
    // 不用再让他去电脑上抓 hilog（TURN 下 session/list 与 session/follow 的耗时最可疑）。
    const trace: string = NetTrace.summaryLine();
    if (trace.length > 0) {
      rows.push(trace);
    }
    const slowest: string = NetTrace.slowestLine();
    if (slowest.length > 0) {
      rows.push(slowest);
    }
    const quality: string = NetTrace.qualityLine();
    if (quality.length > 0) {
      rows.push(quality);
    }
    rows.push(NetTrace.jitterLine());
    const uptime: string = this.connectedAt > 0
      ? (Math.round((Date.now() - this.connectedAt) / 1000) + ' 秒')
      : '—';
    rows.push('保活：' + (KeepAlive.isRunning() ? '已开启（长时任务，熄屏不冻结）' : '未开启（后台可能被冻结）'));
    rows.push('断线原因：' + this.disconnectReasonSummary());
    rows.push('稳定：连接 ' + this.connectCount + ' 次 · 断线 ' + this.disconnectCount
      + ' 次 · 本次已在线 ' + uptime
      + (this.lastRecoveryMs > 0 ? ' · 上次恢复 ' + (Math.round(this.lastRecoveryMs / 100) / 10) + 's' : ''));
    rows.push('日志：' + (LinkLog.pathText().length > 0 ? 'link.log（已落盘，重启也保留）' : '未启用'));
    rows.push('会话：' + (this.currentSessionId.length > 0 ? this.currentSessionId : '—'));
    // 「点了没反应」这类反馈，先看客户端自己认为还有几条待答：数量、等了多久、是不是跨连接补发的。
    rows.push('待确认：' + this.pendingInteractionsSummary());
    rows.push('通知：' + this.notificationSummary());
    return rows;
  }

  /**
   * 一键自检：把「现在能不能正常用」拆成几条能直接判定的事实。
   * 现场排障时先看这个，比让用户翻 link.log 快。
   */
  async runSelfCheck(): Promise<string[]> {
    const lines: string[] = [];
    try {
      this.systemNotificationEnabled = await notificationManager.isNotificationEnabled();
      this.notificationStateChecked = true;
    } catch (error) {
      this.systemNotificationEnabled = false;
      this.notificationStateChecked = true;
    }
    const relay: RelayTransport | undefined = this.activeRelay;
    const connected: boolean = relay !== undefined && this.phase === PHASE_CHAT;
    lines.push((connected ? '✓ ' : '✗ ') + '连接：' + (connected
      ? (this.transportLabel.length > 0 ? this.transportLabel : '已连接')
      : (this.reconnecting ? '重连中（' + this.reconnectStatus + '）' : '未连接')));

    if (relay !== undefined) {
      const silence: number = relay.silenceMs();
      const fresh: boolean = silence >= 0 && silence < AppRuntime.LINK_STALE_MS;
      lines.push((fresh ? '✓ ' : '! ') + '链路：'
        + (silence < 0 ? '还没有数据' : (Math.round(silence / 100) / 10) + ' 秒前有数据'));
      const skip: string = relay.lanSkipReason();
      lines.push((this.transportLabel === 'lan' || this.transportLabel === 'p2p' ? '✓ ' : '· ')
        + '直连：' + (this.transportLabel === 'lan' || this.transportLabel === 'p2p'
          ? '已直连（' + this.transportLabel + '）'
          : (skip.length > 0 ? '暂不走直连（' + skip + '）' : '未尝试')));
    }

    const hostOk: boolean = this.connectedHostHarness.length > 0;
    lines.push((hostOk ? '✓ ' : '✗ ') + 'Host：'
      + (hostOk ? HostCompat.report(this.connectedHostHarness).summary() : '没读到能力信息'));

    // fileUploads/upload 是插件 0.6.5 才进的 allowlist，之前的版本只回 endpoint not allowed。
    const fileUpload: boolean = pluginAtLeast(this.connectedHostClient, 0, 6, 5);
    lines.push((fileUpload ? '✓ ' : '! ') + '文件上传：'
      + (fileUpload ? '主机支持（' + this.connectedHostClient + '）'
        : '主机可能太旧（' + (this.connectedHostClient.length > 0 ? this.connectedHostClient : '未知') + '），需 0.6.5+'));

    const notifyOk: boolean = this.notificationsEnabled && this.systemNotificationEnabled
      && this.notificationLastError.length === 0;
    lines.push((notifyOk ? '✓ ' : '! ') + '通知：' + this.notificationSummary());

    const pendingLine: string = this.pendingInteractionsSummary();
    lines.push((this.pendingInteractions.size === 0 ? '✓ ' : '! ') + '待确认：' + pendingLine);

    lines.push((LinkLog.pathText().length > 0 ? '✓ ' : '! ') + '链路日志：'
      + (LinkLog.pathText().length > 0 ? '已落盘' : '未启用（重启就没了）'));

    const warnings: number = lines.filter((line) => line.startsWith('! ')).length;
    lines.push('');
    lines.push(warnings === 0 ? '结论：没发现需要注意的地方' : '结论：有 ' + warnings + ' 条需要注意（上面带 ! 的）');
    for (const line of lines) {
      if (line.length > 0) {
        LinkLog.write('selfcheck', line);
      }
    }
    this.notify();
    return lines;
  }

  /** 断线原因按次数排序，最多列三类；没有断线就说「无」。 */
  private disconnectReasonSummary(): string {
    if (this.disconnectReasons.size === 0) {
      return '无（本次运行还没断过）';
    }
    const entries: string[] = [];
    this.disconnectReasons.forEach((count: number, reason: string) => {
      entries.push(reason + ' ×' + count);
    });
    return entries.join(' · ');
  }

  /** 通知状态的一句话：用户开关 / 系统开关 / 上次发布失败码，三者分开说。 */
  private notificationSummary(): string {
    const parts: string[] = [];
    parts.push(this.notificationsEnabled ? 'App 内已开启' : 'App 内已关闭');
    if (!this.notificationStateChecked) {
      parts.push('系统状态未查');
    } else {
      parts.push(this.systemNotificationEnabled ? '系统已允许' : '系统未允许（发不出去）');
    }
    if (this.notificationLastError.length > 0) {
      parts.push('上次发布失败 ' + this.notificationLastError);
    }
    return parts.join(' · ');
  }

  /** 待答交互的一句话摘要：没有就写「无」，有就把每条的时间与来源标出来。 */
  private pendingInteractionsSummary(): string {
    if (this.pendingInteractions.size === 0) {
      return '无';
    }
    const now: number = Date.now();
    const parts: string[] = [];
    this.pendingInteractions.forEach((pending: PendingInteraction, key: string) => {
      if (parts.length >= 4) {
        return;
      }
      const kind: string = jsonStr(pending.frame.payload, 'type', '') === 'question/requested' ? '提问' : '审批';
      const verdict: ReplayVerdict = classifyPending(pending.at, this.connectedAt, now, PENDING_INTERACTION_TTL_MS);
      const waited: number = Math.max(0, Math.round((now - pending.at) / 1000));
      const waitedText: string = waited < 60 ? waited + ' 秒' : Math.round(waited / 60) + ' 分';
      const tag: string = verdict.crossConnection ? ' · 跨连接' : '';
      parts.push(kind + ' ' + key.slice(0, 8) + ' · 已等 ' + waitedText + tag);
    });
    const more: number = this.pendingInteractions.size - parts.length;
    return this.pendingInteractions.size + ' 条（' + parts.join('；') + (more > 0 ? '；另 ' + more + ' 条' : '') + '）';
  }

  /**
   * 把诊断信息与链路日志写成文件，返回路径（现场排障时可以直接 hdc file recv 拉走，
   * 不用手抄屏幕，也不依赖 App 里复制粘贴）。
   */
  exportDiagnosticsToFile(): string {
    if (this.filesDir.length === 0) {
      return '';
    }
    const stamp: Date = new Date();
    const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
    const name: string = 'diagnostics-' + stamp.getFullYear() + pad(stamp.getMonth() + 1) + pad(stamp.getDate())
      + '-' + pad(stamp.getHours()) + pad(stamp.getMinutes()) + pad(stamp.getSeconds()) + '.txt';
    const path: string = this.filesDir + '/' + name;
    const lines: string[] = [];
    lines.push('# DSH 远程 诊断导出（' + stamp.toLocaleString() + '）');
    lines.push('');
    // 复现问题最先被问到的就是「哪个版本、什么设备」：先写死这段，别让人再补问一轮。
    lines.push('## 构建与设备');
    lines.push('客户端: ' + clientVersion() + '（versionCode 见安装包）');
    lines.push('主机: ' + this.connectedHostDisplayName() + ' · harness ' + (this.connectedHostHarness.length > 0 ? this.connectedHostHarness : '—')
      + ' · 插件 ' + (this.connectedHostClient.length > 0 ? this.connectedHostClient : '—'));
    lines.push('系统: ' + deviceInfo.osFullName + ' · API ' + deviceInfo.sdkApiVersion
      + ' · 机型 ' + deviceInfo.marketName);
    lines.push('传输: ' + (this.transportLabel.length > 0 ? this.transportLabel : '—'));
    lines.push('');
    for (const row of this.diagnosticsLines()) {
      lines.push(row);
    }
    lines.push('');
    lines.push('## 最近事件');
    for (const row of this.linkEvents) {
      lines.push(row);
    }
    lines.push('');
    lines.push('## link.log（最近 200 行）');
    for (const row of LinkLog.tail(200)) {
      lines.push(row);
    }
    try {
      const file = fileIo.openSync(path,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, lines.join('\n'));
      } finally {
        fileIo.closeSync(file);
      }
      LinkLog.write('life', '诊断已导出');
      return path;
    } catch (error) {
      logWarn('export diagnostics failed');
      return '';
    }
  }

  /** 拉当前会话的定时任务列表。 */
  async loadSchedules(): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    const sessionId: string = this.currentSessionId;
    if (harness === undefined) {
      return;
    }
    this.schedulesLoading = true;
    this.notify();
    try {
      this.schedules = await harness.scheduleList(sessionId);
      this.clearRetry();
    } catch (error) {
      const text: string = errorMessage(error);
      logWarn('schedule/list failed');
      const lower: string = text.toLowerCase();
      const unsupported: boolean = lower.indexOf('unknown') >= 0
        || lower.indexOf('no active remote method') >= 0
        || lower.indexOf('exports this endpoint') >= 0
        || text.indexOf('不支持') >= 0;
      if (unsupported) {
        // 老插件不放行 schedule/* 时不弹红条（它只是在右栏出现时顺手拉的），
        // 记成「不支持」，右栏与面板据此显示说明，不再每次重试。
        this.schedulesSupported = false;
        this.schedules = [];
        this.errorMsg = '';
      } else {
        this.errorMsg = text;
      }
    }
    this.schedulesLoading = false;
    this.notify();
  }

  /** 删除一条定时任务，成功后从列表移除。 */
  async deleteSchedule(schedule: HarnessSchedule): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || schedule.id.length === 0) {
      return;
    }
    const sessionId: string = schedule.sessionId.length > 0 ? schedule.sessionId
      : this.currentSessionId;
    try {
      await harness.scheduleDelete(sessionId, schedule.id);
      this.schedules = this.schedules.filter((item: HarnessSchedule) => item.id !== schedule.id);
      if (this.scheduleHistoryId === schedule.id) {
        this.scheduleHistory = [];
        this.scheduleHistoryId = '';
      }
      this.errorMsg = '';
      this.notify();
    } catch (error) {
      const text: string = errorMessage(error);
      this.errorMsg = '删除定时任务失败：' + text;
      this.setRetry('重新删除', () => {
        this.deleteSchedule(schedule);
      });
      this.notify();
    }
  }

  /** 拉某条任务的投递历史。 */
  async loadScheduleHistory(schedule: HarnessSchedule): Promise<void> {
    const harness: HarnessAlphaClient | undefined = this.harness;
    if (harness === undefined || schedule.id.length === 0) {
      return;
    }
    const sessionId: string = schedule.sessionId.length > 0 ? schedule.sessionId
      : this.currentSessionId;
    try {
      this.scheduleHistory = await harness.scheduleHistory(sessionId, schedule.id, 20);
      this.scheduleHistoryId = schedule.id;
      this.notify();
    } catch (error) {
      this.errorMsg = '读取投递历史失败：' + errorMessage(error);
      this.notify();
    }
  }

  /** 会话页横幅上的「立即重试」：不等退避，马上重连一次。 */
  retryReconnectNow(): void {
    if (!this.reconnecting || this.lastDeviceId.length === 0) {
      return;
    }
    this.clearReconnectTimer();
    this.pushLinkEvent('用户点了「立即重试」');
    this.connectDevice(this.lastDeviceId).catch((error: Error) => {
      logWarn('manual reconnect failed');
    });
  }

  cancelReconnect(): void {
    this.clearReconnectTimer();
    this.reconnectAttempt = 0;
    this.longRetryMode = false;
    this.reconnectStatus = '';
    this.reconnecting = false;
    this.reconnectExhausted = false;
    this.autoRecovering = false;
    this.pendingResumeSessionId = '';
    if (this.phase === PHASE_CHAT) {
      // 从会话页点「停止重连」等于放弃这次会话，回设备列表让用户重新选
      this.phase = PHASE_DEVICES;
      this.teardownConnection();
    }
    this.notify();
  }

  /** 清除某台主机的公钥固定记录，下次连接重新走 TOFU。 */
  async forgetHostPin(hostDeviceId: string): Promise<void> {
    await this.store.forgetHostPin(hostDeviceId);
    this.errorMsg = '';
    this.reconnectStatus = '';
    this.notify();
  }

  /** 该主机是否已有本地固定公钥（用于 UI 决定是否显示「忘记」入口）。 */
  hasHostPin(hostDeviceId: string): boolean {
    const pins: Record<string, string> = this.store.loadHostPins();
    return pins[hostDeviceId] !== undefined;
  }

  private rememberInteraction(key: string, frame: HarnessClientFrame): void {
    if (key.length === 0) {
      return;
    }
    const pending: PendingInteraction = new PendingInteraction();
    pending.frame = frame;
    pending.at = Date.now();
    this.pendingInteractions.set(key, pending);
    // 实况窗插播「需要确认」：一直挂着，直到答完（比轮播有用得多）
    KeepAlive.pulseCapsule([
      '需要确认 · ' + this.pendingInteractions.size,
      this.currentSessionTitle.length > 0 ? this.currentSessionTitle : 'DSH 远程'
    ], '#F5B93F', 0);
  }

  private forgetInteraction(key: string): void {
    if (key.length === 0) {
      return;
    }
    this.pendingInteractions.delete(key);
    // 答完/失效就别再提醒：按这条交互自己的通知 id 撤销，别把并发的其它提醒一起撤掉。
    this.notifiedInteractions.delete(key);
    this.cancelAttentionNoticeFor(key);
    if (this.pendingInteractions.size === 0) {
      KeepAlive.clearCapsulePulse();
    } else {
      KeepAlive.pulseCapsule([
        '需要确认 · ' + this.pendingInteractions.size,
        this.currentSessionTitle.length > 0 ? this.currentSessionTitle : 'DSH 远程'
      ], '#F5B93F', 0);
    }
  }

  /**
   * 会话(重)开、重连之后把还没作答的审批/提问补回聊天。
   * 上游在 client-core 的 `republishPendingSessionInteractions` 里做的是同一件事；
   * 我们的重连会新建客户端实例，所以帧还额外存在这一层，避免断线期间到达的审批凭空消失。
   */
  /** 本轮补发的帧里，哪些是断线前到的（主机很可能已经作废）。 */
  private replayHints: Map<string, string> = new Map<string, string>();

  /** 通知点击带过来的会话 id：界面把它切过去之后再清空。 */
  requestOpenSession(sessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    this.pendingOpenSessionId = sessionId;
    this.notify();
  }

  /** 系统分享 / 拖拽送来的内容先攒着（多次会合并），聊天页同步时取走。 */
  pushExternalInput(input: ExternalInput): void {
    if (input.text.length > 0) {
      this.pendingExternalInput.text = this.pendingExternalInput.text.length > 0
        ? this.pendingExternalInput.text + '\n' + input.text : input.text;
    }
    if (input.images.length > 0) {
      this.pendingExternalInput.images = this.pendingExternalInput.images.concat(input.images);
    }
    if (input.files.length > 0) {
      this.pendingExternalInput.files = this.pendingExternalInput.files.concat(input.files);
    }
    this.notify();
  }

  hasExternalInput(): boolean {
    return this.pendingExternalInput.text.length > 0 || this.pendingExternalInput.images.length > 0
      || this.pendingExternalInput.files.length > 0;
  }

  /** 取走外部内容（取完即清）。 */
  consumeExternalInput(): ExternalInput {
    const taken: ExternalInput = this.pendingExternalInput;
    this.pendingExternalInput = new ExternalInput();
    return taken;
  }

  /** 快捷方式「新建会话」。 */
  requestNewSession(): void {
    this.pendingNewSessionRequest = true;
    this.notify();
  }

  consumeNewSessionRequest(): boolean {
    const flag: boolean = this.pendingNewSessionRequest;
    this.pendingNewSessionRequest = false;
    return flag;
  }

  /** 快捷方式「待确认」：等收到待确认交互再跳过去（冷启动时交互还没到）。 */
  requestAttentionOpen(): void {
    this.pendingAttentionRequest = true;
    this.notify();
  }

  /** 有待确认交互就返回其中一条的 sessionId 并清掉请求；没有就返回空串（下次再看）。 */
  consumePendingAttentionOpen(): string {
    if (!this.pendingAttentionRequest) {
      return '';
    }
    let sessionId: string = '';
    this.pendingInteractions.forEach((pending: PendingInteraction) => {
      if (sessionId.length > 0) {
        return;
      }
      sessionId = jsonStr(pending.frame.payload, 'sessionId', '');
    });
    if (sessionId.length === 0) {
      return '';
    }
    this.pendingAttentionRequest = false;
    return sessionId;
  }

  /** 取一次待打开的会话（取完即清，避免重复跳转）。 */
  consumePendingOpenSession(): string {
    const id: string = this.pendingOpenSessionId;
    this.pendingOpenSessionId = '';
    return id;
  }

  /**
   * —— 跨设备流转（鸿蒙「应用接续」）——
   * 源端把「现在在哪台主机、哪条会话」摊成 want 参数交出去；
   * 目标端的 App 被拉起时从 want 里读回来，自动连那台主机并打开那条会话。
   * 连接本身还是走 Host，不做状态复制——所以两台设备看到的永远是同一份会话。
   */
  private handoffSessionId: string = '';
  private handoffHostId: string = '';
  private handoffHostName: string = '';
  private handoffTimer: number = -1;
  private handoffTries: number = 0;

  /** 源端：手里有没有值得交出去的上下文（连上主机就算，哪怕还没开会话）。 */
  continueReady(): boolean {
    return this.connectedDeviceId.length > 0 || this.keepAliveDeviceId.length > 0;
  }

  /**
   * 源端：接续参数。键名固定，两端版本要一致。
   * 会话 id 允许为空：那说明这边还停在会话列表，交出去的只是「这台主机」，
   * 对面接上后落在同一台主机的会话列表里——**绝不能因为没开会话就拒绝流转**，
   * 那正是系统弹「流转失败」的原因（Continuation: app reject）。
   */
  continuePayload(): Record<string, Object> | undefined {
    const hostId: string = this.connectedDeviceId.length > 0
      ? this.connectedDeviceId : this.keepAliveDeviceId;
    if (hostId.length === 0) {
      return undefined;
    }
    const sessionId: string = this.currentSessionId.length > 0
      ? this.currentSessionId : this.pendingOpenSessionId;
    const payload: Record<string, Object> = {};
    payload['dshHost'] = hostId;
    payload['dshHostName'] = this.connectedHostDisplayName();
    payload['dshSession'] = sessionId;
    payload['dshTitle'] = this.currentSessionTitle;
    return payload;
  }

  /** 目标端：接住流转参数，然后追着把会话接起来。 */
  applyHandoff(params: Record<string, Object> | undefined): void {
    if (params === undefined) {
      return;
    }
    const sessionId: string = jsonStr(params, 'dshSession', '');
    if (jsonStr(params, 'dshHost', '').length === 0) {
      return;
    }
    this.handoffHostId = jsonStr(params, 'dshHost', '');
    this.handoffHostName = jsonStr(params, 'dshHostName', '');
    this.handoffSessionId = sessionId;
    LinkLog.write('life', '流转进来：host=' + this.handoffHostId
      + ' session=' + sessionId.slice(0, 8) + ' title=' + jsonStr(params, 'dshTitle', ''));
    this.startHandoffPursuit();
  }

  private startHandoffPursuit(): void {
    if (this.handoffSessionId.length === 0 || this.handoffTimer >= 0) {
      return;
    }
    this.handoffTries = 0;
    this.handoffTimer = setInterval(() => {
      this.stepHandoff().catch(() => undefined);
    }, 1500);
    setTimeout(() => {
      this.stepHandoff().catch(() => undefined);
    }, 500);
  }

  private stopHandoffPursuit(): void {
    if (this.handoffTimer >= 0) {
      clearInterval(this.handoffTimer);
      this.handoffTimer = -1;
    }
    this.handoffSessionId = '';
  }

  /** 每 1.5 秒推进一次：等到设备页或已连上，就把那条会话打开；40 秒不成就放弃并说明。 */
  private async stepHandoff(): Promise<void> {
    const sessionId: string = this.handoffSessionId;
    if (sessionId.length === 0) {
      this.stopHandoffPursuit();
      return;
    }
    this.handoffTries += 1;
    if (this.handoffTries > 26) {
      const hostName: string = this.handoffHostName.length > 0 ? this.handoffHostName : '主机';
      this.stopHandoffPursuit();
      this.errorMsg = '流转没能接上：' + hostName + ' 不在线，或这台设备还没登录同一账号';
      this.notify();
      return;
    }
    if (this.phase === PHASE_CHAT) {
      if (this.connectedDeviceId !== this.handoffHostId) {
        // 连着的是别的主机：换过去（流转就是要换那台）
        LinkLog.write('life', '流转：从主机 ' + this.connectedDeviceId + ' 切到 ' + this.handoffHostId);
        this.keepAliveToDevices();
        return;
      }
      if (sessionId.length === 0 || this.currentSessionId === sessionId) {
        this.stopHandoffPursuit();
        return;
      }
      this.requestOpenSession(sessionId);
      LinkLog.write('life', '流转：已请求打开会话 ' + sessionId.slice(0, 10));
      this.stopHandoffPursuit();
      return;
    }
    if (this.phase !== PHASE_DEVICES) {
      return;
    }
    // 设备页：找到源端那台主机就直连，找不到先刷新列表
    let target: RemoteHostDevice | undefined = undefined;
    for (const device of this.devices) {
      if (device.deviceId === this.handoffHostId) {
        target = device;
        break;
      }
    }
    if (target === undefined) {
      if (this.handoffTries % 4 === 0) {
        await this.refreshDevices();
      }
      return;
    }
    LinkLog.write('life', '流转：连上主机 ' + target.deviceId
      + (sessionId.length > 0 ? ' 并打开会话' : '（只交出了主机）'));
    await this.connectDevice(target.deviceId);
    if (sessionId.length > 0) {
      this.requestOpenSession(sessionId);
    }
    this.stopHandoffPursuit();
  }

  /** 所有会话里还没作答的审批/提问总数（界面据此决定要不要刷新等待时长）。 */
  pendingInteractionCount(): number {
    return this.pendingInteractions.size;
  }

  /** 该会话里还没作答的审批/提问数量（会话列表的「待确认」角标用）。 */
  pendingConfirmationCount(sessionId: string): number {
    if (sessionId.length === 0) {
      return 0;
    }
    let count: number = 0;
    this.pendingInteractions.forEach((pending: PendingInteraction) => {
      if (jsonStr(pending.frame.payload, 'sessionId', '') === sessionId) {
        count += 1;
      }
    });
    return count;
  }

  private replayPendingInteractions(harness: HarnessAlphaClient, sessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    const now: number = Date.now();
    const frames: HarnessClientFrame[] = [];
    const stale: string[] = [];
    this.pendingInteractions.forEach((pending: PendingInteraction, key: string) => {
      const verdict: ReplayVerdict = classifyPending(pending.at, 0, now, PENDING_INTERACTION_TTL_MS);
      if (verdict.expired) {
        stale.push(key);
        return;
      }
      if (jsonStr(pending.frame.payload, 'sessionId', '') !== sessionId) {
        return;
      }
      frames.push(pending.frame);
    });
    for (const key of stale) {
      this.pendingInteractions.delete(key);
      this.notifiedInteractions.delete(key);
      // 过期的交互如果在后台提醒过，也把那条具体通知撤掉。
      this.cancelAttentionNoticeFor(key);
    }
    if (frames.length === 0) {
      return;
    }
    this.replayHints.clear();
    for (const frame of frames) {
      const key: string = jsonStr(frame.payload, 'type', '') === 'question/requested'
        ? frame.rpcId : jsonStr(frame.payload, 'approvalId', '');
      if (key.length === 0) {
        continue;
      }
      const pending: PendingInteraction | undefined = this.pendingInteractions.get(key);
      if (pending !== undefined) {
        const verdict: ReplayVerdict = classifyPending(pending.at, this.connectedAt, Date.now(),
          PENDING_INTERACTION_TTL_MS);
        if (verdict.crossConnection && verdict.hint.length > 0) {
          this.replayHints.set(key, verdict.hint);
        }
      }
    }
    harness.restorePendingInteractions(frames);
    const count: number = harness.republishPendingSessionInteractions(sessionId);
    this.replayHints.clear();
    logInfo('replay pending interactions session=' + sessionId + ' n=' + count);
    if (count > 0) {
      // 诊断页里能对上「手机上看到几张卡」与「客户端补发了几张」，对不上就是主机侧丢了。
      LinkLog.write('replay', '补发 ' + count + ' 条待确认（会话 ' + sessionId.slice(0, 8) + '）');
    }
  }

  private handleFrame(frame: HarnessClientFrame): void {
    const payload: Record<string, Object> = frame.payload;
    const type: string = jsonStr(payload, 'type', '');
    if (type === 'session/event') {
      this.applyEventPayload(payload);
      return;
    }
    if (type === 'approval/requested') {
      const sessionId: string = jsonStr(payload, 'sessionId', '');
      // 先记下来再看是不是当前会话：审批可能在你翻别的会话/刚重连时到达，
      // 以前这种帧直接丢掉，界面上就永远不会出现，也就没法在 dsh-remote 里点。
      const matches: boolean = sessionId.length === 0 || sessionId === this.currentSessionId;
      logInfo('approval/requested id=' + jsonStr(payload, 'approvalId', '')
        + ' 当前会话=' + (matches ? '是' : '否（先暂存）'));
      this.rememberInteraction(jsonStr(payload, 'approvalId', ''), frame);
      const approvalKey: string = jsonStr(payload, 'approvalId', '').length > 0
        ? jsonStr(payload, 'approvalId', '') : frame.rpcId;
      this.publishAttentionNotice('需要确认',
        (jsonStr(payload, 'toolName', '工具') + ' 请求更高权限').slice(0, 60),
        approvalKey, APPROVAL_NOTICE_BASE, sessionId);
      if (matches) {
        // 补发提示按 approvalId 索引；通知 id 的 key 在拿不到 approvalId 时退回 rpcId。
        const approvalHintKey: string = jsonStr(payload, 'approvalId', '');
        const hintValue: string | undefined = this.replayHints.get(approvalHintKey);
        const hint: string = hintValue !== undefined ? hintValue : '';
        this.messages = addApproval(this.messages, payload, frame.rpcId, hint);
        this.notify();
      }
      return;
    }
    if (type === 'approval/resolved') {
      this.forgetInteraction(jsonStr(payload, 'approvalId', ''));
      this.messages = resolveApproval(this.messages, payload);
      this.notify();
      return;
    }
    if (type === 'question/requested') {
      const sessionId: string = jsonStr(payload, 'sessionId', '');
      this.rememberInteraction(frame.rpcId, frame);
      this.publishAttentionNotice('需要回答', '主机在等你的选择', frame.rpcId,
        QUESTION_NOTICE_BASE, sessionId);
      if (sessionId.length === 0 || sessionId === this.currentSessionId) {
        const questionHintValue: string | undefined = this.replayHints.get(frame.rpcId);
        const questionHint: string = questionHintValue !== undefined ? questionHintValue : '';
        this.messages = addQuestion(this.messages, payload, frame.rpcId, questionHint);
        this.notify();
      }
      return;
    }
    if (type === 'question/resolved') {
      this.forgetInteraction(jsonStr(payload, 'questionRpcId', ''));
      this.messages = resolveQuestion(this.messages, payload);
      this.notify();
      return;
    }
    if (type === 'stream/closed') {
      const reason: string = jsonStr(payload, 'reason', '');
      const failure: Record<string, Object> | undefined = asRecord(payload['error']);
      const code: string = failure !== undefined ? jsonStr(failure, 'code', '') : '';
      const message: string = failure !== undefined ? jsonStr(failure, 'message', '') : '';
      // 传输层自己断的（TRANSPORT_CLOSED/CLIENT_CLOSED）交给重连提示，别在聊天里再糊一条；
      // 业务失败（上下文超窗、提示被主机拒绝等）以前是彻底静默的，这里必须说出来。
      const transportLevel: boolean = code === 'TRANSPORT_CLOSED' || code === 'CLIENT_CLOSED'
        || code === 'CONNECTION_FAILED';
      if (reason === 'failed' && !transportLevel && message.length > 0) {
        if (looksLikeContextOverflow(code, message)) {
          this.messages = appendNotice(this.messages, 'stream:context',
            '上下文已超出模型窗口，这一轮没有执行',
            'error', '先压缩上下文（/compact）再重新发送，或新开一个会话', '/compact', Date.now());
        } else {
          this.messages = appendNotice(this.messages, 'stream:error:' + code, '本轮失败',
            'error', code.length > 0 ? code + ' · ' + message : message, '', Date.now());
        }
      }
      this.handleDisconnect();
    }
  }

  private applyEventPayload(payload: Record<string, Object>): void {
    const raw: Object | undefined = payload['event'];
    if (raw instanceof HarnessSessionEvent) {
      this.applySessionEventDirect(raw);
      return;
    }
    const record: Record<string, Object> | undefined = asRecord(raw);
    if (record !== undefined) {
      this.applySessionEventDirect(eventFromRecord(record));
    }
  }

  private applySessionEventDirect(event: HarnessSessionEvent): void {
    if (event.type.length === 0) {
      return;
    }
    // 步数：每次工具调用算一步，用于「本轮 12 步 · 1m20s」这样的摘要
    if (event.type.indexOf('tool/') === 0) {
      this.turnSteps += 1;
      // 有工具开始跑：鱼娘立刻说「正在敲代码」之类的，比等状态轮换更有互动感
      if (event.type === 'tool/call') {
        const data: Record<string, Object> | undefined = asRecord(event.data);
        const name: string = data === undefined ? '' : jsonStr(data, 'name',
          jsonStr(data, 'toolName', '')).toLowerCase();
        const coding: boolean = name.indexOf('write') >= 0 || name.indexOf('edit') >= 0
          || name.indexOf('patch') >= 0 || name.indexOf('bash') >= 0
          || name.indexOf('shell') >= 0 || name.indexOf('apply') >= 0;
        this.sayPet(coding ? '正在敲代码，马上好' : '让我想想…', 6000);
      }
    }
    this.messages = applySessionEvent(this.messages, event);
    if (event.type === 'user/message') {
      // 主机确认收到了一条用户消息：这条 rpcId 对应的失败尝试和队列项都该结算了。
      const data: Record<string, Object> = asRecord(event.data) ?? {};
      const rpcId: string = messageRequestRpcId(data);
      if (rpcId.length > 0) {
        this.confirmPrompt(this.currentSessionId, rpcId);
        for (const session of this.sessions) {
          if (session.sessionId === this.currentSessionId) {
            session.queued = session.queued.filter(prompt => prompt.rpcId !== rpcId);
          }
        }
      }
    }
    if (event.type === 'user/message' || event.type === 'turn/end') {
      this.scheduleImageHydration();
    }
    if (event.type === 'permission/preset') {
      // 主机确认后的权威值：/permission 命令也会推这个事件
      const preset: string = jsonStr(event.data, 'preset', '');
      if (preset.length > 0) {
        this.permissionPreset = preset;
      }
    }
    if (event.type === 'turn/start') {
      this.generating = true;
      this.turnStartedAt = Date.now();
      this.turnSteps = 0;
      this.lastTurnSummary = '';
      this.longTaskSaid = false;
      KeepAlive.clearCapsulePulse();
      this.sayPet('收到，马上办！', 3000);
    } else if (event.type === 'turn/end') {
      this.generating = false;
      const elapsed: number = this.turnStartedAt > 0 ? Date.now() - this.turnStartedAt : 0;
      const usage: string = this.turnUsageText(event.data);
      this.lastTurnSummary = (this.turnSteps > 0 ? this.turnSteps + ' 步 · ' : '')
        + (elapsed > 0 ? AppRuntime.durationText(elapsed) : '')
        + (usage.length > 0 ? ' · ' + usage : '');
      this.turnStartedAt = 0;
      this.petDoneAt = Date.now();
      const reason: string = jsonStr(event.data, 'reason', '');
      if (reason.length > 0 && reason.indexOf('cancel') < 0) {
        this.sayPet('哎呀，报错了…', 8000);
      } else {
        this.sayPet('完工啦，好开心！', 7000);
      }
      // 实况窗插播一条「完成」：手机锁屏/后台时胶囊直接亮绿，12 秒后回到常规轮播
      KeepAlive.pulseCapsule([
        '完成 · ' + (elapsed > 0 ? AppRuntime.durationText(elapsed) : '刚刚'),
        this.currentSessionTitle.length > 0 ? this.currentSessionTitle : 'DSH 远程'
      ], '#34D399', 12000);
      // 一轮结束后刷新上下文占用（不阻塞 UI）。
      this.refreshProjections().catch(() => undefined);
      // 后台时给一条完成提醒；前台不打扰
      this.publishCompletionNotice('DSH 远程', '「' + (this.currentSessionTitle.length > 0 ? this.currentSessionTitle : '当前会话') + '」这一轮已完成');
    }
    this.notify();
  }
}

let runtimeInstance: AppRuntime | undefined = undefined;

export function getAppRuntime(): AppRuntime {
  if (runtimeInstance === undefined) {
    runtimeInstance = new AppRuntime();
  }
  return runtimeInstance;
}

/** 在投影值里找上下文占用百分比；找不到返回 0。 */
function findPercent(source: Record<string, Object>): number {
  for (const key of Object.keys(source)) {
    const value: Object | undefined = source[key];
    const record: Record<string, Object> | undefined = asRecord(value);
    if (record === undefined) {
      continue;
    }
    const percent: number = jsonNum(record, 'percent', 0);
    if (percent > 0) {
      return percent;
    }
    const used: number = jsonNum(record, 'usedTokens', 0);
    const limit: number = jsonNum(record, 'contextWindow', 0);
    if (used > 0 && limit > 0) {
      return Math.round((used / limit) * 100);
    }
  }
  return 0;
}

/** 一个可选的模型（provider + model）。 */
export class ModelOption {
  provider: string = '';
  model: string = '';
  name: string = '';
  description: string = '';
  /** 该模型支持的推理等级 id；空表示不支持。 */
  efforts: string[] = [];
}

/** 一条斜杠命令候选。 */
export class SlashCommand {
  name: string = '';
  description: string = '';
}

/** 主机没有给清单时的内置候选（按 DSH 官方命令集）。 */
function builtinSlashCommands(): SlashCommand[] {
  const names: string[] = ['compact', 'permission', 'model', 'plan', 'goal', 'feedback', 'export'];
  const labels: string[] = ['压缩上下文', '切换权限预设', '选择模型', '计划模式', '长期目标', '反馈', '导出会话日志'];
  const out: SlashCommand[] = [];
  for (let i = 0; i < names.length; i++) {
    const entry: SlashCommand = new SlashCommand();
    entry.name = '/' + names[i];
    entry.description = labels[i];
    out.push(entry);
  }
  return out;
}

export /** 真实承载（用于区分「换网」和「网络刚恢复」）。 */
/** 形如 sk-xxx / ghp_xxx / Bearer xxx / 长 hex 的片段，展示时打码。 */
const SECRET_PATTERNS: RegExp[] = [
  /sk-[A-Za-z0-9_-]{12,}/g,
  /ghp_[A-Za-z0-9]{20,}/g,
  /github_pat_[A-Za-z0-9_]{20,}/g,
  /(Bearer\s+)[A-Za-z0-9._-]{16,}/g,
  /\b[A-Fa-f0-9]{32,}\b/g
];

/** 把文本里像密钥的片段打码，返回新文本（原文不动，供「看原文」用）。 */
export function maskSecrets(text: string): string {
  if (text.length === 0) {
    return text;
  }
  let out: string = text;
  for (const pattern of SECRET_PATTERNS) {
    out = out.replace(pattern, (match: string, prefix: string | undefined): string => {
      const head: string = typeof prefix === 'string' && prefix.length > 0 ? prefix : '';
      const body: string = match.slice(head.length);
      const tail: string = body.length > 4 ? body.slice(body.length - 4) : '';
      return head + '•••• ' + tail;
    });
  }
  return out;
}

function isRealBearer(label: string): boolean {
  return label === 'Wi-Fi' || label === '移动数据' || label === '有线网络';
}

export function errorMessage(error: Object): string {
  if (error instanceof RemoteGatewayError) {
    return friendlyCode(error.code, error.message);
  }
  if (error instanceof RemoteClientError) {
    return friendlyCode(error.code, error.message);
  }
  if (error instanceof RemoteApiError) {
    const remote: string = error.serverMessage;
    if (remote.length > 0) {
      return remote;
    }
    return friendlyCode(error.code, error.message);
  }
  if (error instanceof Error) {
    return error.message.length > 0 ? error.message : '操作失败';
  }
  return '操作失败';
}

/**
 * 这次失败是不是「主机上根本没有这条 RPC」。
 *
 * 用于智能体团队开关：有的 Host 有 `agentTeam` 投影但插件/内核版本还没实现
 * `agentTeams/setEnabled`，第一次点开关失败后应降级成「主机不支持」，而不是一直报错。
 */
function agentTeamEndpointMissing(error: Object): boolean {
  let code: string = '';
  if (error instanceof RemoteGatewayError) {
    code = error.code;
  } else if (error instanceof RemoteClientError) {
    code = error.code;
  } else {
    return false;
  }
  const upper: string = code.toUpperCase();
  if (upper === 'METHOD_NOT_ALLOWED' || upper === 'METHOD_NOT_FOUND' || upper === 'FEATURE_NOT_SUPPORTED'
    || upper === 'NOT_FOUND' || upper === 'UNSUPPORTED' || upper === 'ENDPOINT_NOT_FOUND') {
    return true;
  }
  const text: string = errorMessage(error).toLowerCase();
  return text.indexOf('not allowed') >= 0 || text.indexOf('not found') >= 0
    || text.indexOf('not support') >= 0 || text.indexOf('unknown endpoint') >= 0;
}

/** Re-throw helper: catch-clause values have no type, wrap them in a real Error first. */
function asError(error: Object): Error {
  if (error instanceof Error) {
    return error;
  }
  return new Error(String(error));
}

/**
 * 是否是「传输层坏了」这一类失败（可以靠换链路恢复），而不是主机业务拒绝。
 * 覆盖：RPC 超时 / 发送失败、通道已关闭、连接失败、链路静默判死。
 */
function isTransportFailure(error: Object): boolean {
  if (error instanceof RemoteGatewayError || error instanceof RemoteClientError) {
    const code: string = error.code;
    if (code === 'TRANSPORT_CLOSED' || code === 'CONNECTION_FAILED' || code === 'TIMEOUT'
      || code === 'transport_closed' || code === 'timeout' || code === 'closed') {
      return true;
    }
  }
  const text: string = errorMessage(error).toLowerCase();
  return text.indexOf('timed out') >= 0 || text.indexOf('send failed') >= 0
    || text.indexOf('not been authorized') >= 0 || text.indexOf('relay connection') >= 0
    || text.indexOf('连接已断开') >= 0 || text.indexOf('链路静默') >= 0
    || text.indexOf('transport') >= 0 || text.indexOf('closed') >= 0;
}

/**
 * 这次失败是不是「这条线路本身到不了」——比 isTransportFailure 宽一点。
 *
 * 它只用在网关缓存作废判断上：pro 网关 DNS 解析不了 / TLS 挂了 / 连接被拒时，
 * 报的是 `CONNECTION_FAILED` +「无法连接服务器：…」，按 isTransportFailure 的字面量
 * 是匹配不上的，但那恰恰说明「缓存里那条线路不通」，必须回退标准地址。
 * 不去改 isTransportFailure：它在「复用连接后要不要重连」等地方有自己的语义，别顺手放大。
 */
function isRouteFailure(error: Object): boolean {
  if (isTransportFailure(error)) {
    return true;
  }
  if (error instanceof RemoteApiError && error.code === 'CONNECTION_FAILED') {
    return true;
  }
  const text: string = errorMessage(error).toLowerCase();
  return text.indexOf('无法连接服务器') >= 0 || text.indexOf('connection failed') >= 0
    || text.indexOf('websocket') >= 0 || text.indexOf('dns') >= 0;
}

/** True when the Server rejected our credentials (as opposed to a network/transport fault). */
function isAuthError(error: Object): boolean {
  if (error instanceof RemoteApiError) {
    return error.code === 'AUTH_INVALID' || error.code === 'AUTH_REQUIRED'
      || error.code === 'TOKEN_EXPIRED' || error.status === 401;
  }
  if (error instanceof RemoteGatewayError) {
    return error.code === 'AUTH_INVALID' || error.code === 'AUTH_REQUIRED';
  }
  return false;
}

function friendlyCode(code: string, fallback: string): string {
  if (code === 'CONNECTION_FAILED') {
    return fallback.length > 0 ? fallback : '无法连接服务器';
  }
  if (code === 'TOKEN_EXPIRED') {
    return '登录状态已过期，正在重新连接…';
  }
  if (code === 'DEVICE_REVOKED') {
    return '此设备已被服务器移除，请重新登录';
  }
  if (code === 'AUTH_REQUIRED' || code === 'AUTH_INVALID') {
    return '登录已过期，请重新登录';
  }
  if (code === 'RPC_TIMEOUT' || code === 'STREAM_TIMEOUT') {
    return '请求超时，请重试';
  }
  if (code === 'TRANSPORT_CLOSED') {
    return '连接已关闭';
  }
  if (code === 'RATE_LIMITED') {
    return '请求过于频繁，请稍后再试';
  }
  if (code === 'CONTEXT_WINDOW_EXCEEDED' || code === 'CONTEXT_LENGTH_EXCEEDED'
    || code === 'CONTEXT_OVERFLOW') {
    return '上下文已超出模型窗口，请先压缩上下文（/compact）再试';
  }
  if (code === 'DEVICE_NOT_FOUND') {
    return '设备不存在';
  }
  if (code === 'FEATURE_NOT_SUPPORTED') {
    return '主机不支持远程访问';
  }
  if (code === 'METHOD_NOT_FOUND') {
    return '主机不支持该功能';
  }
  return fallback;
}

function compareDevices(a: RemoteHostDevice, b: RemoteHostDevice): number {
  if (a.online !== b.online) {
    return a.online ? -1 : 1;
  }
  return b.lastSeenAt - a.lastSeenAt;
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

function sortSessions(sessions: HarnessRemoteSession[]): HarnessRemoteSession[] {
  const sorted: HarnessRemoteSession[] = sessions.slice();
  sorted.sort((a: HarnessRemoteSession, b: HarnessRemoteSession): number => {
    return b.updatedAt - a.updatedAt;
  });
  return sorted;
}

function sessionTitle(session: HarnessRemoteSession): string {
  const title: string = session.title.trim();
  if (title.length > 0) {
    return title;
  }
  if (session.blank) {
    return '新会话';
  }
  return `会话 ${session.sessionId.substring(0, 8)}`;
}

function cloneItem(item: ChatItem): ChatItem {
  const copy: ChatItem = new ChatItem();
  copy.id = item.id;
  copy.kind = item.kind;
  copy.role = item.role;
  copy.text = item.text;
  copy.reasoning = item.reasoning;
  copy.streaming = item.streaming;
  copy.requestRpcId = item.requestRpcId;
  copy.sessionId = item.sessionId;
  copy.timestamp = item.timestamp;
  copy.toolName = item.toolName;
  copy.toolState = item.toolState;
  copy.summary = item.summary;
  copy.approvalId = item.approvalId;
  copy.approvalOutcome = item.approvalOutcome;
  copy.frameRpcId = item.frameRpcId;
  copy.reason = item.reason;
  copy.questions = item.questions.slice();
  copy.questionOutcome = item.questionOutcome;
  copy.questionPage = item.questionPage;
  copy.rev = item.rev;
  copy.noticeKind = item.noticeKind;
  copy.actionCommand = item.actionCommand;
  copy.staleHint = item.staleHint;
  copy.fileNames = item.fileNames.slice();
  copy.sendState = item.sendState;
  copy.images = item.images.slice();
  copy.imageAttachmentIds = item.imageAttachmentIds.slice();
  copy.imageRefs = item.imageRefs.slice();
  copy.files = item.files.slice();
  return copy;
}

/** Fold a native history window into ordered chat items. */
/** 导出用：MM-DD HH:MM（时间为 0 时给空串）。 */
function formatStamp(timestamp: number): string {
  if (timestamp <= 0) {
    return '—';
  }
  const date: Date = new Date(timestamp);
  const pad = (value: number): string => (value < 10 ? '0' + value : '' + value);
  return pad(date.getMonth() + 1) + '-' + pad(date.getDate()) + ' '
    + pad(date.getHours()) + ':' + pad(date.getMinutes());
}

/** 多行文本压成一行，导出工具摘要用。 */
function firstLineOf(text: string): string {
  const cut: number = text.indexOf('\n');
  const line: string = cut >= 0 ? text.substring(0, cut) : text;
  return line.length > 120 ? line.substring(0, 120) + '…' : line;
}

/** 一页历史里最早的事件 seq（没有有效 seq 时返回 -1）。 */
function oldestSeqOf(entries: HarnessHistoryEntry[]): number {
  let oldest: number = -1;
  for (const entry of entries) {
    if (entry.event.seq > 0 && (oldest < 0 || entry.event.seq < oldest)) {
      oldest = entry.event.seq;
    }
  }
  return oldest;
}

function foldHistory(entries: HarnessHistoryEntry[]): ChatItem[] {
  let items: ChatItem[] = [];
  for (const entry of entries) {
    items = applySessionEvent(items, entry.event);
  }
  return items;
}

/** Apply one native Harness session event to the transcript, stamping its sequence. */
function applySessionEvent(items: ChatItem[], event: HarnessSessionEvent): ChatItem[] {
  const next: ChatItem[] = applySessionEventInner(items, event);
  if (next.length === 0 || event.seq <= 0) {
    return next;
  }
  const last: ChatItem = next[next.length - 1];
  if (last.seq === event.seq) {
    return next;
  }
  const stamped: ChatItem = cloneItem(last);
  stamped.seq = event.seq;
  const out: ChatItem[] = next.slice();
  out[out.length - 1] = stamped;
  return out;
}

function applySessionEventInner(items: ChatItem[], event: HarnessSessionEvent): ChatItem[] {
  const data: Record<string, Object> = event.data;
  if (event.type === 'turn/start') {
    return settleTurn(items);
  }
  if (event.type === 'turn/end') {
    // 失败的一轮必须让用户看见：turn/end 的 reason.kind === 'error' 带着结构化失败
    // （上下文超窗就是 code=CONTEXT_WINDOW_EXCEEDED），以前这里只 settleTurn，手机上什么都没有。
    return appendTurnFailure(settleTurn(items), data, event.time);
  }
  if (event.type === 'user/message') {
    return addUserMessage(items, data, event.time);
  }
  if (event.type === 'assistant/message') {
    return addAssistantMessage(items, data, event.time);
  }
  if (event.type === 'assistant/chunk') {
    return applyAssistantChunk(items, data, event.time);
  }
  if (event.type === 'tool/call') {
    return applyToolEvent(items, data, event.time, 'running');
  }
  if (event.type === 'tool/result') {
    return applyToolEvent(items, data, event.time, 'finished');
  }
  return items;
}

/** A closed turn must not leave stale streams, running tools or pending cards. */
function settleTurn(items: ChatItem[]): ChatItem[] {
  if (items.length === 0) {
    return items;
  }
  const next: ChatItem[] = [];
  let changed: boolean = false;
  for (const item of items) {
    if (item.kind === 'assistant' && item.streaming) {
      const settled: ChatItem = cloneItem(item);
      settled.streaming = false;
      settled.rev += 1;
      next.push(settled);
      changed = true;
    } else if (item.kind === 'tool' && item.toolState === 'running') {
      const settled: ChatItem = cloneItem(item);
      settled.toolState = 'failed';
      settled.rev += 1;
      next.push(settled);
      changed = true;
    } else if (item.kind === 'approval' && item.approvalOutcome.length === 0) {
      const settled: ChatItem = cloneItem(item);
      settled.approvalOutcome = 'unavailable';
      settled.rev += 1;
      next.push(settled);
      changed = true;
    } else if (item.kind === 'question' && item.questionOutcome.length === 0) {
      const settled: ChatItem = cloneItem(item);
      settled.questionOutcome = 'cancelled';
      settled.rev += 1;
      next.push(settled);
      changed = true;
    } else {
      next.push(item);
    }
  }
  return changed ? next : items;
}

/**
 * 把 turn/end 的结束原因摊成一条可见提示。
 *
 * DSH 的失败轮是 `turn/end{reason:{kind:'error',error:{message,code}}}`；上下文超窗的
 * code 是 `CONTEXT_WINDOW_EXCEEDED`（见 @deepseek-ai/dsh-llm）。以前客户端只做 settleTurn，
 * 于是「上下文超限」在手机上完全静默——这条提示补的就是那个洞。
 */
function appendTurnFailure(items: ChatItem[], data: Record<string, Object>, time: number): ChatItem[] {
  // reason 有几种历史形态：{kind:'error', error:{code,message}}（DSH 原生）、
  // {kind:'error', failure:{...}}（pi 后端）、以及裸字符串 'error' / 'failed'。
  const raw: Object | undefined = data['reason'];
  let kind: string = '';
  let failure: Record<string, Object> | undefined = undefined;
  const reason: Record<string, Object> | undefined = asRecord(raw);
  if (reason !== undefined) {
    kind = jsonStr(reason, 'kind', '');
    failure = asRecord(reason['error']);
    if (failure === undefined) {
      failure = asRecord(reason['failure']);
    }
  } else if (typeof raw === 'string') {
    kind = raw;
  }
  if (kind === 'max-tokens') {
    return appendNotice(items, 'turn-end:max-tokens', '本轮输出达到模型上限，内容被截断',
      'warn', '输出达到上限，可以让我继续或拆小一点', '', time);
  }
  if (kind !== 'error' && kind !== 'failed') {
    return items;
  }
  const code: string = failure !== undefined ? jsonStr(failure, 'code', '') : '';
  const message: string = failure !== undefined ? jsonStr(failure, 'message', '') : '';
  if (code.length === 0 && message.length === 0) {
    // 只有裸字符串 reason：至少让用户知道这一轮挂了，别静默
    return appendNotice(items, 'turn-end:bare', '本轮失败', 'error', '主机没有给出失败原因',
      '', time);
  }
  if (looksLikeContextOverflow(code, message)) {
    return appendNotice(items, 'turn-end:context', '上下文已超出模型窗口，这一轮没有执行',
      'error', '先压缩上下文（/compact）再重新发送，或新开一个会话', '/compact', time);
  }
  const detail: string = message.length > 0 ? message : (code.length > 0 ? code : '未知原因');
  const hint: string = code.length > 0 ? code + ' · ' + detail : detail;
  return appendNotice(items, 'turn-end:error:' + code, '本轮失败', 'error', hint, '', time);
}

/** 上下文超窗的判据：结构化 code 与会话里常见的英文原文，两头都认。 */
function looksLikeContextOverflow(code: string, message: string): boolean {
  const upper: string = code.toUpperCase();
  if (upper === 'CONTEXT_WINDOW_EXCEEDED' || upper === 'CONTEXT_LENGTH_EXCEEDED'
    || upper === 'CONTEXT_OVERFLOW') {
    return true;
  }
  const text: string = message.toLowerCase();
  return text.indexOf('context_length') >= 0 || text.indexOf('context length') >= 0
    || text.indexOf('context window') >= 0 || text.indexOf('maximum context') >= 0
    || text.indexOf('too long for this model') >= 0 || message.indexOf('上下文超') >= 0;
}

/** 追加一条 notice；同一 id 连续出现时只保留一条，避免重连/重放把聊天刷满。 */
function appendNotice(items: ChatItem[], dedupeKey: string, text: string, noticeKind: string,
  hint: string, actionCommand: string, time: number): ChatItem[] {
  for (let i = items.length - 1; i >= 0 && i >= items.length - 3; i--) {
    const item: ChatItem = items[i];
    if (item.kind === 'notice' && item.id === dedupeKey) {
      return items;
    }
  }
  const created: ChatItem = new ChatItem();
  created.id = dedupeKey;
  created.kind = 'notice';
  created.text = text;
  created.reason = hint;
  created.noticeKind = noticeKind;
  created.actionCommand = actionCommand;
  created.timestamp = time > 0 ? time : Date.now();
  const next: ChatItem[] = items.slice();
  next.push(created);
  return next;
}

function addUserMessage(items: ChatItem[], data: Record<string, Object>, time: number): ChatItem[] {
  if (!isHumanUserMessage(data)) {
    return items;
  }
  const id: string = messageIdOf(data);
  const text: string = messageTextOf(data);
  const attachmentIds: string[] = [];
  const attachmentRefs: string[] = [];
  imageAttachmentsOf(data, attachmentIds, attachmentRefs);
  const files: string[] = fileLabelsOf(data);
  if (!hasVisibleText(text) && attachmentIds.length === 0 && files.length === 0) {
    return items;
  }
  const rpcId: string = messageRequestRpcId(data);
  const next: ChatItem[] = items.slice();
  if (rpcId.length > 0) {
    for (let i = 0; i < next.length; i++) {
      const item: ChatItem = next[i];
      if (item.kind === 'user' && item.requestRpcId === rpcId) {
        const settled: ChatItem = cloneItem(item);
        settled.id = id;
        settled.text = text;
        settled.requestRpcId = rpcId;
        // 主机已经正式收到：排队标记与临时发送状态都该落下，否则这条会继续藏在队列条里。
        settled.queued = false;
        settled.queueItemId = '';
        if (settled.sendState === 'turn-queued' || settled.sendState === 'turn-steer') {
          settled.sendState = '';
        }
        if (attachmentIds.length > 0) {
          settled.imageAttachmentIds = attachmentIds;
          settled.imageRefs = attachmentRefs;
        }
        if (files.length > 0) {
          settled.files = files;
        }
        if (time > 0) {
          settled.timestamp = time;
        }
        settled.rev += 1;
        next[i] = settled;
        return next;
      }
    }
  }
  // 主机回显偶尔不带 rpcId（带附件的消息尤其如此）：按文本 + 时间兜底认领本地那条，
  // 否则同一句话会在聊天里出现两个气泡，看起来像「发了两份」。
  // 回显既可能不带 rpcId，也可能带的是另一个 id：两种情况都按「同文本 + 60 秒内」
  // 认领本地那条乐观气泡，避免同一句出现两个气泡（发图片/文件时最容易撞上）。
  {
    for (let i = next.length - 1; i >= 0; i--) {
      const candidate: ChatItem = next[i];
      if (candidate.kind !== 'user' || candidate.seq > 0 || candidate.id.indexOf('local:') !== 0) {
        continue;
      }
      if (candidate.text !== text) {
        continue;
      }
      if (time > 0 && candidate.timestamp > 0 && Math.abs(time - candidate.timestamp) > 60000) {
        continue;
      }
      const settled: ChatItem = cloneItem(candidate);
      settled.id = id;
      settled.queued = false;
      settled.queueItemId = '';
      if (settled.sendState === 'turn-queued' || settled.sendState === 'turn-steer') {
        settled.sendState = '';
      }
      if (attachmentIds.length > 0) {
        settled.imageAttachmentIds = attachmentIds;
        settled.imageRefs = attachmentRefs;
      }
      if (files.length > 0) {
        settled.files = files;
      }
      if (time > 0) {
        settled.timestamp = time;
      }
      settled.rev += 1;
      next[i] = settled;
      LinkLog.write('submit', '回显无 rpcId，按文本认领 id=' + id.slice(0, 8));
      return next;
    }
  }
  for (const item of next) {
    if (item.id === id) {
      return items;
    }
  }
  const message: ChatItem = new ChatItem();
  message.id = id;
  message.kind = 'user';
  message.role = 'user';
  message.text = text;
  message.requestRpcId = rpcId;
  message.imageAttachmentIds = attachmentIds;
  message.imageRefs = attachmentRefs;
  message.files = files;
  message.timestamp = time > 0 ? time : Date.now();
  next.push(message);
  return next;
}

function addAssistantMessage(items: ChatItem[], data: Record<string, Object>, time: number): ChatItem[] {
  const id: string = messageIdOf(data);
  const text: string = messageTextOf(data);
  const reasoning: string = messageReasoningOf(data);
  const streamId: string = `stream:${stepKeyOf(data)}`;
  const next: ChatItem[] = items.slice();
  let streamIndex: number = -1;
  for (let i = 0; i < next.length; i++) {
    const item: ChatItem = next[i];
    if (item.kind === 'assistant' && item.streaming && item.id === streamId) {
      streamIndex = i;
      break;
    }
  }
  const streamed: ChatItem | undefined = streamIndex >= 0 ? next[streamIndex] : undefined;
  const finalText: string = hasVisibleText(text) ? text
    : streamed !== undefined ? streamed.text : '';
  const finalReasoning: string = hasVisibleText(reasoning) ? reasoning
    : streamed !== undefined ? streamed.reasoning : '';
  if (!hasVisibleText(finalText) && !hasVisibleText(finalReasoning)) {
    if (streamIndex < 0) {
      return items;
    }
    next.splice(streamIndex, 1);
    return next;
  }
  if (streamIndex >= 0) {
    const settled: ChatItem = cloneItem(next[streamIndex]);
    settled.id = id;
    settled.text = finalText;
    settled.reasoning = finalReasoning;
    settled.streaming = false;
    if (time > 0) {
      settled.timestamp = time;
    }
    settled.rev += 1;
    next[streamIndex] = settled;
    return next;
  }
  for (const item of next) {
    if (item.id === id) {
      return items;
    }
  }
  const message: ChatItem = new ChatItem();
  message.id = id;
  message.kind = 'assistant';
  message.role = 'assistant';
  message.text = finalText;
  message.reasoning = finalReasoning;
  message.timestamp = time > 0 ? time : Date.now();
  next.push(message);
  return next;
}

function applyAssistantChunk(items: ChatItem[], data: Record<string, Object>, time: number): ChatItem[] {
  const chunk: Record<string, Object> | undefined = asRecord(data['chunk']);
  if (chunk === undefined) {
    return items;
  }
  const type: string = jsonStr(chunk, 'type', '');
  if (type !== 'text-delta' && type !== 'reasoning-delta') {
    return items;
  }
  const delta: string = jsonStr(chunk, 'text', '');
  if (delta.length === 0) {
    return items;
  }
  const streamId: string = `stream:${stepKeyOf(data)}`;
  const next: ChatItem[] = items.slice();
  let index: number = -1;
  for (let i = 0; i < next.length; i++) {
    const item: ChatItem = next[i];
    if (item.kind === 'assistant' && item.id === streamId) {
      index = i;
      break;
    }
  }
  if (index < 0) {
    if (!hasVisibleText(delta)) {
      return items;
    }
    const created: ChatItem = new ChatItem();
    created.id = streamId;
    created.kind = 'assistant';
    created.role = 'assistant';
    created.text = type === 'text-delta' ? delta : '';
    created.reasoning = type === 'reasoning-delta' ? delta : '';
    created.streaming = true;
    created.timestamp = time > 0 ? time : Date.now();
    next.push(created);
    return next;
  }
  const updated: ChatItem = cloneItem(next[index]);
  if (type === 'reasoning-delta') {
    updated.reasoning = `${updated.reasoning}${delta}`;
  } else {
    updated.text = `${updated.text}${delta}`;
  }
  updated.streaming = true;
  updated.rev += 1;
  next[index] = updated;
  return next;
}

function applyToolEvent(items: ChatItem[], data: Record<string, Object>, time: number,
  state: string): ChatItem[] {
  const message: Record<string, Object> = messageRecord(data);
  const source: Record<string, Object> | undefined = asRecord(message['source']);
  let id: string = source !== undefined ? jsonStr(source, 'callId', '') : '';
  if (id.length === 0) {
    id = jsonStr(data, 'callId', '');
  }
  if (id.length === 0) {
    id = jsonStr(data, 'id', '');
  }
  if (id.length === 0) {
    id = `tool:${randomId()}`;
  }
  const name: string = jsonStr(data, 'name', jsonStr(data, 'toolName', 'Tool'));
  const summary: string = jsonStr(data, 'summary', '');
  const failed: boolean = state === 'finished' && toolResultFailed(data);
  const next: ChatItem[] = items.slice();
  let index: number = -1;
  for (let i = 0; i < next.length; i++) {
    const item: ChatItem = next[i];
    if (item.kind === 'tool' && item.id === id) {
      index = i;
      break;
    }
  }
  if (index < 0) {
    const created: ChatItem = new ChatItem();
    created.id = id;
    created.kind = 'tool';
    created.toolName = name;
    created.toolState = failed ? 'failed' : state;
    created.summary = summary;
    created.text = state === 'running' ? toolCallDetailOf(data) : toolResultDetailOf(data);
    created.timestamp = time > 0 ? time : Date.now();
    next.push(created);
    return next;
  }
  const updated: ChatItem = cloneItem(next[index]);
  if (name !== 'Tool') {
    updated.toolName = name;
  }
  if (summary.length > 0) {
    updated.summary = summary;
  }
  updated.toolState = failed ? 'failed' : state;
  if (state === 'finished') {
    updated.text = toolResultDetailOf(data);
  }
  updated.rev += 1;
  next[index] = updated;
  return next;
}

function addApproval(items: ChatItem[], payload: Record<string, Object>, frameRpcId: string,
  staleHint: string = ''): ChatItem[] {
  const approvalId: string = jsonStr(payload, 'approvalId', '');
  if (approvalId.length === 0) {
    return items;
  }
  const id: string = `approval:${approvalId}`;
  for (const item of items) {
    if (item.id === id) {
      return items;
    }
  }
  const created: ChatItem = new ChatItem();
  created.id = id;
  created.kind = 'approval';
  created.approvalId = approvalId;
  created.sessionId = jsonStr(payload, 'sessionId', '');
  created.toolName = jsonStr(payload, 'toolName', 'Harness');
  created.reason = jsonStr(payload, 'reason', '');
  created.staleHint = staleHint;
  created.frameRpcId = frameRpcId;
  created.timestamp = Date.now();
  const next: ChatItem[] = items.slice();
  next.push(created);
  return next;
}

function resolveApproval(items: ChatItem[], payload: Record<string, Object>): ChatItem[] {
  const approvalId: string = jsonStr(payload, 'approvalId', '');
  const outcome: string = jsonStr(payload, 'outcome', '');
  if (approvalId.length === 0 || outcome.length === 0) {
    return items;
  }
  const next: ChatItem[] = items.slice();
  let changed: boolean = false;
  for (let i = 0; i < next.length; i++) {
    const item: ChatItem = next[i];
    if (item.kind === 'approval' && item.approvalId === approvalId) {
      const updated: ChatItem = cloneItem(item);
      updated.approvalOutcome = outcome;
      updated.rev += 1;
      next[i] = updated;
      changed = true;
    }
  }
  return changed ? next : items;
}

function addQuestion(items: ChatItem[], payload: Record<string, Object>, frameRpcId: string,
  staleHint: string = ''): ChatItem[] {
  const sessionId: string = jsonStr(payload, 'sessionId', '');
  const rawQuestions: Object[] | undefined = asArray(payload['questions']);
  if (sessionId.length === 0 || rawQuestions === undefined || rawQuestions.length === 0) {
    return items;
  }
  const id: string = `question:${frameRpcId.length > 0 ? frameRpcId : randomId()}`;
  const questions: ChatQuestion[] = [];
  for (const raw of rawQuestions) {
    const record: Record<string, Object> | undefined = asRecord(raw);
    if (record === undefined) {
      continue;
    }
    const question: ChatQuestion = new ChatQuestion();
    question.id = jsonStr(record, 'id', '');
    question.question = jsonStr(record, 'question', '');
    question.detail = jsonStr(record, 'detail', '');
    question.header = jsonStr(record, 'header', '');
    question.multiSelect = asBool(record['multiSelect']) === true;
    const rawOptions: Object[] | undefined = asArray(record['options']);
    if (rawOptions !== undefined) {
      for (const rawOption of rawOptions) {
        const optionRecord: Record<string, Object> | undefined = asRecord(rawOption);
        if (optionRecord !== undefined) {
          const label: string = jsonStr(optionRecord, 'label', '');
          if (label.length > 0) {
            question.options.push(label);
          }
        }
      }
    }
    if (question.id.length === 0) {
      continue;
    }
    questions.push(question);
  }
  if (questions.length === 0) {
    return items;
  }
  const next: ChatItem[] = items.slice();
  for (let i = 0; i < next.length; i++) {
    if (next[i].id === id) {
      const updated: ChatItem = cloneItem(next[i]);
      updated.questions = questions;
      updated.rev += 1;
      next[i] = updated;
      return next;
    }
  }
  const created: ChatItem = new ChatItem();
  created.id = id;
  created.kind = 'question';
  created.sessionId = sessionId;
  created.staleHint = staleHint;
  created.frameRpcId = frameRpcId;
  created.questions = questions;
  created.timestamp = Date.now();
  next.push(created);
  return next;
}

function resolveQuestion(items: ChatItem[], payload: Record<string, Object>): ChatItem[] {
  const questionRpcId: string = jsonStr(payload, 'questionRpcId', '');
  const outcome: string = jsonStr(payload, 'outcome', '');
  if (questionRpcId.length === 0 || outcome.length === 0) {
    return items;
  }
  const targetId: string = `question:${questionRpcId}`;
  const next: ChatItem[] = items.slice();
  let changed: boolean = false;
  for (let i = 0; i < next.length; i++) {
    const item: ChatItem = next[i];
    if (item.kind === 'question' && (item.id === targetId || item.frameRpcId === questionRpcId)) {
      const updated: ChatItem = cloneItem(item);
      updated.questionOutcome = outcome;
      updated.rev += 1;
      next[i] = updated;
      changed = true;
    }
  }
  return changed ? next : items;
}

function eventFromRecord(record: Record<string, Object>): HarnessSessionEvent {
  const event: HarnessSessionEvent = new HarnessSessionEvent();
  event.type = jsonStr(record, 'type', '');
  event.time = jsonNum(record, 'time', 0);
  const seq: number | undefined = asNum(record['seq']);
  if (seq !== undefined) {
    event.seq = seq;
  }
  const data: Record<string, Object> | undefined = asRecord(record['data']);
  if (data !== undefined) {
    event.data = data;
  }
  return event;
}

function messageRecord(data: Record<string, Object>): Record<string, Object> {
  const inner: Record<string, Object> | undefined = asRecord(data['message']);
  return inner !== undefined ? inner : data;
}

function messageTextOf(data: Record<string, Object>): string {
  const message: Record<string, Object> = messageRecord(data);
  const parts: string[] = [];
  collectTextBlocks(message['content'], 'text', parts);
  return parts.join('\n');
}

function messageReasoningOf(data: Record<string, Object>): string {
  const message: Record<string, Object> = messageRecord(data);
  const parts: string[] = [];
  collectTextBlocks(message['content'], 'reasoning', parts);
  return parts.join('\n');
}

function collectTextBlocks(value: Object | undefined, blockType: string, parts: string[]): void {
  const blocks: Object[] | undefined = asArray(value);
  if (blocks === undefined) {
    return;
  }
  for (const block of blocks) {
    const record: Record<string, Object> | undefined = asRecord(block);
    if (record === undefined || jsonStr(record, 'type', '') !== blockType) {
      continue;
    }
    const text: string | undefined = asStr(record['text']);
    if (text !== undefined) {
      parts.push(text);
    }
  }
}

/** 1234567 → 1.2 MB；给文件卡片用。 */
function formatBytes(bytes: number): string {
  if (bytes >= 1024 * 1024) {
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }
  if (bytes >= 1024) {
    return Math.round(bytes / 1024) + ' KB';
  }
  return String(Math.max(0, Math.round(bytes))) + ' B';
}

/**
 * 从 user/message 里挑出 `file` 附件，返回「名称 · 大小」标签。
 * 主机只把 png/jpeg/webp/gif 当图片，HEIC 等格式会以 file part 存下来，
 * 而远端没有读文件字节的接口，所以客户端只能展示，不能预览。
 */
function fileLabelsOf(data: Record<string, Object>): string[] {
  const message: Record<string, Object> = messageRecord(data);
  const blocks: Object[] | undefined = asArray(message['content']);
  const out: string[] = [];
  if (blocks === undefined) {
    return out;
  }
  for (const block of blocks) {
    const record: Record<string, Object> | undefined = asRecord(block);
    if (record === undefined || jsonStr(record, 'type', '') !== 'file') {
      continue;
    }
    const attachment: Record<string, Object> | undefined = asRecord(record['attachment']);
    if (attachment === undefined) {
      continue;
    }
    const name: string = jsonStr(attachment, 'name', '');
    const bytes: number = jsonNum(attachment, 'bytes', 0);
    out.push((name.length > 0 ? name : '附件') + ' · ' + formatBytes(bytes));
  }
  return out;
}

/**
 * 把 `imageRefs` 里存的引用 JSON 还原成主机要的对象。
 * 解析不出来（老记录、字段异常）就返回 undefined，退回只发 attachmentId 的老行为。
 */
function parseAttachmentRef(json: string): Record<string, Object> | undefined {
  if (json.length === 0) {
    return undefined;
  }
  try {
    return asRecord(JSON.parse(json) as Object);
  } catch (error) {
    return undefined;
  }
}

/**
 * 从 user/message 的 content 里挑出图片附件（历史回显用；本地刚发的没有 id）。
 * `idsOut` 与 `refsOut` 下标一一对应：refs 是完整 `ImageAttachmentRef` 的 JSON 字符串，
 * 因为 0.2.2+ 的 `session/attachment` 必须收到 mediaType/bytes/width/height 才能校验通过。
 */
function imageAttachmentsOf(data: Record<string, Object>, idsOut: string[], refsOut: string[]): void {
  const message: Record<string, Object> = messageRecord(data);
  const blocks: Object[] | undefined = asArray(message['content']);
  if (blocks === undefined) {
    return;
  }
  for (const block of blocks) {
    const record: Record<string, Object> | undefined = asRecord(block);
    if (record === undefined || jsonStr(record, 'type', '') !== 'image') {
      continue;
    }
    const attachment: Record<string, Object> | undefined = asRecord(record['attachment']);
    if (attachment === undefined) {
      continue;
    }
    const attachmentId: string = jsonStr(attachment, 'attachmentId', '');
    if (attachmentId.length > 0 && !idsOut.includes(attachmentId)) {
      idsOut.push(attachmentId);
      refsOut.push(JSON.stringify(attachment));
    }
  }
}

function isHumanUserMessage(data: Record<string, Object>): boolean {
  const message: Record<string, Object> = messageRecord(data);
  const source: Record<string, Object> | undefined = asRecord(message['source']);
  return source !== undefined && jsonStr(source, 'kind', '') === 'user';
}

function messageRequestRpcId(data: Record<string, Object>): string {
  const message: Record<string, Object> = messageRecord(data);
  const source: Record<string, Object> | undefined = asRecord(message['source']);
  if (source === undefined || jsonStr(source, 'kind', '') !== 'user') {
    return '';
  }
  return jsonStr(source, 'rpcId', '');
}

function messageIdOf(data: Record<string, Object>): string {
  const message: Record<string, Object> = messageRecord(data);
  const id: string = jsonStr(message, 'id', '');
  return id.length > 0 ? id : `message:${randomId()}`;
}

function replyGroupOf(data: Record<string, Object>): string {
  const turn: Object | undefined = data['turn'];
  const asString: string | undefined = asStr(turn);
  if (asString !== undefined) {
    return asString;
  }
  const asNumber: number | undefined = asNum(turn);
  if (asNumber !== undefined) {
    return `${asNumber}`;
  }
  return '';
}

function stepKeyOf(data: Record<string, Object>): string {
  const turn: string = replyGroupOf(data);
  const step: Object | undefined = data['step'];
  const stepString: string | undefined = asStr(step);
  const stepNumber: number | undefined = asNum(step);
  const stepPart: string = stepString !== undefined ? stepString
    : stepNumber !== undefined ? `${stepNumber}` : '?';
  return `${turn.length > 0 ? turn : '?'}:${stepPart}`;
}

function hasVisibleText(text: string): boolean {
  return text.replace(/[\s\u00AD\u200B-\u200F\uFEFF]/g, '').length > 0;
}

function toolResultFailed(data: Record<string, Object>): boolean {
  if (asRecord(data['error']) !== undefined) {
    return true;
  }
  if (asBool(data['isError']) === true) {
    return true;
  }
  const message: Record<string, Object> = messageRecord(data);
  if (asBool(message['isError']) === true) {
    return true;
  }
  const content: Object[] | undefined = asArray(message['content']);
  if (content !== undefined) {
    for (const block of content) {
      const record: Record<string, Object> | undefined = asRecord(block);
      if (record !== undefined && jsonStr(record, 'type', '') === 'tool-result'
        && asBool(record['isError']) === true) {
        return true;
      }
    }
  }
  return false;
}

function toolCallDetailOf(data: Record<string, Object>): string {
  const args: string = jsonStr(data, 'arguments', jsonStr(data, 'argumentsDelta', ''));
  if (args.trim().length === 0) {
    return '';
  }
  try {
    const parsed: Object = JSON.parse(args);
    return boundedText(JSON.stringify(parsed, null, 2));
  } catch (e) {
    return boundedText(args);
  }
}

function toolResultDetailOf(data: Record<string, Object>): string {
  const message: Record<string, Object> = messageRecord(data);
  return boundedText(contentBlocksTextOf(message['content']));
}

function contentBlocksTextOf(value: Object | undefined): string {
  const blocks: Object[] | undefined = asArray(value);
  if (blocks === undefined) {
    return '';
  }
  const parts: string[] = [];
  for (const block of blocks) {
    const record: Record<string, Object> | undefined = asRecord(block);
    if (record === undefined) {
      continue;
    }
    const type: string = jsonStr(record, 'type', '');
    if (type === 'text' || type === 'reasoning') {
      const text: string = jsonStr(record, 'text', '');
      if (text.trim().length > 0) {
        parts.push(text);
      }
    } else if (type === 'image') {
      parts.push('[图片]');
    } else if (type === 'tool-result') {
      const nested: string = contentBlocksTextOf(record['content']);
      if (nested.trim().length > 0) {
        parts.push(nested);
      }
    }
  }
  return parts.join('\n\n');
}

function boundedText(text: string): string {
  if (text.length <= MAX_TOOL_DETAIL_CHARS) {
    return text;
  }
  return text.substring(0, MAX_TOOL_DETAIL_CHARS);
}
