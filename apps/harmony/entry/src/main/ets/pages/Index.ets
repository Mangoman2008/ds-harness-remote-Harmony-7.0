import { ImageLoad } from '../util/ImageLoad';
import { LocalFileLink, parseLocalFileLink } from '../util/LocalFileLink';
import { KeyboardAvoidMode, UIContext, display, window, promptAction } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { KeyCode } from '@ohos.multimodalInput.keyCode';
import { pdfService, pdfViewManager, PdfView } from '@kit.PDFKit';
import { common, Want } from '@kit.AbilityKit';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd, unifiedDataChannel } from '@kit.ArkData';
import { AppRuntime, ChatItem, ChatQuestion, DEFAULT_SERVER_URL, DEFAULT_ACCOUNT, PHASE_BOOT, PHASE_CHAT,
  PHASE_CONNECTING, PHASE_DEVICES, PHASE_SETUP, ModelOption, SlashCommand,
  getAppRuntime, errorMessage, maskSecrets, FailedPromptRow, ExternalInput } from '../services/AppRuntime';
import { RemoteHostDevice } from '../model/Types';
import { DirectoryEntry, HarnessWorkspace } from '../net/HarnessClient';
import { HostPluginBundle, HostPluginRow } from '../net/PluginInventory';
import { WorkspaceGitDiff, WorkspaceGitFile, WorkspaceGitStatus } from '../net/HarnessClient';
import { PluginSettingField, PluginSettingsForm } from '../net/PluginSettings';
import { BotCatalogRow } from '../net/BotCatalog';
import { BotApprovalRow, BotCardRow, BotConnectorRow, BotNotice, BotQuestionRow, BotRow, BotSecretRow,
  BotViewAction, BotViewRow, botRowKey } from '../net/BotApi';
import { BOT_ORIGIN, botApprovalToChatItem, botRowToChatItem, botRowVisible } from '../services/BotChatAdapter';
import { HarnessRemoteSession, HarnessSchedule, HarnessScheduleDelivery, HostSkill } from '../net/HarnessClient';
import { applyTint, darkPalette, lightPalette, Palette, TINT_COUNT, tintAccent } from '../services/Theme';
import { ChatBubbleView, ChatDock, ChatMetrics, DockAction, KitButton, EmptyState } from './ChatKit';
import { isVisibleSession } from '../util/SessionVisibility';
import { textReplyOptions, TextReplyQuestion } from '../util/TextReplyOptions';
import { saveBufferToDocument } from '../services/FileSaver';
import { OAuthProvider, clientVersion as appVersion } from '../net/ServerApi';
import { t, english, LANG_SYSTEM, LANG_ZH, LANG_EN } from '../services/I18n';
import { logWarn } from '../util/Log';
import { inputFromUnifiedData } from '../services/ExternalContent';
import { PetAnim, PetPack } from '../services/PetPack';
import { LinkLog } from '../services/LinkLog';
import { ZipEntry, ZipListing, listZip, zipSizeText } from '../services/ZipArchive';
import {
  Breakpoint, FoldState, breakpointOf, contentColumnWidth, deviceColumns, foldStateOf,
  isCompactWidth, isExpandedWidth, mascotVisible
} from '../services/Adaptive';
import { PickedImage, captureImage, compressPixelMap, pickImages, pickedImageFromBase64 }
  from '../services/ImagePicker';
import { CrossDevice } from '../services/CrossDevice';
import { DshWebGrant } from '../net/DshWebGrant';
import { CrossDeviceCapture } from '../services/CrossDeviceCapture';
import { CollaborationServiceFilter, CollaborationDeviceFilterType, createCollaborationServiceMenuItems,
  CollaborationServiceStateDialog } from '@kit.ServiceCollaborationKit';
import { MAX_FILE_BYTES, FilePickOutcome, PickedFile, SKIP_TOO_LARGE, SkippedFile, pickFiles, saveBytesToUserPick } from '../services/FilePicker';
import { SavedProfile } from '../services/SecureStore';
import { PromptFilePart, PromptImagePart } from '../net/HarnessClient';
import { RtcBridge } from '../services/RtcBridge';
import { heartbeatBodyOf } from '../services/Heartbeat';
import { image } from '@kit.ImageKit';
import { vibrator } from '@kit.SensorServiceKit';
import { util } from '@kit.ArkTS';
import BuildProfile from 'BuildProfile';


/**
 * 会话列表顶部「会话 | Bot」分段选项卡。
 * 单独抽成组件：@Builder 的值传参会沿用第一次渲染时的参数，切换分段后选中态不重绘；
 * 用 @Prop selected 让选中项的文字/底色/无障碍文案跟着状态刷新（对齐上游 WorkspaceTab 的做法）。
 */
@Component
struct SessionsSegmentTab {
  @Prop palette: Palette = lightPalette();
  @Prop label: string = '';
  @Prop selected: boolean = false;
  action: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(13)
      .fontColor(this.selected ? '#04121A' : this.palette.text2)
      .padding({ left: 16, right: 16, top: 6, bottom: 6 })
      .backgroundColor(this.selected ? this.palette.info : this.palette.chip)
      .borderRadius(15)
      .accessibilityText(this.label)
      .onClick(this.action)
  }
}

/** 这台设备是手机吗（决定回车是发送还是换行、要不要申请后台胶囊）。 */
function isPhoneDevice(): boolean {
  try {
    return deviceInfo.deviceType === 'phone';
  } catch (error) {
    return false;
  }
}

/** 桌宠精灵图放大倍数（像素风，整数倍最清晰）。 */
const PET_SCALE: number = 1.2;

@Entry
@Component
struct Index {
  private runtime: AppRuntime = getAppRuntime();
  /** ArkWeb/WebRTC 桥：目前只跑能力自检，数据面仍走 relay。 */
  private rtc: RtcBridge = new RtcBridge();
  private images: MarkdownImageCache = new MarkdownImageCache();
  @State imageVersion: number = 0;
  /** 设置项镜像：直接读 runtime 字段不会触发重建，第一次点选会「看起来没反应」。 */
  @State uiShowInspector: boolean = false;
  @State uiPetEnabled: boolean = true;
  @State uiHomeMascot: boolean = true;
  @State uiThemeTint: number = 0;
  /** 设备列表「隐藏离线」开关（持久化在 runtime）。 */
  @State uiHideOffline: boolean = false;
  /** 聊天排版镜像：字号档位 0 小 / 1 标准 / 2 大。 */
  @State uiChatFontStep: number = 1;
  /** 聊天排版镜像：行距档位 0 紧凑 / 1 标准 / 2 宽松。 */
  @State uiChatLeadingStep: number = 1;
  @State uiCompactHistory: boolean = false;
  @State uiSecretMask: boolean = false;
  /** 连接方式镜像：0 自动 / 1 TURN 优先 / 2 仅服务器中继。 */
  @State uiTransport: number = 0;
  @State uiNotifications: boolean = true;
  @State uiSplitWidth: number = 0;
  /** 会话壁纸（压缩后的 JPEG base64）。 */
  @State wallpaper: string = '';
  /** 壁纸压暗强度：0 淡 / 1 中 / 2 浓。 */
  @State uiWallpaperDim: number = 1;
  /** 桌宠冒出来的俏皮话（2.6 秒后自动消失）。 */
  @State petQuip: string = '';
  /** 双击桌宠时的「炸屏」缩放倍数。 */
  /** 炸屏专用全屏层：单独一层，保证真的铺满整屏（不再靠小挂件自己放大）。 */
  @State petBoomVisible: boolean = false;
  @State petBoomScale: number = 1;
  /** 炸屏层的透明度：层常驻挂载，动画才有组件可作用（反复挂载会让 animateTo 失效）。 */
  @State petBoomOpacity: number = 0;
  private petQuipTimer: number = -1;
  private petLastTap: number = 0;
  private petTapTimer: number = -1;
  /** 会话空闲起点（毫秒）；待命超过 3 分钟就让桌宠睡着。 */
  private petIdleSince: number = 0;
  private petSleepTimer: number = -1;
  private petBooming: boolean = false;
  /** 输入坞实际高度（输入框长高时桌宠跟着上移）。 */
  @State dockHeight: number = 60;
  /** 设置面板的重绘版本号：@Builder 参数不会自己重算，改一次值就重建整块。 */
  @State settingsRev: number = 0;
  /** 桌宠精灵图当前帧 / 当前动画名（素材缺省时为空，界面回到 emoji）。 */
  @State petFrame: number = 0;
  @State petAnim: string = '';
  private petFrameCursor: number = 0;
  private petTimer: number = -1;
  private scroller: Scroller = new Scroller();
  private fieldsPrefilled: boolean = false;
  private mainWindow: window.Window | undefined = undefined;

  @State phase: string = PHASE_BOOT;
  @State busy: boolean = false;
  @State busyAction: string = '';
  @State errorMsg: string = '';
  @State infoMsg: string = '';
  /** 自动重连提示（含倒计时与第几次），原来是死数据只给状态点染色用。 */
  @State reconnectNotice: string = '';
  /** 连上之后短暂显示「已恢复连接 · 用时 Xs」。 */
  @State recoveredNotice: string = '';
  /** 重连倒计时/恢复提示的 1 秒驱动。 */
  private reconnectTickTimer: number = -1;
  @State networkOnline: boolean = true;
  /** 会话页里正在等重连（短抖动不踢回设备列表）。 */
  @State reconnecting: boolean = false;
  /** 连接诊断面板。 */
  @State diagnosticsOpen: boolean = false;
  /** 连接详情（点顶栏传输徽标打开）：传输路径 / 握手耗时 / 延迟 / 回落原因。 */
  @State linkDetailOpen: boolean = false;
  /** 已手动「看原文」的气泡（打码的敏感内容点一下就能展开）。 */
  @State revealedSecrets: string[] = [];
  /** 配色选择面板（10 套预设）。 */
  @State tintPickerOpen: boolean = false;
  /** 聊天排版面板（字号 + 行距两组预设）。 */
  @State typographyOpen: boolean = false;
  /** 当前滚动位置对应的轮次（1 起），轮次导航胶囊显示用。 */
  @State turnPosition: number = 1;
  /** 定时任务面板。 */
  @State schedulesOpen: boolean = false;
  @State devices: RemoteHostDevice[] = [];
  @State sessions: HarnessRemoteSession[] = [];
  @State sessionsLoadFailed: boolean = false;
  @State messages: ChatItem[] = [];
  @State generating: boolean = false;
  /** 主机 inbox 里排队中的消息；存成 @State，避免每次重绘都新建数组。 */
  @State queuedRows: ChatItem[] = [];
  /** 发送失败、可逐条重试/丢弃的请求摘要。 */
  @State failedRows: FailedPromptRow[] = [];
  /** 鱼娘台词的轮换计数（每 4 秒 +1，让同一状态下换着说）。 */
  @State petTalkTick: number = 0;
  private petTalkTimer: number = -1;
  /** 思考时的「字符雨」两行（每 90ms 抖一次），像 Matrix 那样跳字。 */
  @State thinkingRain: string[] = ['', ''];
  private rainTimer: number = -1;
  private rainTick: number = 0;
  /** 滚动位移（浮点累加，支持“每帧 2.5 字”这种非整数速度）。 */
  private rainShift: number = 0;
  @State currentSessionId: string = '';
  @State currentSessionTitle: string = '';
  @State connectedHostName: string = '';
  @State connectedDeviceId: string = '';
  @State deviceAliases: Record<string, string> = {};
  @State renamingDeviceId: string = '';
  @State renameInput: string = '';
  /** 会话重命名编辑态。 */
  @State renamingSession: boolean = false;
  @State sessionTitleInput: string = '';
  /** 会话搜索。 */
  @State sessionSearchInput: string = '';
  @State sessionSearchResults: HarnessRemoteSession[] = [];
  @State sessionSearchActive: boolean = false;
  /** 上下文占用百分比，0 表示未知。 */
  @State contextPercent: number = 0;
  /** 智能体团队协作（以 Host 的 agentTeam 投影为准）。 */
  @State uiAgentTeamChecked: boolean = false;
  @State uiAgentTeamSupported: boolean = false;
  @State uiAgentTeamEnabled: boolean = false;
  @State uiAgentTeamToggling: boolean = false;
  @State uiAgentTeamMembers: number = 0;
  /** 这条连接的数据面：'' | 'lan' | 'p2p' | 'turn' | 'relay'。 */
  @State connectedTransport: string = '';
  /** 已选好、还没发出去的图片。 */
  @State pendingImages: PickedImage[] = [];
  /** 已上传到主机、等着随这条消息发出去的文件（receiptId 已经拿到）。 */
  @State pendingFiles: PromptFilePart[] = [];
  @State pickingFile: boolean = false;
  /** 正在取图/压缩。 */
  @State pickingImages: boolean = false;
  @State connectStage: string = '';
  /** 诊断用：设备型号（读不到就给 unknown）。 */
  private deviceModelLabel(): string {
    try {
      const model: string = deviceInfo.productModel;
      return model.length > 0 ? model : 'unknown';
    } catch (error) {
      return 'unknown';
    }
  }

  /** 连接已经跑了多少秒：卡在哪里一眼能看出来。 */
  @State connectElapsedSec: number = 0;
  private connectStartAt: number = 0;
  private connectTickTimer: number = -1;
  /** 斜杠命令候选。 */
  @State slashCommands: SlashCommand[] = [];
  /** 模型选择器。 */
  @State showModelPicker: boolean = false;
  /** 顶栏齿轮打开的面板。 */
  @State showSessionPanel: boolean = false;
  @State modelOptions: ModelOption[] = [];
  @State currentModelLabel: string = '';
  @State currentModelProvider: string = '';
  @State currentModelEffort: string = '';
  @State permissionPreset: string = '';
  /** 按住说话：波形条高度、计时、是否处于「上滑取消」区。 */
  /** 文字大小档位与倍数（0 小 / 1 标准 / 2 大 / 3 特大）。 */
  @State textScaleMode: number = 1;
  @State profilesList: SavedProfile[] = [];
  /** 「更多」面板（替代系统菜单，自己控制对比度）。 */
  @State showMoreMenu: boolean = false;
  /** 服务器切换面板。 */
  @State showServerSwitch: boolean = false;
  /** 通用设置的点选面板。 */
  @State choiceOpen: boolean = false;
  @State choiceKind: string = '';
  /** 单台设备的操作面板（卡片 ⋯）。 */
  @State deviceMenuId: string = '';
  /** 按下中的服务器行 key，用来做明显的按压反馈。 */
  @State pressedChoiceKey: string = '';
  /** 官方服务器固定地址，切换时直接可选，不用手输。 */
  private static readonly OFFICIAL_SERVER: string = 'https://dsh.r2049.cn';
  @State textScaleValue: number = 1;
  /** 窗口尺寸（vp），PC 上放大窗口时据此调整布局。 */
  @State windowWidthVp: number = 0;
  @State windowHeightVp: number = 0;
  /** 1 vp 等于多少 px（手势给的是 px，translate 收的是 vp）。 */
  private pxPerVp: number = 1;
  /** 当前窗口宽度落在哪个断点（xs/sm/md/lg/xl），布局判断统一走它。 */
  @State breakpoint: Breakpoint = 'sm';
  /** 折叠形态（展开 / 半折 / 折叠）；双折轴三折叠也归一到这三态。 */
  @State foldState: FoldState = 'expanded';
  /** 键盘是否弹起：弹起时收起语境胶囊、收窄列表底部留白。 */
  @State keyboardVisible: boolean = false;
  /** 切换服务器中（与 runtime 同步），用于设备页的即时提示与防重复点击。 */
  @State switchingServer: boolean = false;
  @State switchingTo: string = '';
  /** 提示词面板（本地提示词库）。 */
  @State promptPanelOpen: boolean = false;
  /** 执行轨迹面板：把本次会话里的工具调用按顺序列成时间线。 */
  @State trajectoryOpen: boolean = false;
  /** 新建会话时选择工作区（沿用当前会话或挑一个已有工作区）。 */
  @State newSessionSheetOpen: boolean = false;
  /** 新建工作区面板。 */
  @State workspaceCreateOpen: boolean = false;
  /** 文本文件预览面板。 */
  @State filePreviewOpen: boolean = false;
  /** ZIP 目录预览（只读列条目，不解压）。 */
  @State zipOpen: boolean = false;
  @State zipName: string = '';
  @State zipEntryList: ZipEntry[] = [];
  @State zipSummary: string = '';
  @State zipError: string = '';
  @State zipLoading: boolean = false;
  @State zipFilter: string = '';
  /** 预览的是不是 PDF（走系统 PDF Kit 渲染）。 */
  @State previewIsPdf: boolean = false;
  /** PDF 全屏连续阅读（0.6.8 对齐）：预览面板铺满整屏。 */
  @State pdfFullscreen: boolean = false;
  @State pdfError: string = '';
  private pdfController: pdfViewManager.PdfController = new pdfViewManager.PdfController();
  /** 消息操作面板（自绘，替代系统 ActionSheet）。 */
  @State messageActionsOpen: boolean = false;
  @State messageActionText: string = '';
  @State messageActionKind: string = '';
  @State messageActionSeq: number = 0;
  /** 超长用户消息的分页：item.id → 当前页（从 0 开始）。 */
  @State userMsgPage: Record<string, number> = {};
  /** 被长按那条消息自带的图片（base64），可直接拿来当待发送。 */
  @State messageActionImages: string[] = [];
  @State messageActionTime: number = 0;
  /** 该消息里所有代码块拼起来的内容，空串表示没有代码。 */
  @State messageActionCode: string = '';
  /** 设备详情面板（点 ⋯ 菜单里的「查看详情」打开）。 */
  @State deviceDetailId: string = '';
  /** 会话列表只看收藏。 */
  @State favoriteOnly: boolean = false;
  /** 展开看原文的心跳消息 id（默认折叠成可读正文）。 */
  @State heartbeatExpanded: string[] = [];
  /** 全屏编辑面板（长文写作时用，对齐 Android 的 composer expand）。 */
  @State composerExpanded: boolean = false;
  /** 登录页：密码登录默认收起（有扫码/授权方式时），对齐上游 #335。 */
  @State passwordLoginOpen: boolean = false;
  /** 发送方式面板（长按发送键）。 */
  @State sendModeOpen: boolean = false;
  /** 写作辅助面板（点 ✦）：提示词库 / 全屏编辑。 */
  @State writingMenuOpen: boolean = false;
  /** 归档 / 置顶集合的本地镜像（运行时对象不是可观察的，直接读不会触发重渲染）。 */
  @State archivedIds: string[] = [];
  @State pinnedIds: string[] = [];
  /** 当前会话还有更早历史可翻（同上，运行时字段要镜像）。 */
  @State historyHasMore: boolean = false;
  @State loadingOlderHistory: boolean = false;
  /** 会话抽屉里是否把已归档的会话也列出来。 */
  @State showArchived: boolean = false;
  /** 按工作区过滤会话（存完整 cwd；空 = 全部）。 */
  @State workspaceFilter: string = '';
  /** 会话内搜索（只在当前会话里找）。 */
  @State inSessionSearchOpen: boolean = false;
  @State inSessionQuery: string = '';
  /** 被手工展开的长消息（item.id）。 */
  @State expandedMessages: string[] = [];
  /** 被折叠的「上下文移交」卡片（默认展开，点一下收起）。 */
  @State handoffCollapsed: string[] = [];
  @State workspacePathInput: string = '';
  @State workspaceNameDraft: string = '';
  @State promptDraftInput: string = '';
  /** 上一次同步到的会话 id，用来判断「切了会话」并搬运草稿。 */
  private lastSyncedSessionId: string = '';
  private draftSaveTimer: number = -1;
  /** 每个会话自己的「是否跟随底部」：切走再回来不强行把你拽到底部。 */
  private stickBySession: Record<string, boolean> = {};
  /** 每个会话最后停在的那一行（item.id），切回来据此定位。 */
  private scrollAnchors: Record<string, string> = {};
  private anchorSaveTimer: number = -1;
  @State permissionOptionsList: string[] = [];
  /** 工作区选择。 */
  @State workspaces: HarnessWorkspace[] = [];
  @State selectedWorkspaceId: string = '';
  /** 待选推理等级的模型（null 表示未进入等级选择）。 */
  @State pendingModel: ModelOption | undefined = undefined;
  /** 文件浏览面板。 */
  @State showBrowser: boolean = false;
  @State browsePath: string = '';
  @State directoryEntries: DirectoryEntry[] = [];
  /** 工作区浏览浮层顶部的可编辑路径。 */
  @State browsePathInput: string = '';
  /** 路径框正在编辑：这时别用主机回传的路径覆盖用户输入。 */
  @State browsePathInputFocused: boolean = false;
  /** 新建文件夹：内联输入框开关 + 文件夹名草稿。 */
  @State folderCreateOpen: boolean = false;
  @State folderNameInput: string = '';
  /** 主机是否支持新建文件夹（directoryPicker/list 的 canCreateDirectory）。 */
  @State canCreateDirUi: boolean = false;
  /** 工作区改名。 */
  @State editingWorkspaceId: string = '';
  @State workspaceTitleInput: string = '';

  @State serverInput: string = '';
  @State emailInput: string = '';
  @State passwordInput: string = '';
  /** 两步验证：服务端下发的一次性挑战（非空表示现在要输验证码/恢复码）。 */
  @State passwordChallenge: string = '';
  @State twoFactorCode: string = '';
  private passwordChallengeServer: string = '';
  @State promptInput: string = '';
  @State qrUrl: string = '';
  @State providers: OAuthProvider[] = [];
  @State providerId: string = '';
  private providersRequested: boolean = false;
  @State showSessions: boolean = false;
  /** PC：鼠标悬停在哪一行（会话行/主机卡），用来做 hover 高亮。 */
  @State hoverRowId: string = '';
  /** PC：鼠标停在哪个消息上（气泡旁出快捷操作）。 */
  @State hoverMessageId: string = '';
  /** 分栏分隔条拖动中 / 悬停中。 */
  @State splitDragging: boolean = false;
  @State splitHover: boolean = false;
  private splitDragBase: number = 0;
  /** 竖屏会话抽屉的跟手进度：0 全收起，1 全展开（手势拖动直接改这个值）。 */
  @State drawerOpen: number = 0;
  private drawerCloseTimer: number = -1;
  /** 本次拖动的起点进度，以及它是不是从聊天页发起的（两个地方各有一把手势）。 */
  private drawerDragBase: number = 0;
  private drawerDragFromChat: boolean = false;
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State isLandscape: boolean = false;
  @State accountEmail: string = '';
  @State accountServer: string = '';
  @State namePreviewId: string = '';
  @State headerNamePopup: boolean = false;
  /** 顶栏主机名的切换面板。 */
  @State hostSwitcherOpen: boolean = false;
  /** Git 审查面板：改动清单 + 单个文件 diff + 勾选回传。 */
  @State gitOpen: boolean = false;
  /** 输入框是否聚焦：决定那条柔光亮不亮。 */
  @State inputFocused: boolean = false;
  /** 桌宠拖动：长按后可拖到任意位置，松手弹回坞上方。 */
  @State petDragX: number = 0;
  @State petDragY: number = 0;
  @State petDragging: boolean = false;
  /** 长按已授权拖动（松手后清掉，下一轮要重新长按）。 */
  @State petArmed: boolean = false;
  @State gitLoading: boolean = false;
  @State gitError: string = '';
  @State gitBranch: string = '';
  @State gitSummary: string = '';
  @State gitDiffPath: string = '';
  @State gitDiffText: string = '';
  @State gitDiffError: string = '';
  private gitFiles: WorkspaceGitFile[] = [];
  private gitSelected: string[] = [];
  @State themeMode: number = 0;
  @State languageMode: number = 0;
  @State isDarkUi: boolean = false;
  @State showSettings: boolean = false;
  /** 是否跟随最新消息；用户往上翻时置 false，避免流式输出把列表一直拽到底。 */
  @State stickToBottom: boolean = true;
  private searchDebounceTimer: number = -1;
  /** 上一次强制贴底的会话 id，用于区分「刚切进来」还是「流式更新」。 */
  private lastScrolledSessionId: string = '';
  /** chatRows 缓存：流式输出时每帧全量重算太贵。 */
  private chatRowsKey: string = '';
  private chatRowsCache: ChatItem[] = [];
  /** 图片全屏预览：src、缩放与平移。 */
  @State previewSrc: string = '';
  /** 预览标题：data: 开头时不能拿整串 base64 当标题。 */
  @State previewTitle: string = '';
  /** 文件预览的运行时状态镜像（overlay 直接读 runtime 字段不会重绘，跟 DS-Bot 面板同一个坑）。 */
  @State filePreviewPathUi: string = '';
  @State filePreviewTextUi: string = '';
  @State filePreviewLoadingUi: boolean = false;
  @State filePreviewErrorUi: string = '';
  @State fileReadProgressUi: number = -1;
  /** 文件下载进行中：同一时刻只允许一个，避免连点并发读把连接/超时搅乱。 */
  private hostDownloadBusy: boolean = false;
  /** 正在下载的文件名（进度条横幅显示）；空串 = 没在下载。 */
  @State downloadLabel: string = '';
  /** 下载时连接断了、正在等重连。 */
  @State downloadWaitingUi: boolean = false;
  /** 下载结果提示（成功/失败/取消），横幅里显示几秒再消失。 */
  @State downloadNotice: string = '';
  @State downloadNoticeOk: boolean = true;
  /** 正在下载 / 刚下载完的文件卡路径（进度和结果都显示在那张卡片自己的按钮位置上）。 */
  @State downloadCardPath: string = '';
  @State downloadNoticeCardPath: string = '';
  private downloadNoticeTimer: number = -1;
  /** 3 秒没有新进展就判超时，别无限转圈。 */
  @State filePreviewStalled: boolean = false;
  private previewStallTimer: number = -1;
  private previewProgressAt: number = 0;
  @State previewActive: boolean = false;
  @State previewScale: number = 1;
  @State previewOffsetX: number = 0;
  @State previewOffsetY: number = 0;
  /** 双指缩放/拖动的手势起点：不记起点就会按「累计位移」反复叠加，图片直接飘出屏幕。 */
  private previewScaleStart: number = 1;
  private previewPanStartX: number = 0;
  private previewPanStartY: number = 0;
  /** 输入坞上跟随手指/鼠标的光斑位置与强度。 */
  @State dockLightX: number = 0;
  @State dockLightY: number = 0;
  @State dockLightOpacity: number = 0;
  /** 列表下方陪伴小人的呼吸状态（由定时器来回切）。 */
  @State maidBob: boolean = false;
  private maidTimer: number = -1;
  /** 有待确认交互时每 15 秒跳一次，用来刷新卡片上的「已等待 N 分钟」。 */
  private waitTimer: number = -1;
  @State private waitTick: number = 0;
  /** 发送时刻：3 秒内「停止」置灰，避免刚发出就误触把这一轮停掉。 */
  @State lastSendAt: number = 0;
  /** 停止保护期的 0.5 秒驱动（只为了让置灰状态自己恢复）。 */
  @State stopGuardTick: number = 0;
  private stopGuardTimer: number = -1;
  /** 一键自检的结果行（空表示还没跑过）。 */
  @State private selfCheckLines: string[] = [];
  private dockLightHideTimer: number = -1;
  /** 录音已停止、等主机转写。 */
  /** 被手动展开的连续工具调用段（键是段首工具的 id）。 */
  @State expandedRuns: string[] = [];
  /** 哪些消息的「思考」被展开（默认折叠成两行）。 */
  @State expandedReasoning: string[] = [];
  /** 列表里被折叠的工作区分组（存组标题）。 */
  @State collapsedWorkspaces: string[] = [];
  /** 「最近」入口是否展开（默认收起，不再常驻占一行）。 */
  @State recentOpen: boolean = false;
  /** 终端浮层：输出缓冲 + 可否输入 + 运行状态。 */
  @State terminalOpen: boolean = false;
  @State terminalText: string = '';
  @State terminalWritable: boolean = false;
  @State terminalRunning: boolean = false;
  @State terminalBusy: boolean = false;
  @State terminalTitle: string = '';
  @State terminalInput: string = '';
  /** xterm 视图是否就绪；就绪前的输出先攒着。 */
  private terminalReady: boolean = false;
  private terminalPending: string[] = [];
  private terminalController: webview.WebviewController = new webview.WebviewController();
  /** 应用内 Web 控制台：直接开宿主机上的 dsh web（网页版），地址填一次记住。 */
  /** 图片键的小菜单：相册 / 拍照（挤在一起就别再加按钮了）。 */
  @State imageMenuOpen: boolean = false;
  /** 附近在线设备名：有才显示「用附近设备拍照」那一行。 */
  @State nearbyDevices: string[] = [];
  /** 跨设备取图（服务协同）的进度文案。 */
  @State collabMsg: string = '';
  @State webConsoleOpen: boolean = false;
  @State webConsoleSrc: string = '';
  @State webConsoleInput: string = '';
  @State webConsoleLoading: boolean = false;
  @State webConsoleError: string = '';
  private webConsoleController: webview.WebviewController = new webview.WebviewController();
  private terminalBridge: TerminalBridge = new TerminalBridge();
  /** 主机插件清单浮层。 */
  @State pluginsOpen: boolean = false;
  @State pluginsLoading: boolean = false;
  @State pluginsError: string = '';
  @State pluginsRev: number = 0;
  private hostPlugins: HostPluginBundle[] = [];
  /** 正在编辑的插件设置表单。 */
  @State pluginFormOpen: boolean = false;
  @State pluginFormTitle: string = '';
  @State pluginFormFields: PluginSettingField[] = [];
  @State pluginFormEditing: string = '';
  @State pluginFormDraft: string = '';
  private pluginFormNamespace: string = '';
  private pluginFormRevision: number = 0;
  /** DS-Bot 目录（机器人 + 群组）。 */
  @State botsOpen: boolean = false;
  /** Bot 面板从哪进来的：home（首页卡片）/ settings（设置里的旧入口），决定返回去哪。 */
  @State botsOrigin: string = 'settings';
  /**
   * 面板关闭时要回到哪里 —— 只在「真正打开面板」的那一刻记录一次。
   * 内部导航（会话列表选 Bot、刷新、换 Bot）一律不动它，否则从设置进来、
   * 中途用会话列表切了个 Bot，返回就会落到会话列表而不是设置面板。
   */
  @State botReturnOrigin: string = 'settings';
  /** 会话列表顶部分段：sessions（默认）/ bot。 */
  @State sessionsSegment: string = 'sessions';
  /** Bot 面板当前层级：catalog / conversation。与 botsOrigin（来源）分开记。 */
  @State botDepth: string = 'catalog';
  /** Bot 段的错误（未安装 ds-bot 等）。 */
  @State segmentBotError: string = '';
  /** 会话内「快速换 Bot」弹层。 */
  @State botSwitchOpen: boolean = false;
  /** 技能弹层：列主机上可用的 skills。 */
  @State botSkillsOpen: boolean = false;
  /** 退后台瞬间 Bot 面板是否开着：回前台据此恢复，避免露出主会话页。 */
  private botPanelBeforeHide: boolean = false;
  /** 首页 Bot 摘要的节流时间（避免每次 notify 都拉一次 state）。 */
  private homeBotLoadedAt: number = 0;
  /** DS-Bot 会话页的「图」菜单（拍照 / 相册 / 从其他设备取）。 */
  @State botImageMenuOpen: boolean = false;
  /** 顶部「⋯」唤起的底部弹层（刷新/收起/旁问/工作区/上传/收件箱/设置都收在这里）。 */
  @State botMoreOpen: boolean = false;
  /** 协同取到的图发给 DS-Bot 会话而不是主会话。 */
  /** 从哪个 Bot 会话发起的跨设备取图（空表示不是 Bot 发起的）。 */
  private collabForBotId: string = '';
  private collabForBot: boolean = false;
  /** DS-Bot 会话页的输入框内容与滚动器。 */
  @State botInput: string = '';
  /** DS-Bot 目录搜索（按 Bot / 群名称过滤，纯本地）。 */
  @State botFilter: string = '';
  /** Bot 会话里待发送的图片：先挂在输入框上方，跟文字一起发（和主会话一致）。 */
  @State botPendingImages: PickedImage[] = [];
  @State botSettingsOpen: boolean = false;
  /** 密钥卡片里正在输入的值（按请求 id，不落盘）。 */
  @State botSecretDraft: Record<string, string> = {};
  private botListScroller: Scroller = new Scroller();
  @State botsLoading: boolean = false;
  @State botsError: string = '';
  private bots: BotCatalogRow[] = [];
  /**
   * DS-Bot 会话状态镜像。
   * AppRuntime 是普通 class，@Builder 里直接读它的字段不会让界面重建（ArkUI 只跟踪 @State），
   * 之前点击目录行时运行时数据确实变了，但目录浮层一次都没重绘，看起来就是「点了没反应」。
   * 这里把会话页要显示的状态全部镜像成 @State，由 syncFromRuntime → syncBotState 同步。
   */
  @State botTargetIdUi: string = '';
  /** 每个 Bot 的输入框草稿（切走保存，切回来恢复，绝不把 A 的话发给 B）。 */
  private botDrafts: Record<string, string> = {};
  @State botTargetNameUi: string = '';
  @State botRunningUi: boolean = false;
  @State botSpeakingUi: string = '';
  @State botSendingUi: boolean = false;
  @State botErrorUi: string = '';
  /** 最近一次失败的 Bot 操作（'send' / 'load'）：错误卡片据此换标题与重试语义。 */
  @State botFailureOpUi: string = '';
  @State botLoadingUi: boolean = false;
  @State botHasMoreUi: boolean = false;
  @State botSideOpenUi: boolean = false;
  @State botSideBusyUi: boolean = false;
  @State botInboxOpenUi: boolean = false;
  @State botTaskCountUi: number = 0;
  /** 原生问答卡的自由文本草稿（item.id:questionId → 文本）；分页在 ChatItem.questionPage 上（要 bump rev 才重绘）。 */
  @State questionCustoms: Record<string, string> = {};
  /** 助手文字选择题（text-reply-options）镜像。 */
  @State replyQuestionKey: string = '';
  @State replyQuestionText: string = '';
  @State replyOptions: string[] = [];
  @State replyDismissedKey: string = '';
  @State botRowsUi: BotRow[] = [];
  /**
   * BotRow 适配后的主会话行（只读投影，Bot 数据源仍是 runtime.botRows）。
   * 列表只渲染这一份，渲染入口和主会话同一个 MessageRow。
   */
  @State botChatRowsUi: ChatItem[] = [];
  /** Bot 会话是否贴底：和主会话 stickToBottom 同一套判定，用户往上翻历史时不再拽回。 */
  @State botStickToBottom: boolean = true;
  @State botBotsUi: BotCardRow[] = [];
  @State botRoomsUi: BotCardRow[] = [];
  @State botNoticesUi: BotNotice[] = [];
  @State botApprovalsUi: BotApprovalRow[] = [];
  @State botQuestionsUi: BotQuestionRow[] = [];
  @State botViewsUi: BotViewRow[] = [];
  /** 多选卡片里已勾选的项，形如 `rowId|nodeId|label`。单选卡片不走这里。 */
  @State botViewPicked: string[] = [];
  @State botSidePairsUi: string[] = [];
  @State botAvatarsUi: Record<string, string> = {};
  @State botImagesUi: Record<string, string> = {};
  /** 会话里最后一行的指纹：变了才需要把列表贴到底（翻旧页不贴）。 */
  private botLastRowKey: string = '';
  private botScrollTimer: number = -1;
  private botApprovalIds: string[] = [];
  private botQuestionIds: string[] = [];
  private botViewIds: string[] = [];
  private windowChromeDark: boolean = false;
  private chromeApplied: boolean = false;

  aboutToAppear(): void {
    this.runtime.onUiUpdate = () => {
      this.syncFromRuntime();
    };
    // 把隐藏 Web 里的 WebRTC 桥交给运行时：连接时若它已就绪就走 LAN 直连，否则走中继
    this.runtime.attachRtcBridge(this.rtc);
    this.watchFoldStatus();
    // 键盘避让用 resize：pan 会把整个页面往上推，顶栏整条被顶出屏幕
    this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    this.runtime.bootstrap(getContext(this));
    // 陪伴小人：每 2 秒翻身一次，配合 .animation 就是来回呼吸
    this.maidTimer = setInterval(() => {
      this.maidBob = !this.maidBob;
    }, 2000);
    // 鱼娘台词每 4 秒换一句，别让她一直说同一句话
    if (this.petTalkTimer < 0) {
      this.petTalkTimer = setInterval(() => {
        this.petTalkTick = this.petTalkTick + 1;
        // 顺带检查“这一轮是不是跑太久了”，久了让鱼娘提醒一句
        this.runtime.checkLongTask();
      }, 4000);
    }
    // 桌宠精灵图：素材（dsh-go 的 whale-girl 包）只在本机存在，缺省时自动回退到 emoji
    this.petSleepTimer = setInterval(() => {
      if (this.runtime.petState() === 'idle' && this.petIdleSince > 0
        && Date.now() - this.petIdleSince > 180000) {
        this.restartPetAnimation();
      }
    }, 30000);
    PetPack.load(getContext(this)).then(() => {
      this.restartPetAnimation();
    }).catch(() => undefined);
  }

  aboutToDisappear(): void {
    // 页面要走了，在途的 loopback 图片读取没意义：取消并把句柄关掉，别让主机一直挂着。
    this.images.cancelPending();
    if (this.petTalkTimer >= 0) {
      clearInterval(this.petTalkTimer);
      this.petTalkTimer = -1;
    }
    this.stopThinkingRain();
    if (this.waitTimer >= 0) {
      clearInterval(this.waitTimer);
      this.waitTimer = -1;
    }
    if (this.petSleepTimer >= 0) {
      clearInterval(this.petSleepTimer);
      this.petSleepTimer = -1;
    }
    if (this.botScrollTimer >= 0) {
      clearTimeout(this.botScrollTimer);
      this.botScrollTimer = -1;
    }
    if (this.previewStallTimer >= 0) {
      clearInterval(this.previewStallTimer);
      this.previewStallTimer = -1;
    }
    if (this.stopGuardTimer >= 0) {
      clearInterval(this.stopGuardTimer);
      this.stopGuardTimer = -1;
    }
    this.stopReconnectTick();
    this.stopPetAnimation();
    if (this.maidTimer >= 0) {
      clearInterval(this.maidTimer);
      this.maidTimer = -1;
    }
    if (this.mainWindow !== undefined) {
      this.mainWindow.off('avoidAreaChange');
      this.mainWindow.off('windowSizeChange');
    }
  }

  /**
   * 折叠屏适配：监听折叠状态。
   * 折叠屏展开/折叠时窗口尺寸本来就会变化，断点会跟着更新；这里额外订阅状态，
   * 一是为了在状态切换的瞬间就把断点刷新，二是留一个展开态标记给后续布局用。
   */
  private watchFoldStatus(): void {
    try {
      this.foldState = foldStateOf(display.getFoldStatus());
      display.on('foldStatusChange', (status: display.FoldStatus) => {
        this.foldState = foldStateOf(status);
        this.breakpoint = breakpointOf(this.windowWidthVp);
      });
      // 主屏/副屏/协同显示切换会换一套窗口尺寸，断点也要重算
      display.on('foldDisplayModeChange', (mode: display.FoldDisplayMode) => {
        this.breakpoint = breakpointOf(this.windowWidthVp);
      });
    } catch (error) {
      // 非折叠设备没有该能力，按完全展开处理
      this.foldState = 'expanded';
    }
  }

  /**
   * 系统返回（左右边缘内滑 / 返回键）。
   * 顺序：先关浮层 → 会话页回到主机列表（连接保留）→ 连接中取消 → 其余交给系统。
   * 返回 true 表示已处理，不会退出应用。
   */
  onBackPress(): boolean {
    if (this.imageMenuOpen) {
      this.imageMenuOpen = false;
      return true;
    }
    if (this.previewActive) {
      this.previewActive = false;
      return true;
    }
    if (this.messageActionsOpen) {
      this.messageActionsOpen = false;
      return true;
    }
    if (this.promptPanelOpen) {
      this.promptPanelOpen = false;
      return true;
    }
    if (this.trajectoryOpen) {
      this.trajectoryOpen = false;
      return true;
    }
    if (this.filePreviewOpen) {
      this.filePreviewOpen = false;
      return true;
    }
    if (this.writingMenuOpen) {
      this.writingMenuOpen = false;
      return true;
    }
    if (this.sendModeOpen) {
      this.sendModeOpen = false;
      return true;
    }
    if (this.schedulesOpen) {
      this.schedulesOpen = false;
      return true;
    }
    if (this.tintPickerOpen) {
      this.tintPickerOpen = false;
      return true;
    }
    if (this.typographyOpen) {
      this.typographyOpen = false;
      return true;
    }
    if (this.linkDetailOpen) {
      this.linkDetailOpen = false;
      return true;
    }
    if (this.diagnosticsOpen) {
      this.diagnosticsOpen = false;
      return true;
    }
    if (this.composerExpanded) {
      this.composerExpanded = false;
      return true;
    }
    if (this.newSessionSheetOpen) {
      this.newSessionSheetOpen = false;
      return true;
    }
    if (this.workspaceCreateOpen) {
      this.workspaceCreateOpen = false;
      return true;
    }
    if (this.choiceOpen) {
      this.choiceOpen = false;
      return true;
    }
    if (this.showServerSwitch || this.showMoreMenu || this.showModelPicker
      || this.showSessionPanel || this.showBrowser || this.showSettings) {
      this.showServerSwitch = false;
      this.showMoreMenu = false;
      this.showModelPicker = false;
      this.showSessionPanel = false;
      this.showBrowser = false;
      this.showSettings = false;
      return true;
    }
    if (this.showSessions) {
      this.closeDrawer();
      return true;
    }
    if (this.phase === PHASE_CHAT) {
      // 会话页 → 主机列表，连接保持不断（和左上角箭头同一个行为）
      this.runtime.keepAliveToDevices();
      return true;
    }
    if (this.phase === PHASE_CONNECTING) {
      this.runtime.cancelConnect();
      return true;
    }
    return false;
  }

  onPageShow(): void {
    // 回前台：补查网络状态并做一次链路体检（后台待久了 socket 往往是半开的）。
    // 原来这里只把 appBackground 置回 false，连接死没死全靠用户发消息才知道。
    LinkLog.write('life', '页面回到前台');
    this.runtime.onAppForeground();
    this.runtime.appBackground = false;
    this.restoreBotPanelIfNeeded();
  }

  /**
   * 回前台兜底：进后台时 Bot 面板开着，回来若被系统收起，就按原层级恢复。
   * 之前从收件箱点提醒后被切后台再回来，面板被收起、露出底下的主会话页，
   * 看起来像「跳到主会话」。
   */
  private restoreBotPanelIfNeeded(): void {
    if (!this.botPanelBeforeHide) {
      return;
    }
    this.botPanelBeforeHide = false;
    if (this.botsOpen || this.runtime.botTargetId.length === 0) {
      return;
    }
    this.botsOpen = true;
    LinkLog.write('bot', '回前台恢复面板 depth=' + this.botDepth);
  }

  onPageHide(): void {
    // 留痕：窗口被收起/切走时记一条，排查「点了什么就没了」有据可查
    this.botPanelBeforeHide = this.botsOpen;
    LinkLog.write('life', '页面转到后台');
    this.runtime.appBackground = true;
    this.runtime.refreshCapsule();
  }

  private measureInsets(): void {
    window.getLastWindow(getContext(this)).then((win: window.Window) => {
      this.mainWindow = win;
      // 2in1/PC：设个最小窗口尺寸（官方建议自由窗口应用给出可用下限，别让人拖成一条缝）
      win.setWindowLimits({ minWidth: 480, minHeight: 520 }).catch(() => undefined);
      // 沉浸式布局：页面铺到状态栏/导航条下面，避让交给 applyInsets 的 padding。
      // 不开这个，expandSafeArea 不会真的延伸到系统栏区域，底部就会多出一条导航条留白。
      win.setWindowLayoutFullScreen(true).catch(() => {
      });
      this.applyInsets(win);
      win.on('avoidAreaChange', () => {
        this.applyInsets(win);
      });
      win.on('windowSizeChange', (size: window.Size) => {
        this.applyWindowSize(size);
      });
      win.on('keyboardHeightChange', (height: number) => {
        const shown: boolean = height > 0;
        if (shown === this.keyboardVisible) {
          return;
        }
        this.keyboardVisible = shown;
        // 键盘把可视区压矮后，列表要跟着滚到底，内容整体上移，而不是被输入坞压住
        if (this.stickToBottom) {
          setTimeout(() => {
            this.scrollChatToBottom();
          }, 80);
        }
      });
    }).catch(() => {
      this.topInset = 0;
      this.bottomInset = 0;
    });
  }

  private applyInsets(win: window.Window): void {
    const ui: UIContext = this.getUIContext();
    // 2in1 全屏时系统状态栏高度是 0，但窗口自己那条标题栏还在，内容会顶到它下面被挡住，
    // 所以取「系统栏高度」和「窗口装饰高度」里大的那个当顶部安全区。
    let decorPx: number = 0;
    try {
      decorPx = win.getWindowDecorHeight();
    } catch (error) {
      decorPx = 0;
    }
    const systemTopPx: number = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height;
    const topPx: number = Math.max(systemTopPx, decorPx > 0 ? decorPx + 24 : 0);
    const bottomPx: number = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height;
    this.topInset = ui.px2vp(topPx);
    this.bottomInset = ui.px2vp(bottomPx);
    const rect: window.Rect = win.getWindowProperties().windowRect;
    this.isLandscape = rect.width > rect.height;
    this.windowWidthVp = ui.px2vp(rect.width);
    this.windowHeightVp = ui.px2vp(rect.height);
    this.pxPerVp = this.windowWidthVp > 0 ? rect.width / this.windowWidthVp : 1;
    this.breakpoint = breakpointOf(this.windowWidthVp);
  }

  private applyWindowSize(size: window.Size): void {
    const ui: UIContext = this.getUIContext();
    this.windowWidthVp = ui.px2vp(size.width);
    this.windowHeightVp = ui.px2vp(size.height);
    this.isLandscape = size.width > size.height;
    this.breakpoint = breakpointOf(this.windowWidthVp);
  }

  /** Build identity shown in the UI, so an installed APK can be matched to a source revision. */
  private buildTag(): string {
    return `v${BuildProfile.VERSION_NAME} (${BuildProfile.VERSION_CODE}) · ${BuildProfile.BUILD_MODE_NAME}`;
  }

  /** Copy the authorization link, so a long URL never has to be read off the screen. */
  private copyAuthorizeLink(): void {
    const url: string = this.qrUrl;
    if (url.length === 0) {
      return;
    }
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      promptAction.showToast({ message: this.tr('授权链接已复制') });
    }).catch(() => {
      promptAction.showToast({ message: this.tr('复制失败，可长按链接手动复制') });
    });
  }

  /** Open the authorization link in the system browser (the page that is already signed in). */
  private openAuthorizeLink(): void {
    const url: string = this.qrUrl;
    if (url.length === 0) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    context.openLink(url).catch(() => {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      context.startAbility(want).catch(() => {
      });
    });
  }

  /** 用系统浏览器打开一个地址（Web 控制台兜底用）。 */
  private openInBrowser(url: string): void {
    if (url.length === 0) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    context.openLink(url).catch(() => {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      context.startAbility(want).catch(() => {
        promptAction.showToast({ message: this.tr('没有可用的浏览器') });
      });
    });
  }

  /** 只有存在待确认交互时才需要每 15 秒刷新一次等待时长，平时不空转。 */
  private syncWaitTimer(): void {
    const pending: number = this.runtime.pendingInteractionCount();
    if (pending > 0 && this.waitTimer < 0) {
      this.waitTimer = setInterval(() => {
        this.waitTick += 1;
      }, 15000);
    } else if (pending === 0 && this.waitTimer >= 0) {
      clearInterval(this.waitTimer);
      this.waitTimer = -1;
      // 收尾时再跳一次，让最后一张卡回到「无待确认」的样子
      this.waitTick += 1;
    }
  }

  private syncFromRuntime(): void {
    this.syncWaitTimer();
    // 从通知点进来的话，运行时里存着要打开的会话；等界面同步完再切，避免和 follow 抢
    const wanted: string = this.runtime.consumePendingOpenSession();
    if (wanted.length > 0 && wanted !== this.currentSessionId) {
      this.runtime.openSession(wanted).catch(() => undefined);
    }
    this.uiShowInspector = this.runtime.showInspector;
    this.uiPetEnabled = this.runtime.petEnabled;
    this.uiHomeMascot = this.runtime.homeMascotEnabled;
    this.uiThemeTint = this.runtime.themeTint;
    this.uiHideOffline = this.runtime.hideOfflineHosts;
    this.uiChatFontStep = this.runtime.chatFontStep;
    this.uiChatLeadingStep = this.runtime.chatLeadingStep;
    this.canCreateDirUi = this.runtime.canCreateDirectory;
    this.uiCompactHistory = this.runtime.compactHistory;
    this.uiSecretMask = this.runtime.secretMask;
    this.uiTransport = this.runtime.transportPreference;
    this.uiNotifications = this.runtime.notificationsEnabled;
    this.uiSplitWidth = this.runtime.splitWidth;
    this.wallpaper = this.runtime.wallpaper;
    this.uiWallpaperDim = this.runtime.wallpaperDim;
    if (this.runtime.petState() === 'idle') {
      if (this.petIdleSince === 0) {
        this.petIdleSince = Date.now();
      }
    } else {
      this.petIdleSince = 0;
    }
    this.restartPetAnimation();
    this.phase = this.runtime.phase;
    this.busy = this.runtime.busy;
    this.busyAction = this.runtime.busyAction;
    this.errorMsg = this.runtime.errorMsg;
    this.devices = this.runtime.devices.slice();
    this.sessions = this.runtime.sessions.slice();
    this.sessionsLoadFailed = this.runtime.sessionsLoadFailed;
    this.archivedIds = this.runtime.archivedSessionIds.slice();
    this.pinnedIds = this.runtime.pinnedSessionIds.slice();
    this.historyHasMore = this.runtime.historyHasMore;
    this.loadingOlderHistory = this.runtime.loadingOlderHistory;
    this.messages = this.runtime.messages.slice();
    this.syncReplyOptions();
    this.queuedRows = this.runtime.queuedPrompts();
    this.failedRows = this.runtime.failedPrompts();
    if (this.generating !== this.runtime.generating) {
      this.generating = this.runtime.generating;
      if (this.generating) {
        this.startThinkingRain();
      } else {
        this.stopThinkingRain();
      }
    }
    // 切会话/退出聊天时，上一段聊天里还在拉的图不该继续占用 loopback。
    if (this.phase !== PHASE_CHAT || this.currentSessionId !== this.runtime.currentSessionId) {
      this.images.cancelPending();
    }
    this.currentSessionId = this.runtime.currentSessionId;
    this.currentSessionTitle = this.runtime.currentSessionTitle;
    this.infoMsg = '';
    this.contextPercent = this.runtime.contextPercent;
    this.uiAgentTeamChecked = this.runtime.agentTeamChecked;
    this.uiAgentTeamSupported = this.runtime.agentTeamSupported;
    this.uiAgentTeamEnabled = this.runtime.agentTeamEnabled;
    this.uiAgentTeamToggling = this.runtime.agentTeamToggling;
    this.uiAgentTeamMembers = this.runtime.agentTeamMembers;
    this.connectedTransport = this.runtime.transportLabel;
    this.connectStage = this.runtime.connectStage;
    // 重连文案原来只用于给状态点染色，用户看不到「几秒后重连第几次」。
    // 现在用 reconnectProgressText() 现算（带第几次 + 倒计时），由 1 秒心跳驱动刷新。
    this.reconnectNotice = this.runtime.reconnecting ? this.reconnectProgressText() : '';
    const recoveredLeft: number = this.runtime.recoveredNoticeUntil - Date.now();
    if (recoveredLeft > 0 && this.runtime.recoveredMs() > 0) {
      this.recoveredNotice = this.tr('已恢复连接 · 用时 ')
        + (Math.round(this.runtime.recoveredMs() / 100) / 10) + this.tr(' 秒');
    } else {
      this.recoveredNotice = '';
    }
    this.ensureReconnectTick();
    this.reconnecting = this.runtime.reconnecting;
    this.networkOnline = this.runtime.networkOnline;
    if (this.phase === PHASE_CONNECTING) {
      if (this.connectStartAt === 0) {
        this.connectStartAt = Date.now();
        this.connectElapsedSec = 0;
        this.connectTickTimer = setInterval(() => {
          this.connectElapsedSec = Math.max(0, Math.round((Date.now() - this.connectStartAt) / 1000));
        }, 1000);
      }
    } else if (this.connectStartAt !== 0) {
      this.connectStartAt = 0;
      if (this.connectTickTimer >= 0) {
        clearInterval(this.connectTickTimer);
        this.connectTickTimer = -1;
      }
    }
    this.slashCommands = this.runtime.slashCommands;
    this.modelOptions = this.runtime.modelOptions;
    this.currentModelLabel = this.runtime.currentModelLabel;
    this.currentModelProvider = this.runtime.currentModelProvider;
    this.currentModelEffort = this.runtime.currentModelEffort;
    this.textScaleMode = this.runtime.textScaleMode;
    this.profilesList = this.runtime.profiles.slice();
    this.textScaleValue = this.runtime.textScale();
    this.permissionPreset = this.runtime.permissionPreset;
    this.permissionOptionsList = this.runtime.permissionOptions.slice();
    this.workspaces = this.runtime.workspaces;
    this.selectedWorkspaceId = this.runtime.selectedWorkspaceId;
    this.browsePath = this.runtime.browsePath;
    if (!this.browsePathInputFocused) {
      this.browsePathInput = this.runtime.browsePath;
    }
    this.directoryEntries = this.runtime.directoryEntries;
    if (this.sessionSearchActive) {
      const found: HarnessRemoteSession[] | undefined = this.runtime.searchResults;
      this.sessionSearchResults = found !== undefined ? found : [];
    }
    // 切了会话：先把上一段草稿存回去，再把新会话的草稿捞出来
    if (this.lastSyncedSessionId !== this.currentSessionId) {
      if (this.lastSyncedSessionId.length > 0) {
        this.runtime.saveDraft(this.lastSyncedSessionId, this.promptInput);
        this.stickBySession[this.lastSyncedSessionId] = this.stickToBottom;
      }
      this.lastSyncedSessionId = this.currentSessionId;
      this.promptInput = this.runtime.draftOf(this.currentSessionId);
      const restored: boolean | undefined = this.stickBySession[this.currentSessionId];
      this.stickToBottom = restored === undefined ? true : restored;
      if (!this.stickToBottom) {
        const anchorId: string | undefined = this.scrollAnchors[this.currentSessionId];
        if (anchorId !== undefined) {
          // 消息还没渲染完，稍等一下再定位，必要时补一次
          setTimeout(() => {
            this.scrollToMessage(anchorId);
          }, 260);
          setTimeout(() => {
            if (!this.stickToBottom) {
              this.scrollToMessage(anchorId);
            }
          }, 700);
        }
      }
    }
    // 系统分享 / 拖拽送来的内容：文本接进输入框，图片和文件挂到待发送区。
    // 只有进到聊天页才取走（设备页时先留着，等连上再处理）。
    if (this.phase === PHASE_CHAT && this.runtime.hasExternalInput()) {
      const external: ExternalInput = this.runtime.consumeExternalInput();
      if (external.text.length > 0) {
        this.promptInput = this.promptInput.length > 0 ? this.promptInput + '\n' + external.text : external.text;
        this.runtime.saveDraft(this.currentSessionId, this.promptInput);
      }
      if (external.images.length > 0) {
        this.appendPendingImages(external.images);
      }
      if (external.files.length > 0) {
        // 文件要先传给主机拿回执（和文件选择器同一条上传路径）
        for (const file of external.files) {
          this.runtime.uploadFile(file).then((part: PromptFilePart) => {
            this.pendingFiles = this.pendingFiles.concat([part]);
          }).catch((error: Error) => {
            this.errorMsg = this.tr('文件上传失败：') + error.message;
            promptAction.showToast({ message: this.tr('文件上传失败') });
          });
        }
      }
      promptAction.showToast({ message: this.tr('已收到分享/拖入的内容') });
    }
    // 快捷方式：等连上并进聊天页再执行
    if (this.phase === PHASE_CHAT) {
      const attention: string = this.runtime.consumePendingAttentionOpen();
      if (attention.length > 0 && attention !== this.currentSessionId) {
        this.runtime.openSession(attention).catch(() => undefined);
      }
      // 和界面上的「＋ 新建」保持一致：先开选工作区的弹层（不能拿空 cwd 直接建会话，
      // 主机拒绝用户主目录当工作区）。忙（加载会话中）时先不取走，等空闲再开——冷启动
      // 时快捷方式恰好赶上加载，取走就丢了。
      if (!this.busy && this.runtime.consumeNewSessionRequest()) {
        this.openNewSessionSheet();
      }
    }
    this.switchingServer = this.runtime.switchingServer;
    this.switchingTo = this.runtime.switchingTo;
    this.connectedHostName = this.runtime.connectedHostName;
    this.connectedDeviceId = this.runtime.connectedDeviceId;
    this.deviceAliases = this.runtime.deviceAliases;
    this.accountEmail = this.runtime.email;
    this.accountServer = this.runtime.serverUrl;
    this.themeMode = this.runtime.themeMode;
    this.languageMode = this.runtime.languageMode;
    this.isDarkUi = this.runtime.isDark();
    this.isLandscape = this.runtime.systemLandscape;
    this.syncWindowChrome();
    this.qrUrl = this.runtime.qrUrl;
    this.providers = this.runtime.providers.slice();
    this.providerId = this.runtime.providerId;
    if (this.phase === PHASE_SETUP && !this.providersRequested) {
      this.providersRequested = true;
      this.runtime.loadProviders(this.serverInput);
    }
    if (!this.fieldsPrefilled) {
      // Prefill the official public Server so a fresh install never dials an empty or dead address.
      this.serverInput = this.runtime.serverUrl.length > 0 ? this.runtime.serverUrl : DEFAULT_SERVER_URL;
      this.emailInput = this.runtime.email.length > 0 ? this.runtime.email : DEFAULT_ACCOUNT;
      this.fieldsPrefilled = true;
    }
    if (this.phase === PHASE_CHAT) {
      // 切换/首次进入会话时强制贴底一次：否则 stickToBottom 在首帧测量里可能被判成 false，
      // 列表会停在历史中间，看不到最新消息。
      if (this.currentSessionId !== this.lastScrolledSessionId) {
        this.lastScrolledSessionId = this.currentSessionId;
        this.stickToBottom = true;
        setTimeout(() => {
          this.scrollChatToBottom();
          setTimeout(() => {
            this.scrollChatToBottom();
          }, 300);
        }, 120);
      } else {
        setTimeout(() => {
          this.scrollChatToBottom();
        }, 100);
      }
    }
    this.syncBotState();
    this.syncFilePreview();
  }

  /** 把文件预览的运行时状态搬进 @State，overlay 才跟得上进度。 */
  private syncFilePreview(): void {
    const rt: AppRuntime = this.runtime;
    if (this.filePreviewPathUi !== rt.filePreviewPath) {
      this.filePreviewPathUi = rt.filePreviewPath;
    }
    if (this.filePreviewTextUi !== rt.filePreviewText) {
      this.filePreviewTextUi = rt.filePreviewText;
    }
    if (this.filePreviewLoadingUi !== rt.filePreviewLoading) {
      this.filePreviewLoadingUi = rt.filePreviewLoading;
    }
    if (this.filePreviewErrorUi !== rt.filePreviewError) {
      this.filePreviewErrorUi = rt.filePreviewError;
    }
    if (this.fileReadProgressUi !== rt.fileReadProgress) {
      this.fileReadProgressUi = rt.fileReadProgress;
      this.previewProgressAt = Date.now();
    }
    if (this.downloadWaitingUi !== rt.fileDownloadWaiting) {
      this.downloadWaitingUi = rt.fileDownloadWaiting;
    }
  }

  /** 预览开始时盯进度：3 秒没变化就标记超时。 */
  private watchPreviewProgress(): void {
    if (this.previewStallTimer >= 0) {
      clearInterval(this.previewStallTimer);
    }
    this.previewStallTimer = setInterval(() => {
      if (!this.filePreviewLoadingUi) {
        this.filePreviewStalled = false;
        if (this.previewStallTimer >= 0) {
          clearInterval(this.previewStallTimer);
          this.previewStallTimer = -1;
        }
        return;
      }
      if (this.previewProgressAt > 0 && Date.now() - this.previewProgressAt > 3000) {
        this.filePreviewStalled = true;
        clearInterval(this.previewStallTimer);
        this.previewStallTimer = -1;
      }
    }, 1000);
  }

  /**
   * 把 AppRuntime 里的 DS-Bot 状态搬进 @State。
   * 只改真正变化的值：@State 数组每帧换新引用会把列表整段重建（滚动位置和输入焦点都会被抖掉）。
   */
  private syncBotState(): void {
    const rt: AppRuntime = this.runtime;
    if (this.botTargetIdUi !== rt.botTargetId) {
      // 先把上一个目标的草稿存起来，再切；切回来还能恢复
      if (this.botTargetIdUi.length > 0) {
        this.botDrafts[this.botTargetIdUi] = this.botInput;
      }
      this.botTargetIdUi = rt.botTargetId;
      this.botInput = rt.botTargetId.length > 0
        ? (this.botDrafts[rt.botTargetId] !== undefined ? this.botDrafts[rt.botTargetId] : '')
        : '';
      // 换了会话/退回目录：清掉贴底指纹，下次进会话要重新贴到底
      this.botLastRowKey = '';
      this.botStickToBottom = true;
    }
    // 只允许「进入会话」把深度推进到 conversation；退回目录必须走显式动作。
    // 原来是双向跟随 botTargetId，快速换 Bot 时它短暂为空，就把 depth 误打回 catalog，
    // 于是紧接着点返回被当成「目录 → 关面板」，直接跳过目录。
    if (rt.botTargetId.length > 0 && this.botDepth !== 'conversation') {
      this.botDepth = 'conversation';
    }
    if (this.botTargetNameUi !== rt.botTargetName) {
      this.botTargetNameUi = rt.botTargetName;
    }
    if (this.botRunningUi !== rt.botRunning) {
      this.botRunningUi = rt.botRunning;
    }
    if (this.botSpeakingUi !== rt.botSpeaking) {
      this.botSpeakingUi = rt.botSpeaking;
    }
    if (this.botSendingUi !== rt.botSending) {
      this.botSendingUi = rt.botSending;
    }
    if (this.botErrorUi !== rt.botError) {
      this.botErrorUi = rt.botError;
    }
    if (this.botFailureOpUi !== rt.botFailureOp) {
      this.botFailureOpUi = rt.botFailureOp;
    }
    if (this.botLoadingUi !== rt.botLoading) {
      this.botLoadingUi = rt.botLoading;
    }
    if (this.botHasMoreUi !== rt.botHasMore) {
      this.botHasMoreUi = rt.botHasMore;
    }
    if (this.botSideOpenUi !== rt.sideOpen) {
      this.botSideOpenUi = rt.sideOpen;
    }
    if (this.botSideBusyUi !== rt.sideBusy) {
      this.botSideBusyUi = rt.sideBusy;
    }
    if (this.botInboxOpenUi !== rt.botInboxOpen) {
      this.botInboxOpenUi = rt.botInboxOpen;
    }
    const tasks: number = rt.botTaskCount();
    if (this.botTaskCountUi !== tasks) {
      this.botTaskCountUi = tasks;
    }
    // runtime.botRows 每次变更都是整份换引用（concat/filter/slice），
    // 所以用引用判断要不要重算投影，别每次 notify 都把几百行重新 new 一遍。
    if (this.botRowsSource !== rt.botRows) {
      this.syncBotRowsUi();
      // 只在「最后一行变了」时贴底：往更早翻页是把行插到前面，那种不该把视图拽回底部
      const last: BotRow | undefined = rt.botRows.length > 0 ? rt.botRows[rt.botRows.length - 1] : undefined;
      // 用和 ForEach 同一个稳定 key：以前用 seq+文本长度，连发两条同长度消息时 key 不变，
      // 新消息落地了却不贴底，看起来像「没发出去」。
      const lastKey: string = last === undefined ? '' : botRowKey(last);
      if (lastKey !== this.botLastRowKey) {
        this.botLastRowKey = lastKey;
        // 是否真的滚由 scheduleBotScrollToEnd 里的贴底判定决定：
        // 用户往上翻历史时这里只更新指纹，不把视图拽回底部。
        this.scheduleBotScrollToEnd();
      }
    }
    if (this.phase === PHASE_DEVICES && rt.connectedDeviceId.length > 0 && !this.botsOpen
      && Date.now() - this.homeBotLoadedAt > 15000) {
      this.homeBotLoadedAt = Date.now();
      rt.refreshBotTeam().catch(() => undefined);
    }
    if (this.botBotsUi !== rt.botTeam.bots) {
      this.botBotsUi = rt.botTeam.bots.slice();
    }
    if (this.botRoomsUi !== rt.botTeam.rooms) {
      this.botRoomsUi = rt.botTeam.rooms.slice();
    }
    if (this.botNoticesUi !== rt.botNotices) {
      this.botNoticesUi = rt.botNotices.slice();
    }
    if (this.botSidePairsUi !== rt.sidePairs) {
      this.botSidePairsUi = rt.sidePairs.slice();
    }
    if (this.botAvatarsUi !== rt.botAvatars) {
      this.botAvatarsUi = rt.botAvatars;
    }
    if (this.botImagesUi !== rt.botImages) {
      this.botImagesUi = rt.botImages;
    }
    // 审批/提问/卡片是从 botTeam 里按会话筛出来的，每次调用都新建数组 → 按内容判断有没有变
    const approvals: BotApprovalRow[] = rt.botSessionApprovals();
    const approvalIds: string[] = [];
    for (const row of approvals) {
      approvalIds.push(row.id + '|' + row.tool + '|' + row.reason.length);
    }
    if (!this.sameStrings(this.botApprovalIds, approvalIds)) {
      this.botApprovalIds = approvalIds;
      this.botApprovalsUi = approvals;
    }
    const questions: BotQuestionRow[] = rt.botSessionQuestions();
    const questionIds: string[] = [];
    for (const row of questions) {
      questionIds.push(row.id + '|' + row.options.length + '|' + row.question.length);
    }
    if (!this.sameStrings(this.botQuestionIds, questionIds)) {
      this.botQuestionIds = questionIds;
      this.botQuestionsUi = questions;
    }
    const views: BotViewRow[] = rt.botSessionViews();
    const viewIds: string[] = [];
    for (const row of views) {
      viewIds.push(row.id + '|' + row.actions.length + '|' + row.title);
    }
    if (!this.sameStrings(this.botViewIds, viewIds)) {
      this.botViewIds = viewIds;
      this.botViewsUi = views;
    }
  }

  /** 上一次投影用的 runtime.botRows 引用（数组整份替换，引用变了才重算）。 */
  private botRowsSource: BotRow[] = [];

  /** 把 runtime.botRows 镜像进界面：原始行（判定用）+ 适配后的主会话行（渲染用）。 */
  private syncBotRowsUi(): void {
    this.botRowsSource = this.runtime.botRows;
    this.botRowsUi = this.runtime.botRows.slice();
    this.botChatRowsUi = this.botChatRowsFrom(this.botRowsUi);
  }

  /**
   * BotRow → ChatItem 投影（空行不投影，和以前一样不画空气泡）。
   * 只在数据源变化时整批重算，@Builder 里不再逐行 new 对象。
   */
  private botChatRowsFrom(rows: BotRow[]): ChatItem[] {
    const out: ChatItem[] = [];
    for (const row of rows) {
      if (!botRowVisible(row)) {
        continue;
      }
      out.push(botRowToChatItem(row));
    }
    return out;
  }

  /** Bot 列表行的稳定 key：seq/id/time 与 botRowKey 同口径，本地回显的 local: id 也在里面。 */
  private botChatItemKey(item: ChatItem): string {
    return item.seq + '|' + item.id + '|' + item.timestamp + '|' + item.kind
      + '|' + item.text.length + (item.botLive ? '|l' : '');
  }

  /**
   * 新消息落地后贴到列表底部。
   * 一次性 scrollEdge 常常在新行还没排版时执行（测出来停在倒数第二行），
   * 所以延后一帧再补一次；连续到达的消息合并成一次，不会互相打断。
   *
   * 判定与主会话 stickToBottom 同一套：用户往上翻历史（botStickToBottom=false）时
   * 这里直接不动，2 秒轮询整页刷新也不会把视图拽回底部。
   */
  private scheduleBotScrollToEnd(): void {
    if (!this.botsOpen || this.botTargetIdUi.length === 0) {
      return;
    }
    if (!this.botStickToBottom) {
      return;
    }
    if (this.botScrollTimer >= 0) {
      clearTimeout(this.botScrollTimer);
    }
    this.botScrollTimer = setTimeout(() => {
      this.botScrollTimer = -1;
      // 定时器还没触发时用户可能已经往上翻了：再判一次
      if (!this.botStickToBottom) {
        return;
      }
      try {
        this.botListScroller.scrollEdge(Edge.Bottom);
      } catch (error) {
        // 列表还没挂载（刚关掉会话）时忽略
      }
      // 排版完成后再补一次，否则偶尔停在倒数第二行
      setTimeout(() => {
        if (!this.botStickToBottom) {
          return;
        }
        try {
          this.botListScroller.scrollEdge(Edge.Bottom);
        } catch (error) {
          // 同上
        }
      }, 220);
    }, 90);
  }

  /** Bot 会话「回到最新」：恢复自动贴底并立刻滚到底（和主会话那颗胶囊同一个语义）。 */
  private botScrollToLatest(): void {
    this.botStickToBottom = true;
    this.scheduleBotScrollToEnd();
  }

  private sameStrings(a: string[], b: string[]): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) {
        return false;
      }
    }
    return true;
  }

  private scrollChatToBottom(): void {
    if (this.messages.length === 0 || !this.stickToBottom) {
      return;
    }
    // scrollEdge 比 scrollToIndex 稳：列表项高度不定时 scrollToIndex 偶尔不动
    try {
      this.scroller.scrollEdge(Edge.Bottom);
    } catch (error) {
      this.scroller.scrollToIndex(this.messages.length - 1, false);
    }
  }

  /** 优先走系统分享面板；不可用就复制到剪贴板。 */
  private shareText(text: string): void {
    if (text.trim().length === 0) {
      return;
    }
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const data = new systemShare.SharedData({
        utd: utd.UniformDataType.PLAIN_TEXT,
        content: text
      });
      const controller = new systemShare.ShareController(data);
      controller.show(context, {
        previewMode: systemShare.SharePreviewMode.DETAIL,
        selectionMode: systemShare.SelectionMode.SINGLE
      }).catch(() => {
        this.copyToClipboard(text);
      });
      return;
    } catch (error) {
      this.copyToClipboard(text);
    }
  }

  private copyToClipboard(text: string): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      promptAction.showToast({ message: this.tr('分享内容已复制') });
    }).catch(() => undefined);
  }

  /** 列表里第一个消息项的下标（上面可能还有一个「加载更早」的行）。 */
  private chatItemOffset(): number {
    return this.historyHasMore || this.loadingOlderHistory ? 1 : 0;
  }

  /** 跳到上/下一个用户消息（轮次）；没有更多就提示。 */
  private jumpTurn(delta: number): void {
    const turns: number[] = this.runtime.userTurnIndexes();
    if (turns.length === 0) {
      return;
    }
    const current: number = this.runtime.currentTurnPosition(Math.max(0, this.turnPosition - 1));
    let target: number = Math.min(turns.length, Math.max(1, (current === 0 ? turns.length : current) + delta));
    this.turnPosition = target;
    try {
      this.scroller.scrollToIndex(this.chatItemOffset() + turns[target - 1], true);
    } catch (error) {
      this.scroller.scrollEdge(Edge.Top);
    }
  }

  /** 轮次导航胶囊上的文字：`3/9 · 12 步 · 1m20s`。 */
  private turnPillText(): string {
    const turns: number[] = this.runtime.userTurnIndexes();
    if (turns.length === 0) {
      return '';
    }
    const position: number = Math.min(turns.length, Math.max(1, this.turnPosition));
    const summary: string = this.runtime.lastTurnSummary;
    return position + '/' + turns.length + (summary.length > 0 ? ' · ' + summary : '');
  }

  /** 选文件 → 上传拿回执 → 挂到待发列表（失败要说清楚，不能静默丢掉）。 */
  private attachFile(): Promise<void> {
    if (this.pickingFile) {
      return Promise.resolve();
    }
    this.pickingFile = true;
    return pickFiles(1).then((outcome: FilePickOutcome) => {
      this.pickingFile = false;
      if (outcome.skipped.length > 0) {
        promptAction.showToast({ message: this.fileSkippedText(outcome.skipped) });
      }
      const files: PickedFile[] = outcome.files;
      if (files.length === 0) {
        return;
      }
      const file: PickedFile = files[0];
      this.runtime.uploadFile(file).then((part: PromptFilePart) => {
        this.pendingFiles = this.pendingFiles.concat([part]);
      }).catch((error: Error) => {
        this.errorMsg = this.tr('文件上传失败：') + error.message;
        promptAction.showToast({ message: this.tr('文件上传失败') });
      });
    }).catch(() => {
      this.pickingFile = false;
    });
  }

  /** 待发文件总大小（只算上传成功的，0 表示未知）。 */
  private pendingFilesTotalBytes(): number {
    let total: number = 0;
    for (const file of this.pendingFiles) {
      total += file.bytes;
    }
    return total;
  }

  private removePendingFile(index: number): void {
    const next: PromptFilePart[] = this.pendingFiles.slice();
    next.splice(index, 1);
    this.pendingFiles = next;
  }

  /**
   * 回车键上有没有按 Ctrl / ⌘。
   * getModifierKeyState 在部分 2in1 版本会抛异常，绝不能让它把异常扔回 ArkUI 的事件分发，
   * 所以这里单独包一层；取不到就当作没按修饰键（退化成普通换行，不会误发消息）。
   */
  private modifierPressed(event: KeyEvent, name: string): boolean {
    try {
      const probe: ((keys: Array<string>) => boolean) | undefined = event.getModifierKeyState;
      return probe === undefined ? false : probe([name]);
    } catch (error) {
      LinkLog.write('key', '修饰键读取失败：' + errorMessage(error));
      return false;
    }
  }

  private ctrlEnterPressed(event: KeyEvent): boolean {
    return this.modifierPressed(event, 'Ctrl') || this.modifierPressed(event, 'Meta');
  }

  /**
   * 回车是不是「发送」：
   * - 手机：回车就是换行（屏幕小，误发代价高），发送靠右下角那颗键；
   * - PC/2in1：回车上屏（Enter 发送、Shift+Enter 换行），这是桌面聊天软件的通用约定。
   *   原来绑的 Ctrl+Enter 在鸿蒙 PC 上会被输入法吃掉，实测根本收不到。
   */
  private enterSends(): boolean {
    return !isPhoneDevice();
  }

  /** 拖进窗口的内容（文件/图片/文本）：交给运行时排队，聊天页同步时接进输入框/待发送区。 */
  private handleDropData(data: unifiedDataChannel.UnifiedData | undefined): void {
    if (data === undefined) {
      return;
    }
    inputFromUnifiedData(data).then((input: ExternalInput) => {
      if (input.text.length === 0 && input.images.length === 0 && input.files.length === 0) {
        return;
      }
      this.runtime.pushExternalInput(input);
    }).catch(() => undefined);
  }

  private sendTap(): void {
    if (this.reconnecting) {
      promptAction.showToast({ message: this.tr('正在重连，连上后再发') });
      return;
    }
    const text: string = this.promptInput;
    const picked: PickedImage[] = this.pendingImages;
    const files: PromptFilePart[] = this.pendingFiles;
    if (text.trim().length === 0 && picked.length === 0 && files.length === 0) {
      return;
    }
    this.promptInput = '';
    this.pendingImages = [];
    this.pendingFiles = [];
    const parts: PromptImagePart[] = [];
    for (const image of picked) {
      const part: PromptImagePart = new PromptImagePart();
      part.mediaType = image.mediaType;
      part.base64 = image.base64;
      part.name = image.name;
      parts.push(part);
    }
    // 发出去就把草稿清掉：onChange 不会因为代码里清空而触发，不清的话切回来还是这段文字
    this.runtime.saveDraft(this.currentSessionId, '');
    const fileNames: string[] = [];
    for (const file of files) {
      fileNames.push(file.name);
    }
    LinkLog.write('img', '发送 ' + parts.length + ' 张：'
      + parts.map((part: PromptImagePart) => Math.round(part.base64.length / 1024) + 'KB').join(','));
    this.runtime.sendPrompt(text, parts, files, fileNames);
    this.markSendJustNow();
    // 发送后输入框会从多行缩回单行、坞跟着变矮。必须等这一帧布局落定再滚，
    // 否则滚动是按旧高度算的，收回去之后新消息就矮到坞后面去了。
    this.stickToBottom = true;
    setTimeout(() => {
      this.scrollChatToBottom();
    }, 80);
    setTimeout(() => {
      if (this.stickToBottom) {
        this.scrollChatToBottom();
      }
    }, 240);
  }

  /** 从剪贴板取图：有图片就压一下挂到待发送区，没有就什么也不做。 */
  private pasteImageFromClipboard(): void {
    try {
      const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      board.getData().then((data: pasteboard.PasteData) => {
        if (!data.hasType(pasteboard.MIMETYPE_PIXELMAP)) {
          return;
        }
        const pixel: image.PixelMap = data.getPrimaryPixelMap();
        compressPixelMap(pixel).then((picked: PickedImage) => {
          this.appendPendingImages([picked]);
          promptAction.showToast({ message: this.tr('已粘贴图片') });
        }).catch(() => undefined);
      }).catch(() => undefined);
    } catch (error) {
      // 剪贴板不可用就算了，不打断输入
    }
  }

  /** 从系统相册选图；选完先压再进待发队列。 */
  private attachImage(): Promise<void> {
    if (this.pickingImages) {
      return Promise.resolve();
    }
    this.pickingImages = true;
    const pick = pickImages(4, getContext(this) as common.UIAbilityContext);
    return pick.then((picked: PickedImage[]) => {
      this.pickingImages = false;
      if (picked.length === 0) {
        return;
      }
      // 预检：单张 base64 超过 3.5MB 就会顶到协议单条上限，直接挡下来并说明原因
      const limit: number = 3500000;
      const accepted: PickedImage[] = [];
      let rejected: number = 0;
      for (const image of picked) {
        if (image.base64.length > limit) {
          rejected++;
        } else {
          accepted.push(image);
        }
      }
      if (rejected > 0) {
        promptAction.showToast({
          message: this.tr('有 ') + rejected + this.tr(' 张图片过大已跳过（单张上限约 3.5MB）')
        });
      }
      if (accepted.length > 0) {
        this.appendPendingImages(accepted);
      }
    }).catch((error: Error) => {
      this.pickingImages = false;
      this.errorMsg = this.tr('图片读取失败：') + error.message;
    });
  }

  /**
   * 图片键点一下先问「相册 / 拍照」，不占第二个按钮的位置。
   * 拍照走系统相机：有摄像头的设备（包括 PC）直接拍，2in1 上系统还可以借附近手机的摄像头。
   */
  private chooseImageSource(): void {
    if (this.pickingImages) {
      return;
    }
    this.imageMenuOpen = true;
    this.refreshNearbyDevices();
  }

  /** 查一次附近设备（首次会弹权限）；拿不到就悄悄不显示那一行。 */
  private refreshNearbyDevices(): void {
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    CrossDevice.nearbyNames(context).then((names: string[]) => {
      this.nearbyDevices = names;
    }).catch(() => {
      this.nearbyDevices = [];
    });
  }

  /** 系统「服务协同」菜单：列出附近可用的华为设备，并给出拍照 / 扫描 / 相册三种能力。 */
  @Builder
  CollabMenu() {
    Menu() {
      // 关键：必须显式给设备类型，默认那套只列手机/平板 ——
      // 手机上打开时会把 2in1（PC）过滤掉，菜单就剩一条空白条。
      // 三种能力（拍照 / 文档扫描 / 图片）两边都给：PC 也有摄像头，
      // 对端支不支持由系统面板自己灰掉。
      createCollaborationServiceMenuItems([
        CollaborationServiceFilter.TAKE_PHOTO,
        CollaborationServiceFilter.SCAN_DOCUMENT,
        CollaborationServiceFilter.IMAGE_PICKER
      ], 9, [
        CollaborationDeviceFilterType.PHONE,
        CollaborationDeviceFilterType.TABLET,
        CollaborationDeviceFilterType.PC_2IN1
      ])
    }
  }

  /**
   * 协同回传：对端（手机）拍完/选完，图片字节从这里进来。
   * 状态码见 CrossDeviceCapture 的注释。
   */
  private onCollabState(stateCode: number, bufferType: string, buffer: ArrayBuffer): void {
    const size: number = buffer === undefined ? 0 : buffer.byteLength;
    LinkLog.write('collab', 'state=' + stateCode + ' type=' + bufferType + ' bytes=' + size);
    if (stateCode === 1001202004) {
      CrossDeviceCapture.reset();
      this.collabMsg = this.tr('已在其它设备上开始，请在那台设备拍照/选图…');
      return;
    }
    if (stateCode === 1001202006) {
      this.collabMsg = this.tr('正在回传…');
      return;
    }
    if (stateCode === 0 && size > 0) {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      CrossDeviceCapture.accept(buffer, context.filesDir).then((picked: PickedImage | undefined) => {
        if (picked === undefined) {
          this.collabMsg = this.tr('接收中…（数据还不完整）');
          return;
        }
        // 只有「当时确实是 Bot 面板发起」且「目标没变」才发进 Bot 会话，否则按主会话处理
        if (this.collabForBot && this.collabForBotId.length > 0
          && this.collabForBotId === this.runtime.botTargetId) {
          // 从 DS-Bot 面板发起：直接发进这个 Bot 会话，不进主会话的待发送区
          this.collabForBot = false;
          this.collabForBotId = '';
          this.collabMsg = '';
          this.imageMenuOpen = false;
          this.botImageMenuOpen = false;
          this.markSendJustNow();
          this.runtime.sendBotMessage('', [picked]).then(() => {
            this.scheduleBotScrollToEnd();
            promptAction.showToast({ message: this.tr('已从其它设备取到图片并发出') });
          }).catch((error: Error) => {
            promptAction.showToast({ message: this.tr('发送失败：') + error.message });
          });
          return;
        }
        this.appendPendingImages([picked]);
        this.collabMsg = '';
        this.imageMenuOpen = false;
        promptAction.showToast({ message: this.tr('已从其它设备取到图片') });
      }).catch(() => {
        this.collabMsg = this.tr('取图失败');
      });
      return;
    }
    if (stateCode === 1001202001 || stateCode === 1001202003) {
      CrossDeviceCapture.reset();
      this.collabMsg = this.tr('已取消');
      // 取消了就把「这次是给哪个 Bot 取的」清掉，否则下一次主会话的协同可能被误发进 Bot
      this.collabForBot = false;
      this.collabForBotId = '';
      return;
    }
    if (stateCode !== 0 && stateCode !== 1001202005) {
      this.collabMsg = this.tr('取图失败（') + stateCode + '）';
    }
  }

  /** 图片键弹出的小菜单（自绘，和别的弹层同一套磨砂）。 */
  @Builder
  ImageSourceSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.imageMenuOpen = false;
        })
      Scroll() {
      Column({ space: 8 }) {
        Text(this.tr('添加图片'))
          .fontSize(this.fs(12))
          .fontColor(this.pal().text3)
          .width('100%')
          .padding({ left: 4, bottom: 2 })
        // 跨设备取图：走系统的「服务协同」（WPS 那条链路），两端都保留。
        // 手机发起时一定要显式给设备类型（默认不含 2in1，会只剩一条空白菜单），
        // 能力列表也两端一致：「拍照 / 文档扫描 / 图片」，支不支持由系统面板判断。
        if (true) {
          Button() {
            Row({ space: 10 }) {
              Text(this.tr('从其他设备获取'))
                .fontSize(14)
                .fontColor(this.pal().text)
              Blank()
              Text(this.collabMsg.length > 0
                ? this.collabMsg
                : (this.nearbyDevices.length > 0
                  ? this.nearbyDevices.join('、')
                  : this.tr('拍照 / 扫描 / 相册')))
                .fontSize(11)
                .fontColor(this.collabMsg.length > 0 ? '#22D3EE' : this.pal().text3)
                .maxLines(1)
                .constraintSize({ maxWidth: 200 })
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('›')
                .fontSize(15)
                .fontColor(this.pal().text3)
            }
            .width('100%')
          }
          .width('100%')
          .padding({ top: 13, bottom: 13, left: 14, right: 14 })
          .backgroundColor(this.pal().card)
          .borderRadius(12)
          .border({ width: 1, color: this.pal().border })
          .bindMenu(this.CollabMenu, { placement: Placement.Top })
        }
        this.SettingsRow(this.tr('从相册选'), '', false, () => {
          this.imageMenuOpen = false;
          this.attachImage();
        })
        this.SettingsRow(this.tr('拍照'), this.pcHasCameraHint(), false, () => {
          this.imageMenuOpen = false;
          this.capturePhoto();
        })
        // 小窗（悬浮窗/横屏分屏）里行再多也放得下：超出的部分由外层高度封顶挡住
        Text(this.tr('取消'))
          .fontSize(14)
          .fontColor(this.pal().text2)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 13, bottom: 13 })
          .backgroundColor(this.pal().card)
          .borderRadius(12)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.imageMenuOpen = false;
          })
      }
      .width('100%')
      }
      .scrollBar(BarState.Off)
      .width('100%')
      .constraintSize({
        maxWidth: 520,
        maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.72 : 520
      })
      .padding({
        left: this.compactDock() ? 12 : 16,
        right: this.compactDock() ? 12 : 16,
        top: 12,
        bottom: (this.compactDock() ? 12 : 18) + this.bottomSafePadding()
      })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 })
      .border({ width: 1, color: this.pal().border })
    }
    .width('100%')
    .height('100%')
  }

  /** 拍照那行的小字：PC 有自己的摄像头就用本机，否则系统会找附近设备。 */
  private pcHasCameraHint(): string {
    return isPhoneDevice() ? this.tr('系统相机') : this.tr('本机摄像头 · 也可用附近设备');
  }

  /** 拍照（系统相机；有摄像头的设备直接拍，2in1 上由系统决定是否借用附近手机的摄像头）。 */
  private capturePhoto(): Promise<void> {
    if (this.pickingImages) {
      return Promise.resolve();
    }
    this.pickingImages = true;
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    return captureImage(context).then((picked: PickedImage | undefined) => {
      this.pickingImages = false;
      if (picked === undefined) {
        return;
      }
      this.appendPendingImages([picked]);
    }).catch((error: Error) => {
      this.pickingImages = false;
      promptAction.showToast({ message: this.tr('拍照失败：') + error.message });
    });
  }

  /**
   * 超长用户消息分页：按行切成每页约 1500 字，避免一条消息铺满好几屏。
   * 短消息只有一页，调用方据此决定要不要画翻页条。
   */
  private userMessagePages(item: ChatItem): string[] {
    if (item.text.length <= 1500) {
      return [item.text];
    }
    const lines: string[] = item.text.split('\n');
    const pages: string[] = [];
    let buffer: string[] = [];
    let chars: number = 0;
    for (const line of lines) {
      buffer.push(line);
      chars += line.length + 1;
      if (chars >= 1500) {
        pages.push(buffer.join('\n'));
        buffer = [];
        chars = 0;
      }
    }
    if (buffer.length > 0) {
      pages.push(buffer.join('\n'));
    }
    return pages.length > 0 ? pages : [item.text];
  }

  private userPageOf(item: ChatItem, total: number): number {
    const raw: number | undefined = this.userMsgPage[item.id];
    const page: number = raw === undefined ? 0 : raw;
    if (page < 0) {
      return 0;
    }
    return page >= total ? total - 1 : page;
  }

  private setUserPage(itemId: string, page: number): void {
    const next: Record<string, number> = {};
    const keys: string[] = Object.keys(this.userMsgPage);
    for (const key of keys) {
      next[key] = this.userMsgPage[key];
    }
    next[itemId] = page;
    this.userMsgPage = next;
  }

  /** 统一入口：按签名去重后再挂到待发送区，同一张图不会挂两遍。 */
  private appendPendingImages(list: PickedImage[]): void {
    if (list.length === 0) {
      return;
    }
    const seen: Set<string> = new Set<string>();
    const merged: PickedImage[] = [];
    for (const image of this.pendingImages.concat(list)) {
      const signature: string = image.base64.length + ':' + image.base64.substring(0, 64);
      if (seen.has(signature)) {
        continue;
      }
      seen.add(signature);
      merged.push(image);
    }
    this.pendingImages = merged;
    LinkLog.write('img', '待发送 ' + merged.length + ' 张（本次加 ' + list.length + ' 张）');
  }

  private removePendingImage(index: number): void {
    const next: PickedImage[] = this.pendingImages.slice();
    next.splice(index, 1);
    this.pendingImages = next;
  }

  /** Display name of a host device: user alias wins over the server-registered name. */
  private displayNameFor(device: RemoteHostDevice): string {
    const alias: string | undefined = this.deviceAliases[device.deviceId];
    if (alias !== undefined && alias.length > 0) {
      return alias;
    }
    return device.name;
  }

  /** Display name of the connected host shown in the chat header. */
  private connectedHostDisplay(): string {
    const id: string = this.connectedDeviceId;
    if (id.length > 0) {
      const alias: string | undefined = this.deviceAliases[id];
      if (alias !== undefined && alias.length > 0) {
        return alias;
      }
    }
    return this.connectedHostName;
  }

  /** 权限预设的中文短标签。 */
  /** 底栏账号文案：邮箱只留 @ 前面且截到 18 字符，避免长数字串撑满一行。 */
  private shortAccount(): string {
    const email: string = this.accountEmail;
    if (email.length === 0) {
      return '';
    }
    const at: number = email.indexOf('@');
    const head: string = at > 0 ? email.substring(0, at) : email;
    return head.length > 18 ? head.substring(0, 18) + '…' : head;
  }

  /** 设备卡的 ⋯ 菜单：改名、清除公钥固定（都收进来，省出名字的宽度）。 */
  private openDeviceMenu(device: RemoteHostDevice): void {
    const sheets: SheetInfo[] = [
      {
        title: this.tr('改名'),
        action: () => {
          this.beginRename(device);
        }
      }
    ];
    if (this.runtime.hasHostPin(device.deviceId)) {
      sheets.push({
        title: this.tr('清除公钥固定'),
        action: () => {
          AlertDialog.show({
            title: this.tr('该主机已固定公钥'),
            message: this.tr('主机重置或更换后，本地固定的公钥会对不上，导致无法连接。\n'
              + '清除后下次连接将重新信任首次看到的公钥。'),
            primaryButton: {
              value: this.tr('取消'),
              action: () => {
              }
            },
            secondaryButton: {
              value: this.tr('清除固定记录'),
              fontColor: '#F85749',
              action: () => {
                this.runtime.forgetHostPin(device.deviceId);
                this.errorMsg = '';
                this.infoMsg = this.tr('已清除该主机的公钥固定记录');
              }
            }
          });
        }
      });
    }
    ActionSheet.show({
      title: device.name.length > 0 ? device.name : device.deviceId,
      message: this.tr('主机操作'),
      sheets: sheets
    });
  }

  /** 会话名是否长到需要跑马灯（> 12 个字符才滚，短名字保持自然宽度）。 */
  private titleNeedsMarquee(): boolean {
    return this.currentSessionTitle.length > 12;
  }

  /** 当前服务器胶囊文案  /** 顶栏切换按钮的文案：只给「官方 / 本地 / 自定义」短标签，长邮箱不该出现在这里。 */
  private accountSwitchLabel(): string {
    const url: string = this.runtime.serverUrl;
    if (url.length === 0) {
      return this.tr('切换账号');
    }
    const host: string = serverHostLabel(url);
    if (url.indexOf('dsh.r2049.cn') >= 0) {
      return this.tr('官方') + ' · ' + host;
    }
    if (url.indexOf('192.168.') >= 0 || url.indexOf('127.0.0.1') >= 0 || url.indexOf('localhost') >= 0) {
      return this.tr('本地') + ' · ' + host;
    }
    return host;
  }

  /** 主机选择页直接切换服务器/账号：列出已保存的登录态，点了就换（不用重输密码）。 */
  private openAccountSwitcher(): void {
    this.showMoreMenu = false;
    this.showServerSwitch = true;
  }

  /** 服务器候选：已保存的登录态 + 内置的官方/本地出口（去重）。 */
  private serverChoices(): ServerChoice[] {
    const out: ServerChoice[] = [];
    const currentUrl: string = this.runtime.serverUrl;
    const currentEmail: string = this.runtime.email;
    const push = (url: string, email: string, profile: SavedProfile | undefined): void => {
      const emailFull: string = email;
      for (const existing of out) {
        // 同一个服务器只留一条（先入为主的是已保存的登录态）
        if (existing.url === url) {
          return;
        }
      }
      const choice: ServerChoice = new ServerChoice();
      choice.url = url;
      choice.account = this.shortEmail(emailFull);
      choice.accountFull = emailFull;
      choice.profile = profile;
      choice.host = serverHostLabel(url);
      choice.label = this.serverTag(url);
      choice.active = url === currentUrl && emailFull === currentEmail;
      out.push(choice);
    };
    for (const profile of this.profilesList) {
      push(profile.baseUrl, profile.email, profile);
    }
    push('https://dsh.r2049.cn', '', undefined);
    push('http://192.168.11.128:8080', '', undefined);
    return out;
  }

  /** 服务器短标签：官方 / 本地 / 自定义。 */
  private serverTag(url: string): string {
    if (url.indexOf('dsh.r2049.cn') >= 0) {
      return this.tr('官方服务器');
    }
    if (url.indexOf('192.168.') >= 0 || url.indexOf('127.0.0.1') >= 0 || url.indexOf('localhost') >= 0) {
      return this.tr('本地服务器');
    }
    return this.tr('自定义服务器');
  }

  /** 邮箱只留前缀并截断，避免长数字串撑行。 */
  private shortEmail(email: string): string {
    const at: number = email.indexOf('@');
    const head: string = at > 0 ? email.substring(0, at) : email;
    return head.length > 16 ? head.substring(0, 16) + '…' : head;
  }

  /** 选中某条服务器：有保存的登录态就直接切，没有就带上地址去登录页。 */
  /** 跨天时插一条日期分隔；同一天不打断。 */
  private shouldShowDayDivider(index: number): boolean {
    const rows: ChatItem[] = this.chatRows();
    if (index <= 0 || index >= rows.length) {
      return false;
    }
    const current: number = rows[index].timestamp;
    const previous: number = rows[index - 1].timestamp;
    if (current <= 0) {
      return false;
    }
    if (previous <= 0) {
      return index === 0;
    }
    return !sameDay(current, previous);
  }

  /** 这条回复是否需要折叠：非流式、没被展开过、且超过 24 行。 */
  private isLongCollapsed(item: ChatItem): boolean {
    if (item.streaming || this.expandedMessages.includes(item.id)) {
      return false;
    }
    return this.textLineCount(item.text) > 24;
  }

  /** 文本行数（粗算，用于判断要不要折叠）。 */
  private textLineCount(text: string): number {
    return text.split('\n').length;
  }

  /** 折叠到前 18 行，行尾加省略提示。 */
  /** 气泡里实际显示的文本：开了打码且没点「看原文」就把 Key/Token 遮掉。 */
  private bubbleText(item: ChatItem): string {
    if (!this.runtime.secretMask || this.revealedSecrets.indexOf(item.id) >= 0) {
      return item.text;
    }
    return maskSecrets(item.text);
  }

  /** 这条气泡是否「被遮挡过，可以展开看原文」。 */
  private showsMaskedHint(item: ChatItem): boolean {
    if (!this.runtime.secretMask || this.revealedSecrets.indexOf(item.id) >= 0) {
      return false;
    }
    return maskSecrets(item.text) !== item.text;
  }

  private collapseText(text: string): string {
    const lines: string[] = text.split('\n');
    if (lines.length <= 18) {
      return text;
    }
    return lines.slice(0, 18).join('\n') + '\n\n…';
  }

  /** 文件卡从「这条消息实际显示的正文」里抽：巡检心跳只认可见部分，敏感内容按打码后的文本。 */
  private visibleFileCardText(item: ChatItem): string {
    if (item.text.length > 0 && this.heartbeatBody(item).length > 0) {
      return this.heartbeatOpen(item) ? item.text : this.heartbeatBody(item);
    }
    return this.bubbleText(item);
  }

  /** 这条助手消息有没有可点开的文件（没有就不建卡片的空节点）。 */
  /** 文件卡左上角的类型角标：md / zip / pdf / docx，取不到就给 FILE。 */
  private fileExtBadge(name: string): string {
    const dot: number = name.lastIndexOf('.');
    if (dot < 0 || dot === name.length - 1) {
      return 'FILE';
    }
    const ext: string = name.substring(dot + 1).toUpperCase();
    return ext.length > 4 ? ext.substring(0, 4) : ext;
  }

  private hasMessageFileCards(item: ChatItem): boolean {
    return !item.streaming && assistantFileCards(this.visibleFileCardText(item)).length > 0;
  }

  private deviceDetail(): RemoteHostDevice | undefined {
    for (const device of this.devices) {
      if (device.deviceId === this.deviceDetailId) {
        return device;
      }
    }
    return undefined;
  }

  private deviceDetailName(): string {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    return device === undefined ? '' : device.name;
  }

  private deviceDetailOnline(): boolean {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    return device === undefined ? false : device.online;
  }

  private deviceDetailOnlineLabel(): string {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    return device === undefined ? '' : this.hostSeenLabel(device);
  }

  private deviceDetailField(key: string): string {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    if (device === undefined) {
      return '';
    }
    if (key === 'platform') {
      return device.platform;
    }
    if (key === 'harnessVersion') {
      return device.harnessVersion;
    }
    return device.clientVersion;
  }

  private deviceDetailLastSeen(): string {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    if (device === undefined || device.lastSeenAt <= 0) {
      return '';
    }
    const date: Date = new Date(device.lastSeenAt);
    const pad = (n: number): string => n < 10 ? '0' + n : '' + n;
    return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate())
      + ' ' + pad(date.getHours()) + ':' + pad(date.getMinutes());
  }

  private deviceDetailFingerprint(): string {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    if (device === undefined || device.identityKey.length === 0) {
      return '';
    }
    const key: string = device.identityKey;
    return key.length > 24 ? key.substring(0, 12) + '…' + key.substring(key.length - 8) : key;
  }

  private copyDeviceDetail(): void {
    const device: RemoteHostDevice | undefined = this.deviceDetail();
    if (device === undefined) {
      return;
    }
    const lines: string[] = [
      'name: ' + device.name,
      'deviceId: ' + device.deviceId,
      'platform: ' + device.platform,
      'harness: ' + device.harnessVersion,
      'client: ' + device.clientVersion,
      'online: ' + (device.online ? 'yes' : 'no'),
      'lastSeen: ' + this.deviceDetailLastSeen(),
      'identityKey: ' + device.identityKey
    ];
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'));
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      promptAction.showToast({ message: this.tr('已复制主机信息') });
    }).catch(() => undefined);
  }

  /** 会话列表实际展示的条目：搜索优先，其次「只看收藏」。 */
  /** 会话列表里出现过的不同工作区（按会话数降序，最多 6 个）。 */
  private sessionWorkspaces(): string[] {
    const counts: Map<string, number> = new Map<string, number>();
    for (const session of this.sessions) {
      if (session.cwd.length === 0) {
        continue;
      }
      counts.set(session.cwd, (counts.get(session.cwd) ?? 0) + 1);
    }
    const keys: string[] = [];
    counts.forEach((count: number, cwd: string) => {
      keys.push(cwd);
    });
    keys.sort((a: string, b: string) => (counts.get(b) ?? 0) - (counts.get(a) ?? 0));
    return keys.slice(0, 6);
  }

  private isArchivedSession(sessionId: string): boolean {
    return this.archivedIds.includes(sessionId);
  }

  private isPinnedSession(sessionId: string): boolean {
    return this.pinnedIds.includes(sessionId);
  }

  /**
   * 搜索用哪批会话：优先主机返回的结果；主机没给（或该主机不支持 session/search）时，
   * 退化成在本地会话列表里按标题 / 工作区名过滤 —— 不能让搜索框敲了字什么都不变。
   */
  private searchBaseSessions(): HarnessRemoteSession[] {
    if (this.sessionSearchResults.length > 0) {
      return this.sessionSearchResults;
    }
    const query: string = this.sessionSearchInput.trim().toLowerCase();
    if (query.length === 0) {
      return this.sessions;
    }
    const hits: HarnessRemoteSession[] = [];
    for (const session of this.sessions) {
      const title: string = session.title.toLowerCase();
      const workspace: string = session.cwd.toLowerCase();
      if (title.indexOf(query) >= 0 || workspace.indexOf(query) >= 0) {
        hits.push(session);
      }
    }
    return hits;
  }

  private visibleSessions(): HarnessRemoteSession[] {
    const base: HarnessRemoteSession[] = this.sessionSearchActive
      ? this.searchBaseSessions() : this.sessions;
    const list: HarnessRemoteSession[] = [];
    const query: string = this.sessionSearchActive ? this.sessionSearchInput.trim() : '';
    for (const session of base) {
      // 子会话不进平铺列表；空白占位只保留当前打开的那个、也不参与搜索（对齐 Desktop/Android）
      if (!isVisibleSession(session.sessionId, session.blank, session.origin, this.currentSessionId, query)) {
        continue;
      }
      // 归档的会话默认不进列表；搜索时照常给结果，别让搜到的会话凭空消失
      if (this.workspaceFilter.length > 0 && session.cwd !== this.workspaceFilter) {
        continue;
      }
      const archived: boolean = this.isArchivedSession(session.sessionId);
      if (archived && !this.showArchived && !this.sessionSearchActive) {
        continue;
      }
      if (this.favoriteOnly && !this.runtime.isFavoriteSession(session.sessionId)) {
        continue;
      }
      list.push(session);
    }
    // 置顶最先，其次运行中，其余保持服务端给的时间顺序
    const sorted: HarnessRemoteSession[] = list.sort((a: HarnessRemoteSession, b: HarnessRemoteSession) => {
      const aPin: number = this.runtime.isPinnedSession(a.sessionId) ? 1 : 0;
      const bPin: number = this.runtime.isPinnedSession(b.sessionId) ? 1 : 0;
      if (aPin !== bPin) {
        return bPin - aPin;
      }
      const aRunning: number = a.running ? 1 : 0;
      const bRunning: number = b.running ? 1 : 0;
      return bRunning - aRunning;
    });
    // 折叠的工作区：只留第一行当组头（搜索时不折叠，让人看全结果）
    if (this.sessionSearchActive || this.collapsedWorkspaces.length === 0) {
      return sorted;
    }
    const kept: HarnessRemoteSession[] = [];
    const seen: string[] = [];
    for (const session of sorted) {
      const label: string = this.workspaceGroupLabel(session);
      const first: boolean = !seen.includes(label);
      seen.push(label);
      if (first || !this.collapsedWorkspaces.includes(label)) {
        kept.push(session);
      }
    }
    return kept;
  }

  /** 最近访问的会话标题；列表里没有（已归档/换主机）时给个短 id。 */
  private recentSessionTitle(sessionId: string): string {
    for (const session of this.sessions) {
      if (session.sessionId === sessionId) {
        return formatSessionTitle(session);
      }
    }
    return '#' + sessionId.substring(sessionId.length - 6);
  }

  private chooseServerChoice(choice: ServerChoice): void {
    if (this.switchingServer) {
      return;
    }
    this.showServerSwitch = false;
    const profile: SavedProfile | undefined = choice.profile;
    if (profile !== undefined) {
      if (!choice.active) {
        this.runtime.switchProfile(profile);
      }
      return;
    }
    this.prefillAndLogout(choice.url);
  }

  /** 在已保存登录态里按服务器找一条。 */  /** 在已保存登录态里按服务器找一条。 */
  private findProfile(baseUrl: string): SavedProfile | undefined {
    for (const profile of this.profilesList) {
      if (profile.baseUrl === baseUrl) {
        return profile;
      }
    }
    return undefined;
  }

  /** 退出登录并把登录页的服务器地址预填成指定值（点击官方/本地切换时用）。 */
  private prefillAndLogout(baseUrl: string): void {
    this.serverInput = baseUrl;
    this.fieldsPrefilled = true;
    this.runtime.logout();
  }

  /** 文字大小：所有关键字号都过这个函数，改档位就是整体缩放。 */
  private fs(base: number): number {
    return Math.round(base * this.textScaleValue * 10) / 10;
  }

  /**
   * 聊天正文字号：在全局「文字大小」之上再乘一道「聊天排版」的字号预设。
   * 刻意读 uiChatFontStep（@State）而不是 runtime 字段：这样改档位时，
   * 读到这里的所有 Text 都会被 ArkUI 记为依赖，聊天区立即重排。
   */
  private chatFs(base: number): number {
    const step: number = this.uiChatFontStep;
    const font: number = step === 0 ? 0.9 : (step === 2 ? 1.15 : 1);
    const scaled: number = base * this.textScaleValue * font;
    return Math.round(scaled * 10) / 10;
  }

  /** 聊天正文行高：字号 × 行距预设（紧凑 1.35 / 标准 1.5 / 宽松 1.7）。 */
  private chatLineHeight(size: number): number {
    const step: number = this.uiChatLeadingStep;
    const factor: number = step === 0 ? 1.35 : (step === 2 ? 1.7 : 1.5);
    return Math.round(size * factor * 10) / 10;
  }

  /** 聊天排版当前档位（设置行右侧的说明文字）。 */
  private chatTypographyLabel(): string {
    const font: string = this.uiChatFontStep === 0 ? this.tr('小')
      : (this.uiChatFontStep === 2 ? this.tr('大') : this.tr('标准'));
    const leading: string = this.uiChatLeadingStep === 0 ? this.tr('紧凑')
      : (this.uiChatLeadingStep === 2 ? this.tr('宽松') : this.tr('标准'));
    return font + ' · ' + leading;
  }

  /** 刚发出一条消息：3 秒内把「停止」置灰，避免手滑把这一轮直接停掉。 */
  private markSendJustNow(): void {
    this.lastSendAt = Date.now();
    this.stopGuardTick = this.stopGuardTick + 1;
    if (this.stopGuardTimer < 0) {
      this.stopGuardTimer = setInterval(() => {
        this.stopGuardTick = this.stopGuardTick + 1;
        if (!this.stopGuardActive() && this.stopGuardTimer >= 0) {
          clearInterval(this.stopGuardTimer);
          this.stopGuardTimer = -1;
        }
      }, 500);
    }
  }

  /** 是否还在「刚发出」的保护期里（读 stopGuardTick 让节点跟着定时器重算）。 */
  private stopGuardActive(): boolean {
    return this.lastSendAt > 0 && this.stopGuardTick >= 0
      && Date.now() - this.lastSendAt < 3000;
  }

  private stopGuardToast(): void {
    promptAction.showToast({ message: this.tr('刚发出，稍等再停') });
  }

  /** 设备列表实际要画的主机：开了「隐藏离线」就只留在线主机。 */
  private visibleDevices(): RemoteHostDevice[] {
    const all: RemoteHostDevice[] = this.devices;
    if (!this.uiHideOffline) {
      return all;
    }
    const out: RemoteHostDevice[] = [];
    for (const device of all) {
      if (device.online) {
        out.push(device);
      }
    }
    return out;
  }

  /** 工作区浏览：跳到路径框里手输的目录（回车/「前往」都走这里）。 */
  private browseToTypedPath(): void {
    const path: string = this.browsePathInput.trim();
    if (path.length === 0) {
      return;
    }
    this.browsePathInputFocused = false;
    this.runtime.browseDirectoryResult(path).then((ok: boolean) => {
      if (!ok) {
        const why: string = this.runtime.errorMsg.length > 0 ? '：' + this.runtime.errorMsg : '';
        promptAction.showToast({ message: this.tr('无法打开这个路径') + why });
        return;
      }
      this.browsePathInput = this.runtime.browsePath;
      this.runtime.probeCreateDirectorySupport();
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('无法打开这个路径') + '：' + error.message });
    });
  }

  /** 工作区浏览：在当前目录下新建文件夹（主机没这个 RPC 时按钮禁用，不假装成功）。 */
  private createFolderHere(): void {
    const name: string = this.folderNameInput.trim();
    if (name.length === 0) {
      promptAction.showToast({ message: this.tr('文件夹名') });
      return;
    }
    this.runtime.createBrowseDirectory(name).then((created: string) => {
      if (created.length === 0) {
        const why: string = this.runtime.errorMsg.length > 0 ? this.runtime.errorMsg : this.tr('主机不支持新建文件夹');
        this.canCreateDirUi = this.runtime.canCreateDirectory;
        promptAction.showToast({ message: this.tr('创建失败：') + why });
        return;
      }
      this.folderCreateOpen = false;
      this.folderNameInput = '';
      this.browsePathInput = created;
      promptAction.showToast({ message: this.tr('已创建') });
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('创建失败：') + error.message });
    });
  }

  private setHideOffline(next: boolean): void {
    this.tapHaptic();
    this.uiHideOffline = next;
    this.runtime.setHideOfflineHosts(next);
  }

  /**
   * 一条消息要显示的图片：本地刚发的直接在 item.images 里；
   * 历史的只有 attachmentId，从运行时缓存里取（拉不到就是空，不占位）。
   */
  /** 心跳消息折成可读正文；不是心跳就是空串。 */
  private heartbeatBody(item: ChatItem): string {
    const role: string = item.kind === 'user' ? 'user' : 'assistant';
    return heartbeatBodyOf(item.text, role);
  }

  private heartbeatOpen(item: ChatItem): boolean {
    return this.heartbeatExpanded.includes(item.id);
  }

  private toggleHeartbeat(item: ChatItem): void {
    if (this.heartbeatOpen(item)) {
      this.heartbeatExpanded = this.heartbeatExpanded.filter((id: string) => id !== item.id);
      return;
    }
    this.heartbeatExpanded = this.heartbeatExpanded.concat([item.id]);
  }

  /** 跨智能体移交消息的解析缓存：一条长信封没必要每帧都重新切一遍。 */
  private handoffCache: Map<string, HandoffInfo | undefined> = new Map<string, HandoffInfo | undefined>();

  private handoffInfoOf(item: ChatItem): HandoffInfo | undefined {
    if (item.kind !== 'user') {
      return undefined;
    }
    if (this.handoffCache.has(item.id)) {
      return this.handoffCache.get(item.id);
    }
    const parsed: HandoffInfo | undefined = parseHandoffMessage(item.text);
    if (this.handoffCache.size > 400) {
      this.handoffCache.clear();
    }
    this.handoffCache.set(item.id, parsed);
    return parsed;
  }

  private hasHandoff(item: ChatItem): boolean {
    return this.handoffInfoOf(item) !== undefined;
  }

  /** 交接卡片默认展开（对齐上游 0.6.9）：折叠集合里没有这条就是展开。 */
  private handoffOpen(item: ChatItem): boolean {
    return !this.handoffCollapsed.includes(item.id);
  }

  private toggleHandoff(item: ChatItem): void {
    if (this.handoffOpen(item)) {
      this.handoffCollapsed = this.handoffCollapsed.concat([item.id]);
      return;
    }
    this.handoffCollapsed = this.handoffCollapsed.filter((id: string) => id !== item.id);
  }

  private handoffTitle(item: ChatItem): string {
    const info: HandoffInfo | undefined = this.handoffInfoOf(item);
    if (info === undefined) {
      return '';
    }
    const from: string = info.sourceBackend;
    const to: string = info.targetBackend;
    return this.tr('上下文移交') + ' · ' + from + ' → ' + to;
  }

  private handoffStats(item: ChatItem): string {
    const info: HandoffInfo | undefined = this.handoffInfoOf(item);
    if (info === undefined) {
      return '';
    }
    let text: string = '' + info.turns + this.tr(' 轮对话');
    if (info.files > 0) {
      text = text + ' · ' + info.files + this.tr(' 个改动文件');
    }
    return text;
  }

  private handoffPreset(item: ChatItem): string {
    const info: HandoffInfo | undefined = this.handoffInfoOf(item);
    if (info === undefined || info.preset === 'custom') {
      return '';
    }
    return info.preset === 'review' ? this.tr('代码审核') : this.tr('继续开发');
  }

  private handoffBody(item: ChatItem): string {
    const info: HandoffInfo | undefined = this.handoffInfoOf(item);
    return info === undefined ? '' : info.contextBody;
  }

  private handoffInstruction(item: ChatItem): string {
    const info: HandoffInfo | undefined = this.handoffInfoOf(item);
    return info === undefined ? '' : info.instruction;
  }

  /**
   * 这条消息要显示的图片。
   *
   * 本机刚发的图有本地预览（item.images），主机回显时又会带上 attachmentId；
   * 两边是同一张图但字节不完全相同（本地压过、主机是原图），按字节去重去不掉，
   * 于是气泡里同图出现两份。规则：有本地预览就只显示本地预览，没有再按 id 补水。
   */
  private messageImages(item: ChatItem): string[] {
    const local: string[] = [];
    for (const body of item.images) {
      if (body.length > 0) {
        local.push(body);
      }
    }
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    const push = (body: string): void => {
      if (body.length === 0) {
        return;
      }
      // 同一张图可能既在本地预览里、又在主机附件里（字节未必相同），
      // 用「长度 + 前 64 字符」当签名兜底，保证一个气泡里同一张图只画一次。
      const signature: string = body.length + ':' + body.substring(0, 64);
      if (seen.has(signature)) {
        return;
      }
      seen.add(signature);
      out.push(body);
    };
    for (const body of local) {
      push(body);
    }
    // 本地预览已经画了的张数，主机附件里对应的那几张就不要再画：
    // 「一张图既在本地预览、又在主机附件里」的两条来源只留一条，不再靠字节比较碰运气。
    const hydrated: string[] = [];
    for (const attachmentId of item.imageAttachmentIds) {
      const body: string = this.runtime.imageFor(attachmentId);
      if (body.length > 0) {
        hydrated.push(body);
      }
    }
    for (let i = local.length; i < hydrated.length; i++) {
      push(hydrated[i]);
    }
    return out;
  }

  /** 会话区内容最大宽度：窗口越宽放越宽，不再固定 880。 */
  private chatMaxWidth(): number {
    const w: number = this.windowWidthVp;
    if (w <= 0) {
      return 880;
    }
    if (w >= 1600) {
      return 1180;
    }
    if (w >= 1200) {
      return 1020;
    }
    return 880;
  }

  /** 左侧会话栏宽度：宽窗口下按比例放宽，窄窗口保持 300。 */
  /** 竖屏抽屉宽度（屏宽 82%），跟手位移按它换算。 */
  /**
   * 三栏：会话 | 聊天 | 会话详情。给超宽窗口（2in1 全屏、三折叠三屏展开、大屏平板横放）用，
   * 阈值取 1180vp——再窄右栏会把消息区压到 600 以下。
   */
  private showThreePane(): boolean {
    return this.uiShowInspector && this.windowWidthVp >= 1180
      && this.windowHeightVp >= 560 && this.phase === PHASE_CHAT;
  }

  /**
   * 是否走「会话 + 聊天」双栏。
   * 按断点（窗口宽度 ≥ 600vp）而不是横竖屏判断：平板竖屏、折叠屏展开、PC 窗口都该分栏，
   * 手机横屏（宽 800 但高 360）反而该保持单列。
   */
  private showTwoPane(): boolean {
    // 宽 ≥ 600vp（md 起）且高 ≥ 480vp：手机横屏（840×360）高度不够，仍走单列
    return this.windowWidthVp >= 600 && this.windowHeightVp >= 480
      && this.phase === PHASE_CHAT;
  }

  /**
   * 铰链留白：API 26 的 AvoidAreaType 里没有铰链类型，
   * 只能按「半折态 + 窗口高度」估一个合理间距（不同机型铰链宽度不一样，取 1.2%，夹在 8–24vp）。
   */
  private hingeGapVp(): number {
    const h: number = this.windowHeightVp > 0 ? this.windowHeightVp : 800;
    return Math.round(Math.min(24, Math.max(8, h * 0.012)));
  }

  /** 分栏里会话栏的宽度：用户拖过就用记住的值，否则按窗口比例（夹在 240–460）。 */
  private splitPaneWidth(): number {
    const saved: number = this.runtime.splitWidth;
    const w: number = this.windowWidthVp > 0 ? this.windowWidthVp : 900;
    if (saved > 0) {
      return saved;
    }
    return Math.round(Math.min(460, Math.max(240, w * 0.3)));
  }

  private drawerWidthVp(): number {
    const w: number = this.windowWidthVp > 0 ? this.windowWidthVp : 360;
    return Math.round(w * 0.82);
  }

  /** 松手后归位：过阈值就滑到底，否则弹回并卸载。 */
  private settleDrawer(open: boolean): void {
    if (this.drawerCloseTimer >= 0) {
      clearTimeout(this.drawerCloseTimer);
      this.drawerCloseTimer = -1;
    }
    this.getUIContext().animateTo({ duration: 220, curve: Curve.Friction }, () => {
      this.drawerOpen = open ? 1 : 0;
    });
    if (!open) {
      this.drawerCloseTimer = setTimeout(() => {
        this.showSessions = false;
        this.drawerCloseTimer = -1;
      }, 230);
    }
  }

  /** 点按钮/手势完成后展开抽屉。 */
  private openDrawer(): void {
    if (this.showSessions && this.drawerOpen >= 1) {
      return;
    }
    if (this.drawerCloseTimer >= 0) {
      clearTimeout(this.drawerCloseTimer);
      this.drawerCloseTimer = -1;
    }
    this.showSessions = true;
    this.drawerOpen = 0;
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.drawerOpen = 1;
    });
  }

  private closeDrawer(): void {
    this.settleDrawer(false);
  }

  /** 打开「新建会话」选工作区弹层；先刷新列表，主机不支持时只影响可选项。 */
  private openNewSessionSheet(): void {
    this.runtime.loadWorkspaces().catch(() => undefined);
    this.newSessionSheetOpen = true;
  }

  /** 选定工作区后真正建会话；空串表示沿用当前会话的目录。 */
  private startNewSession(workspaceId: string): void {
    this.runtime.setSelectedWorkspace(workspaceId);
    this.newSessionSheetOpen = false;
    this.closeDrawer();
    this.runtime.createNewSession();
  }

  /**
   * 顶部安全区：手机/平板有系统状态栏，直接用系统给的高度；
   * 只有 2in1 全屏这种读不到状态栏（=0）的情况才兜底，避免标题被窗口标题栏压住。
   */
  private topSafePadding(): number {
    if (this.topInset > 0) {
      return this.topInset;
    }
    return this.isWideLayout() ? 44 : 12;
  }

  /**
   * 底部安全区：手机只让出导航条，别留多余空白；2in1 全屏底部是系统 Dock，
   * 要多让一些，否则账号行会被 Dock 压掉。
   */
  private bottomSafePadding(): number {
    if (this.isWideLayout()) {
      return Math.max(this.bottomInset, 56);
    }
    // 手机上系统报的导航区高度常常是 50vp 往上（含手势区），按它留白会空一大条，
    // 这里只让出导航条本身的可视高度，多留 8vp 呼吸位。
    // 保留一点呼吸位：贴死到屏幕边缘反而显挤（82px 那版是用户认可的观感）
    return 8;
  }

  /** 设备页内容列宽：按断点给（手机满宽 / 平板 1040 / 2in1 1200），都居中。 */
  private deviceColumnWidth(): number {
    return contentColumnWidth(this.breakpoint, this.windowWidthVp);
  }

  /** 宽屏判断统一入口，避免页面里到处散落 width >= 900 之类的魔法数。 */
  /** 手机窄屏（xs/sm）：输入坞按紧凑口径排，别把输入框挤成一条缝。 */
  private compactDock(): boolean {
    return isCompactWidth(this.breakpoint);
  }

  private isWideLayout(): boolean {
    return isExpandedWidth(this.breakpoint);
  }

  /**
   * 会话行密度：设置里显式选了就听设置（0 自动 / 1 紧凑 / 2 超紧凑），
   * 「自动」时只在分栏下收紧，单列保持宽松版。
   */
  private compactRows(): boolean {
    if (this.runtime.layoutDensity === 1 || this.runtime.layoutDensity === 2) {
      return true;
    }
    return this.showTwoPane() || this.showThreePane();
  }

  /** 超紧凑：会话行不显示轮数与工作区目录，只留标题与时间。 */
  private ultraCompactRows(): boolean {
    return this.runtime.layoutDensity === 2;
  }

  /** 小女仆的出场条件：窗口够高就出来，手机横屏（约 405vp）这种就不挤列表。 */
  private showMascot(): boolean {
    return mascotVisible(this.breakpoint, this.windowHeightVp);
  }

  /** 分栏里会话栏宽度：拖过分隔条就用记住的值，否则按窗口 20%（夹在 260–380）。 */
  private listPanelWidth(): number {
    const saved: number = this.runtime.splitWidth;
    if (saved > 0) {
      return saved;
    }
    const w: number = this.windowWidthVp;
    if (w <= 0) {
      return 300;
    }
    const computed: number = Math.round(w * 0.2);
    return Math.max(260, Math.min(380, computed));
  }

  /** 顶栏数据面徽标：LAN/P2P/TURN 是直连，Relay 是中继（中文界面显示「中继」）。 */
  private transportBadgeText(): string {
    if (this.connectedTransport === 'relay') {
      return this.en() ? 'Relay' : '中继';
    }
    if (this.connectedTransport === 'lan') {
      return 'LAN';
    }
    if (this.connectedTransport === 'p2p') {
      return 'P2P';
    }
    if (this.connectedTransport === 'turn') {
      return 'TURN';
    }
    return '';
  }

  /** 桌宠表情：干活 🐳 · 等你确认 🙋 · 刚做完 ✨ · 待命 🌙。 */
  private petFace(): string {
    const state: string = this.runtime.petState();
    if (state === 'working') {
      return '🐳';
    }
    if (state === 'waiting') {
      return '🙋';
    }
    if (state === 'done') {
      return '✨';
    }
    return '🌙';
  }

  /** 自备桌宠素材的规格说明（写清目录、清单字段与图片要求）。 */
  private petSpecText(): string {
    return this.tr('素材说明') + '\n'
      + this.tr('目录') + '：' + PetPack.userPackPath() + '\n'
      + this.tr('清单') + '：pack.json（' + this.tr('结构同内置包') + '）\n'
      + this.tr('字段') + '：animations.{idle,typing,thinking,happy,sleeping}，'
      + this.tr('每项含 sheet / frameW / frameH / frames[{i,ms}]') + '\n'
      + this.tr('图片') + '：PNG，横向精灵图，帧宽高需与 frameW/frameH 一致；'
      + this.tr('建议单帧 128–256px、整图不超过 4096px 宽') + '\n'
      + this.tr('可选') + '：只提供 idle 也能用，其余状态自动回落到 idle。';
  }

  /** 停掉精灵图帧循环。 */  /** 停掉精灵图帧循环。 */
  private stopPetAnimation(): void {
    if (this.petTimer >= 0) {
      clearTimeout(this.petTimer);
      this.petTimer = -1;
    }
  }

  /** 按当前桌宠状态切动画；同一段动画不重开。 */
  private restartPetAnimation(): void {
    if (!PetPack.ready()) {
      return;
    }
    const sleepy: boolean = this.runtime.petState() === 'idle' && this.petIdleSince > 0
      && Date.now() - this.petIdleSince > 180000 && PetPack.anim('sleeping') !== undefined;
    const next: string = sleepy ? 'sleeping' : PetPack.animNameFor(this.runtime.petState());
    if (next.length === 0 || next === this.petAnim) {
      return;
    }
    this.stopPetAnimation();
    this.petAnim = next;
    this.petFrameCursor = 0;
    const tick = (): void => {
      const anim: PetAnim | undefined = PetPack.anim(this.petAnim);
      if (anim === undefined || anim.frames.length === 0) {
        return;
      }
      const frame = anim.frames[this.petFrameCursor % anim.frames.length];
      this.petFrame = frame.index;
      this.petFrameCursor += 1;
      this.petTimer = setTimeout(tick, Math.max(40, frame.ms));
    };
    tick();
  }

  /** 有面板/抽屉盖在会话上时先收起桌宠，别压在人家的按钮上。 */
  private petOverlayAllowed(): boolean {
    return !this.showSettings && !this.showSessionPanel && !this.previewActive
      && !this.messageActionsOpen && !this.drawerOpenFlag() && !this.tintPickerOpen
      && !this.typographyOpen
      && !this.diagnosticsOpen && !this.filePreviewOpen && !this.inSessionSearchOpen
      && !this.choiceOpen && !this.promptPanelOpen;
  }

  private drawerOpenFlag(): boolean {
    return this.drawerOpen > 0.02;
  }

  /** 桌宠：有鲸娘素材就放精灵图，没有就退回 emoji。 */
  @Builder
  PetWidget() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Column({ space: 4 }) {
      Row({ space: 6 }) {
          if (PetPack.ready() && this.petAnim.length > 0) {
            this.PetSprite()
          } else {
            Text(this.petFace())
              .fontSize(this.runtime.petState() === 'working' ? 22 : 20)
              // 干活时轻微「呼吸」，待命时静止；用 iterations: -1 做无限往返，不额外开定时器
              .scale(this.runtime.petState() === 'working' ? { x: 1.12, y: 1.12 } : { x: 1, y: 1 })
              .animation({
                duration: 1100,
                curve: Curve.EaseInOut,
                iterations: this.runtime.petState() === 'working' ? -1 : 1,
                playMode: PlayMode.Alternate
              })
          }
          // 台词只在这里显示，用原来那颗气泡的字体配色（fs(11) + 主文字色），
          // 不再给文字套第二层气泡
          if (this.petTalkLine().length > 0) {
            // 用回原来桌宠气泡里的字体配色：小一号、次要灰（和截图里那版一致）
            Text(this.petTalkLine())
              .fontSize(10)
              .fontColor(this.pal().text3)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: 128 })
          }
        }
        .padding({ left: 8, right: 10, top: 4, bottom: 4 })
        .backgroundColor(this.pal().card)
        .borderRadius(14)
        .border({ width: 1, color: this.pal().border })
        .margin({ bottom: 4 })
        // 双击优先：onClick 会和 TapGesture(count:2) 抢事件，双击永远轮不到
        .onClick(() => {
          this.onPetTap();
        })
        // 长按 350ms 授权拖动；授权后跟手指走，松手弹回原位并放开授权。
        // 用 parallelGesture 而不是 Sequence：Sequence 一旦结束就再也不会重新开始，
        // 这就是「拖过一次以后再也拖不动」的原因。
        .gesture(GestureGroup(GestureMode.Parallel,
          LongPressGesture({ repeat: false, duration: 350 })
            .onAction(() => {
              this.petArmed = true;
              this.petDragging = true;
              this.tapHaptic();
            }),
          PanGesture({ fingers: 1, distance: 2 })
            .onActionUpdate((event: GestureEvent) => {
              if (!this.petArmed) {
                return;
              }
              this.petDragX = event.offsetX;
              this.petDragY = event.offsetY;
            })
            .onActionEnd(() => {
              if (!this.petArmed) {
                return;
              }
              this.petArmed = false;
              this.petDragging = false;
              this.returnPetWithRandomPath();
            })
            .onActionCancel(() => {
              if (!this.petArmed) {
                return;
              }
              this.petArmed = false;
              this.petDragging = false;
              this.returnPetWithRandomPath();
            })
        ))
      }
      .alignItems(HorizontalAlign.End)
    }
    // 抬到输入坞上方；输入框长高时跟着上移（offset 不参与布局，位置更好控）
    .margin({ right: 14 })
    .offset({ x: this.petDragX, y: -(this.dockHeight + 10) + this.petDragY })
    // 拖动时轻微放大 + 提高层级，松手回弹由 animateTo 负责
    // 锚点放右下角：放大时朝左上「鼓」，宠物不会被推出屏幕
    .scale({ x: this.petDragging ? 2 : 1, y: this.petDragging ? 2 : 1,
      centerX: '100%', centerY: '100%' })
    .animation({ duration: 220, curve: Curve.EaseOut })
    .animation({ duration: 160, curve: Curve.EaseOut })
    .zIndex(this.petDragging ? 80 : 0)
    .hitTestBehavior(HitTestMode.Transparent)
    .width('100%')
    .height('100%')
  }

  /** 双击炸屏用的全屏层：居中放大当前帧，盖满整屏。 */
  @Builder
  PetBoomOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(6,10,20,0.55)')
      Stack({ alignContent: Alignment.TopStart }) {
        Image(this.petPixel())
          .width(this.petSheetWidth())
          .height(this.petFrameHeight())
          .objectFit(ImageFit.Fill)
          .interpolation(ImageInterpolation.None)
          .position({ x: -this.petFrame * this.petFrameWidth(), y: 0 })
      }
      .width(this.petFrameWidth())
      .height(this.petFrameHeight())
      .clip(true)
      .scale({ x: this.petBoomScale, y: this.petBoomScale })
    }
    .width('100%')
    // 铺满整个窗口（含状态栏/顶栏区域），否则顶部会露出聊天界面
    .height(this.windowHeightVp > 0 ? this.windowHeightVp : 800)
    .position({ x: 0, y: -this.topSafePadding() })
    .zIndex(90)
    .opacity(this.petBoomOpacity)
    // 不在炸屏时彻底不参与布局与命中测试，否则它会挡住桌宠的点击
    .visibility(this.petBoomVisible ? Visibility.Visible : Visibility.None)
    .hitTestBehavior(HitTestMode.None)
  }

  /** 把精灵图按帧裁出来显示：外层裁切 + 内层按帧横向偏移。 */
  @Builder
  PetSprite() {
    Stack({ alignContent: Alignment.TopStart }) {
      Image(this.petPixel())
        .width(this.petSheetWidth())
        .height(this.petFrameHeight())
        // Fill：组件已经是「整张精灵图 × 放大倍数」，用 Fill 才能把 52×49 的像素图放大到 104×98
        .objectFit(ImageFit.Fill)
        .interpolation(ImageInterpolation.None)
        .position({ x: -this.petFrame * this.petFrameWidth(), y: 0 })
    }
    .width(this.petFrameWidth())
    .height(this.petFrameHeight())
    .clip(true)
  }

  private petPixel(): image.PixelMap | undefined {
    const anim: PetAnim | undefined = PetPack.anim(this.petAnim);
    return anim === undefined ? undefined : anim.pixel;
  }

  private petFrameWidth(): number {
    const anim: PetAnim | undefined = PetPack.anim(this.petAnim);
    return anim === undefined ? 0 : anim.frameW * PET_SCALE;
  }

  private petFrameHeight(): number {
    const anim: PetAnim | undefined = PetPack.anim(this.petAnim);
    return anim === undefined ? 0 : anim.frameH * PET_SCALE;
  }

  /** 整张精灵图的显示宽度（按真实像素宽 × 缩放）。 */
  private petSheetWidth(): number {
    const anim: PetAnim | undefined = PetPack.anim(this.petAnim);
    return anim === undefined ? 0 : anim.sheetW * PET_SCALE;
  }

  /**
   * 鱼娘说的话：按当前活动给不同台词，并且每 4 秒轮换一句，
   * 免得一直显示同一句像卡住了。台词都很短，气泡不会被撑大。
   */
  /** 桌宠气泡里显示的那一句：临时台词优先，其次按活动状态。 */
  private petTalkLine(): string {
    if (this.petQuip.length > 0) {
      return this.petQuip;
    }
    return this.petHint();
  }

  private petHint(): string {
    // 台词由运行时统一决定（事件优先，其次状态 + 轮换），这里只做翻译
    return this.tr(this.runtime.petLine(this.petTalkTick));
  }

  /** 最近两条工具调用里有没有“写代码/跑命令”，用来决定鱼娘说“别催”还是“让我想想”。 */
  private petLooksLikeCoding(): boolean {
    let seen: number = 0;
    for (let i = this.messages.length - 1; i >= 0 && seen < 6; i--) {
      const item: ChatItem = this.messages[i];
      if (item.kind !== 'tool') {
        continue;
      }
      seen += 1;
      const name: string = item.toolName.toLowerCase();
      if (name.indexOf('write') >= 0 || name.indexOf('edit') >= 0
        || name.indexOf('patch') >= 0 || name.indexOf('bash') >= 0
        || name.indexOf('shell') >= 0 || name.indexOf('apply') >= 0) {
        return true;
      }
    }
    return false;
  }

  private themeTintLabel(): string {
    return this.tintName(this.uiThemeTint);
  }

  private transportBadgeColor(): string {
    return this.connectedTransport === 'relay' ? '#C88418' : '#1E9E6A';
  }

  private transportBadgeBg(): string {
    return this.connectedTransport === 'relay' ? 'rgba(240,160,32,0.14)' : 'rgba(52,211,153,0.16)';
  }

  private permissionLabel(): string {
    const preset: string = this.runtime.permissionPreset;
    if (preset === 'read-only') {
      return t('只读');
    }
    if (preset === 'workspace-write') {
      return t('可写');
    }
    if (preset === 'danger-full-access') {
      return t('完全');
    }
    return t('权限');
  }

  private currentSessionInfo(): HarnessRemoteSession | undefined {
    for (const session of this.sessions) {
      if (session.sessionId === this.currentSessionId) {
        return session;
      }
    }
    return undefined;
  }

  /** Short contextual facts about the open session, shown above the input bar. */
  private contextPills(): string[] {
    const pills: string[] = [];
    const session: HarnessRemoteSession | undefined = this.currentSessionInfo();
    if (session === undefined) {
      return pills;
    }
    if (session.cwd.length > 0) {
      const label: string = cwdLabel(session.cwd);
      if (label.length > 0) {
        pills.push(label);
      }
    }
    if (session.turns > 0) {
      pills.push(`${session.turns} 轮`);
    }
    if (session.contextPercent > 0) {
      pills.push(`上下文 ${session.contextPercent}%`);
    }
    return pills;
  }

  private beginRename(device: RemoteHostDevice): void {
    this.renamingDeviceId = device.deviceId;
    this.renameInput = this.displayNameFor(device);
  }

  private confirmRename(): void {
    if (this.renamingDeviceId.length > 0) {
      this.runtime.setDeviceAlias(this.renamingDeviceId, this.renameInput);
    }
    this.renamingDeviceId = '';
    this.renameInput = '';
  }

  private cancelRename(): void {
    this.renamingDeviceId = '';
    this.renameInput = '';
  }

  private onlineDeviceCount(): number {
    let count: number = 0;
    for (const device of this.devices) {
      if (device.online) {
        count++;
      }
    }
    return count;
  }

  /** Active palette, re-evaluated whenever the theme or system mode flips. */
  private pal(): Palette {
    return applyTint(this.isDarkUi ? darkPalette() : lightPalette(), this.uiThemeTint, this.isDarkUi);
  }

  /** 读一下 languageMode 再取文案：让 Text 节点依赖到状态，切语言时才会重算。 */
  private tr(key: string): string {
    const mode: number = this.languageMode;
    return t(key);
  }

  /** 同上，用于「按语言换单位」的拼接文案。 */
  private en(): boolean {
    const mode: number = this.languageMode;
    return english();
  }

  /** 会话列表分组：新会话不再一个个孤立，按 今天/昨天/更早 归堆。 */
  /** 列表分组依据：工作区（没有 cwd 的会话归「未分组」）。 */
  private workspaceGroupLabel(session: HarnessRemoteSession): string {
    return session.cwd.length > 0 ? cwdTail(session.cwd) : this.tr('未分组');
  }

  /**
   * 会话列表 ForEach 的渲染键。ArkUI 对相同键会复用旧列表项（闭包里仍是旧的 Session / 旧的组头），
   * 工作区快照晚到、工作区改名或折叠状态变化后，对应行必须重建，否则组头和成员会一直显示旧值。
   */
  private sessionListRenderKey(session: HarnessRemoteSession): string {
    const label: string = this.workspaceGroupLabel(session);
    return session.sessionId + '#' + this.languageMode + '#'
      + label + '#' + session.cwd + '#' + session.title + '#'
      + session.updatedAt + '#' + (session.running ? '1' : '0') + '#' + session.turns + '#'
      + this.runtime.pendingConfirmationCount(session.sessionId) + '#'
      + (this.isArchivedSession(session.sessionId) ? '1' : '0') + '#'
      + (this.isPinnedSession(session.sessionId) ? '1' : '0') + '#'
      + (this.collapsedWorkspaces.includes(label) ? '1' : '0');
  }

  /** 同一工作区被折叠时，只留第一行当「组头」。 */
  private isWorkspaceCollapsed(session: HarnessRemoteSession): boolean {
    return this.collapsedWorkspaces.includes(this.workspaceGroupLabel(session));
  }

  private toggleWorkspaceGroup(label: string): void {
    const next: string[] = [];
    let removed: boolean = false;
    for (const item of this.collapsedWorkspaces) {
      if (item === label) {
        removed = true;
      } else {
        next.push(item);
      }
    }
    if (!removed) {
      next.push(label);
    }
    this.collapsedWorkspaces = next;
  }

  /** 该工作区里有多少会话（折叠时组头要显示条数）。 */
  private workspaceGroupCount(label: string): number {
    let count: number = 0;
    for (const session of this.visibleSessions()) {
      if (this.workspaceGroupLabel(session) === label) {
        count += 1;
      }
    }
    return count;
  }

  private sessionGroupGap(index: number): string {
    const list: HarnessRemoteSession[] = this.visibleSessions();
    if (index < 0 || index >= list.length) {
      return '';
    }
    // 搜索时按时间平铺，不插组头
    if (this.sessionSearchActive) {
      const label: string = sessionGroupLabel(list[index].updatedAt);
      if (index === 0) {
        return label;
      }
      return sessionGroupLabel(list[index - 1].updatedAt) === label ? '' : label;
    }
    const label: string = this.workspaceGroupLabel(list[index]);
    if (index === 0) {
      return label;
    }
    return this.workspaceGroupLabel(list[index - 1]) === label ? '' : label;
  }

  /** 标题旁的连接状态点：重连中黄、已断开红、其余绿。 */
  private connectionDotColor(): string {
    const status: string = this.runtime.reconnectStatus;
    if (status.length > 0) {
      return '#F5A623';
    }
    if (this.phase === PHASE_CONNECTING) {
      return '#F5A623';
    }
    if (!this.networkOnline) {
      return '#F85749';
    }
    return '#34D399';
  }

  /** 设备页顶部横幅：优先显示重连进度，其次提示断网。空串表示不显示。 */
  private linkBannerText(): string {
    if (this.reconnectNotice.length > 0) {
      return this.reconnectNotice;
    }
    if (this.recoveredNotice.length > 0) {
      return this.recoveredNotice;
    }
    if (!this.networkOnline) {
      return this.tr('网络已断开，恢复后自动重连');
    }
    return '';
  }

  /** 重连进度文案：第 N 次 + 还有几秒重试（每秒刷新一次）。 */
  private reconnectProgressText(): string {
    const attempt: number = this.runtime.reconnectAttemptNumber();
    const remain: number = this.runtime.nextRetryRemainMs();
    if (remain > 0) {
      return this.tr('正在重连（第 ') + attempt + this.tr(' 次，')
        + Math.ceil(remain / 1000) + this.tr(' 秒后重试）');
    }
    return this.tr('正在重连（第 ') + attempt + this.tr(' 次）…');
  }

  /** 有重连或恢复提示时每秒刷一次；都没有就把定时器收掉。 */
  private ensureReconnectTick(): void {
    const need: boolean = this.runtime.reconnecting || this.runtime.recoveredNoticeUntil > Date.now();
    if (need && this.reconnectTickTimer < 0) {
      this.reconnectTickTimer = setInterval(() => {
        if (!this.runtime.reconnecting && this.runtime.recoveredNoticeUntil <= Date.now()) {
          this.recoveredNotice = '';
          this.stopReconnectTick();
          return;
        }
        this.reconnectNotice = this.runtime.reconnecting ? this.reconnectProgressText() : '';
        if (this.runtime.recoveredNoticeUntil > Date.now() && this.runtime.recoveredMs() > 0) {
          this.recoveredNotice = this.tr('已恢复连接 · 用时 ')
            + (Math.round(this.runtime.recoveredMs() / 100) / 10) + this.tr(' 秒');
        } else {
          this.recoveredNotice = '';
        }
      }, 1000);
    } else if (!need) {
      this.stopReconnectTick();
    }
  }

  private stopReconnectTick(): void {
    if (this.reconnectTickTimer >= 0) {
      clearInterval(this.reconnectTickTimer);
      this.reconnectTickTimer = -1;
    }
  }

  /** 设备页底部统计：英文环境换单位，避免模板里嵌死「台 / 在线」。 */
  private hostCountLabel(): string {
    return this.en() ? `${this.devices.length} hosts` : `${this.devices.length} 台主机`;
  }

  private onlineCountLabel(): string {
    return this.en() ? `${this.onlineDeviceCount()} online` : `${this.onlineDeviceCount()} 在线`;
  }

  private themeLabel(mode: number): string {
    if (mode === 1) {
      return this.tr('浅色');
    }
    if (mode === 2) {
      return this.tr('深色');
    }
    return this.tr('跟随系统');
  }

  private themeChoices(): ThemeChoice[] {
    return [
      new ThemeChoice(LANG_SYSTEM, '跟随系统', '跟着系统的深浅色走'),
      new ThemeChoice(1, '浅色', '始终使用浅色界面'),
      new ThemeChoice(2, '深色', '始终使用深色界面')
    ];
  }

  private textScaleChoices(): ThemeChoice[] {
    return [
      new ThemeChoice(0, '小', '0.9×'),
      new ThemeChoice(1, '标准', '1.0×'),
      new ThemeChoice(2, '大', '1.15×'),
      new ThemeChoice(3, '特大', '1.3×')
    ];
  }

  private languageChoices(): ThemeChoice[] {
    return [
      new ThemeChoice(LANG_SYSTEM, '跟随系统', '跟着系统语言走'),
      new ThemeChoice(LANG_ZH, '中文', '始终使用中文界面'),
      new ThemeChoice(LANG_EN, 'English', '始终使用英文界面')
    ];
  }

  /** 连续工具调用折叠：同段 ≥2 条收成一行「N 步」，点开再逐条看。 */
  private chatRows(): ChatItem[] {
    const source: ChatItem[] = this.messages;
    const last: ChatItem | undefined = source.length > 0 ? source[source.length - 1] : undefined;
    const key: string = `${source.length}|${last === undefined ? 0 : last.rev}|${this.languageMode}`
      + `|${this.expandedRuns.join(',')}|${this.textScaleValue}|q${this.queuedRows.length}`;
    if (key === this.chatRowsKey) {
      return this.chatRowsCache;
    }
    const rows: ChatItem[] = [];
    let index: number = 0;
    while (index < source.length) {
      const item: ChatItem = source[index];
      // 主机队列里的消息只在输入坞上方的排队条里出现，不混进会话流。
      if (item.queued) {
        index += 1;
        continue;
      }
      if (item.kind !== 'tool') {
        rows.push(item);
        index += 1;
        continue;
      }
      let end: number = index;
      while (end < source.length && source[end].kind === 'tool') {
        end += 1;
      }
      const count: number = end - index;
      if (count < 2) {
        rows.push(item);
        index = end;
        continue;
      }
      const head: ChatItem = source[index];
      const expanded: boolean = this.isRunExpanded(head.id);
      rows.push(this.toolRunItem(source, index, end, expanded));
      if (expanded) {
        for (let cursor: number = index; cursor < end; cursor += 1) {
          rows.push(source[cursor]);
        }
      }
      index = end;
    }
    const merged: ChatItem[] = this.mergeAssistantRows(rows);
    this.chatRowsKey = key;
    this.chatRowsCache = merged;
    return merged;
  }

  /**
   * 连续多段助手文本合并成一个气泡：模型经常把一段话拆成多条消息发出，
   * 不合并的话屏幕上会堆一串宽度不一的小气泡，看着很碎。
   */
  private mergeAssistantRows(rows: ChatItem[]): ChatItem[] {
    const out: ChatItem[] = [];
    let buffer: ChatItem | undefined = undefined;
    for (const row of rows) {
      if (row.kind !== 'assistant') {
        if (buffer !== undefined) {
          out.push(buffer);
          buffer = undefined;
        }
        out.push(row);
        continue;
      }
      const current: ChatItem | undefined = buffer;
      if (current === undefined) {
        const merged: ChatItem = new ChatItem();
        merged.id = row.id;
        merged.kind = 'assistant';
        merged.role = row.role;
        merged.text = row.text;
        merged.reasoning = row.reasoning;
        merged.streaming = row.streaming;
        merged.sessionId = row.sessionId;
        merged.timestamp = row.timestamp;
        merged.seq = row.seq;
        merged.rev = row.rev;
        buffer = merged;
        continue;
      }
      if (row.text.length > 0) {
        current.text = current.text.length > 0 ? `${current.text}\n\n${row.text}` : row.text;
      }
      if (row.reasoning.length > 0) {
        current.reasoning = current.reasoning.length > 0
          ? `${current.reasoning}\n${row.reasoning}` : row.reasoning;
      }
      current.streaming = row.streaming;
      current.rev = current.rev + 1;
    }
    if (buffer !== undefined) {
      out.push(buffer);
    }
    return out;
  }

  private toolRunItem(source: ChatItem[], start: number, end: number, expanded: boolean): ChatItem {
    const head: ChatItem = source[start];
    const row: ChatItem = new ChatItem();
    row.id = `run:${head.id}`;
    row.kind = 'toolrun';
    row.requestRpcId = head.id;
    row.sessionId = head.sessionId;
    row.timestamp = head.timestamp;
    row.rev = expanded ? 1 : 0;
    row.toolName = head.toolName;
    row.text = `${end - start}${t(' 步 · ')}${expanded ? t('收起') : t('展开')}`;
    row.summary = this.toolRunDetail(source, start, end);
    let running: boolean = false;
    let failed: boolean = false;
    for (let cursor: number = start; cursor < end; cursor += 1) {
      const state: string = source[cursor].toolState;
      if (state === 'running') {
        running = true;
      } else if (state === 'failed') {
        failed = true;
      }
    }
    row.toolState = running ? 'running' : (failed ? 'failed' : 'finished');
    return row;
  }

  private toolRunDetail(source: ChatItem[], start: number, end: number): string {
    const names: string[] = [];
    for (let cursor: number = start; cursor < end; cursor += 1) {
      const name: string = source[cursor].toolName;
      if (name.length > 0 && !names.includes(name)) {
        names.push(name);
      }
    }
    if (names.length === 0) {
      return '';
    }
    const shown: string[] = names.length > 3 ? names.slice(0, 3) : names;
    let detail: string = shown.join(' → ');
    if (names.length > 3) {
      detail = `${detail} → …`;
    }
    return detail;
  }

  /** 这张卡片是不是还在等用户作答（决定要不要跟着 waitTick 刷新）。 */
  private isPendingInteraction(item: ChatItem): boolean {
    if (item.kind === 'approval') {
      return item.approvalOutcome.length === 0;
    }
    if (item.kind === 'question') {
      return item.questionOutcome.length === 0;
    }
    return false;
  }

  private reasoningOpen(item: ChatItem): boolean {
    return this.expandedReasoning.includes(item.id);
  }

  /** 还在等正文时，思考过程算「思考中」。 */
  private reasoningActive(item: ChatItem): boolean {
    return item.streaming && item.text.length === 0;
  }

  /** 折叠时的一行预览：压掉换行和多余空白。 */
  private reasoningPreview(text: string): string {
    return text.replace(/\s+/g, ' ').trim();
  }

  private toggleReasoning(item: ChatItem): void {
    const next: string[] = [];
    let removed: boolean = false;
    for (const id of this.expandedReasoning) {
      if (id === item.id) {
        removed = true;
      } else {
        next.push(id);
      }
    }
    if (!removed) {
      next.push(item.id);
    }
    this.expandedReasoning = next;
  }

  private isRunExpanded(headId: string): boolean {
    return this.expandedRuns.includes(headId);
  }

  private toggleRun(headId: string): void {
    const next: string[] = [];
    let removed: boolean = false;
    for (const key of this.expandedRuns) {
      if (key === headId) {
        removed = true;
      } else {
        next.push(key);
      }
    }
    if (!removed) {
      next.push(headId);
    }
    this.expandedRuns = next;
  }

  /** 设备卡第二行：平台 + 主机版本（Host 没上报版本时只显示平台）。 */
  private hostSubtitle(device: RemoteHostDevice): string {
    const head: string = device.platform.length > 0 ? device.platform : this.tr('远程主机');
    let base: string = head;
    if (device.harnessVersion.length > 0) {
      base = `${head} · ${this.tr('主机')} ${device.harnessVersion}`;
    } else if (device.clientVersion.length > 0) {
      base = `${head} · ${this.tr('插件')} ${device.clientVersion}`;
    }
    const seen: string = this.hostSeenLabel(device);
    return device.online ? base : `${base} · ${seen}`;
  }

  /** 设备卡第三行：在线状态用绿点表达，这里只补「最近活动」，避免「在线」重复两遍。 */
  private hostSeenLabel(device: RemoteHostDevice): string {
    if (device.online) {
      return this.tr('在线');
    }
    if (device.lastSeenAt <= 0) {
      return this.tr('离线');
    }
    const diff: number = Date.now() - device.lastSeenAt;
    if (diff < 60000) {
      return this.en() ? 'just offline' : '刚刚离线';
    }
    if (diff < 3600000) {
      const minutes: number = Math.round(diff / 60000);
      return this.en() ? `${minutes}m ago` : `${minutes} 分钟前`;
    }
    if (diff < 86400000) {
      const hours: number = Math.round(diff / 3600000);
      return this.en() ? `${hours}h ago` : `${hours} 小时前`;
    }
    const days: number = Math.round(diff / 86400000);
    return this.en() ? `${days}d ago` : `${days} 天前`;
  }

  /** 设备页标题栏的溢出菜单：退出登录收进菜单，避免和刷新、主题挤成三颗按钮。 */
  private devicesMenu(): MenuElement[] {
    const items: MenuElement[] = [
      {
        value: this.tr('退出登录'),
        action: () => {
          AlertDialog.show({
            title: this.tr('退出登录'),
            message: this.tr('将清除本机保存的主机凭据，需要重新绑定才能连接。'),
            autoCancel: true,
            primaryButton: {
              value: this.tr('取消'),
              action: () => {
              }
            },
            secondaryButton: {
              value: this.tr('退出'),
              fontColor: '#F85749',
              action: () => {
                this.runtime.logout();
              }
            }
          });
        }
      }
    ];
    return items;
  }

  /** Keep the window background and system bars in sync with the active theme. */
  private syncWindowChrome(): void {
    if (this.chromeApplied && this.windowChromeDark === this.isDarkUi) {
      return;
    }
    this.chromeApplied = true;
    this.windowChromeDark = this.isDarkUi;
    const bg: string = this.pal().bg;
    const content: string = this.pal().text;
    window.getLastWindow(getContext(this)).then((win: window.Window) => {
      win.setWindowBackgroundColor(bg);
      win.setWindowSystemBarProperties({
        statusBarColor: bg,
        statusBarContentColor: content,
        navigationBarColor: bg,
        navigationBarContentColor: content
      }).catch(() => {
      });
    }).catch(() => {
    });
  }

  build() {
    // 整个界面按语言重建一次：ArkUI 对 @Builder 子树的文案节点不会因为模块级文案表
    // 变化而重算，用 ForEach 的 key 换语言时强制重建，比给每个 Text 打状态依赖可靠。
    Column() {
      ForEach([this.languageMode], (lang: number) => {
        this.RootStack()
      }, (lang: number) => `ui-${lang}-${this.themeMode}`)
    }
    .width('100%')
    .height('100%')
    .allowDrop(['general.plain-text', 'general.text', 'general.image', 'general.file',
      'general.jpeg', 'general.png'])
    .onDrop((event: DragEvent, extraParams?: string) => {
      this.handleDropData(event.getData());
    })
  }

  @Builder
  RootStack() {
    Stack() {
      // 背景：顶部一层品牌蓝，底部再压一层青色光晕。
      // 底部这层是给输入坞玻璃「有颜色可透」用的——背后是纯白的话，材质再厚也透不出光感。
      Stack() {
        Column()
          .width('100%')
          .height('100%')
          .radialGradient({ center: ['50%', '0%'], radius: '70%',
            colors: [[this.isDarkUi ? 'rgba(77,107,254,0.18)' : 'rgba(77,107,254,0.10)', 0],
              ['rgba(77,107,254,0)', 1]] })
        Column()
          .width('100%')
          .height('100%')
          .radialGradient({ center: ['50%', '100%'], radius: '58%',
            colors: [[this.isDarkUi ? 'rgba(34,211,238,0.26)' : 'rgba(34,211,238,0.24)', 0],
              ['rgba(34,211,238,0)', 1]] })
        Column()
          .width('100%')
          .height('100%')
          .radialGradient({ center: ['18%', '88%'], radius: '42%',
            colors: [[this.isDarkUi ? 'rgba(147,97,255,0.18)' : 'rgba(147,97,255,0.12)', 0],
              ['rgba(147,97,255,0)', 1]] })
      }
      // 背景层用绝对定位铺满整个窗口（含上下安全区），
      // 否则根容器的 padding 会把渐变内缩，底栏下方那块留白露出纯色底，突然后一块白
      .height(this.windowHeightVp > 0 ? this.windowHeightVp : 800)
      .position({ x: 0, y: -this.topSafePadding() })
      .width('100%')
      .hitTestBehavior(HitTestMode.None)
      Column() {
        if (this.phase === PHASE_BOOT) {
          this.BootScreen()
        } else if (this.phase === PHASE_SETUP) {
          this.SetupScreen()
        } else if (this.phase === PHASE_DEVICES) {
          this.DevicesScreen()
        } else if (this.phase === PHASE_CONNECTING) {
          this.ConnectingScreen()
        } else {
          if (this.showThreePane()) {
            Row() {
              this.SessionsPane()
              Column() {
  Column()
    .width(this.splitDragging ? 2 : 1)
    .height(this.splitDragging || this.splitHover ? '70%' : '0%')
    .backgroundColor(this.splitDragging || this.splitHover
      ? 'rgba(34,211,238,0.70)' : Color.Transparent)
    .borderRadius(1)
}
.width(6)
.height('100%')
.justifyContent(FlexAlign.Center)
.alignItems(HorizontalAlign.Center)
.onHover((isHover: boolean) => {
  this.splitHover = isHover;
})
.gesture(
  PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
    .onActionStart(() => {
      this.splitDragging = true;
      this.splitDragBase = this.splitPaneWidth();
    })
    .onActionUpdate((event: GestureEvent) => {
      this.runtime.setSplitWidth(this.splitDragBase + event.offsetX);
    })
    .onActionEnd(() => {
      this.splitDragging = false;
      this.runtime.setSplitWidth(this.splitPaneWidth());
    })
)
              Column() {
                this.ChatScreen()
              }
              .layoutWeight(1)
              .height('100%')
              Column() {
  Column()
    .width(this.splitDragging ? 2 : 1)
    .height(this.splitDragging || this.splitHover ? '70%' : '0%')
    .backgroundColor(this.splitDragging || this.splitHover
      ? 'rgba(34,211,238,0.70)' : Color.Transparent)
    .borderRadius(1)
}
.width(6)
.height('100%')
.justifyContent(FlexAlign.Center)
.alignItems(HorizontalAlign.Center)
              this.InspectorPane()
            }
            .width('100%')
            .height('100%')
          } else if (this.showTwoPane()) {
            Row() {
              this.SessionsPane()
              // 分隔条：PC 上可以拖着调会话栏宽度，宽度记在本地
              Column() {
  Column()
    .width(this.splitDragging ? 2 : 1)
    .height(this.splitDragging || this.splitHover ? '70%' : '0%')
    .backgroundColor(this.splitDragging || this.splitHover
      ? 'rgba(34,211,238,0.70)' : Color.Transparent)
    .borderRadius(1)
}
.width(6)
.height('100%')
.justifyContent(FlexAlign.Center)
.alignItems(HorizontalAlign.Center)
.onHover((isHover: boolean) => {
  this.splitHover = isHover;
})
.gesture(
  PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
    .onActionStart(() => {
      this.splitDragging = true;
      this.splitDragBase = this.splitPaneWidth();
    })
    .onActionUpdate((event: GestureEvent) => {
      this.runtime.setSplitWidth(this.splitDragBase + event.offsetX);
    })
    .onActionEnd(() => {
      this.splitDragging = false;
      this.runtime.setSplitWidth(this.splitPaneWidth());
    })
)
              Column() {
                this.ChatScreen()
              }
              .layoutWeight(1)
              .height('100%')
            }
            .width('100%')
            .height('100%')
          } else {
            this.ChatScreen()
          }
        }
      }
      .width('100%')
      .height('100%')
      if (this.showSessions && !this.isLandscape) {
        this.SessionsOverlay()
      }
      // 挂载顺序 = 层级顺序：越靠后越在上层。
      // 设置面板在下面，它打开的二级点选必须排在它之后，否则会被压在设置底下点不到。
      // 桌宠浮层：钉在右下角，避开输入坞（嵌在会话列里会被输入框盖住）
      if (this.uiPetEnabled && this.phase === PHASE_CHAT && this.petOverlayAllowed()) {
        this.PetWidget()
      }
      if (this.showSettings) {
        // 外层容器保持稳定：弹出动画挂在这里，只在这块第一次出现/消失时播。
        // 里面的 ForEach 只负责「值变了就重建面板内容」，否则每点一行整块面板都会再弹一次。
        Column() {
          this.SettingsOverlay()
        }
        .width('100%')
        .height('100%')
        .transition(TransitionEffect.translate({ y: 320 })
          .combine(TransitionEffect.opacity(0))
          .animation({ duration: 220, curve: Curve.Friction }))
      }
      if (this.showSessionPanel) {
        this.SessionPanelOverlay()
      }
      if (this.showModelPicker) {
        this.ModelPickerOverlay()
      }
      if (this.promptPanelOpen) {
        this.PromptPanelOverlay()
      }
      if (this.trajectoryOpen) {
        this.TrajectoryOverlay()
      }
      if (this.newSessionSheetOpen) {
        this.NewSessionWorkspaceOverlay()
      }
      if (this.workspaceCreateOpen) {
        this.WorkspaceCreateOverlay()
      }
      if (this.composerExpanded) {
        this.ExpandedComposerOverlay()
      }
      if (this.linkDetailOpen) {
        this.LinkDetailOverlay()
      }
      if (this.tintPickerOpen) {
        this.TintPickerOverlay()
      }
      if (this.typographyOpen) {
        this.TypographyOverlay()
      }
      if (this.pluginFormOpen) {
        this.PluginFormOverlay()
      }
      if (this.botsOpen) {
        this.BotsOverlay()
      }
      if (this.botImageMenuOpen) {
        this.BotImageSheet()
      }
      if (this.botMoreOpen) {
        this.BotMoreSheet()
      }
      if (this.botSwitchOpen) {
        this.BotSwitchSheet()
      }
      if (this.botSkillsOpen) {
        this.BotSkillsSheet()
      }
      // 文件浏览排在 DS-Bot 面板之后：面板里点「文件」要能压在面板上面（面板本身是最后挂的全屏层）
      if (this.showBrowser) {
        this.FileBrowserOverlay()
      }
      if (this.botSettingsOpen) {
        this.BotSettingsOverlay()
      }
      if (this.gitOpen) {
        this.GitOverlay()
      }
      if (this.hostSwitcherOpen) {
        this.HostSwitcherOverlay()
      }
      if (this.pluginsOpen) {
        this.PluginsOverlay()
      }
      if (this.terminalOpen) {
        this.TerminalOverlay()
      }
      if (this.imageMenuOpen) {
        this.ImageSourceSheet()
      }
      // 协同接收组件：必须真实渲染（1×1 即可，不能 0×0，否则框架不投递数据），
      // 且不能吃触摸（否则会挡住底下的按钮）。
      CollaborationServiceStateDialog({
        onState: (stateCode: number, bufferType: string, buffer: ArrayBuffer): void => {
          this.onCollabState(stateCode, bufferType, buffer);
        }
      })
        .width(1)
        .height(1)
        .hitTestBehavior(HitTestMode.Transparent)
      if (this.webConsoleOpen) {
        this.WebConsoleOverlay()
      }
      if (this.diagnosticsOpen) {
        this.DiagnosticsOverlay()
      }
      if (this.schedulesOpen) {
        this.SchedulesOverlay()
      }
      if (this.sendModeOpen) {
        this.SendModeOverlay()
      }
      if (this.writingMenuOpen) {
        this.WritingMenuOverlay()
      }
      if (this.filePreviewOpen) {
        this.FilePreviewOverlay()
      }
      if (this.zipOpen) {
        this.ZipPreviewOverlay()
      }
      if (this.inSessionSearchOpen) {
        this.InSessionSearchOverlay()
      }
      if (this.deviceDetailId.length > 0) {
        this.DeviceDetailOverlay()
      }
      if (this.messageActionsOpen) {
        this.MessageActionsOverlay()
      }
      if (this.showMoreMenu) {
        this.MoreMenuOverlay()
      }
      if (this.showServerSwitch) {
        this.ServerSwitchOverlay()
      }
      if (this.deviceMenuId.length > 0) {
        this.DeviceMenuOverlay()
      }
      if (this.choiceOpen) {
        this.ChoiceSheetOverlay()
      }
      // 炸屏：独立全屏层（只在播放期间挂载，平时不参与命中测试）
      if (this.petBoomVisible) {
        this.PetBoomOverlay()
      }
      if (this.previewActive) {
        this.ImagePreviewOverlay()
      }
      // 隐藏的 WebRTC 桥：1x1 透明，仅承载 JS RTCPeerConnection
      Web({ src: $rawfile('webrtc-bridge.html'), controller: this.rtc.controller })
        .javaScriptAccess(true)
        .domStorageAccess(false)
        .fileAccess(false)
        .javaScriptProxy({
          object: this.rtc.proxyObject(),
          name: 'dshBridge',
          methodList: ['onLog', 'onLocalSdp', 'onIce', 'onState', 'onIceState', 'onTransport',
            'onDataOpen', 'onDataClosed', 'onDataBinary', 'onError'],
          controller: this.rtc.controller
        })
        .onPageEnd(() => {
          this.rtc.markReady();
          this.rtc.startSelfTest();
        })
        .width(1)
        .height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pal().bg)
    // 让页面铺到系统栏下面（内容自己用 padding 避让），否则底部会多出导航条那一条留白
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .padding({ top: this.topSafePadding(), bottom: this.bottomSafePadding() })
    .onAppear(() => {
      this.measureInsets();
    })
  }

  /**
   * 服务器切换面板：自绘列表，选中项有明确的三重反馈
   * （左侧青色竖条 + 高亮底 + 右侧 ✓），按下时行底色再压暗一档。
   */
  @Builder
  ServerSwitchOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showServerSwitch = false;
        })
      Column({ space: 10 }) {
        Row() {
          Column({ space: 2 }) {
            Text(this.tr('切换服务器'))
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
            Text(this.tr('点一下即切换，不用重输密码'))
              .fontSize(11)
              .fontColor(this.pal().text3)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.showServerSwitch = false;
            })
        }
        .width('100%')
        .padding({ bottom: 4 })
        Scroll() {
          Column({ space: 10 }) {
            ForEach(this.serverChoices(), (choice: ServerChoice) => {
          Row({ space: 12 }) {
            // 单选指示：选中填满青色并带内圈白点
            Stack() {
              Column()
                .width(18)
                .height(18)
                .borderRadius(9)
                .border({ width: 2, color: choice.active ? '#22D3EE' : this.pal().borderStrong })
              if (choice.active) {
                Column()
                  .width(9)
                  .height(9)
                  .borderRadius(4.5)
                  .backgroundColor('#22D3EE')
              }
            }
            .width(18)
            .height(18)
            Column({ space: 3 }) {
              Text(choice.label)
                .fontSize(14)
                .fontWeight(choice.active ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.pal().text)
                .width('100%')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(choice.account.length > 0 ? choice.host + ' · ' + choice.account : choice.host)
                .fontSize(11)
                .fontColor(this.pal().text3)
                .width('100%')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Text(choice.active ? '✓' : '›')
              .fontSize(choice.active ? 17 : 15)
              .fontColor(choice.active ? '#22D3EE' : this.pal().text3)
          }
          .width('100%')
          .padding({ top: 12, bottom: 12, left: 14, right: 14 })
          .backgroundColor(choice.active
            ? 'rgba(34,211,238,0.14)'
            : (this.pressedChoiceKey === choice.url + '|' + choice.account ? this.pal().inputBg : this.pal().card))
          .borderRadius(14)
          .border({
            width: choice.active ? 1.5 : 1,
            color: choice.active ? 'rgba(34,211,238,0.75)' : this.pal().border
          })
          .onTouch((event: TouchEvent) => {
            const key: string = choice.url + '|' + choice.account;
            if (event.type === TouchType.Down) {
              this.pressedChoiceKey = key;
            } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
              this.pressedChoiceKey = '';
            }
          })
          .onClick(() => {
            this.chooseServerChoice(choice);
          })
            }, (choice: ServerChoice) => 'sv-' + choice.url + '|' + choice.account)
          }
          .width('100%')
        }
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Auto)
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.62 : 460 })
        .width('100%')
        Text(this.tr('登录其他服务器…'))
          .fontSize(13)
          .fontColor(this.pal().text2)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .backgroundColor(this.pal().chip)
          .borderRadius(14)
          .onClick(() => {
            this.showServerSwitch = false;
            this.runtime.logout();
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 480 })
      .padding({ left: 20, right: 20, top: 18, bottom: 24 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: 1, color: this.pal().border })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 设备页「更多」面板：系统菜单在深色/浅色下对比度不受控（退出登录看不清），
   * 改成自己画：每行大字号 + 明确的底色，退出登录用红底白字。
   */
  @Builder
  MoreMenuOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showMoreMenu = false;
        })
      Column({ space: 10 }) {
        Text(this.tr('更多'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
          .width('100%')
        Row({ space: 8 }) {
          Text(this.tr('切换服务器'))
            .fontSize(15)
            .fontColor(this.pal().text)
          Text(this.runtime.email.length > 0 ? this.runtime.email : '')
            .fontSize(11)
            .fontColor(this.pal().text3)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .padding({ top: 14, bottom: 14, left: 16, right: 16 })
        .backgroundColor(this.pal().card)
        .borderRadius(14)
        .border({ width: 1, color: this.pal().border })
        .onClick(() => {
          this.showMoreMenu = false;
          this.openAccountSwitcher();
        })
        Row({ space: 8 }) {
          Text('⌁')
            .fontSize(15)
            .fontColor('#22D3EE')
          Text(this.tr('执行轨迹'))
            .fontSize(15)
            .fontColor(this.pal().text)
        }
        .width('100%')
        .padding({ top: 14, bottom: 14, left: 16, right: 16 })
        .backgroundColor(this.pal().card)
        .borderRadius(14)
        .border({ width: 1, color: this.pal().border })
        .onClick(() => {
          this.showMoreMenu = false;
          this.trajectoryOpen = true;
        })
        Text(this.tr('退出登录'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 14, bottom: 14 })
          .backgroundColor('#E5484D')
          .borderRadius(14)
          .onClick(() => {
            this.showMoreMenu = false;
            AlertDialog.show({
              title: this.tr('退出登录'),
              message: this.tr('将清除本机保存的主机凭据，需要重新绑定才能连接。'),
              autoCancel: true,
              primaryButton: {
                value: this.tr('取消'),
                action: () => {
                }
              },
              secondaryButton: {
                value: this.tr('退出'),
                fontColor: '#F85749',
                action: () => {
                  this.runtime.logout();
                }
              }
            });
          })
        Text(this.tr('取消'))
          .fontSize(14)
          .fontColor(this.pal().text2)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .backgroundColor(this.pal().chip)
          .borderRadius(14)
          .onClick(() => {
            this.showMoreMenu = false;
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 20, right: 20, top: 18, bottom: 26 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: 1, color: this.pal().border })
    }
    .width('100%')
    .height('100%')
  }

  /** 设置面板：主题做成可选列表，不再靠一颗按钮循环切。 */
  @Builder
  SettingsOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showSettings = false;
        })
      Column() {
        Row() {
          Text(this.tr('设置'))
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text(this.tr('完成'))
            .fontSize(13)
            .fontColor('#22D3EE')
            .padding({ left: 12, right: 4, top: 6, bottom: 6 })
            .onClick(() => {
              this.showSettings = false;
            })
        }
        .width('100%')
        .padding({ bottom: 6 })
        Scroll() {
          Column() {
          // 只重建「行」，不重建 Scroll 本身：否则每次点一行滚动位置都会被重置，看着像整块弹一下
          ForEach([this.settingsRev], (rev: number) => {
          Column({ space: 16 }) {
            // —— 服务器 ——
            Column({ space: 8 }) {
              Text(this.tr('服务器'))
                .fontSize(11)
                .fontColor(this.pal().text3)
                .width('100%')
                .padding({ left: 4 })
              this.SettingsGroupTitle(this.tr('账号与服务器'))
              this.SettingsRow(this.tr('切换服务器'), this.currentServerSummary(), false, () => {
                this.showSettings = false;
                this.showServerSwitch = true;
              })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            // —— 布局（分栏/密度，PC 与折叠屏才用得上）——
            Column({ space: 8 }) {
              Text(this.tr('布局'))
                .fontSize(11)
                .fontColor(this.pal().text3)
                .width('100%')
                .padding({ left: 4 })
              this.SettingsGroupTitle(this.tr('列表与布局'))
              this.SettingsRow(this.tr('列表密度'), this.layoutDensityLabel(), false, () => {
                this.openChoice('density');
              })
              this.SettingsRow(this.tr('右侧详情栏'),
                this.uiShowInspector ? this.tr('显示') : this.tr('隐藏'), false, () => {
                  this.uiShowInspector = !this.uiShowInspector;
                  this.settingsRev = this.settingsRev + 1;
                  this.runtime.setShowInspector(this.uiShowInspector);
                })
              if (this.uiSplitWidth > 0) {
                this.SettingsRow(this.tr('会话栏宽度'),
                  this.uiSplitWidth + 'vp', true, () => {
                    this.tapHaptic();
                    this.uiSplitWidth = 0;
                    this.settingsRev = this.settingsRev + 1;
                    this.runtime.setSplitWidth(0);
                    promptAction.showToast({ message: this.tr('已恢复默认宽度') });
                  })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            // —— 通用（低频，点开再选）——
            Column({ space: 8 }) {
              Text(this.tr('通用'))
                .fontSize(11)
                .fontColor(this.pal().text3)
                .width('100%')
                .padding({ left: 4 })
              this.SettingsGroupTitle(this.tr('高级'))
              this.SettingsRow(this.tr('清空本地数据'), this.tr('草稿/提示词/收藏'), true, () => {
                AlertDialog.show({
                  title: this.tr('清空本地数据'),
                  message: this.tr('会删除本机的草稿、提示词、收藏与最近访问，登录态和主机凭据不动。确定吗？'),
                  autoCancel: true,
                  primaryButton: {
                    value: this.tr('取消'),
                    action: () => {
                    }
                  },
                  secondaryButton: {
                    value: this.tr('清空'),
                    fontColor: '#F85749',
                    action: () => {
                      this.runtime.clearLocalPreferences();
                      promptAction.showToast({ message: this.tr('已清空本地数据') });
                    }
                  }
                });
              })
              this.SettingsGroupTitle(this.tr('桌宠与外观'))
              this.SettingsRow(this.tr('首页动态图'),
                !this.uiHomeMascot
                  ? this.tr('关闭')
                  : (this.runtime.homeMascotImage.length > 0 ? this.tr('自定义图片') : this.tr('内置立绘')),
                false, () => {
                  ActionSheet.show({
                    title: this.tr('首页动态图'),
                    message: this.tr('建议 PNG/JPG，比例约 3:4（如 300×400），单边 ≤1024px、文件 ≤1 MB；'
                      + '选图后会自动压到 512px 以内，透明背景请用 PNG。'),
                    sheets: [
                      {
                        title: this.tr('使用内置立绘'),
                        action: () => {
                          this.uiHomeMascot = true;
                          this.settingsRev = this.settingsRev + 1;
                          this.runtime.setHomeMascotImage('');
                          this.runtime.setHomeMascotEnabled(true);
                        }
                      },
                      {
                        title: this.tr('选择自定义图片'),
                        action: () => {
                          this.openHomeMascotPicker();
                        }
                      },
                      {
                        title: this.tr('关闭（不显示）'),
                        action: () => {
                          this.uiHomeMascot = false;
                          this.settingsRev = this.settingsRev + 1;
                          this.runtime.setHomeMascotEnabled(false);
                        }
                      }
                    ]
                  });
                })
              this.SettingsRow(this.tr('桌宠'),
                this.uiPetEnabled ? this.tr('开 · 干活/等确认/完成 四态') : this.tr('关'),
                false, () => {
                  this.uiPetEnabled = !this.uiPetEnabled;
                  this.settingsRev = this.settingsRev + 1;
                  this.runtime.setPetEnabled(this.uiPetEnabled);
                })
              this.SettingsRow(this.tr('桌宠素材'),
                PetPack.ready()
                  ? (PetPack.packSource() + ' · ' + PetPack.animNames())
                  : this.tr('未安装（用 emoji）'),
                false, () => {
                  AlertDialog.show({
                    title: this.tr('桌宠素材规格'),
                    message: this.petSpecText(),
                    autoCancel: true,
                    primaryButton: {
                      value: this.tr('重新加载'),
                      action: () => {
                        PetPack.reload(getContext(this)).then(() => {
                          this.restartPetAnimation();
                          promptAction.showToast({ message: PetPack.ready()
                            ? (this.tr('已加载：') + PetPack.packSource())
                            : this.tr('没有找到可用素材，继续用 emoji') });
                        }).catch(() => undefined);
                      }
                    },
                    secondaryButton: {
                      value: this.tr('关闭'),
                      action: () => undefined
                    }
                  });
                })
              this.SettingsRow(this.tr('精简历史'),
                this.uiCompactHistory ? this.tr('开 · 历史工具输出转摘要') : this.tr('关 · 传完整历史'),
                false, () => {
                  this.uiCompactHistory = !this.uiCompactHistory;
                  this.settingsRev = this.settingsRev + 1;
                  this.runtime.setCompactHistory(!this.runtime.compactHistory).then(() => {
                    promptAction.showToast({ message: this.runtime.compactHistory
                      ? this.tr('已开启：下次打开会话生效') : this.tr('已关闭：下次打开会话生效') });
                  }).catch(() => undefined);
                })
              this.SettingsRow(this.tr('敏感内容打码'),
                this.uiSecretMask ? this.tr('开 · 点气泡看原文') : this.tr('关 · 原文显示'),
                false, () => {
                  this.uiSecretMask = !this.uiSecretMask;
                  this.settingsRev = this.settingsRev + 1;
                  this.runtime.setSecretMask(this.uiSecretMask);
                })
              this.SettingsGroupTitle(this.tr('远程与主机'))
              this.SettingsRow(this.tr('DS-Bot'),
                this.bots.length > 0 ? ('' + this.bots.length + ' ' + this.tr('个')) : this.tr('查看机器人/群组'),
                false, () => {
                  this.openBotsOverlay('settings');
                })
              this.SettingsRow(this.tr('会员'),
                this.membershipLabel(),
                false, () => {
                  this.runtime.refreshMembership();
                  promptAction.showToast({ message: this.tr('正在刷新会员状态…') });
                })
              this.SettingsRow(this.tr('流转到其他设备'),
                this.runtime.continueReady() ? this.tr('在系统任务中心点本应用') : this.tr('先连上主机'),
                false, () => {
                  promptAction.showToast({
                    message: this.tr('长按系统任务中心里的本应用 → 流转；两台设备需登录同一华为账号')
                  });
                })
              if (this.runtime.gitReviewSupported()) {
                this.SettingsRow(this.tr('Git 审查'),
                  this.gitSummary.length > 0 ? this.gitSummary : this.tr('查看工作区改动'),
                  false, () => {
                    this.openGitOverlay();
                  })
              }
              this.SettingsRow(this.tr('插件管理'),
                this.hostPlugins.length > 0
                  ? ('' + this.hostPlugins.length + ' ' + this.tr('个插件包'))
                  : this.tr('查看主机插件'),
                false, () => {
                  this.openPluginsOverlay();
                })
              this.SettingsRow(this.tr('终端'),
                this.terminalRunning ? this.tr('运行中') : this.tr('打开会话终端'),
                false, () => {
                  this.openTerminalOverlay();
                })
              this.SettingsRow(this.tr('Web 控制台'),
                this.runtime.webConsoleUrl.length > 0 ? this.runtime.webConsoleUrl : this.tr('打开宿主机网页版'),
                false, () => {
                  this.openWebConsole();
                })
              this.SettingsRow(this.tr('连接诊断'),
                this.connectedTransport.length > 0 ? this.transportBadgeText() : this.tr('未连接'), false, () => {
                  const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                  const lines: string[] = [
                    'bundle: cn.r2049.dshremote',
                    'app: ' + appVersion(),
                    'server: ' + this.accountServer,
                    'account: ' + this.accountEmail,
                    'host: ' + this.connectedHostDisplay(),
                    'transport: ' + (this.connectedTransport.length > 0 ? this.connectedTransport : 'none'),
                    'phone-model: ' + this.deviceModelLabel()
                  ];
                  const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'));
                  pasteboard.getSystemPasteboard().setData(data).then(() => {
                    promptAction.showToast({ message: this.tr('诊断信息已复制') });
                  }).catch(() => undefined);
                })
              this.SettingsGroupTitle(this.tr('通知与提醒'))
              this.SettingsRow(this.tr('完成通知'),
                this.uiNotifications ? this.tr('开') : this.tr('关'), false, () => {
                  const next: boolean = !this.uiNotifications;
                  this.uiNotifications = next;
                  this.settingsRev = this.settingsRev + 1;
                  this.runtime.notificationsEnabled = next;
                  if (next) {
                    const ability: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                    this.runtime.requestNotificationPermission(ability).then((granted: boolean) => {
                      if (!granted) {
                        promptAction.showToast({ message: this.tr('系统通知权限未开启') });
                      }
                    }).catch(() => undefined);
                  }
                  this.runtime.notify();
                })
              this.SettingsGroupTitle(this.tr('外观与语言'))
              this.SettingsRow(this.tr('外观'), this.themeLabel(this.themeMode), false, () => {
                this.openChoice('theme');
              })
              this.SettingsRow(this.tr('文字大小'), this.textScaleLabel(), false, () => {
                this.openChoice('scale');
              })
              this.SettingsRow(this.tr('配色'), this.themeTintLabel(), false, () => {
                this.tintPickerOpen = true;
              })
              this.SettingsRow(this.tr('聊天排版'), this.chatTypographyLabel(), false, () => {
                this.typographyOpen = true;
              })
              this.SettingsRow(this.tr('语言'), this.languageLabel(), false, () => {
                this.openChoice('language');
              })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            // —— 危险操作放最后 ——
            Column({ space: 8 }) {
              Text(this.tr('账号'))
                .fontSize(11)
                .fontColor(this.pal().text3)
                .width('100%')
                .padding({ left: 4 })
              Text(this.tr('退出登录'))
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor('#FFFFFF')
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ top: 13, bottom: 13 })
                .backgroundColor('#E5484D')
                .borderRadius(12)
                .onClick(() => {
                  this.showSettings = false;
                  AlertDialog.show({
                    title: this.tr('退出登录'),
                    message: this.tr('将清除本机保存的主机凭据，需要重新绑定才能连接。'),
                    autoCancel: true,
                    primaryButton: {
                      value: this.tr('取消'),
                      action: () => {
                      }
                    },
                    secondaryButton: {
                      value: this.tr('退出'),
                      fontColor: '#F85749',
                      action: () => {
                        this.runtime.logout();
                      }
                    }
                  });
                })
              Text(this.buildTag())
                .fontSize(10)
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ top: 4 })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding({ bottom: 8 })
          }, (rev: number) => 'settings-body-' + rev)
          }
          .width('100%')
        }
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Auto)
        // 拉到顶/到底有回弹，别像撞墙一样硬停
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.66 : 480 })
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
  }

  /** 设置里的一行：左边标题、右边当前值 + 箭头。 */
  /** 设置面板里的分组标题：小字号 + 分隔线，避免一长条看不清层次。 */
  @Builder
  SettingsGroupTitle(title: string) {
    Row({ space: 8 }) {
      Text(title)
        .fontSize(this.fs(11))
        .fontWeight(FontWeight.Medium)
        .fontColor(this.pal().text3)
        .letterSpacing(1)
      Column()
        .layoutWeight(1)
        .height(0.5)
        .backgroundColor(this.pal().border)
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 6, bottom: 2 })
  }

  @Builder
  SettingsRow(title: string, value: string, danger: boolean, action: () => void) {
    Row({ space: 10 }) {
      Text(title)
        .fontSize(14)
        .fontColor(danger ? '#F85749' : this.pal().text)
      Blank()
      if (value.length > 0) {
        Text(value)
          .fontSize(12)
          .fontColor(this.pal().text3)
          .maxLines(1)
          .constraintSize({ maxWidth: 170 })
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Text('›')
        .fontSize(15)
        .fontColor(this.pal().text3)
    }
    .width('100%')
    .padding({ top: 13, bottom: 13, left: 14, right: 14 })
    .backgroundColor(this.pal().card)
    .borderRadius(12)
    .border({ width: 1, color: this.pal().border })
    .onClick(() => {
      this.tapHaptic();
      action();
    })
  }

  /**
   * PC/宽屏下壁纸只当氛围：再加一层冷色蒙层，别让气泡和文字被照片搅糊。
   */
  private wideChatScrim(): string {
    return this.isDarkUi ? 'rgba(6,9,18,0.42)' : 'rgba(244,247,252,0.42)';
  }

  /**
   * 宽屏消息气泡底色：手机沿用半透明玻璃，PC 上用面板色（各主题都自带实底），
   * 这样壁纸、半透明气泡、灰字叠在一起的问题就没了。
   */
  private chatBubbleSurface(): string {
    // 手机/宽屏统一用面板实底：壁纸 + 半透明气泡 + 灰字叠一起会糊。
    return this.pal().panel;
  }

  /** 壁纸压暗色：淡/中/浓三档，深浅色各一套。 */
  private wallpaperScrim(): string {
    if (this.isDarkUi) {
      return this.uiWallpaperDim === 0 ? 'rgba(10,14,24,0.42)'
        : (this.uiWallpaperDim === 2 ? 'rgba(10,14,24,0.76)' : 'rgba(10,14,24,0.62)');
    }
    // 浅色蒙层压成冷灰蓝而不是奶白：壁纸还在，但不会把整屏刷成一片白，
    // 也不会让壁纸的暖色直接透到气泡上。
    return this.uiWallpaperDim === 0 ? 'rgba(214,223,237,0.34)'
      : (this.uiWallpaperDim === 2 ? 'rgba(206,215,230,0.76)' : 'rgba(210,219,234,0.58)');
  }

  private wallpaperDimLabel(): string {
    if (this.uiWallpaperDim === 0) {
      return this.tr('淡 · 壁纸更明显');
    }
    if (this.uiWallpaperDim === 2) {
      return this.tr('浓 · 更接近纯色');
    }
    return this.tr('中 · 平衡');
  }

  /** 选一张壁纸：压到长边 720、JPEG q70 再存（虚化后不需要高清）。 */
  /** 选一张图当首页立绘：压到 512px 长边存 base64，和壁纸同一套压缩思路。 */
  private async openHomeMascotPicker(): Promise<void> {
    try {
      const picked: PickedImage[] = await pickImages(1, getContext(this) as common.UIAbilityContext);
      if (picked.length === 0) {
        return;
      }
      let base64: string = picked[0].base64;
      try {
        const bytes: Uint8Array = new util.Base64Helper().decodeSync(base64);
        const source: image.ImageSource = image.createImageSource(bytes.buffer as ArrayBuffer);
        const info: image.ImageInfo = await source.getImageInfo();
        const longest: number = Math.max(info.size.width, info.size.height);
        const scale: number = longest > 512 ? 512 / longest : 1;
        const pixel: image.PixelMap = await source.createPixelMap({
          desiredSize: {
            width: Math.max(1, Math.round(info.size.width * scale)),
            height: Math.max(1, Math.round(info.size.height * scale))
          }
        });
        const packer: image.ImagePacker = image.createImagePacker();
        const encoded: ArrayBuffer = await packer.packing(pixel, { format: 'image/jpeg', quality: 82 });
        base64 = new util.Base64Helper().encodeToStringSync(new Uint8Array(encoded));
      } catch (error) {
        logWarn('home mascot compress failed, keep original');
      }
      this.uiHomeMascot = true;
      this.settingsRev = this.settingsRev + 1;
      this.runtime.setHomeMascotImage(base64);
      this.runtime.setHomeMascotEnabled(true);
      promptAction.showToast({ message: this.tr('首页立绘已更新') });
    } catch (error) {
      logWarn('home mascot pick failed: ' + errorMessage(error));
      promptAction.showToast({ message: this.tr('选图失败，换一张试试') });
    }
  }

  /** 打开 Git 审查：拉一次工作区改动清单。 */
  private openGitOverlay(): void {
    this.gitOpen = true;
    this.gitLoading = true;
    this.gitError = '';
    this.gitDiffPath = '';
    this.gitDiffText = '';
    this.gitSelected = [];
    this.runtime.loadGitStatus().then((status: WorkspaceGitStatus) => {
      this.gitFiles = status.files;
      this.gitBranch = status.branch;
      this.gitSummary = (status.branch.length > 0 ? status.branch + ' · ' : '')
        + status.totalFiles + this.tr(' 个文件 · +') + status.totalAdditions + ' −' + status.totalDeletions;
      this.gitLoading = false;
    }).catch((error: Error) => {
      this.gitLoading = false;
      this.gitError = errorMessage(error);
      this.gitSummary = '';
    });
  }

  private openGitDiff(path: string): void {
    this.gitDiffPath = path;
    this.gitDiffText = '';
    this.gitDiffError = '';
    this.runtime.loadGitDiff(path).then((diff: WorkspaceGitDiff) => {
      this.gitDiffText = diff.isBinary ? this.tr('二进制文件，没有文本 diff') : diff.diff;
      if (this.gitDiffText.length === 0) {
        this.gitDiffText = this.tr('没有差异内容');
      }
    }).catch((error: Error) => {
      this.gitDiffError = errorMessage(error);
    });
  }

  private toggleGitFile(path: string): void {
    const next: string[] = [];
    let removed: boolean = false;
    for (const item of this.gitSelected) {
      if (item === path) {
        removed = true;
      } else {
        next.push(item);
      }
    }
    if (!removed) {
      next.push(path);
    }
    this.gitSelected = next;
  }

  /** 把勾选的文件作为一条消息回传，让 agent 针对这些改动继续处理。 */
  private sendGitSelection(): void {
    if (this.gitSelected.length === 0) {
      promptAction.showToast({ message: this.tr('先勾选要处理的文件') });
      return;
    }
    const lines: string[] = [];
    lines.push(this.tr('请针对下面这些工作区改动继续修改：'));
    for (const path of this.gitSelected) {
      lines.push('- ' + path);
    }
    this.gitOpen = false;
    this.runtime.sendPrompt(lines.join(String.fromCharCode(10)));
  }

  /** 打开 DS-Bot 目录：主机没装时给出明确提示。 */
  private openBotsOverlay(origin: string): void {
    if (!this.botsOpen) {
      // 只在真正打开时锁一次来源；面板内部再次调用（刷新/返回目录）不覆盖
      this.botReturnOrigin = origin;
    }
    this.botsOrigin = origin;
    if (origin === 'home') {
      // 从首页进来时设置面板不该在背后
      this.botSettingsOpen = false;
    }
    this.botsOpen = true;
    this.botsLoading = true;
    this.botsError = '';
    this.runtime.refreshBotTeam().then(() => {
      this.botsLoading = false;
    }).catch((error: Error) => {
      this.botsLoading = false;
      this.botsError = error.message;
    });
    this.runtime.fetchBotCatalog().then((rows: BotCatalogRow[]) => {
      this.bots = rows;
      this.botsLoading = false;
    }).catch((error: Error) => {
      this.botsLoading = false;
      const message: string = errorMessage(error);
      if (message.indexOf('BOT_NOT_INSTALLED') >= 0) {
        this.botsError = this.tr('此主机未安装 DS-Bot');
      } else if (message.indexOf('BOT_UNSUPPORTED') >= 0) {
        this.botsError = this.tr('此主机未开放 DS-Bot');
      } else {
        this.botsError = message;
      }
    });
  }

  /** 切换多选卡片里某一项的勾选状态。 */
  private toggleBotViewPick(key: string): void {
    const next: string[] = [];
    let found: boolean = false;
    for (const k of this.botViewPicked) {
      if (k === key) {
        found = true;
      } else {
        next.push(k);
      }
    }
    if (!found) {
      next.push(key);
    }
    this.botViewPicked = next;
  }

  /** 关掉 Bot 面板：按来源回到首页 / 设置，而不是一律落回设置。 */
  private closeBotPanel(): void {
    this.botsOpen = false;
    this.botDepth = 'catalog';
    if (this.botReturnOrigin === 'settings') {
      // 回到「设置」面板本体，而不是 Bot 自己的只读设置页
      this.botSettingsOpen = false;
      this.showSettings = true;
    } else if (this.botReturnOrigin === 'sessions') {
      // 回会话列表，并保持在 Bot 段
      this.sessionsSegment = 'bot';
      this.openDrawer();
    }
  }

  /** 首页 Bot 卡片的一句话摘要。 */
  private homeBotSummary(): string {
    if (this.runtime.connectedDeviceId.length === 0) {
      return this.tr('未连接主机');
    }
    if (this.botsError.length > 0) {
      return this.botsError;
    }
    const count: number = this.botBotsUi.length;
    if (count === 0) {
      return this.tr('查看 Bot 团队');
    }
    const running: string = this.runtime.botRunning ? this.tr(' · 运行中') : '';
    return count + this.tr(' 个 Bot') + running;
  }

  /** 打开插件管理：读一次宿主的插件清单。 */
  private openPluginsOverlay(): void {
    this.pluginsOpen = true;
    this.pluginsLoading = true;
    this.pluginsError = '';
    this.runtime.loadHostPlugins().then((list: HostPluginBundle[]) => {
      this.hostPlugins = list;
      this.pluginsLoading = false;
      this.pluginsRev = this.pluginsRev + 1;
    }).catch((error: Error) => {
      this.pluginsLoading = false;
      this.pluginsError = errorMessage(error);
      this.pluginsRev = this.pluginsRev + 1;
    });
  }

  /** 启停一个插件包或单个插件。 */
  private toggleHostPlugin(target: string, enabled: boolean, isBundle: boolean): void {
    this.runtime.setHostPluginEnabled(target, enabled, isBundle).then((note: string) => {
      promptAction.showToast({ message: note.length > 0 ? note : this.tr('已修改，重启 Harness 生效') });
      this.openPluginsOverlay();
    }).catch((error: Error) => {
      promptAction.showToast({ message: errorMessage(error) });
    });
  }

  /** 会员状态一句话：未开通 / 有效（到期日）/ 已过期 / 已撤销。 */
  private membershipLabel(): string {
    const status: string = this.runtime.membership.status;
    const expiry: number = this.runtime.membership.expiresAt;
    const date: string = expiry > 0 ? formatDateOnly(expiry) : '';
    if (status === 'active') {
      return date.length > 0 ? this.tr('有效 · 到期 ') + date : this.tr('有效');
    }
    if (status === 'expired') {
      return this.tr('已过期') + (date.length > 0 ? ' · ' + date : '');
    }
    if (status === 'revoked') {
      return this.tr('已撤销');
    }
    if (status === 'none') {
      return this.tr('未开通');
    }
    return this.tr('点此查询');
  }

  /** 打开某个插件的设置表单。 */
  private openPluginForm(title: string, form: PluginSettingsForm | undefined): void {
    if (form === undefined) {
      return;
    }
    this.pluginFormTitle = title;
    this.pluginFormFields = form.fields;
    this.pluginFormNamespace = form.namespace;
    this.pluginFormRevision = form.revision;
    this.pluginFormEditing = '';
    this.pluginFormDraft = '';
    this.pluginFormOpen = true;
  }

  /** 保存一个字段：布尔直接切，其余用编辑框里的草稿编码。 */
  private savePluginField(field: PluginSettingField, draft: string): void {
    const value: Object | undefined = field.encode(draft);
    if (value === undefined) {
      promptAction.showToast({ message: this.tr('格式不对，检查一下再存') });
      return;
    }
    this.runtime.savePluginSetting(this.pluginFormNamespace, this.pluginFormRevision, field.key, value)
      .then(() => {
        promptAction.showToast({ message: this.tr('已保存') });
        this.pluginFormOpen = false;
        this.openPluginsOverlay();
      })
      .catch((error: Error) => {
        promptAction.showToast({ message: errorMessage(error) });
      });
  }

  private toastPluginReadOnly(): void {
    promptAction.showToast({ message: this.tr('这个插件被宿主标记为只读') });
  }

  /** 打开会话终端：拉一个流，输出滚进缓冲区。 */
  private openTerminalOverlay(): void {
    if (this.terminalBusy) {
      return;
    }
    this.terminalBusy = true;
    this.terminalOpen = true;
    this.terminalText = '';
    this.terminalTitle = '';
    this.terminalReady = false;
    this.terminalPending = [];
    this.terminalBridge.onData = (data: string) => {
      this.runtime.writeTerminal(data);
    };
    this.terminalBridge.onReady = () => {
      this.terminalReady = true;
      this.flushTerminalPending();
    };
    this.runtime.openTerminal((data: string) => {
      this.writeTerminalView(data);
    }, (writable: boolean, running: boolean) => {
      this.terminalWritable = writable;
      this.terminalRunning = running;
      if (!running) {
        this.terminalBusy = false;
      }
    }).then((title: string) => {
      this.terminalTitle = title;
      this.terminalBusy = false;
      this.terminalRunning = true;
    }).catch((error: Error) => {
      this.terminalBusy = false;
      this.terminalRunning = false;
      this.terminalText = this.tr('无法打开终端') + '：' + errorMessage(error);
    });
  }

  /** 把一段输出送进 xterm；视图没就绪先缓冲（最多留 2 万字符）。 */
  private writeTerminalView(data: string): void {
    if (!this.terminalReady) {
      this.terminalPending.push(data);
      let total: number = 0;
      for (const chunk of this.terminalPending) {
        total += chunk.length;
      }
      while (total > 20000 && this.terminalPending.length > 0) {
        total -= this.terminalPending[0].length;
        this.terminalPending.shift();
      }
      return;
    }
    try {
      const literal: string = JSON.stringify(data);
      this.terminalController.runJavaScript('window.__dshTerm && window.__dshTerm.write(' + literal + ');');
    } catch (error) {
      logWarn('terminal write failed');
    }
  }

  private flushTerminalPending(): void {
    const chunks: string[] = this.terminalPending;
    this.terminalPending = [];
    for (const chunk of chunks) {
      this.writeTerminalView(chunk);
    }
  }

  private closeTerminalOverlay(): void {
    this.runtime.closeTerminal();
    this.terminalOpen = false;
    this.terminalRunning = false;
    this.terminalWritable = false;
  }

  private sendTerminalInput(): void {
    const text: string = this.terminalInput;
    if (text.length === 0) {
      return;
    }
    this.runtime.writeTerminal(text + String.fromCharCode(13));
    this.terminalInput = '';
  }

  /** 密码登录：有挑战就走第二步，否则先拿挑战。 */
  private submitPasswordLogin(): void {
    const server: string = this.serverInput;
    const challenge: string = this.passwordChallengeServer === server ? this.passwordChallenge : '';
    this.runtime.login(server, this.emailInput, this.passwordInput, challenge, this.twoFactorCode)
      .then((next: string | undefined) => {
        if (next !== undefined && next.length > 0 && this.serverInput === server) {
          this.passwordChallengeServer = server;
          this.passwordChallenge = next;
          this.passwordInput = '';
          this.twoFactorCode = '';
        } else if (this.passwordChallenge.length > 0) {
          this.passwordChallenge = '';
          this.twoFactorCode = '';
        }
      })
      .catch(() => undefined);
  }

  private async openWallpaperPicker(): Promise<void> {
    try {
      const picked: PickedImage[] = await pickImages(1, getContext(this) as common.UIAbilityContext);
      if (picked.length === 0) {
        return;
      }
      let base64: string = picked[0].base64;
      try {
        const bytes: Uint8Array = new util.Base64Helper().decodeSync(base64);
        const source: image.ImageSource = image.createImageSource(bytes.buffer as ArrayBuffer);
        const info: image.ImageInfo = await source.getImageInfo();
        const longest: number = Math.max(info.size.width, info.size.height);
        const scale: number = longest > 720 ? 720 / longest : 1;
        const pixel: image.PixelMap = await source.createPixelMap({
          desiredSize: {
            width: Math.max(1, Math.round(info.size.width * scale)),
            height: Math.max(1, Math.round(info.size.height * scale))
          }
        });
        const packer: image.ImagePacker = image.createImagePacker();
        const encoded: ArrayBuffer = await packer.packing(pixel, { format: 'image/jpeg', quality: 70 });
        base64 = new util.Base64Helper().encodeToStringSync(new Uint8Array(encoded));
      } catch (error) {
        logWarn('wallpaper compress failed, keep original');
      }
      this.wallpaper = base64;
      this.settingsRev = this.settingsRev + 1;
      this.runtime.setWallpaper(base64);
      promptAction.showToast({ message: this.tr('壁纸已更新') });
    } catch (error) {
      logWarn('wallpaper pick failed: ' + errorMessage(error));
    }
  }

  /** 单击/双击的统一入口：320ms 内第二下算双击（炸屏），否则延时 320ms 说俏皮话。 */
  /** 松手回位：先随机折到一个中间点再回原位，总时长约 680ms（原来 340ms 太快）。 */
  private returnPetWithRandomPath(): void {
    const scatter: number = 60;
    const midX: number = this.petDragX * 0.35 + (Math.random() - 0.5) * scatter;
    const midY: number = this.petDragY * 0.35 + (Math.random() - 0.5) * scatter;
    animateTo({ duration: 280, curve: Curve.EaseOut }, () => {
      this.petDragX = midX;
      this.petDragY = midY;
    });
    setTimeout(() => {
      animateTo({ duration: 400, curve: Curve.Friction }, () => {
        this.petDragX = 0;
        this.petDragY = 0;
      });
    }, 280);
  }

  private onPetTap(): void {
    const now: number = Date.now();
    if (now - this.petLastTap < 320) {
      this.petLastTap = 0;
      if (this.petTapTimer >= 0) {
        clearTimeout(this.petTapTimer);
        this.petTapTimer = -1;
      }
      this.playPetBoom();
      return;
    }
    this.petLastTap = now;
    if (this.petTapTimer >= 0) {
      clearTimeout(this.petTapTimer);
    }
    this.petTapTimer = setTimeout(() => {
      this.petTapTimer = -1;
      this.sayPetQuip();
    }, 320);
  }

  /** 点一下桌宠：按当前状态随机说一句俏皮话。 */
  private sayPetQuip(): void {
    if (this.petIdleSince > 0 && Date.now() - this.petIdleSince > 180000) {
      // 睡着被点醒：重新计时，动画切回 idle
      this.petIdleSince = Date.now();
      this.restartPetAnimation();
    }
    const state: string = this.runtime.petState();
    const pool: string[] = state === 'working'
      ? ['别催别催，正在想…', '键盘都要冒烟了', '这活儿有点难，等我捋捋', '先把思路理顺再动手',
        '正在搬砖，勿扰', '再等等，快好了']
      : (state === 'waiting'
        ? ['有个事得你点个头', '你倒是看看我举的手', '卡在这儿了，需要你拍板', '我举着手呢…']
        : (state === 'done'
          ? ['干完啦！', '这波不错吧？', '收工，喝口水', '活儿我拿下了']
          : ['随时待命～', '呼吸中…', '要不咱们聊点别的？', '喝水去吧，我盯着',
            '摸鱼也要有节奏', '在的，叫我干嘛']));
    const index: number = Math.floor(Math.random() * pool.length);
    this.petQuip = pool[index >= pool.length ? 0 : index];
    if (this.petQuipTimer >= 0) {
      clearTimeout(this.petQuipTimer);
    }
    this.petQuipTimer = setTimeout(() => {
      this.petQuipTimer = -1;
      this.petQuip = '';
    }, 2600);
  }

  /** 双击桌宠：放大到铺满屏幕，停一下再缩回去（时间按手感定的，别太突兀）。 */
  private playPetBoom(): void {
    if (this.petBooming) {
      return;
    }
    this.petBooming = true;
    this.tapHaptic();
    const frameW: number = Math.max(1, this.petFrameWidth());
    const frameH: number = Math.max(1, this.petFrameHeight());
    const viewW: number = this.windowWidthVp > 0 ? this.windowWidthVp : 400;
    const viewH: number = this.windowHeightVp > 0 ? this.windowHeightVp : 800;
    // 覆盖整屏所需的倍数（宽高都盖住，取大的那个）；系数 1 = 刚好铺满
    const target: number = Math.max(viewW / frameW, viewH / frameH) * 0.85;
    this.petBoomScale = 1;
    this.petBoomVisible = true;
    animateTo({ duration: 120, curve: Curve.EaseOut }, () => {
      this.petBoomOpacity = 1;
    });
    animateTo({ duration: 580, curve: Curve.Friction }, () => {
      this.petBoomScale = target;
    });
    setTimeout(() => {
      animateTo({ duration: 680, curve: Curve.EaseInOut }, () => {
        this.petBoomScale = 1;
      });
      animateTo({ duration: 520, curve: Curve.EaseIn }, () => {
        this.petBoomOpacity = 0;
      });
      setTimeout(() => {
        this.petBoomVisible = false;
        this.petBooming = false;
      }, 700);
    }, 800);
  }

  /** 轻触反馈：设置行点按给一记很短的振动（拿不到振动器就安静跳过）。 */
  private tapHaptic(): void {
    try {
      vibrator.startVibration({ type: 'time', duration: 12 },
        { id: 0, usage: 'touch' }).catch(() => undefined);
    } catch (error) {
      logWarn('vibrate failed');
    }
  }

  private currentServerSummary(): string {
    return this.accountSwitchLabel();
  }

  private textScaleLabel(): string {
    if (this.textScaleMode === 0) {
      return this.tr('小') + ' 0.9×';
    }
    if (this.textScaleMode === 2) {
      return this.tr('大') + ' 1.15×';
    }
    if (this.textScaleMode === 3) {
      return this.tr('特大') + ' 1.3×';
    }
    return this.tr('标准') + ' 1.0×';
  }

  private languageLabel(): string {
    if (this.languageMode === 1) {
      return '中文';
    }
    if (this.languageMode === 2) {
      return 'English';
    }
    return this.tr('跟随系统');
  }

  /** 打开通用设置的选择面板（外观 / 文字大小 / 语言）。 */
  private openChoice(kind: string): void {
    this.choiceKind = kind;
    this.choiceOpen = true;
  }

  /** 布局密度文案：0 自动 / 1 紧凑 / 2 超紧凑。 */
  private layoutDensityLabel(): string {
    const value: number = this.runtime.layoutDensity;
    if (value === 1) {
      return this.tr('紧凑');
    }
    if (value === 2) {
      return this.tr('超紧凑');
    }
    return this.tr('自动（分栏时紧凑）');
  }

  /** 连接方式的当前档位文案（与 Android 三档一致）。 */
  private transportPreferenceLabel(): string {
    const value: number = this.uiTransport;
    if (value === 1) {
      return this.tr('TURN 中转');
    }
    if (value === 2) {
      return this.tr('服务器转发');
    }
    return this.tr('自动（推荐）');
  }

  private transportChoices(): ThemeChoice[] {
    return [
      new ThemeChoice(0, this.tr('自动（推荐）'), this.tr('LAN / P2P 优先，逐级回退。')),
      new ThemeChoice(1, this.tr('TURN 中转'), this.tr('跳过直连，TURN 优先，Relay 回退。')),
      new ThemeChoice(2, this.tr('服务器转发'), this.tr('仅通过服务器 Relay 连接。'))
    ];
  }

  private densityChoices(): ThemeChoice[] {
    return [
      new ThemeChoice(0, this.tr('自动'), this.tr('分栏时自动收紧，单列保持宽松')),
      new ThemeChoice(1, this.tr('紧凑'), this.tr('行高小一点，同屏多两行')),
      new ThemeChoice(2, this.tr('超紧凑'), this.tr('只留标题和时间，隐藏轮数与目录'))
    ];
  }

  /**
   * 登录页是否展开账号密码输入：没有可用的扫码/授权方式时必须露出；
   * 有的话默认收起，用户点「用账号密码登录」再展开（对齐上游 #335）。
   */
  private showPasswordLogin(): boolean {
    if (this.passwordLoginOpen) {
      return true;
    }
    // 已经填了账号/密码就别收起来（providers 晚到时输入框突然消失最恼人）
    if (this.emailInput.length > 0 || this.passwordInput.length > 0) {
      return true;
    }
    return this.providers.length === 0;
  }

  private choiceTitleText(): string {
    if (this.choiceKind === 'theme') {
      return this.tr('外观');
    }
    if (this.choiceKind === 'scale') {
      return this.tr('文字大小');
    }
    if (this.choiceKind === 'density') {
      return this.tr('列表密度');
    }
    if (this.choiceKind === 'transport') {
      return this.tr('连接方式');
    }
    return this.tr('语言');
  }

  private choiceItems(): ThemeChoice[] {
    if (this.choiceKind === 'theme') {
      return this.themeChoices();
    }
    if (this.choiceKind === 'scale') {
      return this.textScaleChoices();
    }
    if (this.choiceKind === 'density') {
      return this.densityChoices();
    }
    if (this.choiceKind === 'transport') {
      return this.transportChoices();
    }
    return this.languageChoices();
  }

  private choiceCurrentValue(): number {
    if (this.choiceKind === 'theme') {
      return this.themeMode;
    }
    if (this.choiceKind === 'scale') {
      return this.textScaleMode;
    }
    if (this.choiceKind === 'density') {
      return this.runtime.layoutDensity;
    }
    if (this.choiceKind === 'transport') {
      return this.uiTransport;
    }
    return this.languageMode;
  }

  private applyChoice(value: number): void {
    if (this.choiceKind === 'theme') {
      this.runtime.setThemeMode(value);
    } else if (this.choiceKind === 'scale') {
      this.runtime.setTextScaleMode(value);
    } else if (this.choiceKind === 'density') {
      this.runtime.setLayoutDensity(value);
    } else if (this.choiceKind === 'transport') {
      // 只落盘，下次连接生效；当前连接不强制重连。
      this.uiTransport = value;
      this.runtime.setTransportPreference(value).catch(() => undefined);
    } else {
      this.runtime.setLanguageMode(value);
    }
    // 字号/密度这类改的是 @State 派生的尺寸，ForEach 不换 key 就不会重排；
    // 这里同时把设置面板版本号推进一格，回到面板时也不用等重开。
    this.settingsRev = this.settingsRev + 1;
    this.choiceOpen = false;
  }

  /** 通用设置的点选面板（带弹出/收回动画）。 */
  @Builder
  ChoiceSheetOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.choiceOpen = false;
        })
      Column({ space: 8 }) {
        Row() {
          Text(this.choiceTitleText())
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.choiceOpen = false;
            })
        }
        .width('100%')
        .padding({ bottom: 2 })
        ForEach(this.choiceItems(), (choice: ThemeChoice) => {
          Row({ space: 10 }) {
            Column({ space: 2 }) {
              Text(t(choice.label))
                .fontSize(14)
                .fontColor(this.pal().text)
              Text(t(choice.hint))
                .fontSize(11)
                .fontColor(this.pal().text3)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            if (this.choiceCurrentValue() === choice.value) {
              Text('✓')
                .fontSize(16)
                .fontColor('#22D3EE')
            }
          }
          .width('100%')
          .padding({ top: 12, bottom: 12, left: 14, right: 14 })
          .backgroundColor(this.choiceCurrentValue() === choice.value
            ? 'rgba(34,211,238,0.14)' : this.pal().card)
          .borderRadius(12)
          .border({
            width: this.choiceCurrentValue() === choice.value ? 1.5 : 1,
            color: this.choiceCurrentValue() === choice.value
              ? 'rgba(34,211,238,0.75)' : this.pal().border
          })
          .onClick(() => {
            this.applyChoice(choice.value);
          })
        }, (choice: ThemeChoice) => 'choice-' + choice.value)
      }
      .width('100%')
      .constraintSize({ maxWidth: 480 })
      .padding({ left: 20, right: 20, top: 16, bottom: 22 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 单台设备的能力菜单（卡片上的 ⋯）：行之间留间距、危险项单独标红。 */
  @Builder
  DeviceMenuOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.deviceMenuId = '';
        })
      Column({ space: 10 }) {
        Column({ space: 3 }) {
          Text(this.deviceMenuTitle())
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.tr('主机操作'))
            .fontSize(11)
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        Text(this.tr('查看详情'))
          .fontSize(this.fs(15))
          .fontColor(this.pal().text)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 14, bottom: 14 })
          .backgroundColor(this.pal().card)
          .borderRadius(14)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            const target: string = this.deviceMenuId;
            this.deviceMenuId = '';
            this.deviceDetailId = target;
          })
        Text(this.tr('改名'))
          .fontSize(14)
          .fontColor(this.pal().text)
          .width('100%')
          .padding({ top: 13, bottom: 13, left: 16 })
          .backgroundColor(this.pal().card)
          .borderRadius(12)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            const device: RemoteHostDevice | undefined = this.deviceById(this.deviceMenuId);
            this.deviceMenuId = '';
            if (device !== undefined) {
              this.beginRename(device);
            }
          })
        if (this.deviceMenuPinned()) {
          Text(this.tr('清除公钥固定'))
            .fontSize(14)
            .fontColor('#F85749')
            .width('100%')
            .padding({ top: 13, bottom: 13, left: 16 })
            .backgroundColor('rgba(248,87,73,0.10)')
            .borderRadius(12)
            .border({ width: 1, color: 'rgba(248,87,73,0.35)' })
            .onClick(() => {
              const id: string = this.deviceMenuId;
              this.deviceMenuId = '';
              this.confirmForgetPin(id);
            })
        }
        Text(this.tr('取消'))
          .fontSize(13)
          .fontColor(this.pal().text2)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .backgroundColor(this.pal().chip)
          .borderRadius(12)
          .onClick(() => {
            this.deviceMenuId = '';
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 460 })
      .padding({ left: 20, right: 20, top: 16, bottom: 22 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  private deviceMenuTitle(): string {
    const device: RemoteHostDevice | undefined = this.deviceById(this.deviceMenuId);
    if (device === undefined) {
      return '';
    }
    const name: string = this.displayNameFor(device);
    return name.length > 0 ? name : device.deviceId;
  }

  private deviceMenuPinned(): boolean {
    return this.deviceMenuId.length > 0 && this.runtime.hasHostPin(this.deviceMenuId);
  }

  private deviceById(id: string): RemoteHostDevice | undefined {
    for (const device of this.devices) {
      if (device.deviceId === id) {
        return device;
      }
    }
    return undefined;
  }

  private confirmForgetPin(deviceId: string): void {
    AlertDialog.show({
      title: this.tr('该主机已固定公钥'),
      message: this.tr('主机重置或更换后，本地固定的公钥会对不上，导致无法连接。\n'
        + '清除后下次连接将重新信任首次看到的公钥。'),
      primaryButton: {
        value: this.tr('取消'),
        action: () => {
        }
      },
      secondaryButton: {
        value: this.tr('清除固定记录'),
        fontColor: '#F85749',
        action: () => {
          this.runtime.forgetHostPin(deviceId);
          this.errorMsg = '';
          this.infoMsg = this.tr('已清除该主机的公钥固定记录');
        }
      }
    });
  }

  @Builder
  LogoChip() {    Column() {
      Text('DS')
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .letterSpacing(2)
    }
    .width(72)
    .height(72)
    .borderRadius(22)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
    .shadow({ radius: 30, color: 'rgba(77,107,254,0.5)', offsetX: 0, offsetY: 10 })
  }

  @Builder
  BootScreen() {
    Column({ space: 14 }) {
      Blank()
      this.LogoChip()
      Text('DSH REMOTE')
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.pal().text)
        .letterSpacing(6)
        .textShadow({ radius: 16, color: 'rgba(77,107,254,0.55)' })
      LoadingProgress()
        .width(36)
        .height(36)
        .color('#22D3EE')
      Text(this.tr('正在初始化…'))
        .fontSize(13)
        .fontColor(this.pal().text2)
        .letterSpacing(1)
      Blank()
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  SetupScreen() {
    Scroll() {
      Column() {
      Column({ space: 14 }) {
      this.LogoChip()
      Column({ space: 6 }) {
        Text('DSH REMOTE')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
          .letterSpacing(6)
          .textShadow({ radius: 18, color: 'rgba(77,107,254,0.6)' })
        Text(this.tr('连接你的 DEEPSEEK HARNESS 主机'))
          .fontSize(12)
          .fontColor(this.pal().text2)
          .letterSpacing(1)
      }
      if (this.profilesList.length > 0) {
        Column({ space: 8 }) {
          Text(this.tr('已保存的登录（一键进入）'))
            .fontSize(11)
            .fontColor(this.pal().text3)
            .width('100%')
          ForEach(this.profilesList, (profile: SavedProfile) => {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(profile.email)
                  .fontSize(13)
                  .fontColor(this.pal().text)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(profile.baseUrl)
                  .fontSize(10)
                  .fontColor(this.pal().text3)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Text(this.tr('进入'))
                .fontSize(11)
                .fontColor('#0B1220')
                .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                .backgroundColor('#22D3EE')
                .borderRadius(10)
            }
            .width('100%')
            .padding({ top: 8, bottom: 8, left: 12, right: 12 })
            .backgroundColor(this.pal().chip)
            .borderRadius(12)
            .border({ width: 1, color: this.pal().border })
            .enabled(!this.busy)
            .onClick(() => {
              this.runtime.switchProfile(profile);
            })
          }, (profile: SavedProfile) => 'login-' + profile.baseUrl + '|' + profile.email)
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
      }
      Row({ space: 8 }) {
        Text(this.tr('常用'))
          .fontSize(11)
          .fontColor(this.pal().text3)
        Text('官方 ' + 'dsh.r2049.cn')
          .fontSize(11)
          .fontColor(this.serverInput.indexOf('dsh.r2049.cn') >= 0 ? '#0B1220' : this.pal().text2)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor(this.serverInput.indexOf('dsh.r2049.cn') >= 0 ? '#22D3EE' : this.pal().chip)
          .borderRadius(9)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.serverInput = 'https://dsh.r2049.cn';
          })
        Text(this.tr('本地') + ' 192.168.11.128')
          .fontSize(11)
          .fontColor(this.serverInput.indexOf('192.168.11.128') >= 0 ? '#0B1220' : this.pal().text2)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor(this.serverInput.indexOf('192.168.11.128') >= 0 ? '#22D3EE' : this.pal().chip)
          .borderRadius(9)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.serverInput = 'http://192.168.11.128:8080';
          })
      }
      .width('100%')
      .padding({ top: 2, bottom: 2 })
      TextInput({ text: this.serverInput, placeholder: this.tr('服务器地址（http://…）') })
        .height(48)
        .backgroundColor(this.pal().chip)
        .fontColor(this.pal().text)
        .placeholderColor(this.pal().text3)
        .caretColor('#22D3EE')
        .borderRadius(14)
        .border({ width: 1, color: this.pal().borderStrong })
        .padding({ left: 16, right: 16 })
        .onChange((value: string) => {
          this.serverInput = value;
        })
      if (this.showPasswordLogin()) {
      TextInput({ text: this.emailInput, placeholder: this.tr('邮箱') })
        .height(48)
        .backgroundColor(this.pal().chip)
        .fontColor(this.pal().text)
        .placeholderColor(this.pal().text3)
        .caretColor('#22D3EE')
        .borderRadius(14)
        .border({ width: 1, color: this.pal().borderStrong })
        .padding({ left: 16, right: 16 })
        .onChange((value: string) => {
          this.emailInput = value;
        })
      TextInput({ text: this.passwordInput, placeholder: this.tr('密码') })
        .type(InputType.Password)
        .height(48)
        .backgroundColor(this.pal().chip)
        .fontColor(this.pal().text)
        .placeholderColor(this.pal().text3)
        .caretColor('#22D3EE')
        .borderRadius(14)
        .border({ width: 1, color: this.pal().borderStrong })
        .padding({ left: 16, right: 16 })
        .onChange((value: string) => {
          this.passwordInput = value;
        })
        .onSubmit(() => {
          this.submitPasswordLogin();
        })
      if (this.passwordChallenge.length > 0 && this.passwordChallengeServer === this.serverInput) {
        TextInput({ text: this.twoFactorCode, placeholder: this.tr('验证码或恢复码') })
          .height(48)
          .backgroundColor(this.pal().chip)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .caretColor('#22D3EE')
          .borderRadius(14)
          .border({ width: 1, color: 'rgba(34,211,238,0.45)' })
          .padding({ left: 16, right: 16 })
          .onChange((value: string) => {
            this.twoFactorCode = value;
          })
          .onSubmit(() => {
            this.submitPasswordLogin();
          })
        Text(this.tr('重新输入密码'))
          .fontSize(this.fs(11))
          .fontColor('#22D3EE')
          .onClick(() => {
            this.passwordChallenge = '';
            this.twoFactorCode = '';
            this.passwordChallengeServer = '';
          })
      }
      Button(this.tr('登录'))
        .width('100%')
        .height(50)
        .backgroundColor(Color.Transparent)
        .linearGradient({ angle: 135, colors: [['#4D6BFE', 0], ['#3AA6F0', 0.55], ['#22D3EE', 1]] })
        .shadow({ radius: 18, color: 'rgba(77,107,254,0.45)', offsetX: 0, offsetY: 6 })
        .fontColor('#FFFFFF')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .borderRadius(14)
        .enabled(!this.busy)
        .onClick(() => {
          this.submitPasswordLogin();
        })
      } else {
        Row({ space: 6 }) {
          Text(this.tr('用账号密码登录'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .onClick(() => {
              this.passwordLoginOpen = true;
            })
          Text(this.tr('· DeepSeek 账号请用上面的扫码/授权'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
      }
      if (this.providers.length > 0) {
        Column({ space: 8 }) {
          Text(this.tr('扫码 / 浏览器授权登录（选账号对应的提供商）'))
            .fontSize(12)
            .fontColor(this.pal().text2)
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
            ForEach(this.providers, (item: OAuthProvider) => {
              Button(item.displayName)
                .height(38)
                .fontSize(13)
                .fontColor('#22D3EE')
                .backgroundColor(this.pal().chip)
                .borderRadius(19)
                .border({ width: 1, color: this.providerId === item.id ? 'rgba(34,211,238,0.9)' : this.pal().borderStrong })
                .margin(4)
                .enabled(!this.busy)
                .onClick(() => {
                  this.runtime.selectProvider(item.id);
                  this.runtime.startQrLogin(this.serverInput);
                })
            }, (item: OAuthProvider) => item.id)
          }
        }
        .width('100%')
      } else {
        Button(this.tr('扫码 / 浏览器授权登录'))
          .width('100%')
          .height(44)
          .backgroundColor(this.pal().chip)
          .fontColor('#22D3EE')
          .fontSize(14)
          .borderRadius(14)
          .border({ width: 1, color: this.pal().borderStrong })
          .enabled(!this.busy)
          .onClick(() => {
            this.runtime.loadProviders(this.serverInput);
            this.runtime.startQrLogin(this.serverInput);
          })
      }
      if (this.qrUrl.length > 0) {
        Column({ space: 10 }) {
          Text(this.tr('用已登录同一账号的浏览器扫码或点按钮授权'))
            .fontSize(12)
            .fontColor(this.pal().text2)
            .textAlign(TextAlign.Center)
          QRCode(this.qrUrl)
            .width(160)
            .height(160)
            .color('#0B0F19')
            .backgroundColor('#FFFFFF')
            .borderRadius(12)
          Button(this.tr('在浏览器中打开授权页'))
            .width('100%')
            .height(40)
            .backgroundColor(Color.Transparent)
            .linearGradient({ angle: 135, colors: [['#4D6BFE', 0], ['#3AA6F0', 0.55], ['#22D3EE', 1]] })
            .fontColor('#FFFFFF')
            .fontSize(14)
            .borderRadius(12)
            .onClick(() => {
              this.openAuthorizeLink();
            })
          Text(this.qrUrl)
            .fontSize(11)
            .fontColor('#22D3EE')
            .copyOption(CopyOptions.LocalDevice)
            .textAlign(TextAlign.Center)
            .wordBreak(WordBreak.BREAK_ALL)
            .width('100%')
          Button(this.tr('复制授权链接'))
            .height(30)
            .fontSize(12)
            .fontColor(this.pal().text2)
            .backgroundColor(this.pal().border)
            .borderRadius(15)
            .onClick(() => {
              this.copyAuthorizeLink();
            })
          Row({ space: 12 }) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color('#22D3EE')
            Text(this.tr('等待浏览器授权…'))
              .fontSize(12)
              .fontColor(this.pal().text2)
          }
          Button(this.tr('取消'))
            .height(32)
            .fontSize(12)
            .backgroundColor(this.pal().chip)
            .fontColor(this.pal().text2)
            .borderRadius(16)
            .onClick(() => {
              this.runtime.cancelQrLogin();
            })
        }
        .width('100%')
        .padding(12)
        .borderRadius(14)
        .backgroundColor(this.pal().card)
      }
      if (this.busy) {
        LoadingProgress()
          .width(24)
          .height(24)
          .color('#22D3EE')
      }
      if (this.infoMsg.length > 0) {
        Text(this.infoMsg)
          .fontSize(12)
          .fontColor('#34D399')
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 6, bottom: 2, left: 16, right: 16 })
      }
      if (this.errorMsg.length > 0) {
        Text(this.errorMsg)
          .fontSize(13)
          .fontColor('#F85749')
          .textAlign(TextAlign.Center)
        if (this.errorMsg.indexOf('设备身份读取失败') >= 0) {
          Row({ space: 8 }) {
            Text('重试')
              .fontSize(12)
              .fontColor(this.pal().text2)
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .backgroundColor(this.pal().chip)
              .borderRadius(14)
              .border({ width: 1, color: this.pal().borderStrong })
              .onClick(() => {
                const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                this.runtime.retryBootstrap(context);
              })
            Text('重置设备身份')
              .fontSize(12)
              .fontColor('#FFFFFF')
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
              .borderRadius(14)
              .onClick(() => {
                const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                AlertDialog.show({
                  title: this.tr('重置设备身份'),
                  message: this.tr('安全存储里的私钥已经读不到了。重置会生成一个新的设备身份，'
                    + '需要重新登录，服务器上会把这台设备当成新设备。继续？'),
                  primaryButton: {
                    value: this.tr('取消'),
                    action: () => {
                    }
                  },
                  secondaryButton: {
                    value: this.tr('重置'),
                    fontColor: '#F85749',
                    action: () => {
                      this.runtime.resetIdentityAndRestart(context);
                    }
                  }
                });
              })
          }
          .margin({ top: 8 })
        }
      }
      Row({ space: 10 }) {
        Text(this.buildTag())
          .fontSize(10)
          .fontColor(this.pal().text3)
        Text(this.tr('设置'))
          .fontSize(10)
          .fontColor('#22D3EE')
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .backgroundColor(this.pal().chip)
          .borderRadius(9)
          .onClick(() => {
            this.showSettings = true;
          })
      }
      .margin({ top: 4 })
      }
      .padding(24)
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  @Builder
  DevicesScreen() {
    Column() {
      // 第一行：标题压在整行正中，按钮独立浮在右侧，标题位置不再被按钮宽度带偏
      Stack({ alignContent: Alignment.Center }) {
        Column({ space: 6 }) {
          Text(this.tr('DSH主机列表'))
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
            .letterSpacing(2)
          Row()
            .width(32)
            .height(3)
            .borderRadius(2)
            .linearGradient({ angle: 90, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
        }
        .alignItems(HorizontalAlign.Center)
        // 按钮组浮在右上角，宽度不参与标题居中计算
        Row({ space: 8 }) {
          Blank()
          Button({ type: ButtonType.Circle }) {
            Image($r('app.media.ic_settings'))
              .width(18)
              .height(18)
              .fillColor(this.pal().text2)
          }
          .width(32)
          .height(32)
          .backgroundColor(this.pal().chip)
          .border({ width: 1, color: this.pal().borderStrong })
          .onClick(() => {
            this.showSettings = true;
          })
          Button({ type: ButtonType.Circle }) {
            Image($r('app.media.ic_refresh'))
              .width(18)
              .height(18)
              .fillColor(this.pal().text2)
          }
          .width(32)
          .height(32)
          .backgroundColor(this.pal().chip)
          .border({ width: 1, color: this.pal().borderStrong })
          .enabled(!this.busy)
          .onClick(() => {
            this.runtime.refreshDevices();
          })
        }
        .width('100%')
      }
      .width('100%')
      // 宽屏：标题留在顶部，下面的「胶囊 + 主机卡片 + 小人」作为一组垂直居中
      if (this.isWideLayout()) {
        Blank()
      }
      // 第二行：当前服务器胶囊（自己一行，点开切换），不参与标题行竞争
      Row() {
        Row({ space: 6 }) {
          Column()
            .width(6)
            .height(6)
            .borderRadius(3)
            .backgroundColor('#22D3EE')
          Text(this.accountSwitchLabel())
            .fontSize(12)
            .fontColor(this.pal().text2)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('⌄')
            .fontSize(11)
            .fontColor(this.pal().text3)
        }
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .backgroundColor(this.pal().chip)
        .borderRadius(12)
        .border({ width: 1, color: this.pal().border })
        .constraintSize({ maxWidth: 260 })
        .onClick(() => {
          this.openAccountSwitcher();
        })
        Blank()
      }
      .width('100%')
      .padding({ top: 8 })
      .width('100%')
      .padding({ left: 20, right: 20, top: 16, bottom: 12 })
      // 隐藏离线（对齐上游 0.6.9）：只列在线主机；状态持久化，下次打开还是这个选择
      Row({ space: 8 }) {
        Text(this.tr('隐藏离线'))
          .fontSize(12)
          .fontColor(this.uiHideOffline ? this.pal().accent : this.pal().text2)
        Toggle({ type: ToggleType.Switch, isOn: this.uiHideOffline })
          .selectedColor(this.pal().accent)
          .onChange((isOn: boolean) => {
            this.setHideOffline(isOn);
          })
        Blank()
        if (this.uiHideOffline) {
          Text(this.tr('显示全部'))
            .fontSize(11)
            .fontColor(this.pal().text2)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(this.pal().chip)
            .borderRadius(9)
            .border({ width: 1, color: this.pal().border })
            .onClick(() => {
              this.setHideOffline(false);
            })
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 6 })
      if (this.busy) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color('#22D3EE')
          Text(this.switchingServer && this.switchingTo.length > 0
            ? this.tr('正在切换服务器…') + ' ' + serverHostLabel(this.switchingTo)
            : this.tr('正在刷新设备…'))
            .fontSize(13)
            .fontColor(this.pal().text2)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .padding({ left: 20, right: 20, bottom: 8 })
      }
      if (this.errorMsg.length > 0) {
        Row({ space: 8 }) {
          Column()
            .width(3)
            .height(16)
            .borderRadius(1.5)
            .backgroundColor('#F85749')
          Text(this.errorMsg)
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.runtime.errorMsg.length > 0 && this.runtime.canRetry()) {
            Text(this.runtime.retryLabel())
              .fontSize(this.fs(12))
              .fontColor('#FFFFFF')
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(10)
              .backgroundColor('#F85749')
              .onClick(() => {
                if (this.runtime.errorMsg.length > 0) this.runtime.retryLastError();
              })
          }
          Text('✕')
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .padding({ left: 6, right: 2, top: 2, bottom: 2 })
            .onClick(() => {
              this.runtime.clearError();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('rgba(248,87,73,0.10)')
        .borderRadius(10)
        .margin({ left: 20, right: 20, bottom: 8 })
      }
      if (this.linkBannerText().length > 0) {
        Row({ space: 8 }) {
          if (this.reconnectNotice.length > 0) {
            LoadingProgress()
              .width(15)
              .height(15)
              .color('#F5A623')
          }
          Text(this.linkBannerText())
            .fontSize(this.fs(12))
            .fontColor('#F5A623')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.reconnectNotice.length > 0) {
            Text(this.tr('停止重连'))
              .fontSize(this.fs(12))
              .fontColor('#F5A623')
              .padding({ left: 8, right: 4, top: 3, bottom: 3 })
              .onClick(() => {
                this.runtime.cancelReconnect();
              })
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('rgba(245,166,35,0.12)')
        .borderRadius(10)
        .margin({ left: 20, right: 20, bottom: 8 })
      }
      List({ space: 12 }) {
        ForEach(this.visibleDevices(), (device: RemoteHostDevice) => {
          ListItem() {
            this.DeviceCard(device)
          }
        }, (device: RemoteHostDevice) => `${device.deviceId}#${this.languageMode}`)
      }
      .width('100%')
      // 宽屏双列：一列会留出大片空白，两列更像桌面端的主机面板
      .lanes(deviceColumns(this.breakpoint, this.visibleDevices().length))
      // 列表按内容高度（多台时滚动），剩下的空间交给下面的小人居中，别让她贴底
      .constraintSize({ maxHeight: 560 })
      .padding({ left: 20, right: 20, top: 8, bottom: 12 })
      .scrollBar(BarState.Off)

      if (this.devices.length > 0 && this.onlineDeviceCount() === 0 && this.uiHideOffline && !this.busy) {
        // 开了「隐藏离线」但一台在线的都没有：说清楚为什么列表是空的，并给一键还原
        Column({ space: 10 }) {
          Text('🌙')
            .fontSize(24)
          Text(this.tr('没有在线的主机'))
            .fontSize(this.fs(14))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Text(this.tr('在线主机才会出现在这里'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .textAlign(TextAlign.Center)
            .maxLines(2)
          Text(this.tr('显示全部'))
            .fontSize(this.fs(12))
            .fontColor('#FFFFFF')
            .padding({ left: 16, right: 16, top: 8, bottom: 8 })
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .borderRadius(10)
            .onClick(() => {
              this.setHideOffline(false);
            })
        }
        .width('100%')
        .padding({ left: 24, right: 24, top: 18, bottom: 18 })
        .margin({ left: 20, right: 20, top: 8 })
        .backgroundColor(this.pal().card)
        .borderRadius(16)
        .border({ width: 1, color: this.pal().border })
        .alignItems(HorizontalAlign.Center)
      }

      // 一级入口：Bot 团队（与主机卡并列，用 info 色区分，整卡可点）
      Row({ space: 12 }) {
        Stack() {
          Image($r('app.media.ic_prompt'))
            .width(22)
            .height(22)
            .fillColor(this.pal().info)
        }
        .width(44)
        .height(44)
        .alignContent(Alignment.Center)
        .backgroundColor(this.pal().infoSoft)
        .borderRadius(12)
        Column({ space: 3 }) {
          Text(this.tr('Bot 团队'))
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.homeBotSummary())
            .fontSize(11)
            .fontColor(this.pal().text3)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Text('›')
          .fontSize(16)
          .fontColor(this.pal().text3)
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 12, bottom: 12 })
      .backgroundColor(this.pal().card)
      .borderRadius(14)
      .border({ width: 1, color: this.pal().border })
      .margin({ left: 20, right: 20, top: 4, bottom: 8 })
      .onClick(() => {
        if (this.runtime.connectedDeviceId.length === 0) {
          promptAction.showToast({ message: this.tr('先连接一台主机再打开 Bot 团队') });
          return;
        }
        this.openBotsOverlay('home');
      })
      // 陪伴小人固定一块高度，上下由两个 Blank 撑开，整页内容在宽屏里垂直居中
      if (this.showMascot()) {
        // 立绘从「孤零零飘在中间」降成背景层：贴底、半透明、不拦点击
        Column() {
          this.MaidMascot()
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.End)
        .opacity(0.38)
        .hitTestBehavior(HitTestMode.None)
      }
      if (this.isWideLayout()) {
        Blank()
      }
      if (this.devices.length === 0 && !this.busy) {
        // 空态别只留一行灰字：给一张卡片说清楚下一步该做什么
        Column({ space: 10 }) {
          Text('🖥')
            .fontSize(26)
          Text(this.tr('还没有可用的主机'))
            .fontSize(this.fs(14))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Text(this.tr('在电脑上安装 DSH 并用同一账号登录，主机就会出现在这里'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .textAlign(TextAlign.Center)
            .maxLines(2)
          Row({ space: 10 }) {
            Text(this.tr('刷新'))
              .fontSize(this.fs(12))
              .fontColor('#FFFFFF')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
              .borderRadius(10)
              .onClick(() => {
                this.runtime.refreshDevices();
              })
            Text(this.tr('切换服务器'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor(this.pal().chip)
              .borderRadius(10)
              .border({ width: 1, color: this.pal().border })
              .onClick(() => {
                this.showServerSwitch = true;
              })
          }
          .padding({ top: 2 })
        }
        .width('100%')
        .padding({ left: 24, right: 24, top: 18, bottom: 18 })
        .margin({ left: 20, right: 20, top: 8 })
        .backgroundColor(this.pal().card)
        .borderRadius(16)
        .border({ width: 1, color: this.pal().border })
        .alignItems(HorizontalAlign.Center)
      }
      Column()
        .width('100%')
        .height(0.5)
        .backgroundColor(this.pal().border)
        .margin({ top: 8 })
      Row({ space: 12 }) {
        Column({ space: 2 }) {
          // 账号只显示邮箱前缀：google-110176351561077530156@… 那种长串会把整行吃掉
          Text(this.shortAccount())
            .fontSize(12)
            .fontColor(this.pal().text2)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          // 版本号跟在服务器域名后面，报障时一眼能报出装的是哪一版
          Text(serverHostLabel(this.accountServer) + ' · v' + appVersion())
            .fontSize(10)
            .fontColor(this.pal().text3)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Text(this.hostCountLabel() + ' · ' + this.onlineCountLabel())
          .fontSize(12)
          .fontColor(this.pal().text2)
          .maxLines(1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 12 })
    }
    .width('100%')
    .height('100%')
    .constraintSize({ maxWidth: this.deviceColumnWidth() })
  }

  /** 列表下方的陪伴小人：缓慢上下浮 + 轻微摆头，落地处有一圈随呼吸缩放的影子。 */
  @Builder
  MaidMascot() {
    Column({ space: 2 }) {
      // 关掉时不挂载任何一层：底下的影子条也属于立绘，不能留一条横条
      if (this.uiHomeMascot) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column()
            .width(104)
            .height(12)
            .borderRadius(6)
            .backgroundColor(this.isDarkUi ? 'rgba(0,0,0,0.30)' : 'rgba(90,120,190,0.16)')
            .scale({ x: this.maidBob ? 1 : 0.86 })
            .opacity(this.maidBob ? 0.9 : 0.6)
            .animation({ duration: 2000, curve: Curve.EaseInOut })
          if (this.runtime.homeMascotImage.length > 0) {
            Image(imageDataUri(this.runtime.homeMascotImage))
              .width(158)
              .height(204)
              .objectFit(ImageFit.Contain)
              .translate({ y: this.maidBob ? -7 : 0 })
              .rotate({ angle: this.maidBob ? 1.2 : -1.2 })
              .animation({ duration: 2000, curve: Curve.EaseInOut })
          } else {
            Image($r('app.media.maid_mascot'))
              .width(158)
              .height(204)
              .objectFit(ImageFit.Contain)
              .translate({ y: this.maidBob ? -7 : 0 })
              .rotate({ angle: this.maidBob ? 1.2 : -1.2 })
              .animation({ duration: 2000, curve: Curve.EaseInOut })
          }
        }
        .height(190)
        .width('100%')
      }
      Text(this.tr('选一台主机，继续上次的工作'))
        .fontSize(12)
        .fontColor(this.pal().text3)
        .padding({ top: 2 })
    }
    .width('100%')
    .padding({ top: 2, bottom: 6 })
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  DeviceCard(device: RemoteHostDevice) {
    Row({ space: 14 }) {
      // 主机头像：用电脑图形代替首字母圆圈（在线绿、离线灰）
      Stack({ alignContent: Alignment.BottomEnd }) {
        Image($r('app.media.ic_host'))
          .width(22)
          .height(22)
          .fillColor(device.online ? '#34D399' : this.pal().text3)
        Column()
          .width(9)
          .height(9)
          .borderRadius(4.5)
          .backgroundColor(device.online ? '#34D399' : this.pal().text3)
          .border({ width: 2, color: this.pal().card })
          .margin({ right: 1, bottom: 1 })
      }
      .width(44)
      .height(44)
      .padding(6)
      .backgroundColor(device.online ? 'rgba(52,211,153,0.10)' : this.pal().chip)
      .borderRadius(12)
      .border({ width: 1, color: device.online ? 'rgba(52,211,153,0.28)' : this.pal().border })
      Column({ space: 4 }) {
        if (this.renamingDeviceId === device.deviceId) {
          TextInput({ text: this.renameInput, placeholder: this.tr('输入主机名称') })
            .height(34)
            .fontSize(14)
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .caretColor('#22D3EE')
            .backgroundColor(this.pal().inputBg)
            .borderRadius(10)
            .border({ width: 1, color: 'rgba(34,211,238,0.45)' })
            .padding({ left: 10, right: 10 })
            .onChange((value: string) => {
              this.renameInput = value;
            })
            .onSubmit(() => {
              this.confirmRename();
            })
        } else {
          Text(this.displayNameFor(device).length > 0 ? this.displayNameFor(device) : device.deviceId)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
            // 手机上名字列只有 ~150vp，16sp 单行会把 DESKTOP-R5BVQJJ 截成 DESKTOP-...；
            // 放宽到两行、字号降一档，短名字仍是一行，长名字能看全。
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onHover((isHover: boolean) => {
              const name: string = this.displayNameFor(device);
              this.namePreviewId = isHover && name.length > 12 ? device.deviceId : '';
            })
            .gesture(LongPressGesture()
              .onAction(() => {
                this.namePreviewId = device.deviceId;
              }))
            .bindPopup(this.namePreviewId === device.deviceId, {
              message: this.displayNameFor(device).length > 0 ? this.displayNameFor(device) : device.deviceId,
              placement: Placement.Bottom,
              autoCancel: true,
              onStateChange: (state: PopupStateChangeParam) => {
                if (!state.isVisible && this.namePreviewId === device.deviceId) {
                  this.namePreviewId = '';
                }
              }
            })
        }
        Row({ space: 5 }) {
          Column()
            .width(6)
            .height(6)
            .borderRadius(3)
            .backgroundColor(device.online ? '#34D399' : this.pal().text3)
          // 手机上右侧三个按钮把这一列压得很窄，单行省略会把版本号整段吃掉，
          // 所以允许折到第二行（整卡可点即连接，别指望用户读截断的字）
          Text(this.hostSubtitle(device))
            .fontSize(11)
            .fontColor(this.pal().text3)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      if (this.renamingDeviceId === device.deviceId) {
        Row({ space: 8 }) {
          Text(this.tr('取消'))
            .fontSize(12)
            .fontColor(this.pal().text2)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor(this.pal().chip)
            .borderRadius(14)
            .border({ width: 1, color: this.pal().borderStrong })
            .onClick(() => {
              this.cancelRename();
            })
          Text(this.tr('确定'))
            .fontSize(12)
            .fontColor('#FFFFFF')
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .borderRadius(14)
            .onClick(() => {
              this.confirmRename();
            })
        }
      } else {
        Text('⋯')
          .fontSize(15)
          .fontColor(this.pal().text2)
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .backgroundColor(this.pal().chip)
          .borderRadius(13)
          .border({ width: 1, color: this.pal().borderStrong })
          .onClick(() => {
            this.deviceMenuId = device.deviceId;
          })
        if (device.online) {
          Text(this.tr('连接'))
            .fontSize(14)
            .fontColor('#FFFFFF')
            .padding({ left: 14, right: 14, top: 9, bottom: 9 })
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .borderRadius(20)
            .shadow({ radius: 10, color: 'rgba(77,107,254,0.30)', offsetX: 0, offsetY: 3 })
            .onClick(() => {
              this.runtime.connectDevice(device.deviceId);
            })
        }
      }
    }
    .width('100%')
    .padding({ top: 16, bottom: 16, left: 16, right: 16 })
    .backgroundColor(this.hoverRowId === device.deviceId ? this.pal().inputBg : this.pal().card)
    .borderRadius(18)
    .border({ width: 1, color: this.pal().border })
    .onHover((isHover: boolean) => {
      this.hoverRowId = isHover ? device.deviceId : '';
    })
    // 整行可点即连接；PC 上右键出能力菜单（改名 / 详情 / 清除公钥）
    .onClick(() => {
      if (device.online && this.renamingDeviceId !== device.deviceId) {
        this.runtime.connectDevice(device.deviceId);
      }
    })
    .onMouse((event: MouseEvent) => {
      if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
        this.deviceMenuId = device.deviceId;
      }
    })
  }

  @Builder
  ConnectingScreen() {
    Column({ space: 16 }) {
      Blank()
      this.LogoChip()
      LoadingProgress()
        .width(40)
        .height(40)
        .color('#22D3EE')
      Text(this.tr('正在建立安全连接…'))
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.pal().text)
        .letterSpacing(1)
      Text((this.connectStage.length > 0 ? this.connectStage : this.tr('NOISE IK 握手 · 能力协商需要几秒'))
        + (this.connectElapsedSec > 0 ? '  ·  ' + this.connectElapsedSec + 's' : ''))
        .fontSize(12)
        .fontColor(this.connectStage.length > 0 ? this.pal().text2 : this.pal().text3)
        .letterSpacing(1)
      Button(this.tr('取消'))
        .height(36)
        .fontSize(14)
        .backgroundColor(this.pal().chip)
        .fontColor(this.pal().text2)
        .borderRadius(18)
        .border({ width: 1, color: this.pal().borderStrong })
        .padding({ left: 20, right: 20 })
        .onClick(() => {
          this.runtime.cancelConnect();
        })
      if (this.errorMsg.length > 0) {
        Text(this.errorMsg)
          .fontSize(13)
          .fontColor('#F85749')
          .textAlign(TextAlign.Center)
        if (this.runtime.errorMsg.length > 0 && this.runtime.canRetry()) {
          Button(this.runtime.retryLabel())
            .height(36)
            .fontSize(13)
            .fontColor('#FFFFFF')
            .padding({ left: 22, right: 22 })
            .borderRadius(18)
            .backgroundColor('#F85749')
            .onClick(() => {
              if (this.runtime.errorMsg.length > 0) this.runtime.retryLastError();
            })
        }
      }
      Blank()
    }
    .padding(24)
    .width('100%')
    .height('100%')
  }

  @Builder
  ChatScreen() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 会话壁纸：画在会话自己的 Stack 最底层（放根容器会被会话底色盖住，看着像没加）
      if (this.wallpaper.length > 0) {
        Stack() {
          Image(imageDataUri(this.wallpaper))
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .blur(16)
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.wallpaperScrim())
          // 再来一层：壁纸只当氛围，气泡与文字必须清楚（手机也加，避免糊成一片）
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor(this.wideChatScrim())
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }
      Column({ space: this.foldState === 'half' ? this.hingeGapVp() : 0 }) {
      Stack({ alignContent: Alignment.Center }) {
        Row() {
        Row() {
          Text('‹')
            .fontSize(26)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
            .width(38)
            .height(38)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              // 只是回列表，连接保留：同一台主机再进来不重新认证
              this.runtime.keepAliveToDevices();
            })
        }
        .width(this.isLandscape ? 80 : 120)
        .justifyContent(FlexAlign.Start)
          Blank()

        // 三颗图标共用一套尺寸（22 的图形 + 40 的点击区），粗细与视觉重量才对得上
        this.TopIcon($r('app.media.ic_settings'), () => {
          if (!this.runtime.modelCatalogLoaded) {
            this.runtime.refreshModelCatalog();
          }
          this.runtime.refreshPermissionState();
          // 打开面板时重读一次投影：智能体团队开关以 Host 为准（重连后也走这里补回）。
          this.runtime.refreshProjections().catch(() => undefined);
          // 先把键盘收掉，否则会话设置底部（壁纸/连接状态）会被输入法挡住
          try {
            this.getUIContext().getFocusController().clearFocus();
          } catch (error) {
            logWarn('clear focus failed');
          }
          this.showSessionPanel = true;
        })
        this.TopIcon($r('app.media.ic_plus'), () => {
          this.showSessions = false;
          this.drawerOpen = 0;
          this.openNewSessionSheet();
        })
        if (!this.isLandscape) {
          this.TopIcon($r('app.media.ic_menu'), () => {
            this.openDrawer();
            this.runtime.loadWorkspaces();
          })
        }
        }
        .width('100%')

        Column({ space: 2 }) {
          // 主机名做成可按的胶囊：点一下弹主机列表直接切，不用退回设备页
          Row({ space: 6 }) {
            Text(this.connectedHostDisplay())
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.pal().text)
              .maxLines(1)
              // 名字太长不截断，放不下就自己滚（比「…」更有信息量，也不会挤压右侧按钮）
              .textOverflow({ overflow: TextOverflow.MARQUEE })
              .marqueeOptions({ start: true, step: 2, fromStart: true, delay: 1500 })
              .constraintSize({ maxWidth: this.headerTitleCap() })
            if (!this.compactHeader()) {
              Text(this.tr('切换'))
                .fontSize(this.fs(10))
                .fontColor('#22D3EE')
            }
          }
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .backgroundColor(this.pal().chip)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.runtime.refreshDevices().catch(() => undefined);
            this.hostSwitcherOpen = true;
          })
          Row({ space: 5 }) {
            Column()
              .width(5)
              .height(5)
              .borderRadius(2.5)
              .backgroundColor(this.generating ? '#22D3EE' : '#34D399')
            if (this.renamingSession) {
              TextInput({ text: this.sessionTitleInput, placeholder: this.tr('会话名称') })
                .height(30)
                .fontSize(12)
                .backgroundColor(this.pal().inputBg)
                .fontColor(this.pal().text)
                .borderRadius(8)
                .border({ width: 1, color: this.pal().borderStrong })
                .padding({ left: 8, right: 8 })
                .constraintSize({ maxWidth: 200 })
                .onChange((value: string) => {
                  this.sessionTitleInput = value;
                })
                .onSubmit(() => {
                  this.runtime.renameCurrentSession(this.sessionTitleInput);
                  this.renamingSession = false;
                })
              Text('✓')
                .fontSize(14)
                .fontColor('#34D399')
                .padding({ left: 4, right: 4 })
                .onClick(() => {
                  this.runtime.renameCurrentSession(this.sessionTitleInput);
                  this.renamingSession = false;
                })
            } else {
              Row({ space: 4 }) {
                Column()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor(this.connectionDotColor())
                // 会话名过长时用 TextOverflow.MARQUEE 自己滚，不再硬截成「…」
                Text(this.generating ? this.tr('正在生成…') : this.currentSessionTitle)
                  .fontSize(12)
                  .fontColor(this.generating ? '#22D3EE' : this.pal().text2)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.MARQUEE })
                  .constraintSize({ maxWidth: 190 })
                  .onClick(() => {
                    if (!this.generating && this.currentSessionId.length > 0) {
                      this.sessionTitleInput = this.currentSessionTitle;
                      this.renamingSession = true;
                    }
                  })
                  .gesture(LongPressGesture().onAction(() => {
                    if (this.currentSessionId.length === 0) {
                      return;
                    }
                    ActionSheet.show({
                      title: this.currentSessionTitle.length > 0 ? this.currentSessionTitle : this.tr('会话'),
                      message: this.currentSessionId,
                      sheets: [
                        {
                          title: this.tr('重命名'),
                          action: () => {
                            this.sessionTitleInput = this.currentSessionTitle;
                            this.renamingSession = true;
                          }
                        },
                        {
                          title: this.tr('复制为 Markdown'),
                          action: () => {
                            const data: pasteboard.PasteData = pasteboard.createData(
                              pasteboard.MIMETYPE_TEXT_PLAIN, this.runtime.sessionMarkdown());
                            pasteboard.getSystemPasteboard().setData(data).then(() => {
                              promptAction.showToast({ message: this.tr('会话 Markdown 已复制') });
                            }).catch(() => {
                              promptAction.showToast({ message: this.tr('复制失败') });
                            });
                          }
                        },
                        {
                          title: this.tr('归档会话'),
                          action: () => {
                            this.runtime.archiveCurrentSession();
                          }
                        }
                      ]
                    });
                  }))
              }
              .alignItems(VerticalAlign.Center)
              if (this.connectedTransport.length > 0) {
                Text(this.transportBadgeText())
                  .fontSize(9)
                  .fontColor(this.transportBadgeColor())
                  .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                  .backgroundColor(this.transportBadgeBg())
                  .borderRadius(5)
                  .margin({ left: 4 })
                  // 点徽标看「走的是哪条路、多快、为什么没直连」，排障不用再翻日志
                  .onClick(() => {
                    this.linkDetailOpen = true;
                  })
              }
              if (sessionBackendBadge(this.currentSessionId).length > 0) {
                Text(sessionBackendBadge(this.currentSessionId))
                  .fontSize(9)
                  .fontColor('#8B5CF6')
                  .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                  .backgroundColor('rgba(139,92,246,0.14)')
                  .borderRadius(5)
                  .margin({ left: 4 })
              }
              if (this.contextPercent > 0) {
                Text(this.contextPercent + '%')
                  .fontSize(10)
                  .fontColor(this.contextPercent >= 80 ? '#F85749' : this.pal().text3)
                  .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  .backgroundColor(this.pal().inputBg)
                  .borderRadius(6)
              }
            }
          }
        }
        .constraintSize({ maxWidth: this.windowWidthVp > 0 ? this.windowWidthVp * 0.56 : 200 })
        .alignItems(HorizontalAlign.Center)
        .clip(true)
        // 这层盖在图标上方，必须透明命中，否则齿轮/加号完全点不到
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .height(56)
      .padding({ left: 12, right: 12 })
      // 顶栏横条：毛玻璃压住滚过来的消息，内容不硬切
      .backgroundColor(this.isDarkUi ? 'rgba(18,22,34,0.72)' : 'rgba(247,249,255,0.76)')
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 24] }
      })
      Column()
        .width('100%')
        .height(0.5)
        .backgroundColor(this.pal().border)
      if (this.reconnecting) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(15)
            .height(15)
            .color('#F5A623')
          Text(this.reconnectNotice.length > 0
            ? this.reconnectNotice
            : this.tr('连接中断，正在重连…'))
            .fontSize(this.fs(12))
            .fontColor('#F5A623')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(this.tr('立即重试'))
            .fontSize(this.fs(12))
            .fontColor('#F5A623')
            .padding({ left: 8, right: 4, top: 3, bottom: 3 })
            .onClick(() => {
              this.runtime.retryReconnectNow();
            })
          Text(this.tr('停止'))
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .padding({ left: 8, right: 4, top: 3, bottom: 3 })
            .onClick(() => {
              this.runtime.cancelReconnect();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('rgba(245,166,35,0.12)')
        .borderRadius(10)
        .margin({ left: 16, right: 16, top: 6 })
      }
      if (this.errorMsg.length > 0) {
        Row({ space: 8 }) {
          Column()
            .width(3)
            .height(16)
            .borderRadius(1.5)
            .backgroundColor('#F85749')
          Text(this.errorMsg)
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.runtime.errorMsg.length > 0 && this.runtime.canRetry()) {
            Text(this.runtime.retryLabel())
              .fontSize(this.fs(12))
              .fontColor('#FFFFFF')
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(10)
              .backgroundColor('#F85749')
              .onClick(() => {
                if (this.runtime.errorMsg.length > 0) this.runtime.retryLastError();
              })
          }
          Text('✕')
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .padding({ left: 6, right: 2, top: 2, bottom: 2 })
            .onClick(() => {
              this.runtime.clearError();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('rgba(248,87,73,0.10)')
        .borderRadius(10)
        .margin({ left: 16, right: 16, top: 6 })
      }
      List({ scroller: this.scroller, space: this.isWideLayout() ? 16 : 14 }) {
        if (this.historyHasMore || this.loadingOlderHistory) {
          ListItem() {
            Row({ space: 8 }) {
              Text(this.loadingOlderHistory ? this.tr('加载中…') : this.tr('加载更早的消息'))
                .fontSize(this.fs(12))
                .fontColor(this.loadingOlderHistory ? this.pal().text3 : '#4D6BFE')
                .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                .backgroundColor(this.pal().inputBg)
                .borderRadius(14)
                .border({ width: 1, color: this.pal().border })
                .onClick(() => {
                  if (!this.loadingOlderHistory) {
                    this.runtime.loadOlderHistory();
                  }
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding({ top: 4, bottom: 2 })
          }
        }
        if (this.messages.length === 0) {
          ListItem() {
            Column({ space: 12 }) {
              if (this.sessionsLoadFailed) {
                Text(this.tr('会话列表加载失败'))
                  .fontSize(13)
                  .fontColor('#F85749')
                Button(this.tr('重试'))
                  .height(34)
                  .fontSize(13)
                  .padding({ left: 24, right: 24 })
                  .backgroundColor(Color.Transparent)
                  .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
                  .fontColor('#FFFFFF')
                  .borderRadius(17)
                  .enabled(!this.busy)
                  .onClick(() => {
                    this.runtime.retrySessionLoad();
                  })
                if (this.busy) {
                  Text(this.tr('正在重新加载…'))
                    .fontSize(11)
                    .fontColor(this.pal().text3)
                }
              } else if (this.busy) {
                Text(this.runtime.transportLabel === 'relay'
                  ? this.tr('中继较慢，正在加载会话…')
                  : this.tr('正在加载会话…'))
                  .fontSize(13)
                  .fontColor(this.pal().text3)
                  .padding(32)
              } else if (this.currentSessionId.length === 0) {
                // 还没选会话（打开被取消/出错回到空态）：别显示「发送第一条消息」的引导，那会让人以为在会话里
                Column({ space: 8 }) {
                  Text('💬')
                    .fontSize(22)
                  Text(this.tr('还没有选择会话'))
                    .fontSize(this.fs(13))
                    .fontColor(this.pal().text2)
                  Text(this.tr('点右上角菜单从会话列表里选一个'))
                    .fontSize(this.fs(11))
                    .fontColor(this.pal().text3)
                }
                .alignItems(HorizontalAlign.Center)
                .padding({ top: 40, bottom: 10 })
              } else {
                // 空会话别只留一句话：给几条能直接点的提示词，顺手把 slash 入口说清楚
                Column({ space: 8 }) {
                  Text('✨')
                    .fontSize(22)
                  Text(this.tr('发送第一条消息开始对话'))
                    .fontSize(this.fs(13))
                    .fontColor(this.pal().text2)
                  if (this.runtime.prompts.length > 0) {
                    ForEach(this.runtime.prompts.slice(0, 3), (item: string) => {
                      Text(item)
                        .fontSize(this.fs(11))
                        .fontColor(this.pal().text2)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                        .backgroundColor(this.pal().card)
                        .borderRadius(10)
                        .border({ width: 1, color: this.pal().border })
                        .constraintSize({ maxWidth: 260 })
                        .onClick(() => {
                          this.promptInput = item;
                          this.runtime.saveDraft(this.currentSessionId, item);
                        })
                    }, (item: string) => 'empty-prompt-' + item)
                  }
                  Text(this.tr('输入 / 查看主机命令，点星号打开提示词库'))
                    .fontSize(this.fs(10))
                    .fontColor(this.pal().text3)
                    .padding({ top: 2 })
                }
                .alignItems(HorizontalAlign.Center)
                .padding({ top: 30, bottom: 10 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
            .padding({ top: 40 })
          }
        }
        ForEach(this.chatRows(), (item: ChatItem, index: number) => {
          ListItem() {
            Column({ space: 6 }) {
              if (this.shouldShowDayDivider(index)) {
                Text(dayDividerLabel(item.timestamp, this.en()))
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                  .padding({ left: 10, right: 10, top: 3, bottom: 3 })
                  .backgroundColor(this.pal().chip)
                  .borderRadius(8)
                  .margin({ top: 8, bottom: 2 })
              }
              this.MessageRow(item)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)
          }
        }, (item: ChatItem) => `${item.id}#${item.rev}#${this.languageMode}#${this.textScaleValue}`
          // 聊天排版（字号/行距）进 key：不然改完预设，列表项被复用、字号看着没变
          + `#f${this.uiChatFontStep}l${this.uiChatLeadingStep}`
          + (item.kind === 'user' ? `#up${this.userMsgPage[item.id] === undefined ? 0 : this.userMsgPage[item.id]}` : '')
          + (this.isPendingInteraction(item) ? `#t${this.waitTick}` : ''))
      }
      .layoutWeight(1)
      .width('100%')
      .constraintSize({ maxWidth: this.chatMaxWidth() })
      // 宽屏下消息区居中，而不是贴着会话栏（2in1/三屏下特别明显）
      .alignSelf(ItemAlign.Center)
      // 多缓存几屏，滚动时少重建气泡（长会话明显）
      .cachedCount(6)
      // 底部留白要盖住「语境胶囊 + 输入坞」的高度，最后一条消息才不会被压在下面；
      // 键盘弹起时胶囊行收起，但仍要留够输入坞（约 46 + 16）的高度
      .padding({ left: 16, right: 16, top: 8, bottom: this.keyboardVisible ? 74 : 132 })
      // PC/横屏常驻滑块，鼠标可以直接拖；竖屏手机上仍然滚才出现
      .scrollBar(this.isLandscape ? BarState.On : BarState.Auto)
      .scrollBarWidth(this.isLandscape ? 6 : 3)
      .scrollBarColor(this.isDarkUi ? 'rgba(255,255,255,0.28)' : 'rgba(31,45,90,0.22)')
      .edgeEffect(EdgeEffect.Spring)
      // 只有「用户手动拖动」才停止跟随；程序化滚动不产生 touch，不会误判。
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Move && this.stickToBottom) {
          this.stickToBottom = false;
        }
      })
      .onReachEnd(() => {
        this.stickToBottom = true;
      })
      // 滚到顶就自动往更早翻一页（按钮仍然留着，翻不动时点它不会重复拉）
      .onReachStart(() => {
        if (this.historyHasMore && !this.loadingOlderHistory) {
          this.runtime.loadOlderHistory();
        }
      })
      // 记住当前停在哪个条目，切走再回来据此恢复位置
      .onScrollIndex((first: number) => {
        if (first < 0 || this.currentSessionId.length === 0) {
          return;
        }
        const rows: ChatItem[] = this.chatRows();
        if (first >= rows.length) {
          return;
        }
        const anchorId: string = rows[first].id;
        if (this.anchorSaveTimer >= 0) {
          clearTimeout(this.anchorSaveTimer);
        }
        this.anchorSaveTimer = setTimeout(() => {
          this.anchorSaveTimer = -1;
          this.scrollAnchors[this.currentSessionId] = anchorId;
        }, 400);
        // 轮次胶囊跟着滚动更新（第几轮）
        const messageIndex: number = first - this.chatItemOffset();
        if (messageIndex >= 0) {
          const position: number = this.runtime.currentTurnPosition(messageIndex);
          if (position > 0 && position !== this.turnPosition) {
            this.turnPosition = position;
          }
        }
      })
      // 右往左横滑唤出会话抽屉：手势只挂在消息区，输入坞的触摸不再被抢
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 10 })
          .onActionStart(() => {
            if (this.isLandscape || this.showSessions) {
              this.drawerDragFromChat = false;
              return;
            }
            this.drawerDragFromChat = true;
            this.drawerDragBase = 0;
          })
          .onActionUpdate((event: GestureEvent) => {
            if (!this.drawerDragFromChat || event.offsetX >= 0) {
              return;
            }
            const width: number = this.drawerWidthVp();
            const progress: number = Math.min(1, Math.max(0, this.drawerDragBase - event.offsetX / width));
            if (progress <= 0) {
              return;
            }
            if (!this.showSessions) {
              this.showSessions = true;
            }
            this.drawerOpen = progress;
          })
          .onActionEnd(() => {
            if (!this.drawerDragFromChat) {
              return;
            }
            this.drawerDragFromChat = false;
            if (this.drawerOpen > 0.32) {
              this.settleDrawer(true);
              this.runtime.loadWorkspaces();
            } else {
              this.settleDrawer(false);
            }
          })
      )
      }
      .width('100%')
      .height('100%')


      // 主会话的交互卡片：贴在输入坞上方（原来主会话没有卡片渲染分支）
      if (this.runtime.sessionViewCards().length > 0) {
        this.SessionViewCards()
      }

      // 半折悬停（桌面立着那种）：输入坞限制在下半屏，上半留给消息，中间那道间隔就是铰链
      if (this.foldState === 'half') {
        Column() {
          this.ComposerDock()
        }
        .width('100%')
        .constraintSize({ maxHeight: Math.max(180, this.windowHeightVp * 0.42) })
        .justifyContent(FlexAlign.End)
      } else {
        this.ComposerDock()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 底部输入坞：不再是整条玻璃，图片键、输入框、发送键各自一块玻璃，中间留缝。 */
  /** 写作辅助：提示词库 / 全屏编辑（点输入坞上的 ✦ 打开）。 */
  @Builder
  WritingMenuOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.45)')
        .onClick(() => {
          this.writingMenuOpen = false;
        })
      Column({ space: 10 }) {
        Row() {
          Column({ space: 3 }) {
            Text(this.tr('写作辅助'))
              .fontSize(this.fs(16))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
            Text(this.tr('提示词库可一键填入常用说法；长文用全屏编辑'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(this.fs(14))
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.writingMenuOpen = false;
            })
        }
        .width('100%')
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.tr('提示词库'))
              .fontSize(this.fs(14))
              .fontColor(this.pal().text)
            Text(this.tr('挑一条常用提示词填进输入框'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(1)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('›')
            .fontSize(this.fs(15))
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .backgroundColor(this.pal().inputBg)
        .borderRadius(14)
        .border({ width: 1, color: this.pal().border })
        .onClick(() => {
          this.writingMenuOpen = false;
          this.promptDraftInput = '';
          this.promptPanelOpen = true;
        })
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.tr('全屏编辑'))
              .fontSize(this.fs(14))
              .fontColor(this.pal().text)
            Text(this.tr('整屏写长文，换行不会丢'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(1)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('›')
            .fontSize(this.fs(15))
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .backgroundColor(this.pal().inputBg)
        .borderRadius(14)
        .border({ width: 1, color: this.pal().border })
        .onClick(() => {
          this.writingMenuOpen = false;
          this.composerExpanded = true;
        })
      }
      .width('100%')
      .constraintSize({ maxWidth: 460 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 240 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 180, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 发送方式：排队 / 插话。自定义面板替掉系统 ActionSheet（后者样式和信息层级都别扭）。 */
  @Builder
  SendModeOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.45)')
        .onClick(() => {
          this.sendModeOpen = false;
        })
      Column({ space: 10 }) {
        Row() {
          Column({ space: 3 }) {
            Text(this.tr('发送方式'))
              .fontSize(this.fs(16))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
            Text(this.runtime.generating
              ? this.tr('正在生成：插话会立刻打断当前这一轮')
              : this.tr('空闲时两种方式没有区别'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(this.fs(14))
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.sendModeOpen = false;
            })
        }
        .width('100%')
        this.SendModeRow(this.tr('排队发送'), this.tr('本轮结束后再发，不打断'),
          !this.runtime.steerMode, false)
        this.SendModeRow(this.tr('插话打断'), this.tr('立刻发出去，打断当前这一轮'),
          this.runtime.steerMode, true)
      }
      .width('100%')
      .constraintSize({ maxWidth: 460 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 240 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 180, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 发送方式的一行：左侧标题+说明，右侧选中标记。 */
  @Builder
  SendModeRow(title: string, hint: string, selected: boolean, steer: boolean) {
    Row({ space: 10 }) {
      Column({ space: 2 }) {
        Text(title)
          .fontSize(this.fs(14))
          .fontColor(this.pal().text)
        Text(hint)
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text(selected ? '✓' : '')
        .fontSize(this.fs(14))
        .fontColor(steer ? '#F5A623' : '#22D3EE')
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .backgroundColor(selected
      ? (steer ? 'rgba(245,166,35,0.14)' : 'rgba(34,211,238,0.12)')
      : this.pal().inputBg)
    .borderRadius(14)
    .border({ width: 1,
      color: selected ? (steer ? 'rgba(245,166,35,0.45)' : 'rgba(34,211,238,0.45)') : this.pal().border })
    .onClick(() => {
      this.runtime.setSteerMode(steer);
      this.sendModeOpen = false;
    })
  }

  /** 手机上生成中的「停止」小方块：贴在输入框内部右上角，不额外占一行宽度。 */
  @Builder
  StopChipOverlay() {
    if (this.compactDock() && this.generating) {
      Column() {
        Column()
          .width(11)
          .height(11)
          .borderRadius(2)
          .backgroundColor('#F85749')
      }
      .width(30)
      .height(30)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor('rgba(248,87,73,0.14)')
      .borderRadius(15)
      .border({ width: 1, color: 'rgba(248,87,73,0.40)' })
      .opacity(this.stopGuardActive() ? 0.45 : 1)
      .onClick(() => {
        if (this.stopGuardActive()) {
          this.stopGuardToast();
          return;
        }
        this.runtime.stopGeneration();
      })
    }
  }

  /**
   * 主会话里的交互卡片（show_view）。原来只有 Bot 面板的会话页会渲染，
   * 主会话完全没有卡片分支，所以 Bot 在主会话发的卡片手机上不显示。
   */
  @Builder
  SessionViewCards() {
    Column({ space: 6 }) {
      ForEach(this.runtime.sessionViewCards(), (row: BotViewRow) => {
        Column({ space: 6 }) {
          Text(row.title.length > 0 ? row.title : this.tr('卡片'))
            .fontSize(this.fs(12))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
            .width('100%')
          if (row.text.length > 0) {
            Text(row.text)
              .fontSize(this.fs(11))
              .fontColor(this.pal().text2)
              .maxLines(4)
              .width('100%')
          }
          if (row.actions.length > 0 && row.actions[0].multi && row.actions[0].kind === 'options') {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(row.actions, (action: BotViewAction) => {
                Text(action.label)
                  .fontSize(this.fs(11))
                  .fontColor(this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)
                    ? '#FFFFFF' : this.pal().text2)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .margin({ right: 6, bottom: 4 })
                  .backgroundColor(this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)
                    ? '#4D6BFE' : 'rgba(34,211,238,0.12)')
                  .borderRadius(8)
                  .onClick(() => {
                    this.toggleBotViewPick(row.id + '|' + action.id + '|' + action.label);
                  })
              }, (action: BotViewAction) => 'sm:' + row.id + ':' + action.id + ':' + action.label)
            }
            .width('100%')
            Button(this.tr('提交'))
              .width('100%')
              .height(30)
              .fontSize(this.fs(12))
              .fontColor('#FFFFFF')
              .backgroundColor('#4D6BFE')
              .borderRadius(8)
              .enabled(this.botViewPicked.length > 0)
              .onClick(() => {
                const picked: string[] = [];
                let nodeId: string = '';
                for (const action of row.actions) {
                  if (this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)) {
                    picked.push(action.label);
                    if (nodeId.length === 0) {
                      nodeId = action.id;
                    }
                  }
                }
                if (picked.length === 0 || nodeId.length === 0) {
                  return;
                }
                const values: Record<string, Object> = {};
                values['selected'] = picked as Object;
                this.runtime.replyBotView(row.sessionId, row.id, nodeId, values).catch(() => undefined);
                this.botViewPicked = [];
              })
          } else {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(row.actions, (action: BotViewAction) => {
                Text(action.label)
                  .fontSize(this.fs(11))
                  .fontColor(action.kind === 'cancel' ? this.pal().text2 : '#22D3EE')
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .margin({ right: 6, bottom: 4 })
                  .backgroundColor('rgba(34,211,238,0.12)')
                  .borderRadius(8)
                  .onClick(() => {
                    const values: Record<string, Object> = {};
                    if (action.kind === 'options') {
                      values['selected'] = [action.label as Object];
                    } else if (action.kind === 'confirm') {
                      values['confirmed'] = true;
                    } else if (action.kind === 'cancel') {
                      values['confirmed'] = false;
                    }
                    this.runtime.replyBotView(row.sessionId, row.id, action.id, values).catch(() => undefined);
                  })
              }, (action: BotViewAction) => 's:' + row.id + ':' + action.id + ':' + action.label)
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(10)
        .backgroundColor(this.pal().card)
        .borderRadius(10)
        .border({ width: 1, color: 'rgba(34,211,238,0.35)' })
      }, (row: BotViewRow) => 'sv:' + row.id)
    }
    .width('100%')
    .padding({ left: 12, right: 12, bottom: 6 })
  }

  /** 排队条：本轮还在跑时排进去的消息，逐条可插队或移出。 */
  @Builder
  QueueDock() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text('⏳')
          .fontSize(this.fs(11))
        Text(this.tr('排队中') + ' ' + this.queuedRows.length)
          .fontSize(this.fs(11))
          .fontColor(this.pal().accent)
          .layoutWeight(1)
      }
      .width('100%')
      ForEach(this.queuedRows, (item: ChatItem) => {
        Row({ space: 8 }) {
          Text(item.text.trim().length > 0 ? item.text.trim() : this.tr('等待执行'))
            .fontSize(this.fs(12))
            .fontColor(this.pal().text2)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (item.queueItemId.length > 0) {
            Text(this.tr('插队'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().accent)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .backgroundColor(this.pal().accentSoft)
              .borderRadius(8)
              .accessibilityText(this.tr('插队'))
              .onClick(() => { this.runtime.steerQueued(item); })
            Text(this.tr('移出'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .accessibilityText(this.tr('移出队列'))
              .onClick(() => { this.runtime.removeQueued(item); })
          }
        }
        .width('100%')
      }, (item: ChatItem) => item.sessionId + ':' + item.id + ':' + item.queueItemId + ':' + item.text)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor(this.pal().card)
    .borderRadius(14)
    .border({ width: 1, color: this.pal().border })
    .margin({ bottom: 6 })
  }

  @Builder
  FailedPromptDock() {
    Scroll() {
      Column({ space: 6 }) {
        ForEach(this.failedRows, (row: FailedPromptRow) => {
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text((row.imageCount > 0 ? this.tr('图片') + ' × ' + row.imageCount + '  ' : '')
                + (this.uiSecretMask ? maskSecrets(row.text) : row.text))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.uiSecretMask ? maskSecrets(row.error) : row.error)
                .fontSize(this.fs(11))
                .fontColor(this.pal().danger)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Text(this.tr('重试'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().accent)
              .padding(8)
              .onClick(() => { this.runtime.retryFailedPrompt(row.key); })
            Text(this.tr('丢弃'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text3)
              .padding(8)
              .onClick(() => { this.runtime.discardFailedPrompt(row.key); })
          }
          .width('100%')
        }, (row: FailedPromptRow) => row.key)
      }
      .width('100%')
    }
    .constraintSize({ maxHeight: 128 })
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor(this.pal().card)
    .borderRadius(14)
    .border({ width: 1, color: this.pal().border })
    .margin({ bottom: 6 })
  }

  @Builder
  ComposerDock() {
    Column() {
      this.ReplyOptionsDock()
      if (this.failedRows.length > 0) {
        this.FailedPromptDock()
      }
      // 排队中的消息列在输入框正上方，与 Android 的 QueueDock 同位置。
      if (this.queuedRows.length > 0) {
        this.QueueDock()
      }
      // 轮次导航 / 回到最新：放进输入坞自己的 Column，布局上不会与输入框重叠
        // 轮次导航：↑ 上一轮 / ↓ 下一轮 + 当前位置与上一轮用量（对齐 dsh-Go 的轮次导航）
        // 键盘弹起时整块隐藏：它会被输入坞压住，只露出一条白边和小箭头（真机上很难看）
        if (this.runtime.userTurnIndexes().length > 1 && !this.keyboardVisible) {
          Row({ space: 6 }) {
            Text('↑')
              .fontSize(13)
              .fontColor(this.pal().text2)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .onClick(() => {
                this.jumpTurn(-1);
              })
            Text(this.turnPillText())
              .fontSize(11)
              .fontColor(this.pal().text3)
              .maxLines(1)
              .onClick(() => {
                this.stickToBottom = false;
              })
            Text('↓')
              .fontSize(13)
              .fontColor(this.pal().text2)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .onClick(() => {
                this.jumpTurn(1);
              })
          }
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .backgroundColor(this.pal().card)
          .borderRadius(14)
          .border({ width: 1, color: this.pal().border })
          .margin({ bottom: 4 })
        }
        if (!this.stickToBottom && !this.keyboardVisible) {
          Row() {
            Text('↓ ' + this.tr('回到最新'))
              .fontSize(12)
              .fontColor(this.pal().text2)
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor(this.pal().card)
              .borderRadius(14)
              .border({ width: 1, color: this.pal().border })
              .shadow({ radius: 10, color: 'rgba(0,0,0,0.12)', offsetX: 0, offsetY: 2 })
              .onClick(() => {
                this.stickToBottom = true;
                this.scrollChatToBottom();
              })
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .margin({ bottom: 6 })
        }

      Column({ space: 8 }) {
        // 键盘弹起时收起语境胶囊：它正好压在输入法候选条上方，会挡住半个候选框
        if (!this.keyboardVisible && this.contextPills().length > 0) {
          Row({ space: 8 }) {
            ForEach(this.contextPills(), (pill: string) => {
              // 语境提示做成纯文字：带底色的胶囊连排会看成一条横带，压在输入框上方很割裂
              Text(pill)
                .fontSize(this.fs(10))
                .fontColor(this.pal().text3)
                .maxLines(1)
                .opacity(0.9)
            }, (pill: string) => pill)
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 2, bottom: 4 })
          .justifyContent(FlexAlign.Start)
        }
      Column() {
        if (this.promptInput.startsWith('/') && this.slashCommands.length > 0) {
          Scroll() {
            Row({ space: 8 }) {
              ForEach(this.slashCommands, (command: SlashCommand) => {
                Row({ space: 6 }) {
                  Text(command.name)
                    .fontSize(this.fs(12))
                    .fontColor('#22D3EE')
                  if (command.description.length > 0) {
                    Text(command.description)
                      .fontSize(this.fs(11))
                      .fontColor(this.pal().text3)
                      .maxLines(1)
                  }
                }
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .backgroundColor(this.pal().inputBg)
                .borderRadius(9)
                .border({ width: 1, color: this.pal().border })
                .onClick(() => {
                  this.promptInput = command.name + ' ';
                })
              }, (command: SlashCommand) => command.name)
            }
            .padding({ left: 16, right: 16 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
          .padding({ top: 4, bottom: 2 })
        }
        if (this.pendingFiles.length > 0) {
          Row({ space: 8 }) {
            ForEach(this.pendingFiles, (file: PromptFilePart, index: number) => {
              Row({ space: 6 }) {
                Image($r('app.media.ic_attach_file'))
                  .width(this.fs(12))
                  .height(this.fs(12))
                  .fillColor(this.pal().text3)
                  .objectFit(ImageFit.Contain)
                Text(file.bytes > 0 ? file.name + ' · ' + sizeLabel(file.bytes) : file.name)
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text2)
                  .maxLines(1)
                  .constraintSize({ maxWidth: 170 })
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('✕')
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text3)
                  .onClick(() => {
                    this.removePendingFile(index);
                  })
              }
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .backgroundColor(this.pal().inputBg)
              .borderRadius(10)
            }, (file: PromptFilePart, index: number) => `${file.receiptId}#${index}`)
            if (this.pendingFiles.length > 1) {
              Text(this.tr('合计') + ' ' + sizeLabel(this.pendingFilesTotalBytes()))
                .fontSize(this.fs(10))
                .fontColor(this.pal().text3)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 2, bottom: 2 })
        }
        if (this.pendingImages.length > 0) {
          Scroll() {
            Row({ space: 8 }) {
              ForEach(this.pendingImages, (picked: PickedImage, index: number) => {
                Stack({ alignContent: Alignment.TopEnd }) {
                  if (picked.preview !== undefined) {
                    Image(picked.preview)
                      .width(56)
                      .height(56)
                      .borderRadius(10)
                      .objectFit(ImageFit.Cover)
                  } else {
                    Column()
                      .width(56)
                      .height(56)
                      .borderRadius(10)
                      .backgroundColor(this.pal().chip)
                  }
                  Text(Math.max(1, Math.round(picked.bytes / 1024)) + 'K')
                    .fontSize(this.fs(9))
                    .fontColor('#FFFFFF')
                    .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                    .backgroundColor('rgba(0,0,0,0.45)')
                    .borderRadius(6)
                    .margin({ top: 58, right: 2 })
                  Text('✕')
                    .fontSize(this.fs(11))
                    .fontColor('#FFFFFF')
                    .width(18)
                    .height(18)
                    .textAlign(TextAlign.Center)
                    .backgroundColor('rgba(0,0,0,0.55)')
                    .borderRadius(9)
                    .onClick(() => {
                      this.removePendingImage(index);
                    })
                }
              }, (picked: PickedImage, index: number) => index + ':' + picked.bytes)
            }
            .padding({ left: 16, right: 16 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
          .padding({ top: 2, bottom: 2 })
        }
        // 宽屏（PC）：所有控件收进同一块圆角矩形底板里，按钮不再"散落"在输入框外；
        // 窄屏保持原来的分发式玻璃（各自一块、中间留缝）。
        Row({ space: this.compactDock() ? 6 : 8 }) {
          // 图片：选相册里的图，压完挂在输入框上方，随下一次发送一起交给主机
          Row() {
            if (this.pickingImages) {
              LoadingProgress()
                .width(18)
                .height(18)
                .color('#22D3EE')
            } else {
              Image($r('app.media.ic_image'))
                .width(this.fs(18))
                .height(this.fs(18))
                .fillColor(this.pal().text2)
                .objectFit(ImageFit.Contain)
            }
          }
          .width(this.compactDock() ? 40 : 46)
          .height(this.compactDock() ? 40 : 46)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .borderRadius(12)
          // 对齐资讯类 App 的底栏光感：厚材质 + 低白度过衬，让下层内容模糊透上来
          .backgroundBlurStyle(BlurStyle.NONE, {
            colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
            adaptiveColor: AdaptiveColor.DEFAULT,
            blurOptions: { grayscale: [0, 12] }
          })
          .border({ width: 0,
            color: this.isDarkUi ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.95)' })
          .backgroundColor('rgba(0,0,0,0)')
          .shadow({ radius: 0,
            color: this.isDarkUi ? 'rgba(0,0,0,0.50)' : 'rgba(31,45,90,0.22)',
            offsetX: 0, offsetY: 6 })
          .clip(true)
          .onTouch((event: TouchEvent) => {
            this.trackDockLight(event);
          })
          .onClick(() => {
            this.chooseImageSource();
          })
          // 文件键：和图片键同规格，左边再挂一枚
          Row() {
            Image($r('app.media.ic_attach_file'))
              .width(this.fs(18))
              .height(this.fs(18))
              .fillColor(this.pal().text2)
              .objectFit(ImageFit.Contain)
          }
          .width(this.compactDock() ? 40 : 46)
          .height(this.compactDock() ? 40 : 46)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .borderRadius(12)
          .backgroundColor('rgba(0,0,0,0)')
          .backgroundBlurStyle(BlurStyle.NONE, {
            colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
            adaptiveColor: AdaptiveColor.DEFAULT,
            blurOptions: { grayscale: [0, 12] }
          })
          .border({ width: 0,
            color: this.isDarkUi ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.95)' })
          .shadow({ radius: 0,
            color: this.isDarkUi ? 'rgba(0,0,0,0.50)' : 'rgba(31,45,90,0.22)',
            offsetX: 0, offsetY: 6 })
          .clip(true)
          .onTouch((event: TouchEvent) => {
            this.trackDockLight(event);
          })
          .onClick(() => {
            this.attachFile();
          })
          // 提示词库入口：和图片键同规格的小圆玻璃
          Row() {
            Image($r('app.media.ic_prompt'))
              .width(this.fs(18))
              .height(this.fs(18))
              .fillColor(this.pal().text2)
              .objectFit(ImageFit.Contain)
          }
          .width(this.compactDock() ? 40 : 46)
          .height(this.compactDock() ? 40 : 46)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .borderRadius(12)
          .backgroundColor('rgba(0,0,0,0)')
          .backgroundBlurStyle(BlurStyle.NONE, {
            colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
            adaptiveColor: AdaptiveColor.DEFAULT,
            blurOptions: { grayscale: [0, 12] }
          })
          .border({ width: 0,
            color: this.isDarkUi ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.95)' })
          .shadow({ radius: 0,
            color: this.isDarkUi ? 'rgba(0,0,0,0.50)' : 'rgba(31,45,90,0.22)',
            offsetX: 0, offsetY: 6 })
          .clip(true)
          .onTouch((event: TouchEvent) => {
            this.trackDockLight(event);
          })
          .onClick(() => {
            // 一键出「写作辅助」面板：提示词库 / 全屏编辑（长按在鼠标与触控下都不稳，已弃用）
            this.writingMenuOpen = true;
          })
          // 展开：只在有空间时给（手机上会挤占输入框宽度，长文交给全屏编辑入口）
          if (!this.compactDock()) {
          Row() {
            Image($r('app.media.ic_expand'))
              .width(this.fs(18))
              .height(this.fs(18))
              .fillColor(this.pal().text2)
              .objectFit(ImageFit.Contain)
          }
          .width(this.compactDock() ? 40 : 46)
          .height(this.compactDock() ? 40 : 46)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .borderRadius(12)
          .backgroundColor('rgba(0,0,0,0)')
          .backgroundBlurStyle(BlurStyle.NONE, {
            colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
            adaptiveColor: AdaptiveColor.DEFAULT,
            blurOptions: { grayscale: [0, 12] }
          })
          .border({ width: 0,
            color: this.isDarkUi ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.95)' })
          .shadow({ radius: 0,
            color: this.isDarkUi ? 'rgba(0,0,0,0.50)' : 'rgba(31,45,90,0.22)',
            offsetX: 0, offsetY: 6 })
          .clip(true)
          .onTouch((event: TouchEvent) => {
            this.trackDockLight(event);
          })
          .onClick(() => {
            this.composerExpanded = true;
          })
          }
          // 输入框自己就是一块玻璃；换行靠回车，高度随内容长到 5 行再内部滚动
          Stack() {
          TextArea({ text: this.promptInput,
            placeholder: this.generating
              ? (this.compactDock() ? this.tr('正在生成…') : this.tr('正在生成，可插话…'))
              : (this.runtime.steerMode
                ? (this.compactDock() ? this.tr('插话发送…') : this.tr('插话发送（长按发送键切换）'))
                : (this.isWideLayout() ? this.tr('发送消息…（Enter 发送 · Shift+Enter 换行）')
                  : this.tr('发送消息…'))) })
            .width('100%')
            .constraintSize({ minHeight: this.compactDock() ? 44 : 46,
              maxHeight: this.isLandscape ? 160 : (this.isWideLayout() ? 240 : 132) })
            // PC 键盘约定：Enter 换行，Ctrl+Enter（或 ⌘+Enter）发送，Shift+Enter 也按换行。
            // 这里只拦「修饰键+Enter」，其余一律交给 TextArea 默认行为，换行不会被吃掉。
            .onKeyEvent((event: KeyEvent) => {
              if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_ENTER) {
                return;
              }
              // ArkUI 的 KeyEvent 没有 ctrlKey 字段，修饰键要走 getModifierKeyState；
              // 它在 2in1 上偶尔会抛，抛进事件分发会把整页打掉，所以全包在 try 里并留痕。
              try {
                if (this.enterSends()) {
                  // PC：Shift+Enter 换行（交给 TextArea 默认行为），其余直接发
                  if (this.modifierPressed(event, 'Shift')) {
                    return;
                  }
                  this.sendTap();
                } else if (this.ctrlEnterPressed(event)) {
                  this.sendTap();
                }
              } catch (error) {
                LinkLog.write('key', '回车发送异常：' + errorMessage(error));
              }
            })
            // PC 上回车直接发：TextArea 的 onKeyEvent 收不到输入法转发的回车，
            // 得靠 enterKeyType=Send + onSubmit 这条路（手机仍然是回车换行）。
            .enterKeyType(this.enterSends() ? EnterKeyType.Send : EnterKeyType.NEW_LINE)
            .onSubmit(() => {
              if (this.enterSends()) {
                this.sendTap();
              }
            })
            // 聚焦时整块底提亮（等同于两侧按键被点亮），背景层一定可见
            .backgroundColor('rgba(0,0,0,0)')
            .backgroundBlurStyle(BlurStyle.NONE, {
              colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
              adaptiveColor: AdaptiveColor.DEFAULT,
              blurOptions: { grayscale: [0, 12] }
            })
            .fontColor(this.pal().text)
            .fontSize(this.fs(15))
            .lineHeight(this.fs(22))
            .placeholderColor(this.pal().text3)
            .caretColor('#22D3EE')
            .borderRadius(12)
            .border({ width: 0,
              color: this.isDarkUi ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.95)' })
            .padding({ left: 18, right: 18, top: 12, bottom: 12 })
            .onFocus(() => {
              this.inputFocused = true;
            })
            .onBlur(() => {
              this.inputFocused = false;
            })
            .clip(true)
            // 生成中保持可输入：否则「插话」无从谈起。
            .enabled(true)
            // 光斑放最后画：否则会被 TextArea 自己的玻璃底盖住（这次是真看不见的原因）
            .onFocus(() => {
              if (this.stickToBottom) {
                setTimeout(() => {
                  this.scrollChatToBottom();
                }, 80);
              }
            })
            .onChange((value: string) => {
              this.promptInput = value;
              if (value === '/' && this.slashCommands.length === 0) {
                this.runtime.loadSlashCommands();
              }
              // 草稿落盘做个 400ms 防抖，别每敲一个字就写一次 preferences
              if (this.draftSaveTimer >= 0) {
                clearTimeout(this.draftSaveTimer);
              }
              this.draftSaveTimer = setTimeout(() => {
                this.draftSaveTimer = -1;
                this.runtime.saveDraft(this.currentSessionId, this.promptInput);
              }, 400);
            })
            // 粘贴：剪贴板里是图片就直接挂到待发送区（文本仍按默认插入）
            .onPaste(() => {
              this.pasteImageFromClipboard();
            })
            // 内边距不对称：左边留多点好读，右边贴着发送键留少点
            .padding({ left: this.compactDock() ? 14 : 12, right: this.compactDock() ? 8 : 12,
              top: 10, bottom: 10 })
            // 跟手光斑：坐标就是这块自己的局部坐标
            .onTouch((event: TouchEvent) => {
              this.trackDockLight(event);
            })
            .onMouse((event: MouseEvent) => {
              this.trackDockMouse(event);
            })
          }
          .layoutWeight(1)
          .constraintSize({ minHeight: this.compactDock() ? 44 : 46,
            maxHeight: this.isLandscape ? 160 : (this.isWideLayout() ? 240 : 132) })
          if (this.generating && !this.compactDock()) {
            Text('■')
              .fontSize(this.fs(16))
              .fontColor(this.stopGuardActive() ? this.pal().text3 : '#F85749')
              .width(46)
              .height(46)
              .textAlign(TextAlign.Center)
              .backgroundColor('rgba(0,0,0,0)')
              .borderRadius(12)
              .border({ width: 0,
                color: this.stopGuardActive() ? this.pal().border : 'rgba(248,87,73,0.35)' })
              .backgroundBlurStyle(BlurStyle.NONE, {
                colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
                adaptiveColor: AdaptiveColor.DEFAULT,
                blurOptions: { grayscale: [0, 12] }
              })
              .shadow({ radius: 0,
                color: this.isDarkUi ? 'rgba(0,0,0,0.50)' : 'rgba(31,45,90,0.22)',
                offsetX: 0, offsetY: 5 })
              .clip(true)
              .onTouch((event: TouchEvent) => {
                this.trackDockLight(event);
              })
              .onClick(() => {
                if (this.stopGuardActive()) {
                  this.stopGuardToast();
                  return;
                }
                this.runtime.stopGeneration();
              })
          }
          if (this.generating && this.compactDock() && this.promptInput.trim().length === 0
            && this.pendingImages.length === 0) {
            // 手机上生成中且没输入：最右边这颗键直接用成「停止」，垂直居中一颗键，不再另占位
            Column() {
              Column()
                .width(13)
                .height(13)
                .borderRadius(3)
                .backgroundColor('#FFFFFF')
            }
            .width(42)
            .height(42)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .backgroundColor(this.stopGuardActive() ? this.pal().chip : '#F85749')
            .borderRadius(21)
            .opacity(this.stopGuardActive() ? 0.5 : 1)
            .shadow({ radius: 0, color: 'rgba(248,87,73,0.40)', offsetX: 0, offsetY: 5 })
            .onClick(() => {
              if (this.stopGuardActive()) {
                this.stopGuardToast();
                return;
              }
              this.runtime.stopGeneration();
            })
          } else {
          Text('↑')
            .fontSize(this.fs(20))
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
            .width(this.compactDock() ? 42 : 46)
            .height(this.compactDock() ? 42 : 46)
            .textAlign(TextAlign.Center)
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .borderRadius(23)
            .shadow({ radius: 0, color: 'rgba(77,107,254,0.45)', offsetX: 0, offsetY: 5 })
            .clip(true)
            .opacity(this.reconnecting ? 0.45 : 1)
            // 不给键盘焦点：焦点落到发送键上时，Enter/Space 会变成「发送」，
            // PC 用户按 Enter 想换行却把消息发出去了。鼠标点它照样能发。
            .focusable(false)
            .onTouch((event: TouchEvent) => {
              this.trackDockLight(event);
            })
            .onClick(() => {
              this.sendTap();
            })
            .onKeyEvent((event: KeyEvent) => {
              if (event.type === KeyType.Down
                && (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_SPACE)) {
                this.sendTap();
              }
            })
            .gesture(LongPressGesture().onAction(() => {
              this.sendModeOpen = true;
            }))
          }
        }
        .width('100%')
        .padding({ left: 6, right: 6, top: 5, bottom: 5 })
        .backgroundColor(this.chatBubbleSurface())
        .borderRadius(22)
        .border({ width: 1, color: this.pal().border })
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const height: number = Number(newValue.height);
          if (height > 0 && Math.abs(height - this.dockHeight) > 0.5) {
            this.dockHeight = height;
          }
        })
      }
      // 这一层不再画玻璃：底板交给按钮行的每一块自己画，中间才断得开
      .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: this.chatMaxWidth() })
      .padding({ left: 12, right: 12, top: 8, bottom: 10 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  /** Shared sessions list (header + rows); wrapped by the overlay or the landscape pane. */
  /** 会话列表顶部「会话 | Bot」分段：默认会话段，不改原有默认行为。 */
  @Builder
  SessionsSegmentBar() {
    Row({ space: 8 }) {
      SessionsSegmentTab({
        palette: this.pal(),
        label: this.tr('会话'),
        selected: this.sessionsSegment === 'sessions',
        action: () => {
          this.sessionsSegment = 'sessions';
        }
      })
      SessionsSegmentTab({
        palette: this.pal(),
        label: 'Bot',
        selected: this.sessionsSegment === 'bot',
        action: () => {
          this.sessionsSegment = 'bot';
          this.ensureSegmentBots();
        }
      })
      Blank()
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 4 })
  }

  /** 会话列表里的 Bot 段：直接复用 botTeam 数据，不另开请求。 */
  @Builder
  BotSegmentPanel() {
    Column() {
      if (this.runtime.connectedDeviceId.length === 0) {
        EmptyState({
          icon: $r('app.media.ic_host'),
          title: this.tr('连接主机后可查看 Bot'),
          fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info
        })
      } else if (this.segmentBotError.indexOf('未安装') >= 0) {
        EmptyState({
          icon: $r('app.media.ic_prompt'),
          title: this.tr('此主机未安装 DS-Bot'),
          fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info
        })
      } else if (this.botBotsUi.length === 0 && this.botRoomsUi.length === 0) {
        EmptyState({
          icon: $r('app.media.ic_prompt'),
          title: this.tr('还没有 Bot'),
          hint: this.tr('在主机上创建一个 Bot 或群，这里就会出现'),
          actionLabel: this.tr('刷新'),
          fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info,
          onAction: () => {
            this.ensureSegmentBots();
          }
        })
      } else {
        List({ space: 8 }) {
          ForEach(this.botBotsUi, (bot: BotCardRow) => {
            ListItem() {
              KitButton({
                label: bot.title.length > 0 ? bot.title : bot.id,
                icon: $r('app.media.ic_prompt'),
                // 只把「前面的符号」染成品牌蓝，标题保持常规颜色（别一起变蓝）
                fg: this.pal().text,
                iconFg: this.botIsMain(bot.id) ? '#4D6BFE' : '',
                bg: this.pal().card, stroke: this.pal().border,
                dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft,
                onTap: () => {
                  this.openBotFromSessions('bot', bot.id, bot.title, bot.sessionId);
                }
              })
            }
          }, (bot: BotCardRow) => 'segB:' + bot.id)
          ForEach(this.botRoomsUi, (room: BotCardRow) => {
            ListItem() {
              KitButton({
                label: room.title.length > 0 ? room.title : room.id,
                icon: $r('app.media.ic_menu'),
                fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border,
                dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft,
                onTap: () => {
                  this.openBotFromSessions('room', room.id, room.title, room.sessionId);
                }
              })
            }
          }, (room: BotCardRow) => 'segR:' + room.id)
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 8 })
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .layoutWeight(1)
  }

  /** 会话列表 Bot 段：拉一次 team + catalog（只为判定「未安装」）。 */
  private ensureSegmentBots(): void {
    this.segmentBotError = '';
    if (this.runtime.connectedDeviceId.length === 0) {
      return;
    }
    this.runtime.refreshBotTeam().catch((error: Error) => {
      this.segmentBotError = errorMessage(error);
    });
    this.runtime.fetchBotCatalog().catch((error: Error) => {
      const message: string = errorMessage(error);
      if (message.indexOf('BOT_NOT_INSTALLED') >= 0) {
        this.segmentBotError = this.tr('此主机未安装 DS-Bot');
      } else if (message.indexOf('BOT_UNSUPPORTED') >= 0) {
        this.segmentBotError = this.tr('此主机未开放 DS-Bot');
      }
    });
  }

  /** 从会话列表的 Bot 段直接进某个 Bot 会话。 */
  private openBotFromSessions(kind: string, id: string, name: string, sessionId: string): void {
    // 分段保持「Bot」：返回时要落回 Bot 段
    this.closeDrawer();
    this.botsOrigin = 'sessions';
    // 从会话列表直进 Bot 会话没走 openBotsOverlay，来源要在这里锁，
    // 否则关面板会按上一次的来源（可能是 settings）落回去。
    this.botReturnOrigin = 'sessions';
    this.botsOpen = true;
    this.botsLoading = true;
    this.botsError = '';
    this.runtime.openBotTarget(kind, id, name, sessionId).then(() => {
      this.botsLoading = false;
    }).catch((error: Error) => {
      this.botsLoading = false;
      this.botsError = errorMessage(error);
    });
  }

  @Builder
  SessionsPanelBody() {
    Column() {
      Row() {
        Text('会话')
          .fontSize(this.fs(18))
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pal().text)
        if (this.runtime.favoriteSessions.length > 0) {
          Text('★ ' + this.runtime.favoriteSessions.length)
            .fontSize(this.fs(11))
            .fontColor('#F5A623')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor(this.favoriteOnly ? 'rgba(245,166,35,0.28)' : 'rgba(245,166,35,0.12)')
            .borderRadius(7)
            .margin({ left: 6 })
            .onClick(() => {
              this.favoriteOnly = !this.favoriteOnly;
            })
        }
        if (this.archivedIds.length > 0) {
          Text(this.showArchived
            ? this.tr('收起归档')
            : this.tr('已归档 ') + this.archivedIds.length)
            .fontSize(this.fs(11))
            .fontColor(this.showArchived ? '#22D3EE' : this.pal().text3)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .backgroundColor(this.showArchived ? 'rgba(34,211,238,0.16)' : this.pal().inputBg)
            .borderRadius(7)
            .margin({ left: 6 })
            .onClick(() => {
              this.showArchived = !this.showArchived;
            })
        }
        Text(`${this.visibleSessions().length}`)
          .fontSize(this.fs(12))
          .fontColor(this.pal().text3)
          .margin({ left: 6 })
        Blank()
        Text('＋ 新建')
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .backgroundColor('rgba(34,211,238,0.10)')
          .borderRadius(15)
          .border({ width: 1, color: 'rgba(34,211,238,0.30)' })
          .onClick(() => {
            this.openNewSessionSheet();
          })
      }
      .width('100%')
      .padding({ left: 18, right: 18, top: 16, bottom: 12 })
      Row({ space: 8 }) {
        TextInput({ text: this.sessionSearchInput, placeholder: this.tr('搜索会话名称…') })
          .layoutWeight(1)
          .height(36)
          .fontSize(this.fs(13))
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 12, right: 12 })
          .onChange((value: string) => {
            this.sessionSearchInput = value;
            this.sessionSearchActive = value.trim().length > 0;
            // 每敲一个字就走一次中继 RPC 太贵（一次 400~600ms），加 250ms 防抖
            if (this.searchDebounceTimer >= 0) {
              clearTimeout(this.searchDebounceTimer);
            }
            this.searchDebounceTimer = setTimeout(() => {
              this.searchDebounceTimer = -1;
              this.runtime.searchSessions(this.sessionSearchInput);
            }, 250);
          })
        if (!this.sessionSearchActive && this.runtime.recentSessions.length > 0) {
          Text(this.tr('最近') + (this.recentOpen ? ' ▾' : ' ▸'))
            .fontSize(this.fs(12))
            .fontColor(this.recentOpen ? '#22D3EE' : this.pal().text3)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.recentOpen ? 'rgba(34,211,238,0.12)' : this.pal().inputBg)
            .borderRadius(9)
            .border({ width: 1, color: this.recentOpen ? 'rgba(34,211,238,0.40)' : this.pal().border })
            .onClick(() => {
              this.recentOpen = !this.recentOpen;
            })
        }
        if (this.sessionSearchActive) {
          Text('清除')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.pal().inputBg)
            .borderRadius(9)
            .border({ width: 1, color: this.pal().border })
            .onClick(() => {
              this.sessionSearchInput = '';
              this.sessionSearchActive = false;
              this.sessionSearchResults = [];
              this.runtime.searchSessions('');
            })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4, bottom: 8 })
      if (this.editingWorkspaceId.length > 0) {
        Row({ space: 8 }) {
          TextInput({ text: this.workspaceTitleInput, placeholder: this.tr('工作区名称') })
            .layoutWeight(1)
            .height(34)
            .fontSize(this.fs(12))
            .backgroundColor(this.pal().inputBg)
            .fontColor(this.pal().text)
            .borderRadius(9)
            .border({ width: 1, color: this.pal().border })
            .onChange((value: string) => {
              this.workspaceTitleInput = value;
            })
          Text('✓')
            .fontSize(this.fs(14))
            .fontColor('#34D399')
            .padding({ left: 8, right: 8 })
            .onClick(() => {
              this.runtime.renameWorkspace(this.editingWorkspaceId, this.workspaceTitleInput);
              this.editingWorkspaceId = '';
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 2, bottom: 6 })
      }
      if (this.workspaces.length > 0) {
        Scroll() {
          Row({ space: 8 }) {
            Text('跟随当前会话')
              .fontSize(this.fs(11))
              .fontColor(this.selectedWorkspaceId.length === 0 ? '#22D3EE' : this.pal().text3)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(this.selectedWorkspaceId.length === 0
                ? 'rgba(34,211,238,0.12)' : this.pal().inputBg)
              .borderRadius(9)
              .border({ width: 1, color: this.selectedWorkspaceId.length === 0
                ? 'rgba(34,211,238,0.45)' : this.pal().border })
              .onClick(() => {
                this.runtime.setSelectedWorkspace('');
              })
            Text('＋ ' + this.tr('新建'))
              .fontSize(this.fs(11))
              .fontColor('#22D3EE')
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor('rgba(34,211,238,0.10)')
              .borderRadius(9)
              .border({ width: 1, color: 'rgba(34,211,238,0.40)' })
              .onClick(() => {
                this.workspacePathInput = this.runtime.browsePath.length > 0
                  ? this.runtime.browsePath : '';
                this.workspaceNameDraft = '';
                this.workspaceCreateOpen = true;
              })
            ForEach(this.workspaces, (workspace: HarnessWorkspace) => {
              Text(workspace.title.length > 0 ? workspace.title : workspace.path)
                .fontSize(this.fs(11))
                .maxLines(1)
                .constraintSize({ maxWidth: 140 })
                .fontColor(this.selectedWorkspaceId === workspace.workspaceId
                  ? '#22D3EE' : this.pal().text3)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .backgroundColor(this.selectedWorkspaceId === workspace.workspaceId
                  ? 'rgba(34,211,238,0.12)' : this.pal().inputBg)
                .borderRadius(9)
                .border({ width: 1, color: this.selectedWorkspaceId === workspace.workspaceId
                  ? 'rgba(34,211,238,0.45)' : this.pal().border })
                .onClick(() => {
                  this.runtime.setSelectedWorkspace(workspace.workspaceId);
                })
                .gesture(LongPressGesture().onAction(() => {
                  ActionSheet.show({
                    title: workspace.title.length > 0 ? workspace.title : workspace.path,
                    message: workspace.path,
                    sheets: [
                      {
                        title: this.tr('浏览文件'),
                        action: () => {
                          this.showBrowser = true;
                          this.runtime.openWorkspace(workspace.workspaceId);
                        }
                      },
                      {
                        title: this.tr('重命名'),
                        action: () => {
                          this.editingWorkspaceId = workspace.workspaceId;
                          this.workspaceTitleInput = workspace.title;
                        }
                      },
                      {
                        title: this.tr('删除工作区'),
                        action: () => {
                          this.runtime.deleteWorkspace(workspace.workspaceId);
                        }
                      }
                    ]
                  });
                }))
            }, (workspace: HarnessWorkspace) =>
              `${workspace.workspaceId}#${this.languageMode}#${workspace.title}#${workspace.path}#`
              + `${this.selectedWorkspaceId === workspace.workspaceId ? '1' : '0'}`)
          }
          .padding({ left: 16, right: 16 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .padding({ top: 2, bottom: 6 })
      }
      Column()
        .width('100%')
        .height(0.5)
        .backgroundColor(this.pal().border)
      if (this.recentOpen && !this.sessionSearchActive && this.runtime.recentSessions.length > 0) {
        Scroll() {
          Row({ space: 8 }) {
            Text(this.tr('最近'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
            ForEach(this.runtime.recentSessions, (id: string) => {
              Text(this.recentSessionTitle(id))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text2)
                .maxLines(1)
                .constraintSize({ maxWidth: 120 })
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .backgroundColor(this.pal().inputBg)
                .borderRadius(9)
                .border({ width: 1, color: this.pal().border })
                .onClick(() => {
                  this.closeDrawer();
                  this.runtime.openSession(id);
                })
            }, (id: string) => 'recent-' + id)
          }
          .padding({ left: 16, right: 16, bottom: 6 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }
      if (!this.sessionSearchActive && this.sessionWorkspaces().length > 1) {
        Scroll() {
          Row({ space: 8 }) {
            Text(this.tr('工作区'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
            Text(this.tr('全部'))
              .fontSize(this.fs(11))
              .fontColor(this.workspaceFilter.length === 0 ? '#22D3EE' : this.pal().text3)
              .padding({ left: 9, right: 9, top: 4, bottom: 4 })
              .backgroundColor(this.workspaceFilter.length === 0
                ? 'rgba(34,211,238,0.14)' : this.pal().inputBg)
              .borderRadius(8)
              .onClick(() => {
                this.workspaceFilter = '';
              })
            ForEach(this.sessionWorkspaces(), (cwd: string) => {
              Text(cwdTail(cwd))
                .fontSize(this.fs(11))
                .fontColor(this.workspaceFilter === cwd ? '#22D3EE' : this.pal().text3)
                .maxLines(1)
                .constraintSize({ maxWidth: 110 })
                .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                .backgroundColor(this.workspaceFilter === cwd
                  ? 'rgba(34,211,238,0.14)' : this.pal().inputBg)
                .borderRadius(8)
                .onClick(() => {
                  this.workspaceFilter = this.workspaceFilter === cwd ? '' : cwd;
                })
            }, (cwd: string) => 'ws-' + cwd + '#' + (this.workspaceFilter === cwd ? '1' : '0'))
          }
          .padding({ left: 16, right: 16, bottom: 6 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
      }
      if (this.visibleSessions().length === 0) {
        Column({ space: 6 }) {
          Text(this.sessionSearchActive ? this.tr('没有匹配的会话') : this.tr('还没有会话'))
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
          if (!this.sessionSearchActive) {
            Text(this.tr('点右上角「新建」开一个'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
          }
        }
        .width('100%')
        .padding({ top: 18, bottom: 12 })
        .alignItems(HorizontalAlign.Center)
      }
      List({ space: 8 }) {
        ForEach(this.visibleSessions(),
          (session: HarnessRemoteSession, index: number) => {
          ListItem() {
            Column() {
            if (this.sessionGroupGap(index).length > 0) {
              Row({ space: 6 }) {
                Text(this.tr(this.sessionGroupGap(index)))
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text3)
                if (!this.sessionSearchActive) {
                  Text('' + this.workspaceGroupCount(this.sessionGroupGap(index)))
                    .fontSize(this.fs(10))
                    .fontColor(this.pal().text3)
                }
                if (!this.sessionSearchActive) {
                  Text(this.collapsedWorkspaces.includes(this.sessionGroupGap(index))
                    ? this.tr('展开') : this.tr('收起'))
                    .fontSize(this.fs(10))
                    .fontColor('#22D3EE')
                }
                Blank()
              }
              .width('100%')
              .padding({ left: 4, right: 4, top: index === 0 ? 0 : 10, bottom: 4 })
              .onClick(() => {
                if (this.sessionSearchActive) {
                  return;
                }
                this.toggleWorkspaceGroup(this.sessionGroupGap(index));
              })
            }
            Row({ space: 10 }) {
              Column()
                .width(3)
                .height(34)
                .borderRadius(1.5)
                .backgroundColor(session.sessionId === this.currentSessionId ? '#4D6BFE' : this.pal().chip)
              Column({ space: 3 }) {
                Text(formatSessionTitle(session))
                  .fontSize(this.fs(14))
                  .fontWeight(session.sessionId === this.currentSessionId ? FontWeight.Medium : FontWeight.Normal)
                  .fontColor(session.sessionId === this.currentSessionId ? this.pal().text : this.pal().text2)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Row({ space: 6 }) {
                  Text(formatSessionTime(session.updatedAt))
                    .fontSize(this.fs(11))
                    .fontColor(this.pal().text2)
                  if (session.turns > 0 && !this.ultraCompactRows()) {
                    Text(session.turns + this.tr(' 轮'))
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                  }
                  if (cwdTail(session.cwd).length > 0 && !this.ultraCompactRows()) {
                    Text(cwdTail(session.cwd))
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                      .maxLines(1)
                      .constraintSize({ maxWidth: 90 })
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  if (this.runtime.draftOf(session.sessionId).length > 0) {
                    Text(this.tr('草稿'))
                      .fontSize(this.fs(9))
                      .fontColor('#F0A020')
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor('rgba(240,160,32,0.14)')
                      .borderRadius(5)
                  }
                  if (this.runtime.pendingConfirmationCount(session.sessionId) > 0) {
                    Text('待确认 ' + this.runtime.pendingConfirmationCount(session.sessionId))
                      .fontSize(this.fs(9))
                      .fontColor('#F5A623')
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor('rgba(245,166,35,0.16)')
                      .borderRadius(5)
                  }
                  if (session.running) {
                    Row({ space: 3 }) {
                      Column()
                        .width(4)
                        .height(4)
                        .borderRadius(2)
                        .backgroundColor('#34D399')
                      Text('运行中')
                        .fontSize(this.fs(10))
                        .fontColor('#34D399')
                    }
                  }
                  if (sessionBackendBadge(session.sessionId).length > 0) {
                    Text(sessionBackendBadge(session.sessionId))
                      .fontSize(this.fs(9))
                      .fontColor('#8B5CF6')
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor('rgba(139,92,246,0.14)')
                      .borderRadius(5)
                  }
                  if (this.isPinnedSession(session.sessionId)) {
                    Text('置顶')
                      .fontSize(this.fs(9))
                      .fontColor('#4D6BFE')
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor('rgba(77,107,254,0.14)')
                      .borderRadius(5)
                  }
                  if (this.isArchivedSession(session.sessionId)) {
                    Text(this.tr('已归档'))
                      .fontSize(this.fs(9))
                      .fontColor(this.pal().text3)
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor(this.pal().inputBg)
                      .borderRadius(5)
                  }
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Text(this.runtime.isFavoriteSession(session.sessionId) ? '★' : '☆')
                .fontSize(this.fs(14))
                .fontColor(this.runtime.isFavoriteSession(session.sessionId) ? '#F5A623' : this.pal().text3)
                .padding({ left: 6, right: 2, top: 6, bottom: 6 })
                .onClick(() => {
                  this.runtime.toggleFavoriteSession(session.sessionId);
                })
            }
            .width('100%')
            .padding({ top: this.compactRows() ? 7 : 10, bottom: this.compactRows() ? 7 : 10,
              left: 12, right: 12 })
            .backgroundColor(session.sessionId === this.currentSessionId
              ? 'rgba(77,107,254,0.14)'
              : (this.hoverRowId === session.sessionId ? this.pal().inputBg : this.pal().card))
            .onHover((isHover: boolean) => {
              this.hoverRowId = isHover ? session.sessionId : '';
            })
            .borderRadius(this.compactRows() ? 12 : 14)
            .opacity(this.isArchivedSession(session.sessionId) ? 0.6 : 1)
            .border({ width: 1,
              color: session.sessionId === this.currentSessionId
                ? 'rgba(77,107,254,0.40)' : this.pal().border })
            .focusable(true)
            .onClick(() => {
              this.closeDrawer();
              this.runtime.openSession(session.sessionId);
            })
            .onKeyEvent((event: KeyEvent) => {
              if (event.type === KeyType.Down
                && (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_SPACE)) {
                this.runtime.openSession(session.sessionId);
              }
            })
            // 长按（触屏）和右键（PC）都出同一个会话菜单
            .gesture(LongPressGesture().onAction(() => {
              this.openSessionMenu(session);
            }))
            .onMouse((event: MouseEvent) => {
              if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
                this.openSessionMenu(session);
              }
            })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
        }, (session: HarnessRemoteSession) => this.sessionListRenderKey(session))
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: 12, right: 12, top: 10 })
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 右栏会话详情（三栏模式常驻）：会话概览 + 模型/权限 + 上下文 + 快捷入口。
   * 内容与「齿轮」面板同源，但排成竖排窄栏，避免在超宽窗口里还要点开浮层。
   */
  @Builder
  InspectorPane() {
    Column({ space: 12 }) {
      Column({ space: 3 }) {
        Text(this.tr('会话详情'))
          .fontSize(this.fs(13))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .width('100%')
        Text(this.currentSessionTitle.length > 0 ? this.currentSessionTitle : this.tr('新会话'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 上下文
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(this.tr('上下文'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
          Text(this.contextPercent > 0 ? `${this.contextPercent}%` : '—')
            .fontSize(this.fs(12))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.contextPercent >= 80 ? '#F85749' : this.pal().text)
        }
        .width('100%')
        Progress({ value: this.contextPercent, total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(4)
          .color(this.contextPercent >= 80 ? '#F85749' : '#22D3EE')
        if (this.contextPercent >= 60) {
          Text(this.tr('压缩上下文'))
            .fontSize(this.fs(11))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor('rgba(34,211,238,0.10)')
            .borderRadius(8)
            .onClick(() => {
              this.runtime.sendPrompt('/compact');
            })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 模型
      Column({ space: 4 }) {
        Text(this.tr('模型'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
        Text(this.modelSummary())
          .fontSize(this.fs(12))
          .fontColor(this.pal().text2)
          .maxLines(2)
          .width('100%')
        Text(this.tr('更换模型'))
          .fontSize(this.fs(11))
          .fontColor('#22D3EE')
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .backgroundColor('rgba(34,211,238,0.10)')
          .borderRadius(8)
          .onClick(() => {
            this.runtime.refreshModelCatalog();
            this.showModelPicker = true;
          })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 权限：横向三个小 chip，省下竖排占掉的高度
      Column({ space: 4 }) {
        Text(this.tr('权限'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
        Row({ space: 6 }) {
          ForEach(this.permissionChoices(), (preset: string) => {
            Text(this.permissionChoiceLabel(preset))
              .fontSize(this.fs(10))
              .fontColor(preset === this.permissionPreset ? '#0B1220' : this.pal().text2)
              .layoutWeight(1)
              .textAlign(TextAlign.Center)
              .padding({ top: 4, bottom: 4 })
              .backgroundColor(preset === this.permissionPreset ? '#34D399' : this.pal().inputBg)
              .borderRadius(8)
              .border({ width: 1, color: this.pal().border })
              .onClick(() => {
                this.runtime.selectPermission(preset);
              })
          }, (preset: string) => preset)
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 定时任务摘要：最多两条，其余进面板看
      if (this.runtime.schedulesSupported && this.runtime.schedules.length > 0) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(this.tr('定时任务'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Blank()
            Text(this.runtime.schedules.length + this.tr(' 个'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
              .onClick(() => {
                this.schedulesOpen = true;
              })
          }
          .width('100%')
          ForEach(this.runtime.schedules.slice(0, 2), (schedule: HarnessSchedule) => {
            Column({ space: 1 }) {
              Text(schedule.title.length > 0 ? schedule.title : schedule.id)
                .fontSize(this.fs(11))
                .fontColor(this.pal().text2)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.scheduleSummary(schedule))
                .fontSize(this.fs(9))
                .fontColor(this.pal().text3)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }, (schedule: HarnessSchedule) => 'insp-' + schedule.id)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }

      // 快捷入口
      Column({ space: 6 }) {
        Text(this.tr('快捷入口'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
        Row({ space: 6 }) {
          Text(this.tr('定时任务'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor(this.pal().inputBg)
            .borderRadius(8)
            .onClick(() => {
              this.schedulesOpen = true;
              this.runtime.loadSchedules();
            })
          Text(this.tr('诊断'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor(this.pal().inputBg)
            .borderRadius(8)
            .onClick(() => {
              this.diagnosticsOpen = true;
              // 诊断里要显示系统通知开关，打开时现查一次，别显示上次的旧状态
              this.runtime.refreshNotificationState();
            })
        }
        Row({ space: 6 }) {
          Text(this.tr('导出'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor(this.pal().inputBg)
            .borderRadius(8)
            .onClick(() => {
              const data: pasteboard.PasteData = pasteboard.createData(
                pasteboard.MIMETYPE_TEXT_PLAIN, this.runtime.sessionMarkdown());
              pasteboard.getSystemPasteboard().setData(data).then(() => {
                promptAction.showToast({ message: this.tr('会话 Markdown 已复制') });
              }).catch(() => undefined);
            })
          Text(this.tr('归档'))
            .fontSize(this.fs(11))
            .fontColor('#F85749')
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor('rgba(248,87,73,0.10)')
            .borderRadius(8)
            .onClick(() => {
              this.runtime.archiveCurrentSession();
            })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      Blank()
      Text(this.connectionSummary())
        .fontSize(this.fs(10))
        .fontColor(this.pal().text3)
        .maxLines(2)
        .width('100%')
    }
    .width(300)
    .padding({ left: 14, right: 14, top: 16, bottom: 16 })
    .margin({ right: 8, top: 8, bottom: 8 })
    .backgroundColor(this.overlayGlass())
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
      colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
      adaptiveColor: AdaptiveColor.DEFAULT,
      blurOptions: { grayscale: [0, 12] }
    })
    .borderRadius(18)
    .border({ width: 1, color: this.pal().border })
    .alignItems(HorizontalAlign.Start)
    // 常驻栏没有「打开面板」这个动作，出现时自己补一次模型目录与权限状态
    .onAppear(() => {
      if (!this.runtime.modelCatalogLoaded) {
        this.runtime.refreshModelCatalog();
      }
      this.runtime.refreshPermissionState();
      this.runtime.loadSchedules();
    })
  }

  /** 文件浏览：只读列目录，点目录进入、点 .. 返回上级。 */
  @Builder
  FileBrowserOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showBrowser = false;
        })
      Column() {
        Row({ space: 10 }) {
          Text('↑ 上级')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text2)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.pal().chip)
            .borderRadius(9)
            .onClick(() => {
              this.runtime.browseUp();
            })
          Column({ space: 2 }) {
            Text(this.runtime.browseScopeName.length > 0
              ? this.tr('工作区') + ' · ' + this.runtime.browseScopeName
              : this.tr('工作区'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().accent)
              .maxLines(1)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('关闭')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .onClick(() => {
              this.showBrowser = false;
            })
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 14, bottom: 6 })
        // 路径框：可编辑，回车（或点「前往」）跳到该绝对/相对路径
        Row({ space: 8 }) {
          TextInput({ text: this.browsePathInput, placeholder: this.tr('路径') })
            .layoutWeight(1)
            .height(34)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .backgroundColor(this.pal().inputBg)
            .borderRadius(9)
            .border({ width: 1, color: this.pal().border })
            .padding({ left: 10, right: 10 })
            .onFocus(() => {
              this.browsePathInputFocused = true;
            })
            .onBlur(() => {
              this.browsePathInputFocused = false;
            })
            .onChange((value: string) => {
              this.browsePathInput = value;
            })
            .onSubmit(() => {
              this.browseToTypedPath();
            })
          Text(this.tr('前往'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().accent)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.pal().accentSoft)
            .borderRadius(9)
            .onClick(() => {
              this.browseToTypedPath();
            })
        }
        .width('100%')
        .padding({ left: 14, right: 14, bottom: 6 })
        // 新建文件夹：主机声明 canCreateDirectory 才可用；否则置灰并写明原因
        Row({ space: 8 }) {
          if (this.folderCreateOpen && this.canCreateDirUi) {
            TextInput({ text: this.folderNameInput, placeholder: this.tr('文件夹名') })
              .layoutWeight(1)
              .height(32)
              .fontSize(this.fs(11))
              .fontColor(this.pal().text)
              .placeholderColor(this.pal().text3)
              .backgroundColor(this.pal().inputBg)
              .borderRadius(9)
              .border({ width: 1, color: this.pal().accent })
              .padding({ left: 10, right: 10 })
              .onChange((value: string) => {
                this.folderNameInput = value;
              })
              .onSubmit(() => {
                this.createFolderHere();
              })
            Text(this.tr('创建'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().accent)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(this.pal().accentSoft)
              .borderRadius(9)
              .onClick(() => {
                this.createFolderHere();
              })
            Text('✕')
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .padding({ left: 6, right: 6, top: 6, bottom: 6 })
              .onClick(() => {
                this.folderCreateOpen = false;
                this.folderNameInput = '';
              })
          } else {
            Text(this.tr('新建文件夹'))
              .fontSize(this.fs(11))
              .fontColor(this.canCreateDirUi ? this.pal().accent : this.pal().text3)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(this.canCreateDirUi ? this.pal().accentSoft : this.pal().chip)
              .borderRadius(9)
              .opacity(this.canCreateDirUi ? 1 : 0.55)
              .onClick(() => {
                if (!this.canCreateDirUi) {
                  promptAction.showToast({ message: this.tr('主机不支持新建文件夹') });
                  return;
                }
                this.folderCreateOpen = true;
                this.folderNameInput = '';
              })
            if (!this.canCreateDirUi) {
              Text(this.tr('主机不支持新建文件夹'))
                .fontSize(this.fs(10))
                .fontColor(this.pal().text3)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            } else {
              Blank()
            }
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, bottom: 8 })
        if (this.runtime.directoryTruncated) {
          Text(this.tr('这个目录超过 500 项，只显示前 500 个'))
            .fontSize(this.fs(10))
            .fontColor('#F5A623')
            .width('100%')
            .padding({ left: 14, right: 14, bottom: 6 })
        }
        List({ space: 4 }) {
          ForEach(this.directoryEntries, (entry: DirectoryEntry) => {
            ListItem() {
              Row({ space: 10 }) {
                Text(entry.isDirectory ? '📁' : '📄')
                  .fontSize(this.fs(14))
                Text(entry.name)
                  .fontSize(this.fs(13))
                  .fontColor(this.pal().text)
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (!entry.isDirectory && entry.size > 0) {
                  Text(Math.round(entry.size / 1024) + ' KB')
                    .fontSize(this.fs(10))
                    .fontColor(this.pal().text3)
                }
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 10, bottom: 10 })
              .onClick(() => {
                const full: string = entry.path.length > 0 ? entry.path : (this.browsePath + '/' + entry.name);
                if (entry.isDirectory) {
                  this.runtime.browseDirectory(full);
                  return;
                }
                this.routeFilePreview(full, entry.size);
              })
            }
          }, (entry: DirectoryEntry) => entry.path.length > 0 ? entry.path : entry.name)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .constraintSize({ maxHeight: '70%' })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
    .onAppear(() => {
      this.browsePathInput = this.browsePath;
      this.browsePathInputFocused = false;
      this.folderCreateOpen = false;
      this.folderNameInput = '';
      // 先按「不支持」画，探测结果回来再放开：避免换主机后沿用上一条连接的旧能力
      this.canCreateDirUi = false;
      this.runtime.canCreateDirectory = false;
      // 主机有没有 directoryPicker/createDirectory，只有问一次才知道
      this.runtime.probeCreateDirectorySupport();
    })
  }

  /**
   * 顶栏齿轮面板：把「会话信息 / 模型 / 推理等级 / 权限 / 上下文 / 连接」收在一处。
   * 每一行都带当前值，点哪行改哪个；比原来的 ActionSheet 少一层猜测。
   */
  @Builder
  SessionPanelOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showSessionPanel = false;
        })
      Scroll() {
      Column() {
      ForEach([this.settingsRev], (rev: number) => {
      Column({ space: 0 }) {
        Row({ space: 8 }) {
          Text('🔍')
            .fontSize(this.fs(13))
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.pal().chip)
            .borderRadius(9)
            .margin({ right: 2 })
            .onClick(() => {
              this.showSessionPanel = false;
              this.inSessionQuery = '';
              this.inSessionSearchOpen = true;
            })
          Column({ space: 2 }) {
            Text(this.tr('会话设置'))
              .fontSize(this.fs(16))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
            Text(this.currentSessionTitle.length > 0 ? this.currentSessionTitle : this.tr('新会话'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(this.fs(15))
            .fontColor(this.pal().text3)
            .width(32)
            .height(32)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.showSessionPanel = false;
            })
        }
        .width('100%')
        .padding({ left: 18, right: 12, top: 16, bottom: 8 })

        // —— 模型 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('模型'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.modelSummary())
              .fontSize(this.fs(14))
              .fontColor(this.pal().text)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text(this.tr('更换'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor('rgba(34,211,238,0.10)')
            .borderRadius(10)
            .onClick(() => {
              this.showSessionPanel = false;
              this.runtime.refreshModelCatalog();
              this.showModelPicker = true;
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 12, bottom: 12 })

        // —— 推理等级（当前模型有等级才显示）——
        if (this.currentModelEfforts().length > 0) {
          Column({ space: 6 }) {
            Text(this.tr('推理等级'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .width('100%')
            Scroll() {
              Row({ space: 8 }) {
                ForEach(this.currentModelEfforts(), (effort: string) => {
                  Text(effort)
                    .fontSize(this.fs(11))
                    .fontColor(effort === this.currentModelEffort ? '#0B1220' : this.pal().text2)
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .backgroundColor(effort === this.currentModelEffort ? '#22D3EE' : this.pal().inputBg)
                    .borderRadius(10)
                    .border({ width: 1, color: this.pal().border })
                    .onClick(() => {
                      this.runtime.selectModel(this.currentModelProvider, this.currentModelLabel, effort);
                    })
                }, (effort: string) => effort)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
          .width('100%')
          .padding({ left: 18, right: 18, top: 4, bottom: 12 })
        }

        // —— 权限 ——
        Column({ space: 6 }) {
          Text(this.tr('权限'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
          Row({ space: 8 }) {
            ForEach(this.permissionChoices(), (preset: string) => {
              Text(this.permissionChoiceLabel(preset))
                .fontSize(this.fs(11))
                .fontColor(preset === this.permissionPreset ? '#0B1220' : this.pal().text2)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(preset === this.permissionPreset ? '#34D399' : this.pal().inputBg)
                .borderRadius(10)
                .border({ width: 1, color: this.pal().border })
                .onClick(() => {
                  this.permissionPreset = preset;
                  this.runtime.selectPermission(preset);
                })
            }, (preset: string) => preset)
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 智能体团队协作：状态以 Host 投影为准，不支持就置灰写明 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('智能体团队协作'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.agentTeamStatusText())
              .fontSize(this.fs(12))
              .fontColor(this.uiAgentTeamSupported ? this.pal().text2 : this.pal().text3)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.uiAgentTeamEnabled })
            .selectedColor('#4D6BFE')
            .enabled(this.uiAgentTeamSupported && this.uiAgentTeamChecked
              && !this.uiAgentTeamToggling)
            .opacity(this.uiAgentTeamSupported ? 1 : 0.45)
            .onChange((isOn: boolean) => {
              this.tapHaptic();
              this.runtime.setAgentTeamEnabled(isOn).then((reason: string) => {
                // 不管成败都按运行时状态重建面板：失败时开关要回到 Host 的真实值。
                this.settingsRev = this.settingsRev + 1;
                if (reason.length > 0) {
                  promptAction.showToast({ message: this.tr('切换失败：') + reason });
                }
              }).catch(() => undefined);
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 上下文 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('上下文'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.contextPercent > 0 ? `${this.contextPercent}%` : '—')
              .fontSize(this.fs(14))
              .fontColor(this.contextPercent >= 80 ? '#F85749' : this.pal().text)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Row({ space: 8 }) {
            Text(this.tr('导出'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor(this.pal().inputBg)
              .borderRadius(10)
              .onClick(() => {
                const data: pasteboard.PasteData = pasteboard.createData(
                  pasteboard.MIMETYPE_TEXT_PLAIN, this.runtime.sessionMarkdown());
                pasteboard.getSystemPasteboard().setData(data).then(() => {
                  promptAction.showToast({ message: this.tr('会话 Markdown 已复制') });
                }).catch(() => {
                  promptAction.showToast({ message: this.tr('复制失败') });
                });
              })
            Text(this.tr('压缩上下文'))
              .fontSize(this.fs(12))
              .fontColor('#22D3EE')
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor('rgba(34,211,238,0.10)')
              .borderRadius(10)
              .onClick(() => {
                this.showSessionPanel = false;
                this.runtime.sendPrompt('/compact');
              })
          }
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 文字大小：会话里直接调，改完立刻重排 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('文字大小'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.textScaleLabel())
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          ForEach(this.textScaleChoices(), (choice: ThemeChoice) => {
            Text(choice.label)
              .fontSize(this.fs(11))
              .fontColor(this.textScaleMode === choice.value ? '#22D3EE' : this.pal().text3)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .backgroundColor(this.textScaleMode === choice.value
                ? 'rgba(34,211,238,0.14)' : this.pal().inputBg)
              .borderRadius(8)
              .onClick(() => {
                this.tapHaptic();
                this.runtime.setTextScaleMode(choice.value);
                this.textScaleMode = choice.value;
                this.textScaleValue = this.runtime.textScale();
                this.settingsRev = this.settingsRev + 1;
              })
          }, (choice: ThemeChoice) => 'scale:' + choice.value + ':' + this.textScaleMode)
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 桌宠开关：首页（齿轮面板）就能关，不用翻设置抽屉 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('显示桌宠'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.uiPetEnabled ? this.tr('显示中') : this.tr('已隐藏'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.uiPetEnabled })
            .selectedColor('#4D6BFE')
            .onChange((isOn: boolean) => {
              this.uiPetEnabled = isOn;
              this.settingsRev = this.settingsRev + 1;
              this.runtime.setPetEnabled(isOn);
              this.tapHaptic();
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 思考动效开关：不想被字符雨晃眼时可以关掉 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('思考动效'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.runtime.thinkAnim ? this.tr('字符雨滚动') : this.tr('静态文字'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.runtime.thinkAnim })
            .selectedColor('#4D6BFE')
            .onChange((isOn: boolean) => {
              this.runtime.setThinkAnim(isOn);
              this.settingsRev = this.settingsRev + 1;
              this.tapHaptic();
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 会话壁纸 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('会话壁纸'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.wallpaper.length > 0 ? this.tr('已设置 · 自动虚化') : this.tr('无'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text(this.wallpaper.length > 0 ? this.tr('更换') : this.tr('选择'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor('rgba(34,211,238,0.10)')
            .borderRadius(10)
            .onClick(() => {
              this.tapHaptic();
              this.openWallpaperPicker();
            })
          if (this.wallpaper.length > 0) {
            Text(this.tr('移除'))
              .fontSize(this.fs(12))
              .fontColor('#F85749')
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor('rgba(248,87,73,0.10)')
              .borderRadius(10)
              .onClick(() => {
                this.tapHaptic();
                this.wallpaper = '';
                this.settingsRev = this.settingsRev + 1;
                this.runtime.setWallpaper('');
                promptAction.showToast({ message: this.tr('壁纸已移除') });
              })
          }
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 壁纸强度（只在设了壁纸时出现）——
        if (this.wallpaper.length > 0) {
          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text(this.tr('壁纸强度'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
              Text(this.wallpaperDimLabel())
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Text(this.tr('切换'))
              .fontSize(this.fs(12))
              .fontColor('#22D3EE')
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .backgroundColor('rgba(34,211,238,0.10)')
              .borderRadius(10)
              .onClick(() => {
                this.tapHaptic();
                const next: number = (this.uiWallpaperDim + 1) % 3;
                this.uiWallpaperDim = next;
                this.settingsRev = this.settingsRev + 1;
                this.runtime.setWallpaperDim(next);
              })
          }
          .width('100%')
          .padding({ left: 18, right: 18, top: 4, bottom: 12 })
        }

        // —— 定时任务 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('定时任务'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.runtime.schedules.length > 0
              ? this.runtime.schedules.length + this.tr(' 个任务')
              : this.tr('还没有'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text(this.tr('管理'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .onClick(() => {
              this.schedulesOpen = true;
              this.runtime.loadSchedules();
            })
        }
        .width('100%')
        // 这一行之前漏了左右内边距，导致「定时任务」贴边、值和按钮错位
        .padding({ left: 18, right: 18, top: 4, bottom: 12 })

        // —— 连接 ——
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(this.tr('连接状态'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
            Text(this.connectionSummary())
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text(this.tr('诊断'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .onClick(() => {
              this.diagnosticsOpen = true;
              // 诊断里要显示系统通知开关，打开时现查一次，别显示上次的旧状态
              this.runtime.refreshNotificationState();
            })
          Text(this.tr('断开连接'))
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor('rgba(248,87,73,0.10)')
            .borderRadius(10)
            .onClick(() => {
              this.showSessionPanel = false;
              this.runtime.disconnectAndClose();
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 4, bottom: 18 })
      }
      .width('100%')
      .constraintSize({ maxWidth: 520 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20, bottomLeft: 0, bottomRight: 0 })
      .border({ width: 1, color: this.pal().border })
      }, (rev: number) => 'session-body-' + rev)
      }
      .width('100%')
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      // 面板限高，内容多了自己滚，不再顶出屏幕
      .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.82 : 640 })
      .width('100%')
    }
    .width('100%')
    .height('100%')
  }

  /** 智能体团队行文案：检查中 / 主机不支持 / 开关状态（名字册条数）。 */
  private agentTeamStatusText(): string {
    if (!this.uiAgentTeamChecked) {
      return this.tr('读取中…');
    }
    if (!this.uiAgentTeamSupported) {
      return this.tr('主机不支持');
    }
    if (this.uiAgentTeamToggling) {
      return this.tr('正在切换…');
    }
    if (!this.uiAgentTeamEnabled) {
      return this.tr('已关闭');
    }
    return this.uiAgentTeamMembers > 0
      ? this.tr('已开启') + ' · ' + this.uiAgentTeamMembers + this.tr(' 个成员')
      : this.tr('已开启');
  }

  /** 面板里的模型行文案：provider/model @effort。 */
  private modelSummary(): string {
    if (this.currentModelLabel.length === 0) {
      return this.runtime.modelCatalogLoaded ? this.tr('未选择') : this.tr('正在读取模型目录…');
    }
    const head: string = this.currentModelProvider.length > 0
      ? this.currentModelProvider + '/' + this.currentModelLabel
      : this.currentModelLabel;
    return this.currentModelEffort.length > 0 ? head + ' @' + this.currentModelEffort : head;
  }

  /** 当前模型支持哪些推理等级（从目录里找）。 */
  private currentModelEfforts(): string[] {
    for (const option of this.runtime.modelOptions) {
      if (option.model === this.currentModelLabel
        && (this.currentModelProvider.length === 0 || option.provider === this.currentModelProvider)) {
        return option.efforts;
      }
    }
    return [];
  }

  /** 主机报告的预设清单优先；没读到就退回内置三项。 */
  private permissionChoices(): string[] {
    if (this.permissionOptionsList.length > 0) {
      return this.permissionOptionsList;
    }
    return ['read-only', 'workspace-write', 'danger-full-access'];
  }

  private permissionChoiceLabel(preset: string): string {
    if (preset === 'read-only') {
      return this.tr('只读');
    }
    if (preset === 'workspace-write') {
      return this.tr('可写');
    }
    if (preset === 'danger-full-access') {
      return this.tr('完全');
    }
    return preset;
  }

  /** 面板里的连接行：主机 + 数据面。 */
  private connectionSummary(): string {
    const host: string = this.connectedHostDisplay();
    const mode: string = this.transportBadgeText();
    if (host.length === 0) {
      return this.tr('未连接');
    }
    return mode.length > 0 ? host + ' · ' + mode : host;
  }

  /** 模型选择器：底部面板形式，点选后立即切换当前会话的模型。 */
  @Builder
  ModelPickerOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.showModelPicker = false;
        })
      Column() {
        Row() {
          Text('选择模型')
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('关闭')
            .fontSize(this.fs(13))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .onClick(() => {
              this.showModelPicker = false;
            })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 16, bottom: 10 })
        if (this.pendingModel !== undefined) {
          Column({ space: 6 }) {
            Text('选择 ' + this.pendingModel!.name + ' 的推理等级')
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
              .width('100%')
              .padding({ left: 18, right: 18 })
            Scroll() {
              Row({ space: 8 }) {
                Text('默认')
                  .fontSize(this.fs(11))
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .backgroundColor(this.pal().inputBg)
                  .borderRadius(9)
                  .border({ width: 1, color: this.pal().border })
                  .onClick(() => {
                    this.runtime.selectModel(this.pendingModel!.provider,
                      this.pendingModel!.model, '');
                    this.pendingModel = undefined;
                    this.showModelPicker = false;
                  })
                ForEach(this.pendingModel!.efforts, (effort: string) => {
                  Text(effort)
                    .fontSize(this.fs(11))
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor('rgba(34,211,238,0.10)')
                    .borderRadius(9)
                    .border({ width: 1, color: 'rgba(34,211,238,0.35)' })
                    .onClick(() => {
                      this.runtime.selectModel(this.pendingModel!.provider,
                        this.pendingModel!.model, effort);
                      this.pendingModel = undefined;
                      this.showModelPicker = false;
                    })
                }, (effort: string) => effort)
              }
              .padding({ left: 18, right: 18 })
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
          .width('100%')
          .padding({ top: 4, bottom: 8 })
        }
        if (this.modelOptions.length === 0) {
          Text('模型目录为空：请确认主机已配置模型服务商')
            .fontSize(this.fs(13))
            .fontColor(this.pal().text3)
            .padding({ left: 18, right: 18, top: 8, bottom: 24 })
        } else {
          List({ space: 6 }) {
            ForEach(this.modelOptions, (option: ModelOption) => {
              ListItem() {
                Row({ space: 10 }) {
                  Column({ space: 2 }) {
                    Text(option.name.length > 0 ? option.name : option.model)
                      .fontSize(this.fs(14))
                      .fontColor(this.pal().text)
                    Text(option.provider + ' · ' + option.model)
                      .fontSize(this.fs(11))
                      .fontColor(this.pal().text3)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (option.model === this.currentModelLabel) {
                    Text('当前')
                      .fontSize(this.fs(11))
                      .fontColor('#22D3EE')
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .backgroundColor('rgba(34,211,238,0.12)')
                      .borderRadius(8)
                  }
                }
                .width('100%')
                .padding({ left: 14, right: 14, top: 11, bottom: 11 })
                .backgroundColor(this.pal().card)
                .borderRadius(12)
                .border({ width: 1, color: this.pal().border })
                .onClick(() => {
                  if (option.efforts.length > 0) {
                    this.pendingModel = option;
                    return;
                  }
                  this.runtime.selectModel(option.provider, option.model, '');
                  this.showModelPicker = false;
                })
              }
            }, (option: ModelOption) => option.provider + '/' + option.model)
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 14, right: 14, bottom: 16 })
          .scrollBar(BarState.Off)
        }
      }
      .width('100%')
      .constraintSize({ maxHeight: '62%' })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
  }

  /** Portrait: sessions slide in from the right over a scrim. */
  @Builder
  SessionsOverlay() {
    Stack({ alignContent: Alignment.End }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .opacity(this.drawerOpen)
        .onClick(() => {
          this.closeDrawer();
        })
      Column() {
        this.SessionsSegmentBar()
        if (this.sessionsSegment === 'sessions') {
          this.SessionsPanelBody()
        } else {
          this.BotSegmentPanel()
        }
      }
      .width(this.drawerWidthVp())
      .height('100%')
      .backgroundColor(this.pal().panel)
      .border({ width: { left: 0.5 }, color: this.pal().borderStrong })
      // 位移完全由手势进度决定：拉多少露多少，松手才补齐或弹回
      .translate({ x: (1 - this.drawerOpen) * this.drawerWidthVp() })
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 8 })
          .onActionStart(() => {
            this.drawerDragBase = this.drawerOpen;
            this.drawerDragFromChat = false;
          })
          .onActionUpdate((event: GestureEvent) => {
            if (this.drawerDragFromChat) {
              return;
            }
            const width: number = this.drawerWidthVp();
            this.drawerOpen = Math.min(1, Math.max(0, this.drawerDragBase - event.offsetX / width));
          })
          .onActionEnd(() => {
            this.settleDrawer(this.drawerOpen >= 0.55);
          })
      )
    }
    .width('100%')
    .height('100%')
  }

  /** Landscape: sessions stay pinned on the left next to the chat. */
  @Builder
  SessionsPane() {
    Column() {
      this.SessionsSegmentBar()
      if (this.sessionsSegment === 'sessions') {
        this.SessionsPanelBody()
      } else {
        this.BotSegmentPanel()
      }
    }
    .width(this.listPanelWidth())
    .margin({ left: 8, top: 8, bottom: 8 })
    .backgroundColor(this.pal().panel)
    .borderRadius(18)
    .border({ width: 1, color: this.pal().border })
    .clip(true)
  }

  @Builder
  MessageRow(item: ChatItem) {
    if (item.origin === BOT_ORIGIN) {
      // Bot 适配行：数据源仍是 BotRow，只是借主会话这一个行入口渲染。
      // 不走下面的 streaming / 工具行 / 分叉 / 引用分支。
      this.BotMessageRow(item)
    } else if (item.kind === 'user') {
      Row() {
        // 纵向容器：气泡在上，排队状态和时间在下（横向排时状态会被宽气泡挤出屏幕）
        Column({ space: 4 }) {
          Column({ space: 6 }) {
            if (this.messageImages(item).length > 0) {
              Column({ space: 6 }) {
                ForEach(this.messageImages(item), (base64: string, index: number) => {
                  Image(imageDataUri(base64))
                    .width(168)
                    .height(168)
                    .borderRadius(10)
                    .objectFit(ImageFit.Cover)
                    .onClick(() => {
                      this.openPreview(imageDataUri(base64));
                    })
                }, (base64: string, index: number) => index + ':' + base64.length)
              }
            }
            if (this.hasHandoff(item)) {
              this.HandoffCard(item)
            } else if (item.text.length > 0) {
              if (this.heartbeatBody(item).length > 0) {
                Text(this.heartbeatOpen(item) ? item.text : this.heartbeatBody(item))
                  .fontSize(this.fs(this.heartbeatOpen(item) ? 12 : 15))
                  .fontColor('#FFFFFF')
                  .textAlign(TextAlign.Start)
                Text(this.heartbeatOpen(item) ? this.tr('收起巡检原文') : this.tr('查看巡检原文'))
                  .fontSize(this.fs(11))
                  .fontColor('rgba(255,255,255,0.78)')
                  .padding({ top: 2, bottom: 2 })
                  .onClick(() => {
                    this.toggleHeartbeat(item);
                  })
              } else {
                Text(this.userMessagePages(item)[this.userPageOf(item, this.userMessagePages(item).length)])
                  .fontSize(this.chatFs(15))
                  .lineHeight(this.chatLineHeight(this.chatFs(15)))
                  .fontColor('#FFFFFF')
                  .textAlign(TextAlign.Start)
                if (this.userMessagePages(item).length > 1) {
                  Row({ space: 12 }) {
                    Text(this.tr('上一页'))
                      .fontSize(this.fs(11))
                      .fontColor('rgba(255,255,255,0.85)')
                      .onClick(() => {
                        const total: number = this.userMessagePages(item).length;
                        this.setUserPage(item.id, Math.max(0, this.userPageOf(item, total) - 1));
                      })
                    Text((this.userPageOf(item, this.userMessagePages(item).length) + 1)
                      + ' / ' + this.userMessagePages(item).length)
                      .fontSize(this.fs(11))
                      .fontColor('rgba(255,255,255,0.65)')
                    Text(this.tr('下一页'))
                      .fontSize(this.fs(11))
                      .fontColor('rgba(255,255,255,0.85)')
                      .onClick(() => {
                        const total: number = this.userMessagePages(item).length;
                        this.setUserPage(item.id, Math.min(total - 1,
                          this.userPageOf(item, total) + 1));
                      })
                  }
                  .margin({ top: 2 })
                }
              }
            }
            if (item.files.length > 0) {
              Column({ space: 4 }) {
                ForEach(item.files, (label: string, index: number) => {
                  Row({ space: 6 }) {
                    Text('📎')
                      .fontSize(12)
                    Text(label)
                      .fontSize(12)
                      .fontColor('rgba(255,255,255,0.94)')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                  .backgroundColor('rgba(255,255,255,0.16)')
                  .borderRadius(8)
                }, (label: string, index: number) => index + ':' + label)
              }
              .alignItems(HorizontalAlign.Start)
            }
          }
          .padding({ top: 10, bottom: 10, left: 14, right: 14 })
          .linearGradient({
            angle: 135,
            colors: [[this.pal().accent2, 0], [this.pal().accent2, 0.7], [this.pal().accent, 1]]
          })
          .borderRadius({ topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 6 })
          .alignItems(HorizontalAlign.Start)
          .shadow({ radius: 12, color: 'rgba(61,92,246,0.30)', offsetX: 0, offsetY: 3 })
          if (item.sendState === 'queued') {
            Text(this.tr('断线排队中 · 重连后自动发送'))
              .fontSize(this.fs(10))
              .fontColor('rgba(255,255,255,0.78)')
          }
          if (item.sendState === 'withdrawn') {
            Text(this.tr('已撤回'))
              .fontSize(this.fs(10))
              .fontColor('rgba(255,255,255,0.85)')
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
              .backgroundColor('rgba(0,0,0,0.26)')
              .borderRadius(7)
          }
          if (item.timestamp > 0) {
            Text(formatClock(item.timestamp))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
              .padding({ top: 2 })
          }
        }
        .width('80%')
        .alignItems(HorizontalAlign.End)
        .gesture(LongPressGesture().onAction(() => {
          this.offerMessageActions(item);
        }))
        .onMouse((event: MouseEvent) => {
          if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
            this.offerMessageActions(item);
          }
        })
        .onHover((isHover: boolean) => {
          // 鼠标（PC）停在气泡上才出快捷操作；触屏不走这里，行为不变
          this.hoverMessageId = isHover ? item.id : '';
        })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      if (this.hoverMessageId === item.id) {
        this.MessageQuickActions(item, true)
      }
    } else if (item.kind === 'assistant') {
      this.AssistantRow(item)
    } else if (item.kind === 'tool') {
      this.ToolRow(item)
    } else if (item.kind === 'toolrun') {
      this.ToolRunRow(item)
    } else if (item.kind === 'approval') {
      this.ApprovalRow(item)
    } else if (item.kind === 'question') {
      this.QuestionRow(item)
    } else if (item.kind === 'notice') {
      this.NoticeRow(item)
    }
  }

  /**
   * 失败/提醒行：上下文超窗、输出截断、主机拒绝等。
   * 以前这些在手机上完全看不到（turn/end 的 reason 被丢掉），现在固定占一行。
   */
  @Builder
  NoticeRow(item: ChatItem) {
    Row() {
      Row() {
        Column({ space: 6 }) {
          Row({ space: 6 }) {
            Text(item.noticeKind === 'error' ? '⚠' : '!')
              .fontSize(this.fs(13))
              .fontColor(item.noticeKind === 'error' ? '#F85749' : '#F0A020')
            Text(this.tr(item.text))
              .fontSize(this.fs(13))
              .fontWeight(FontWeight.Medium)
              .fontColor(item.noticeKind === 'error' ? '#F85749' : '#C88418')
              .textAlign(TextAlign.Start)
              .layoutWeight(1)
          }
          .alignItems(VerticalAlign.Top)
          if (item.reason.length > 0) {
            Text(this.tr(item.reason))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
              .textAlign(TextAlign.Start)
          }
          if (item.actionCommand.length > 0) {
            Button(this.tr('压缩上下文'))
              .height(30)
              .fontSize(this.fs(12))
              .padding({ left: 14, right: 14 })
              .backgroundColor(this.pal().chip)
              .fontColor(this.pal().text)
              .borderRadius(15)
              .enabled(!this.generating && !this.busy)
              .onClick(() => {
                this.runtime.sendPrompt(item.actionCommand);
              })
          }
        }
        .padding({ top: 10, bottom: 10, left: 14, right: 14 })
        .backgroundColor(this.pal().inputBg)
        .borderRadius(14)
        .border({ width: 1, color: item.noticeKind === 'error' ? 'rgba(248,87,73,0.35)' : 'rgba(240,160,32,0.35)' })
        .alignItems(HorizontalAlign.Start)
      }
      .width('88%')
      .constraintSize({ maxWidth: 780 })
      .justifyContent(FlexAlign.Start)
    }
    .width('100%')
  }

  /**
   * 跨智能体移交（handoff）卡片：来源 → 目标 + 轮数/改动文件 + 展开的上下文正文。
   * 默认展开，点标题行收起；正文很长时卡片内滚动，不把整条会话撑爆。
   */
  @Builder
  HandoffCard(item: ChatItem) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text('⇄')
          .fontSize(this.chatFs(13))
          .fontColor('#FFFFFF')
        Column({ space: 2 }) {
          Text(this.handoffTitle(item))
            .fontSize(this.chatFs(13))
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .maxLines(2)
          Row({ space: 6 }) {
            Text(this.handoffStats(item))
              .fontSize(this.chatFs(10))
              .fontColor('rgba(255,255,255,0.76)')
              .maxLines(1)
            if (this.handoffPreset(item).length > 0) {
              Text(this.handoffPreset(item))
                .fontSize(this.chatFs(9))
                .fontColor('#FFFFFF')
                .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                .backgroundColor('rgba(255,255,255,0.18)')
                .borderRadius(6)
            }
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Text(this.handoffOpen(item) ? '⌃' : '⌄')
          .fontSize(this.chatFs(13))
          .fontColor('rgba(255,255,255,0.85)')
          .padding({ left: 4, right: 2 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.toggleHandoff(item);
      })
      if (this.handoffOpen(item) && this.handoffBody(item).length > 0) {
        Scroll() {
          Text(this.handoffBody(item))
            .fontSize(this.chatFs(12))
            .lineHeight(this.chatLineHeight(this.chatFs(12)))
            .fontColor('rgba(255,255,255,0.92)')
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .constraintSize({ maxHeight: 240 })
        .width('100%')
        .padding(10)
        .backgroundColor('rgba(0,0,0,0.18)')
        .borderRadius(10)
        .scrollBar(BarState.Off)
      }
      // 信封里跟在 </handoff_context> 后面的才是「这次要做什么」，别把它吞掉
      if (this.handoffInstruction(item).length > 0) {
        Text(this.handoffInstruction(item))
          .fontSize(this.chatFs(15))
          .lineHeight(this.chatLineHeight(this.chatFs(15)))
          .fontColor('#FFFFFF')
          .textAlign(TextAlign.Start)
          .width('100%')
          .margin({ top: 2 })
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor('rgba(255,255,255,0.12)')
    .borderRadius(12)
    .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
    .alignItems(HorizontalAlign.Start)
  }

  /** 轻量 Markdown 渲染：代码块、标题、行内代码与粗体标记不再裸露。 */
  @Builder
  MarkdownText(text: string, streaming: boolean) {
    Column({ space: 5 }) {
      // key 里带上 imageVersion：图片解码完成/失败后重建这些行，否则会一直停在「图片加载中」。
      ForEach(markdownLines(streaming ? text + '▍' : text), (line: MdLine, index: number) => {
        if (line.tableHeader.length > 0) {
          Column({ space: 0 }) {
            Row({ space: 0 }) {
              ForEach(line.tableHeader, (cell: string, ci: number) => {
                Text(cell)
                  .fontSize(this.chatFs(12))
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.pal().text)
                  .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                  .layoutWeight(1)
                  .textAlign(TextAlign.Start)
              }, (cell: string, ci: number) => 'h:' + ci + ':' + cell)
            }
            .width('100%')
            .backgroundColor(this.pal().chip)
            ForEach(line.tableRows, (row: string[], ri: number) => {
              Row({ space: 0 }) {
                ForEach(row, (cell: string, ci: number) => {
                  Text(cell)
                    .fontSize(this.chatFs(12))
                    .fontColor(this.pal().text2)
                    .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                    .layoutWeight(1)
                    .textAlign(TextAlign.Start)
                }, (cell: string, ci: number) => 'c:' + ri + ':' + ci + ':' + cell)
              }
              .width('100%')
              .border({ width: { top: 0.5 }, color: this.pal().border })
            }, (row: string[], ri: number) => 'r:' + ri + ':' + row.join('|'))
          }
          .width('100%')
          .borderRadius(8)
          .border({ width: 1, color: this.pal().border })
          .clip(true)
        } else if (line.imageSrc.length > 0) {
          this.MdImage(line)
        } else if (line.codeLines.length > 0) {
          Column({ space: 0 }) {
            // 右上角：语言名 + 复制按钮（长按整块也能复制，但按钮更明确）
            Row({ space: 8 }) {
              Blank()
              if (line.codeLang.length > 0) {
                Text(line.codeLang)
                  .fontSize(this.fs(9))
                  .fontColor(this.pal().text3)
              }
              Text(this.tr('复制'))
                .fontSize(this.fs(10))
                .fontColor('#22D3EE')
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .backgroundColor('rgba(34,211,238,0.12)')
                .borderRadius(6)
                .onClick(() => {
                  const data: pasteboard.PasteData = pasteboard.createData(
                    pasteboard.MIMETYPE_TEXT_PLAIN,
                    line.codeLines.join(String.fromCharCode(10)));
                  pasteboard.getSystemPasteboard().setData(data).then(() => {
                    promptAction.showToast({ message: this.tr('已复制整段代码') });
                  }).catch(() => undefined);
                })
            }
            .width('100%')
            .padding({ right: 8, top: 5, bottom: 2 })
            Column({ space: 0 }) {
              ForEach(line.codeLines, (codeLine: string, ci: number) => {
                Text(codeLine.length > 0 ? codeLine : ' ')
                  .fontSize(this.chatFs(12))
                  .fontFamily('monospace')
                  .fontColor(this.pal().text2)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                  .copyOption(CopyOptions.LocalDevice)
              }, (codeLine: string, ci: number) => 'code:' + ci + ':' + codeLine)
            }
            .width('100%')
            .padding({ left: 8, right: 8, top: 6, bottom: 8 })
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .backgroundColor(this.pal().inputBg)
          .borderRadius(8)
          .clip(true)
          .gesture(LongPressGesture().onAction(() => {
            const data: pasteboard.PasteData = pasteboard.createData(
              pasteboard.MIMETYPE_TEXT_PLAIN, line.codeLines.join(String.fromCharCode(10)));
            pasteboard.getSystemPasteboard().setData(data).then(() => {
              promptAction.showToast({ message: this.tr('已复制整段代码') });
            }).catch(() => undefined);
          }))
        } else if (line.hr) {
          Divider()
            .strokeWidth(1)
            .color(this.pal().border)
            .width('100%')
            .margin({ top: 3, bottom: 3 })
        } else if (line.quote) {
          // 引用块：左侧 3vp 竖线 + 灰字（用 border-left，高度跟着内容走）
          Column() {
            this.MdInline(this.chatFs(14), FontWeight.Normal, this.pal().text2, line.spans)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 10, top: 2, bottom: 2 })
          .border({ width: { left: 3 }, color: this.pal().borderStrong })
        } else if (line.bullet) {
          Row({ space: 6 }) {
            Text('·')
              .fontSize(this.chatFs(15))
              .fontColor(this.pal().text3)
            this.MdInline(this.chatFs(15), FontWeight.Normal, this.pal().text, line.spans)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
        } else {
          this.MdInline(line.heading ? this.chatFs(17) : this.chatFs(15),
            line.heading ? FontWeight.Bold : FontWeight.Normal, this.pal().text, line.spans)
        }
      }, (line: MdLine, index: number) => index.toString() + ':' + this.imageVersion)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 助手交付文件卡：图标 + 文件名（有大小才显示）。
   * 点击直接走 routeFilePreview，大小留 0 由它自己 stat，不额外发 RPC。
   */
  /**
   * 助手交付文件卡：图标 + 文件名（有大小才显示）。
   * 点击直接走 routeFilePreview，大小留 0 由它自己 stat，不额外发 RPC。
   */
  @Builder
  MessageFileCards(text: string) {
    Column({ space: 8 }) {
      Text(this.tr('相关文件') + ' · ' + assistantFileCards(text).length)
        .fontSize(this.fs(10))
        .fontColor(this.pal().text3)
        .width('100%')
      ForEach(assistantFileCards(text), (card: ChatFileCard) => {
        Column() {
          Row({ space: 10 }) {
            // 类型角标：比 🔗 图标更像“文件卡”，一眼能分清 md / zip / pdf
            Text(this.fileExtBadge(card.name))
              .fontSize(this.fs(9))
              .fontWeight(FontWeight.Medium)
              .fontColor('#22D3EE')
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .backgroundColor('rgba(34,211,238,0.12)')
              .borderRadius(8)
            Column({ space: 2 }) {
              Text(card.name)
                .fontSize(this.fs(13))
                .fontColor(this.pal().text)
                .width('100%')
                .textAlign(TextAlign.Start)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.downloadCardPath === card.path
                ? (this.downloadWaitingUi
                  ? this.tr('连接中断，等待重连后继续')
                  : this.tr('正在下载') + ' ' + Math.round(Math.max(0, this.fileReadProgressUi) * 100) + '%')
                : (card.size > 0 ? sizeLabel(card.size) : this.tr('点击预览')))
                .fontSize(this.fs(10))
                .fontColor(this.downloadCardPath === card.path ? '#22D3EE' : this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            if (this.downloadCardPath === card.path && (this.fileReadProgressUi >= 0 || this.downloadWaitingUi)) {
              // 下载中：按钮原位显示百分比，卡片底部同时有一条细进度线
              Text(Math.round(Math.max(0, this.fileReadProgressUi) * 100) + '%')
                .fontSize(this.fs(11))
                .fontWeight(FontWeight.Medium)
                .fontColor('#22D3EE')
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .borderRadius(8)
                .backgroundColor('rgba(34,211,238,0.10)')
            } else if (this.downloadNoticeCardPath === card.path && this.downloadNotice.length > 0) {
              // 刚下完/失败：同一位置停留几秒，不用去别处找提示
              Text(this.downloadNoticeOk ? '✓ ' + this.tr('已保存') : '✗ ' + this.tr('失败'))
                .fontSize(this.fs(11))
                .fontColor(this.downloadNoticeOk ? '#34D399' : '#F85749')
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .borderRadius(8)
                .backgroundColor(this.downloadNoticeOk ? 'rgba(52,211,153,0.12)' : 'rgba(248,87,73,0.12)')
            } else {
              // 下载：把主机原文件原样读回来存到本机（不依赖预览，hap/zip 这类也能存）
              Text(this.tr('下载'))
                .fontSize(this.fs(11))
                .fontColor('#22D3EE')
                .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                .borderRadius(8)
                .backgroundColor('rgba(34,211,238,0.10)')
                .onClick(() => {
                  this.downloadHostFile(card.path, card.name);
                })
            }
            Text('›')
              .fontSize(this.fs(15))
              .fontColor(this.pal().text3)
          }
          .width('100%')
          .padding({ left: 10, right: 10, top: 10, bottom: 10 })
          if (this.downloadCardPath === card.path && (this.fileReadProgressUi >= 0 || this.downloadWaitingUi)) {
            Progress({
              value: Math.round(Math.max(0, this.fileReadProgressUi) * 100),
              total: 100,
              type: ProgressType.Linear
            })
              .width('100%')
              .height(2)
              .color('#22D3EE')
              .backgroundColor('rgba(34,211,238,0.18)')
          }
        }
        .width('100%')
        .backgroundColor(this.pal().card)
        .borderRadius(12)
        .border({ width: 1, color: this.pal().border })
        .shadow({ radius: 6, color: 'rgba(0,0,0,0.06)', offsetY: 2 })
        .clip(true)
        .onClick(() => {
          this.routeFilePreview(card.path, card.size);
        })
      }, (card: ChatFileCard) => card.path)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 行内片段渲染：一段文字里混排加粗/斜体/删除线/行内代码/链接。
   * 用 Text + Span 保证整段能正常换行；行内代码靠 textBackgroundStyle 上底色。
   */
  @Builder
  MdInline(size: number, weight: FontWeight, color: ResourceColor, spans: MdSpan[]) {
    Text() {
      ForEach(spans, (span: MdSpan, index: number) => {
        Span(span.text)
          .fontSize(span.code ? size - 1 : size)
          .fontFamily(span.code ? 'monospace' : '')
          .fontWeight(span.bold || span.code ? FontWeight.Medium : weight)
          .fontStyle(span.italic ? FontStyle.Italic : FontStyle.Normal)
          .fontColor(span.href.length > 0 ? this.pal().accent : color)
          .decoration({
            type: span.strike
              ? TextDecorationType.LineThrough
              : (span.href.length > 0 ? TextDecorationType.Underline : TextDecorationType.None),
            color: span.strike ? color : (span.href.length > 0 ? this.pal().accent : color)
          })
          .textBackgroundStyle({
            color: span.code ? this.pal().chip : '#00000000',
            radius: span.code ? 4 : 0
          })
          .onClick(() => {
            if (span.href.length > 0) {
              this.openMdTarget(span.href);
            }
          })
      }, (span: MdSpan, index: number) => 'sp' + index + ':' + span.text)
    }
    .fontSize(size)
    .lineHeight(this.chatLineHeight(size))
    .fontColor(color)
    .width('100%')
    .textAlign(TextAlign.Start)
    .wordBreak(WordBreak.BREAK_ALL)
    .copyOption(CopyOptions.LocalDevice)
  }

  /** 行内链接：网页交给系统浏览器，本地路径交给文件预览（图片/PDF/Office/Markdown 都能开）。 */
  private openMdTarget(target: string): void {
    if (target.startsWith('http://') || target.startsWith('https://')) {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      context.openLink(target).catch(() => {
        promptAction.showToast({ message: this.tr('无法打开链接') });
      });
      return;
    }
    // 本地文件链接（file://、盘符、/ 绝对路径、带扩展名的相对工作区路径）先解析：
    // 去掉 :行号 / #L 行号后缀，相对路径按当前会话 cwd 补齐，再走 App 内已有预览。
    const local: LocalFileLink | undefined = parseLocalFileLink(target);
    if (local !== undefined) {
      this.routeFilePreview(this.runtime.resolveLocalFilePath(local.path), 0);
      return;
    }
    // 解析不出来的（比如无扩展名的相对路径）沿用旧行为，直接把原文当路径。
    const path: string = target.startsWith('file://') ? target.substring(7) : target;
    this.routeFilePreview(path, 0);
  }

  /** 手指按下/滑动：光斑跟到触点，并按 180ms 淡入。 */
  private trackDockLight(event: TouchEvent): void {
    const touches: TouchObject[] = event.touches;
    if (event.type === TouchType.Down || event.type === TouchType.Move) {
      if (touches.length === 0) {
        return;
      }
      this.dockLightX = touches[0].x;
      this.dockLightY = touches[0].y;
      this.fadeDockLight(true);
      return;
    }
    // 抬手或被父级手势打断时先留一帧，别一按就灭
    if (this.dockLightHideTimer >= 0) {
      clearTimeout(this.dockLightHideTimer);
    }
    this.dockLightHideTimer = setTimeout(() => {
      this.dockLightHideTimer = -1;
      this.fadeDockLight(false);
    }, 260);
  }

  /** 鼠标悬停也用同一套光斑，桌面/2in1 上鼠标划过就能看到。 */
  private trackDockMouse(event: MouseEvent): void {
    if (event.action === MouseAction.Move || event.action === MouseAction.Press) {
      this.dockLightX = event.x;
      this.dockLightY = event.y;
      this.fadeDockLight(true);
      return;
    }
    if (event.action === MouseAction.Release) {
      this.fadeDockLight(false);
    }
  }

  private fadeDockLight(visible: boolean): void {
    if (visible && this.dockLightHideTimer >= 0) {
      clearTimeout(this.dockLightHideTimer);
      this.dockLightHideTimer = -1;
    }
    const target: number = visible ? 1 : 0;
    if (this.dockLightOpacity === target) {
      return;
    }
    this.getUIContext().animateTo({
      duration: visible ? 160 : 260,
      curve: Curve.EaseOut
    }, () => {
      this.dockLightOpacity = target;
    });
  }

  /** 点开图片：全屏查看，双指缩放 / 拖动 / 双击复位。 */
  private openPreview(src: string, title: string = ''): void {
    this.previewTitle = title.length > 0 ? title : (src.startsWith('data:')
      ? this.tr('图片预览')
      : src.substring(src.lastIndexOf('/') + 1));
    if (!(isRemoteImage(src) && parseHostImage(src) === undefined) && !this.images.has(src)) {
      // 慢链路下 300ms 定时器会落空，改成立即开、overlay 自己显示 loading
      this.loadMdImage(src);
    }
    this.previewSrc = src;
    this.previewScale = 1;
    this.previewOffsetX = 0;
    this.previewOffsetY = 0;
    this.previewActive = true;
  }

  /**
   * 把平移量夹在「放大后仍覆盖屏幕」的范围内。
   * 之前完全不夹：连续拖动会把图整张推出屏幕，看起来就像图丢了。
   */
  private previewClampOffset(): void {
    const maxX: number = Math.max(0, this.windowWidthVp * (this.previewScale - 1) / 2);
    const maxY: number = Math.max(0, this.windowHeightVp * (this.previewScale - 1) / 2);
    this.previewOffsetX = Math.min(maxX, Math.max(-maxX, this.previewOffsetX));
    this.previewOffsetY = Math.min(maxY, Math.max(-maxY, this.previewOffsetY));
  }

  private onPreviewPinchStart(): void {
    this.previewScaleStart = this.previewScale;
  }

  private onPreviewPinchUpdate(scale: number): void {
    this.previewScale = Math.min(6, Math.max(1, this.previewScaleStart * scale));
    this.previewClampOffset();
  }


  private onPreviewGestureEnd(): void {
    if (this.previewScale <= 1.02) {
      this.previewScale = 1;
      this.previewOffsetX = 0;
      this.previewOffsetY = 0;
      return;
    }
    this.previewClampOffset();
  }

  private onPreviewDoubleTap(): void {
    this.previewScale = this.previewScale > 1.05 ? 1 : 2.5;
    this.previewOffsetX = 0;
    this.previewOffsetY = 0;
  }

  /** 读一下 imageVersion，让预览层在图片解码完成后自动重建。 */
  private previewReady(): boolean {
    const version: number = this.imageVersion;
    return this.images.has(this.previewSrc);
  }

  /** 把当前预览的图存下来：data: URL 直接解码，本地路径走工作区读文件。 */
  private savePreviewImage(): void {
    const src: string = this.previewSrc;
    if (src.length === 0) {
      return;
    }
    const stamp: string = '' + Date.now();
    const name: string = 'dsh-image-' + stamp + '.png';
    const write = (bytes: Uint8Array): void => {
      saveBytesToUserPick(bytes, name).then((uri: string) => {
        if (uri.length > 0) {
          promptAction.showToast({ message: this.tr('已保存') });
        }
      }).catch((error: Error) => {
        promptAction.showToast({ message: this.tr('保存失败：') + error.message });
      });
    };
    if (src.startsWith('data:')) {
      const comma: number = src.indexOf(',');
      const base64: string = comma > 0 ? src.substring(comma + 1) : '';
      const helper: util.Base64Helper = new util.Base64Helper();
      write(helper.decodeSync(base64));
      return;
    }
    this.runtime.readFileBuffer(src).then((buffer: ArrayBuffer) => {
      write(new Uint8Array(buffer));
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('读取图片失败：') + error.message });
    });
  }

  @Builder
  ImagePreviewOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.92)')
        .onClick(() => {
          this.previewActive = false;
        })
      if (isRemoteImage(this.previewSrc) && parseHostImage(this.previewSrc) === undefined) {
        Image(this.previewSrc)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          .scale({ x: this.previewScale, y: this.previewScale })
          .translate({ x: this.previewOffsetX, y: this.previewOffsetY })
          .gesture(
            GestureGroup(GestureMode.Parallel,
              PinchGesture({ fingers: 2 })
                .onActionStart(() => { this.onPreviewPinchStart(); })
                .onActionUpdate((event: GestureEvent) => { this.onPreviewPinchUpdate(event.scale); })
                .onActionEnd(() => { this.onPreviewGestureEnd(); }),
              // 这个 Pan 不读 offset（拖动走 onTouch 的屏幕坐标增量），只负责「认领」手势：
              // 否则单指拖动会被下面的会话列表当成滚动吃掉，预览层只收到 Cancel。
              PanGesture()
                .onActionStart(() => { this.previewPanStartX = this.previewOffsetX; this.previewPanStartY = this.previewOffsetY; })
                .onActionUpdate((event: GestureEvent) => {
                  // 放大越多，手指同样的位移走过的「图片内容」越少，手感就越拖沓。
                  // 用 1.5 倍作为基准（那个倍数下手感已确认舒服），往上按倍数放大拖动速度，
                  // 封顶 3 倍，避免高倍时过于灵敏。
                  const gain: number = Math.min(PREVIEW_PAN_MAX_GAIN,
                    Math.max(1, this.previewScale / PREVIEW_PAN_REFERENCE_SCALE));
                  this.previewOffsetX = this.previewPanStartX + event.offsetX * gain;
                  this.previewOffsetY = this.previewPanStartY + event.offsetY * gain;
                  this.previewClampOffset();
                })
                .onActionEnd(() => {
                  this.previewClampOffset();
                }),
              TapGesture({ count: 2 })
                .onAction(() => { this.onPreviewDoubleTap(); })
            )
          )
      } else if (this.previewReady()) {
        Image(this.images.pixel(this.previewSrc))
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          .scale({ x: this.previewScale, y: this.previewScale })
          .translate({ x: this.previewOffsetX, y: this.previewOffsetY })
          .gesture(
            GestureGroup(GestureMode.Parallel,
              PinchGesture({ fingers: 2 })
                .onActionStart(() => { this.onPreviewPinchStart(); })
                .onActionUpdate((event: GestureEvent) => { this.onPreviewPinchUpdate(event.scale); })
                .onActionEnd(() => { this.onPreviewGestureEnd(); }),
              // 这个 Pan 不读 offset（拖动走 onTouch 的屏幕坐标增量），只负责「认领」手势：
              // 否则单指拖动会被下面的会话列表当成滚动吃掉，预览层只收到 Cancel。
              PanGesture()
                .onActionStart(() => { this.previewPanStartX = this.previewOffsetX; this.previewPanStartY = this.previewOffsetY; })
                .onActionUpdate((event: GestureEvent) => {
                  // 放大越多，手指同样的位移走过的「图片内容」越少，手感就越拖沓。
                  // 用 1.5 倍作为基准（那个倍数下手感已确认舒服），往上按倍数放大拖动速度，
                  // 封顶 3 倍，避免高倍时过于灵敏。
                  const gain: number = Math.min(PREVIEW_PAN_MAX_GAIN,
                    Math.max(1, this.previewScale / PREVIEW_PAN_REFERENCE_SCALE));
                  this.previewOffsetX = this.previewPanStartX + event.offsetX * gain;
                  this.previewOffsetY = this.previewPanStartY + event.offsetY * gain;
                  this.previewClampOffset();
                })
                .onActionEnd(() => {
                  this.previewClampOffset();
                }),
              TapGesture({ count: 2 })
                .onAction(() => { this.onPreviewDoubleTap(); })
            )
          )
      }
      if (!(isRemoteImage(this.previewSrc) && parseHostImage(this.previewSrc) === undefined) && !this.previewReady()) {
        Column({ space: 10 }) {
          LoadingProgress()
            .width(28)
            .height(28)
            .color('#22D3EE')
          Text(this.images.errorOf(this.previewSrc).length > 0
            ? this.tr('图片加载失败')
            : this.tr('图片加载中…'))
            .fontSize(this.fs(12))
            .fontColor('rgba(255,255,255,0.75)')
        }
        .hitTestBehavior(HitTestMode.None)
      }
      // 顶部：路径 + 关闭
      Row({ space: 10 }) {
        Text(this.previewTitle.length > 0 ? this.previewTitle : this.previewSrc)
          .fontSize(this.fs(11))
          .fontColor('rgba(255,255,255,0.75)')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.tr('保存'))
          .fontSize(this.fs(13))
          .fontColor('#FFFFFF')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor('rgba(255,255,255,0.18)')
          .borderRadius(14)
          .onClick(() => {
            this.savePreviewImage();
          })
        Text(this.tr('关闭'))
          .fontSize(this.fs(13))
          .fontColor('#FFFFFF')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor('rgba(255,255,255,0.18)')
          .borderRadius(14)
          .onClick(() => {
            this.previewActive = false;
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14 })
      .position({ x: 0, y: this.topInset + 8 })
    }
    .width('100%')
    .height('100%')
  }

  /** 消息里的图片：远端链接直接交给 Image；主机本地路径走 workspaceFiles/readBytes；Host loopback 图片走 loopback。 */
  @Builder
  MdImage(line: MdLine) {
    Column({ space: 4 }) {
      if (isRemoteImage(line.imageSrc) && parseHostImage(line.imageSrc) === undefined) {
        Image(line.imageSrc)
          .width('100%')
          .constraintSize({ maxHeight: 420 })
          .objectFit(ImageFit.Contain)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.openPreview(line.imageSrc);
          })
      } else if (this.images.has(line.imageSrc)) {
        Image(this.images.pixel(line.imageSrc))
          .width('100%')
          .constraintSize({ maxHeight: 420 })
          .objectFit(ImageFit.Contain)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.openPreview(line.imageSrc);
          })
      } else if (this.images.errorOf(line.imageSrc).length > 0) {
        Row({ space: 8 }) {
          Text('🖼')
            .fontSize(13)
          Column({ space: 2 }) {
            Text(t('图片加载失败'))
              .fontSize(12)
              .fontColor(this.pal().text2)
            Text(this.images.errorOf(line.imageSrc))
              .fontSize(10)
              .fontColor(this.pal().danger)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(line.imageSrc)
              .fontSize(10)
              .fontColor(this.pal().text3)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Text(t('重试'))
            .fontSize(11)
            .fontColor('#22D3EE')
            .onClick(() => {
              this.images.forget(line.imageSrc);
              this.loadMdImage(line.imageSrc);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .padding({ left: 10, right: 10, top: 10, bottom: 10 })
        .backgroundColor(this.pal().chip)
        .borderRadius(10)
      } else {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color('#22D3EE')
          Text(t('图片加载中…'))
            .fontSize(11)
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .padding(10)
        .backgroundColor(this.pal().chip)
        .borderRadius(10)
      }
      if (line.imageAlt.length > 0) {
        Text(line.imageAlt)
          .fontSize(10)
          .fontColor(this.pal().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .onAppear(() => {
      this.loadMdImage(line.imageSrc);
    })
  }

  /** 懒加载：主机本地路径走 readBytes；Host 127.0.0.1 图片走 loopback；真远端由 Image 自己拉。 */
  private loadMdImage(src: string): void {
    if (src.length === 0) {
      return;
    }
    const host: HostImageTarget | undefined = parseHostImage(src);
    if (host === undefined && isRemoteImage(src)) {
      return;
    }
    if (this.images.has(src) || this.images.isPending(src)) {
      return;
    }
    // 失败过的不要自动重试：重建会再次触发 onAppear，失败图会变成死循环；重试走「重试」按钮。
    if (this.images.errorOf(src).length > 0) {
      return;
    }
    // 按「每段 RPC 回来就重新计时」而不是一刀切总时长：弱网下分片传输慢是正常的，
    // 真正该判超时的是主机某一步彻底没响应（60 秒）。超时即取消底层 loopback 读取。
    const task: ImageLoad = new ImageLoad(() => {
      this.images.fail(src, this.tr('加载超时（Host 无响应）'));
      this.imageVersion = this.imageVersion + 1;
    });
    this.images.markPending(src, task);
    const load: Promise<string> = host !== undefined
      ? this.runtime.readHostImage(host.port, host.path, task)
      : this.runtime.readImageBase64(src);
    load.then((base64: string) => {
      // 这一步可能已经超时/被取消，progress() 会抛 LOOPBACK_CANCELLED 交给 catch 收尾。
      task.progress();
      if (base64.length === 0) {
        throw new Error('empty');
      }
      return decodeBase64Image(base64);
    }).then((pixel: PixelMap) => {
      if (task.settled) {
        return;
      }
      task.finish();
      this.images.put(src, pixel);
      this.imageVersion = this.imageVersion + 1;
    }).catch((error: Error) => {
      if (task.settled) {
        // 超时/页面离开已经处理过失败状态，这里只吞掉后续异常。
        return;
      }
      task.finish();
      logWarn('md image failed: ' + src + ' — ' + errorMessage(error));
      this.images.fail(src, errorMessage(error));
      this.imageVersion = this.imageVersion + 1;
    });
  }

  /** 会话行菜单：收藏 / 置顶 / 复制标题 / 复制为 Markdown / 归档或取消归档。 */
  private openSessionMenu(session: HarnessRemoteSession): void {
    ActionSheet.show({
    title: formatSessionTitle(session),
    message: session.cwd.length > 0 ? session.cwd : session.sessionId,
    sheets: [
      {
        title: this.runtime.isFavoriteSession(session.sessionId) ? this.tr('取消收藏') : this.tr('收藏'),
        action: () => {
          this.runtime.toggleFavoriteSession(session.sessionId);
        }
      },
      {
        title: this.isPinnedSession(session.sessionId)
          ? this.tr('取消置顶') : this.tr('置顶'),
        action: () => {
          this.runtime.togglePinSession(session.sessionId);
        }
      },
      {
        title: this.tr('复制标题'),
        action: () => {
          const data: pasteboard.PasteData = pasteboard.createData(
            pasteboard.MIMETYPE_TEXT_PLAIN, formatSessionTitle(session));
          pasteboard.getSystemPasteboard().setData(data).then(() => {
            promptAction.showToast({ message: this.tr('已复制标题') });
          }).catch(() => undefined);
        }
      },
      {
        title: this.tr('复制为 Markdown'),
        action: () => {
          this.closeDrawer();
          this.runtime.sessionMarkdownFor(session.sessionId).then((markdown: string) => {
            if (markdown.length === 0) {
              promptAction.showToast({ message: this.tr('这张会话还没有内容') });
              return;
            }
            const data: pasteboard.PasteData = pasteboard.createData(
              pasteboard.MIMETYPE_TEXT_PLAIN, markdown);
            pasteboard.getSystemPasteboard().setData(data).then(() => {
              promptAction.showToast({ message: this.tr('会话 Markdown 已复制') });
            }).catch(() => {
              promptAction.showToast({ message: this.tr('复制失败') });
            });
          }).catch(() => {
            promptAction.showToast({ message: this.tr('导出失败') });
          });
        }
      },
      {
        title: this.isArchivedSession(session.sessionId)
          ? this.tr('取消归档') : this.tr('归档会话'),
        action: () => {
          if (this.isArchivedSession(session.sessionId)) {
            this.runtime.unarchiveSession(session.sessionId);
          } else {
            this.runtime.archiveSession(session.sessionId);
          }
        }
      }
    ]
    });
  }

  /** PC 鼠标悬停时贴在气泡下方的快捷操作（复制 / 引用 / 分叉）。 */
  @Builder
  MessageQuickActions(item: ChatItem, alignEnd: boolean) {
    Row({ space: 6 }) {
      Text(this.tr('复制'))
        .fontSize(this.fs(10))
        .fontColor(this.pal().text3)
        .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        .backgroundColor(this.pal().chip)
        .borderRadius(7)
        .onClick(() => {
          const data: pasteboard.PasteData = pasteboard.createData(
            pasteboard.MIMETYPE_TEXT_PLAIN, item.text);
          pasteboard.getSystemPasteboard().setData(data).then(() => {
            promptAction.showToast({ message: this.tr('已复制') });
          }).catch(() => undefined);
        })
      if (item.text.length > 0) {
        Text(this.tr('引用'))
          .fontSize(this.fs(10))
          .fontColor(this.pal().text3)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.pal().chip)
          .borderRadius(7)
          .onClick(() => {
            const quoted: string = item.text.split('\n')
              .map((line: string) => '> ' + line).join('\n') + '\n\n';
            this.promptInput = quoted + this.promptInput;
            this.runtime.saveDraft(this.currentSessionId, this.promptInput);
            promptAction.showToast({ message: this.tr('已引用到输入框') });
          })
      }
      if (item.text.length > 0) {
        Text(this.tr('分享'))
          .fontSize(this.fs(10))
          .fontColor(this.pal().text3)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.pal().chip)
          .borderRadius(7)
          .onClick(() => {
            this.shareText(this.runtime.shareCardText(item));
          })
      }
      if (item.seq > 0 && this.runtime.currentSessionId.length > 0) {
        Text(this.tr('分叉'))
          .fontSize(this.fs(10))
          .fontColor(this.pal().text3)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.pal().chip)
          .borderRadius(7)
          .onClick(() => {
            this.runtime.forkCurrentSession(item.seq);
          })
      }
    }
    .width('100%')
    .justifyContent(alignEnd ? FlexAlign.End : FlexAlign.Start)
    .padding({ top: 2 })
  }

  /** 长按消息：复制正文 / 从这里分叉（分叉不再占用长按默认动作）。 */
  private offerMessageActions(item: ChatItem): void {
    this.messageActionText = item.text.length > 0 ? item.text : item.summary;
    this.messageActionKind = item.kind;
    this.messageActionSeq = item.seq;
    this.messageActionTime = item.timestamp;
    this.messageActionCode = extractCodeBlocks(item.text);
    // 用渲染层那一份（已按「长度+前 64 字符」去重）：item.images 里可能同时有本地预览
    // 和主机附件两份同一张图，直接拿来当待发送会变成两张。
    this.messageActionImages = this.messageImages(item);
    this.messageActionsOpen = true;
  }

  /**
   * 点开一个文件：PDF 交给系统 PDF Kit；Office 文档先让主机渲染成 PDF 再看；
   * 其它按文本预览。
   */
  /**
   * 按扩展名分流：文本/图片/PDF 才预览，Office 先探测主机能力，
   * 其它类型不读任何数据、只提示去电脑上打开。
   */
  /** 下载结束后的横幅提示：停留 8 秒，成功绿色、失败红色（另有一条系统 toast）。 */
  private showDownloadNotice(text: string, ok: boolean, cardPath: string = ''): void {
    this.downloadNotice = text;
    this.downloadNoticeOk = ok;
    this.downloadNoticeCardPath = cardPath;
    if (this.downloadNoticeTimer >= 0) {
      clearTimeout(this.downloadNoticeTimer);
    }
    this.downloadNoticeTimer = setTimeout(() => {
      this.downloadNoticeTimer = -1;
      this.downloadNotice = '';
      this.downloadNoticeCardPath = '';
    }, 8000);
  }

  /** 文件卡「下载」：按块读回主机字节，再用系统保存面板存到本机。 */
  private downloadHostFile(path: string, name: string): void {
    if (this.hostDownloadBusy) {
      promptAction.showToast({ message: this.tr('正在下载，请稍候') });
      return;
    }
    const label: string = name.length > 0 ? name : path.substring(path.lastIndexOf('/') + 1);
    this.hostDownloadBusy = true;
    this.downloadLabel = label;
    this.downloadCardPath = path;
    this.downloadNoticeCardPath = '';
    this.downloadNotice = '';
    LinkLog.write('download', 'start ' + label + ' path=' + path);
    promptAction.showToast({ message: this.tr('正在下载') + ' ' + label + '…', duration: 2000 });
    let context: common.UIAbilityContext | undefined = undefined;
    try {
      context = getContext(this) as common.UIAbilityContext;
    } catch (error) {
      context = undefined;
    }
    this.runtime.downloadFileBuffer(path).then((buffer: ArrayBuffer) => {
      LinkLog.write('download', 'read ' + label + ' bytes=' + buffer.byteLength);
      return saveBufferToDocument(label, buffer, context);
    }).then((uri: string) => {
      this.hostDownloadBusy = false;
      this.downloadLabel = '';
      this.downloadCardPath = '';
      LinkLog.write('download', 'done uri=' + uri);
      if (uri.length === 0) {
        this.showDownloadNotice(this.tr('已取消保存'), false, path);
        promptAction.showToast({ message: this.tr('已取消保存') });
        return;
      }
      this.showDownloadNotice(this.tr('已保存到本机') + '：' + label + '\n' + uri, true, path);
      promptAction.showToast({ message: this.tr('已保存到本机') + '\n' + label, duration: 3000 });
      this.runtime.notifyDownloadFinished(true, label, uri).catch(() => undefined);
    }).catch((error: Error) => {
      this.hostDownloadBusy = false;
      this.downloadLabel = '';
      this.downloadCardPath = '';
      LinkLog.write('download', 'failed ' + label + ': ' + errorMessage(error));
      this.showDownloadNotice(this.tr('下载失败') + '：' + errorMessage(error), false, path);
      promptAction.showToast({
        message: this.tr('下载失败') + '：' + errorMessage(error),
        duration: 4000
      });
      this.runtime.notifyDownloadFinished(false, label, errorMessage(error)).catch(() => undefined);
    });
  }

  private routeFilePreview(path: string, size: number): void {
    if (AppRuntime.isImagePath(path)) {
      this.previewImageFile(path);
      return;
    }
    const ext: string = AppRuntime.extOf(path);
    if (ext === 'pdf') {
      this.filePreviewOpen = true;
      this.openFilePreview(path);
      return;
    }
    if (ext === 'zip') {
      this.openZipPreview(path);
      return;
    }
    if (AppRuntime.isOfficePath(path)) {
      // 探测失败不阻塞：拿不到 officeKit 就按「不支持」提示
      this.runtime.officePreviewAvailable().then((ok: boolean) => {
        if (ok) {
          this.filePreviewOpen = true;
          this.openFilePreview(path);
          return;
        }
        const officeName: string = path.substring(path.lastIndexOf('/') + 1);
        promptAction.showToast({
          message: this.tr('这个类型暂不支持预览，请到电脑上打开') + '\n' + officeName,
          duration: 4000
        });
      }).catch(() => undefined);
      return;
    }
    if (AppRuntime.isTextPath(path)) {
      this.filePreviewOpen = true;
      this.openFilePreview(path);
      return;
    }
    // 其它类型：不读数据，给文件名 + 大小 + 指引
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    const sizeText: string = size > 0 ? AppRuntime.sizeText(size) : '';
    promptAction.showToast({
      message: this.tr('这个类型暂不支持预览，请到电脑上打开') + '\n' + name
        + (sizeText.length > 0 ? ' · ' + sizeText : ''),
      duration: 4000
    });
  }

  /** 图片文件：读字节拼成 data URL，走现有图片预览。 */
  private previewImageFile(path: string): void {
    this.resetPdfDocument();
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    this.runtime.readImagePreviewUrl(path).then((url: string) => {
      this.filePreviewOpen = true;
      this.openPreview(url, name);
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('图片预览失败：') + error.message });
    });
  }

  /** 打开 ZIP 目录预览：整块读进来，只解析中央目录。 */
  private openZipPreview(path: string): void {
    this.zipOpen = true;
    this.zipName = path.substring(path.lastIndexOf('/') + 1);
    this.zipEntryList = [];
    this.zipSummary = '';
    this.zipError = '';
    this.zipFilter = '';
    this.zipLoading = true;
    this.runtime.readFileBuffer(path).then((buffer: ArrayBuffer) => {
      const bytes: Uint8Array = new Uint8Array(buffer);
      const listing: ZipListing = listZip(bytes);
      this.zipEntryList = listing.entries;
      if (!listing.ok) {
        this.zipError = listing.encrypted
          ? this.tr('这个压缩包已加密，只能看到大小，无法列出内容')
          : (listing.error.length > 0 ? listing.error : this.tr('这个压缩包已加密，只能看到大小，无法列出内容'));
      } else {
        let unpacked: number = 0;
        for (const entry of listing.entries) {
          unpacked += entry.size;
        }
        this.zipSummary = listing.entries.length + this.tr(' 个文件 · 解压后 ') + zipSizeText(unpacked);
      }
    }).catch((error: Object) => {
      this.zipError = errorMessage(error);
    }).finally(() => {
      this.zipLoading = false;
    });
  }

  /** ZIP 目录浮层：只读列出条目，不做解压。 */
  @Builder
  ZipPreviewOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 2 }) {
          Text(this.zipName)
            .fontSize(this.fs(15))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.zipSummary.length > 0) {
            Text(this.zipSummary)
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .onClick(() => {
            this.zipOpen = false;
          })
      }
      .width('100%')

      if (this.zipLoading) {
        Row({ space: 8 }) {
          LoadingProgress().width(16).height(16).color('#22D3EE')
          Text(this.tr('读取压缩包…')).fontSize(this.fs(12)).fontColor(this.pal().text2)
        }
      } else if (this.zipError.length > 0) {
        Text(this.zipError)
          .fontSize(this.fs(12))
          .fontColor('#F5A623')
          .width('100%')
      } else {
        TextInput({ text: this.zipFilter, placeholder: this.tr('过滤文件名…') })
          .height(36)
          .width('100%')
          .fontSize(this.fs(12))
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 10, right: 10 })
          .onChange((value: string) => {
            this.zipFilter = value;
          })
        List({ space: 6 }) {
          ForEach(this.zipFilteredEntries(), (entry: ZipEntry) => {
            ListItem() {
              Row({ space: 8 }) {
                Text(entry.isDirectory ? 'E' : 'F')
                  .fontSize(this.fs(9))
                  .fontColor(entry.isDirectory ? '#F5B93F' : '#22D3EE')
                  .width(18)
                  .height(18)
                  .textAlign(TextAlign.Center)
                  .backgroundColor('rgba(34,211,238,0.10)')
                  .borderRadius(4)
                Text(entry.name)
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text)
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (entry.encrypted) {
                  Text(this.tr('加密'))
                    .fontSize(this.fs(9))
                    .fontColor('#F5A623')
                    .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                    .backgroundColor('rgba(245,166,35,0.14)')
                    .borderRadius(4)
                }
                if (!entry.isDirectory) {
                  Text(this.tr('压缩 ') + zipSizeText(entry.packedSize)
                    + this.tr(' / 原大小 ') + zipSizeText(entry.size))
                    .fontSize(this.fs(9))
                    .fontColor(this.pal().text3)
                }
              }
              .width('100%')
              .padding({ top: 4, bottom: 4 })
            }
          }, (entry: ZipEntry) => entry.name + ':' + entry.size)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Auto)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }

  /** 按过滤词筛条目（大小写不敏感）。 */
  private zipFilteredEntries(): ZipEntry[] {
    const keyword: string = this.zipFilter.trim().toLowerCase();
    if (keyword.length === 0) {
      return this.zipEntryList;
    }
    const out: ZipEntry[] = [];
    for (const entry of this.zipEntryList) {
      if (entry.name.toLowerCase().indexOf(keyword) >= 0) {
        out.push(entry);
      }
    }
    return out;
  }

  private openFilePreview(path: string): void {
    // 换一份文件先把上一份 PDF 放掉，别让渲染器一直被占
    this.resetPdfDocument();
    this.filePreviewStalled = false;
    this.previewProgressAt = Date.now();
    this.watchPreviewProgress();
    const lower: string = path.toLowerCase();
    const isOffice: boolean = AppRuntime.isOfficePath(path);
    const isPdf: boolean = lower.endsWith('.pdf');
    this.previewIsPdf = isPdf || isOffice;
    this.pdfError = '';
    if (!isPdf && !isOffice) {
      this.runtime.previewFile(path, this.runtime.browseScope);
      return;
    }
    if (isOffice) {
      this.runtime.filePreviewPath = path;
      this.runtime.filePreviewLoading = true;
      this.runtime.filePreviewError = '';
      this.runtime.notify();
      this.runtime.renderOfficePdfBuffer(path, this.runtime.browseScope).then((buffer: ArrayBuffer) => {
        this.loadPdfIntoViewer(buffer);
      }).catch((error: Error) => {
        this.pdfError = this.tr('主机没能渲染这个文档：') + error.message;
        this.runtime.filePreviewLoading = false;
        this.runtime.notify();
      });
      return;
    }
    this.runtime.filePreviewPath = path;
    this.runtime.filePreviewLoading = true;
    this.runtime.filePreviewError = '';
    this.runtime.notify();
    this.runtime.readFileBuffer(path, this.runtime.browseScope).then((buffer: ArrayBuffer) => {
      this.loadPdfIntoViewer(buffer);
    }).catch((error: Error) => {
      this.pdfError = error.message;
      this.runtime.filePreviewLoading = false;
      this.runtime.notify();
    });
  }

  /**
   * 打开新 PDF 前必须先释放上一份：PDFKit 规定「后续调用前要先 releaseDocument」，
   * 否则报 "The loaded document has not been freed."（任何 PDF 都打不开）。
   */
  private resetPdfDocument(): void {
    try {
      this.pdfController.releaseDocument();
    } catch (error) {
      // 还没有加载过文档时 release 会抛，忽略即可
    }
  }

  /** 把 PDF 字节交给阅读器：先释放旧文档，失败时区分「渲染器占用」和「文件取不到」。 */
  private loadPdfIntoViewer(buffer: ArrayBuffer): Promise<void> {
    this.resetPdfDocument();
    return this.pdfController.loadDocumentFromMemory(buffer).then(() => {
      this.runtime.filePreviewLoading = false;
      this.runtime.notify();
    }).catch((error: Error) => {
      const raw: string = error.message;
      this.pdfError = raw.indexOf('freed') >= 0
        ? this.tr('PDF 渲染器仍占用上一份文档（已尝试释放），请关掉预览重新打开')
        : this.tr('PDF 打开失败：') + raw;
      this.runtime.filePreviewLoading = false;
      this.runtime.notify();
    });
  }

  /** 关掉预览时把 PDF 文档也释放掉，别把内存和渲染器占着。 */
  private closeFilePreview(): void {
    this.filePreviewOpen = false;
    this.resetPdfDocument();
  }

  private copyActionText(): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.messageActionText);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      promptAction.showToast({ message: this.tr('已复制') });
    }).catch(() => {
      promptAction.showToast({ message: this.tr('复制失败') });
    });
  }

  /**
   * 助手正文消息体：心跳折叠 / 敏感打码 / 长文折叠 / Markdown + 文件卡。
   * 主会话 AssistantRow 与 Bot 会话（BotMessageRow）共用这一份；
   * streaming 由调用方给：主会话传 item.streaming，Bot 传 botLive（只借光标，不是流式）。
   */
  @Builder
  AssistantTextBody(item: ChatItem, streaming: boolean) {
    if (item.text.length > 0 && this.heartbeatBody(item).length > 0) {
      // 巡检心跳：默认只显示可读正文，标签原文折叠起来
      this.MarkdownText(this.heartbeatOpen(item) ? item.text : this.heartbeatBody(item),
        streaming)
      Text(this.heartbeatOpen(item) ? this.tr('收起巡检原文') : this.tr('查看巡检原文'))
        .fontSize(this.fs(11))
        .fontColor('#22D3EE')
        .padding({ top: 2, bottom: 2 })
        .onClick(() => {
          this.toggleHeartbeat(item);
        })
    } else if (item.text.length > 0) {
      // 敏感内容（Key/Token）默认打码，点一下看原文
      if (this.showsMaskedHint(item)) {
        Text(this.tr('已遮挡敏感内容 · 点此看原文'))
          .fontSize(this.fs(10))
          .fontColor('#22D3EE')
          .padding({ top: 2, bottom: 2 })
          .onClick(() => {
            this.revealedSecrets = this.revealedSecrets.concat([item.id]);
          })
      }
      // 长回复先折叠到 18 行，避免一条消息把整屏占满
      if (this.isLongCollapsed(item)) {
        this.MarkdownText(this.collapseText(this.bubbleText(item)), streaming)
        Text(this.tr('展开全文') + ' · ' + this.textLineCount(item.text) + this.tr(' 行'))
          .fontSize(this.fs(11))
          .fontColor('#22D3EE')
          .padding({ top: 2, bottom: 2 })
          .onClick(() => {
            this.expandedMessages = this.expandedMessages.concat([item.id]);
          })
      } else {
        this.MarkdownText(this.bubbleText(item), streaming)
      }
    }
    // 助手交付的本机文件：行内代码绝对路径 / markdown 本地链接，点卡开现有预览
    if (this.hasMessageFileCards(item)) {
      this.MessageFileCards(this.visibleFileCardText(item))
    }
  }

  @Builder
  AssistantRow(item: ChatItem) {
    Row() {
      // A definite-width inner row gives the bubble a hard wrap budget; the inner
      // Texts carry no percentage width so they can never stretch past the card.
      Row() {
        Column({ space: 6 }) {
          if (item.reasoning.length > 0) {
            Column({ space: 3 }) {
              Row({ space: 6 }) {
                Text(this.tr(this.reasoningActive(item) ? '思考中' : '思考'))
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                Text(this.reasoningOpen(item) ? this.tr('收起') : this.tr('展开'))
                  .fontSize(this.fs(10))
                  .fontColor('#22D3EE')
              }
              .width('100%')
              .accessibilityText(this.reasoningOpen(item)
                ? this.tr('收起思考过程') : this.tr('展开思考过程'))
              .onClick(() => {
                this.toggleReasoning(item);
              })
              // 只要这轮还在跑、正文还没出来，就滚（item.streaming 有时比 generating 晚一拍，
              // 只认 streaming 会出现「思考不动」；两个条件取或更稳）
              // 只要这轮还在跑、有思考文本，就用「解码」效果展示；不再要求正文为空
              // （正文往往一开始就有几个字，旧条件会立刻退回静态文本，看起来就是“不动”）
              if ((item.streaming || this.generating) && item.reasoning.length > 0
                && this.runtime.thinkAnim) {
                // 正在思考、还没出正文：黑客帝国式「字符雨」——字符随机跳动，
                // 中间偶尔露出真实思考里的词，比机械横滚更像在运算。
                Column({ space: 1 }) {
                  // 直接读数组元素，不用 ForEach：ForEach 按 key 复用，
                  // key 固定为 rain:0/1 时内容变化不会重绘（这就是之前“文字不动”的真因）
                  Text(this.thinkingRain.length > 0 ? this.thinkingRain[0] : '')
                    .fontSize(this.fs(11))
                    .fontColor('#22D3EE')
                    .fontFamily('monospace')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Clip })
                    .width('100%')
                  Text(this.thinkingRain.length > 1 ? this.thinkingRain[1] : '')
                    .fontSize(this.fs(11))
                    .fontColor('rgba(34,211,238,0.55)')
                    .fontFamily('monospace')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Clip })
                    .width('100%')
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
              } else if (this.reasoningOpen(item)) {
                Text(item.reasoning)
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text2)
                  .maxLines(400)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textAlign(TextAlign.Start)
              } else {
                // 默认折叠：只留一行预览，点「展开」才看全文（外观沿用宽屏透明底 + 左侧色条）。
                Text(this.reasoningPreview(item.reasoning))
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text3)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textAlign(TextAlign.Start)
                  .width('100%')
              }
            }
            .width('100%')
            .padding({ left: 10, right: 8, top: 4, bottom: 4 })
            .backgroundColor(Color.Transparent)
            .borderRadius(8)
            .border({ width: { left: 2 }, color: 'rgba(34,211,238,0.35)' })
            .alignItems(HorizontalAlign.Start)
          }
          this.AssistantTextBody(item, item.streaming)
          if (item.timestamp > 0) {
            Row({ space: 8 }) {
              Text(formatClock(item.timestamp))
                .fontSize(this.fs(10))
                .fontColor(this.pal().text3)
              // 复制回复：不只在长按菜单里，正文下方直接给一个（手机上尤其有用）
              if (item.text.length > 0 && !item.streaming) {
                Text(this.tr('复制回复'))
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                  .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  .backgroundColor(this.pal().chip)
                  .borderRadius(6)
                  .onClick(() => {
                    const data: pasteboard.PasteData = pasteboard.createData(
                      pasteboard.MIMETYPE_TEXT_PLAIN, item.text);
                    pasteboard.getSystemPasteboard().setData(data).then(() => {
                      promptAction.showToast({ message: this.tr('已复制回复') });
                    }).catch(() => undefined);
                  })
              }
            }
          }
          if (item.streaming && item.text.length === 0 && item.reasoning.length === 0) {
            Row({ space: 8 }) {
              LoadingProgress()
                .width(14)
                .height(14)
                .color('#22D3EE')
              Text('正在思考…')
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
            }
          }
        }
        .padding({ top: 12, bottom: 12, left: 16, right: 16 })
        .backgroundColor(this.chatBubbleSurface())
        .borderRadius(16)
        .border({ width: 1,
          color: this.hoverMessageId === item.id ? this.pal().borderStrong : this.pal().border })
        .alignItems(HorizontalAlign.Start)
        .gesture(LongPressGesture().onAction(() => {
          this.offerMessageActions(item);
        }))
        .onMouse((event: MouseEvent) => {
          if (event.action === MouseAction.Press && event.button === MouseButton.Right) {
            this.offerMessageActions(item);
          }
        })
        .onHover((isHover: boolean) => {
          this.hoverMessageId = isHover ? item.id : '';
        })
      }
      .width('88%')
      .constraintSize({ maxWidth: 780 })
      .justifyContent(FlexAlign.Start)
      if (this.hoverMessageId === item.id) {
        this.MessageQuickActions(item, false)
      }
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
  }

  /** 消息操作：底部面板，带原文预览和图标行，替代黑白的系统 ActionSheet。 */
  @Builder
  MessageActionRow(icon: string, label: string, danger: boolean, action: () => void) {
    Row({ space: 12 }) {
      Text(icon)
        .fontSize(this.fs(14))
        .width(22)
        .textAlign(TextAlign.Center)
        .fontColor(danger ? '#F85749' : '#22D3EE')
      Text(label)
        .fontSize(this.fs(14))
        .fontColor(danger ? '#F85749' : this.pal().text)
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 11, bottom: 11 })
    .backgroundColor(this.pal().card)
    .borderRadius(12)
    .border({ width: 1, color: danger ? 'rgba(248,87,73,0.35)' : this.pal().border })
    .onClick(() => {
      action();
    })
  }

  @Builder
  MessageActionsOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.messageActionsOpen = false;
        })
      Column({ space: 8 }) {
        Row() {
          Column({ space: 1 }) {
            Text(this.tr('消息操作'))
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
            Text((this.messageActionKind === 'user' ? this.tr('你发送的消息') : this.tr('助手回复'))
              + (this.messageActionTime > 0 ? '  ·  ' + formatClock(this.messageActionTime) : ''))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.messageActionsOpen = false;
            })
        }
        .width('100%')

        // 原文预览：两行就够，让人确认点的是哪条
        if (this.messageActionText.length > 0) {
          Text(this.messageActionText)
            .fontSize(this.fs(12))
            .fontColor(this.pal().text2)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .padding({ left: 12, right: 12, top: 10, bottom: 10 })
            .backgroundColor(this.pal().inputBg)
            .borderRadius(12)
            .border({ width: { left: 3 }, color: 'rgba(34,211,238,0.55)' })
        }

        this.MessageActionRow('⧉', this.tr('复制文本'), false, () => {
          this.copyActionText();
          this.messageActionsOpen = false;
        })
        if (this.messageActionCode.length > 0) {
          this.MessageActionRow('{}', this.tr('复制代码块'), false, () => {
            const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.messageActionCode);
            pasteboard.getSystemPasteboard().setData(data).then(() => {
              promptAction.showToast({ message: this.tr('已复制代码') });
            }).catch(() => undefined);
            this.messageActionsOpen = false;
          })
        }
        if (this.messageActionImages.length > 0) {
          this.MessageActionRow('🖼', this.tr('图片加入待发送'), false, () => {
            const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
            const bodies: string[] = this.messageActionImages.slice();
            this.messageActionsOpen = false;
            const tasks: Promise<PickedImage | undefined>[] = [];
            for (const body of bodies) {
              tasks.push(pickedImageFromBase64(body, context.filesDir));
            }
            Promise.all(tasks).then((list: Array<PickedImage | undefined>) => {
              const accepted: PickedImage[] = [];
              for (const one of list) {
                if (one !== undefined) {
                  accepted.push(one);
                }
              }
              if (accepted.length === 0) {
                promptAction.showToast({ message: this.tr('这张图读不出来') });
                return;
              }
              this.appendPendingImages(accepted);
              promptAction.showToast({ message: this.tr('图片已加入待发送') });
            }).catch(() => undefined);
          })
        }
        this.MessageActionRow('❝', this.tr('引用到输入框'), false, () => {
          const quoted: string = this.messageActionText.split('\n')
            .map((line: string) => '> ' + line).join('\n') + '\n\n';
          this.promptInput = quoted + this.promptInput;
          this.runtime.saveDraft(this.currentSessionId, this.promptInput);
          this.messageActionsOpen = false;
        })
        if (this.messageActionSeq > 0 && this.runtime.currentSessionId.length > 0) {
          this.MessageActionRow('⑂', this.tr('从这里分叉'), false, () => {
            this.runtime.forkCurrentSession(this.messageActionSeq);
            this.messageActionsOpen = false;
          })
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 360 })
      .padding({ left: 14, right: 14, top: 12, bottom: 16 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 文本文件预览：主机上读回来直接显示，二进制给提示。 */
  @Builder
  FilePreviewOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.closeFilePreview();
        })
      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.filePreviewPathUi.substring(this.filePreviewPathUi.lastIndexOf('/') + 1))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.pal().text)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.filePreviewPathUi)
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          if (this.previewIsPdf && this.pdfError.length === 0) {
            Text(this.pdfFullscreen ? this.tr('还原') : this.tr('全屏'))
              .fontSize(this.fs(12))
              .fontColor('#22D3EE')
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor('rgba(34,211,238,0.10)')
              .borderRadius(9)
              .onClick(() => {
                this.pdfFullscreen = !this.pdfFullscreen;
              })
          }
          Text('关闭')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor(this.pal().chip)
            .borderRadius(9)
            .onClick(() => {
              this.closeFilePreview();
            })
        }
        .width('100%')

        if (this.filePreviewLoadingUi && this.filePreviewStalled) {
          Column({ space: 8 }) {
            Text(this.tr('读取超时：主机 3 秒没有返回数据'))
              .fontSize(this.fs(12))
              .fontColor('#F85749')
            Row({ space: 10 }) {
              Text(this.tr('重试'))
                .fontSize(this.fs(12))
                .fontColor('#22D3EE')
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor('rgba(34,211,238,0.12)')
                .borderRadius(9)
                .onClick(() => {
                  this.openFilePreview(this.filePreviewPathUi);
                })
              Text(this.tr('关闭'))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text3)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(this.pal().chip)
                .borderRadius(9)
                .onClick(() => { this.closeFilePreview(); })
            }
          }
          .padding({ top: 12, bottom: 12 })
        } else if (this.filePreviewLoadingUi) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(16)
              .height(16)
              .color('#22D3EE')
            Text(this.fileReadProgressUi >= 0
              ? this.tr('读取中…') + ' ' + Math.round(this.fileReadProgressUi * 100) + '%'
              : this.tr('读取中…'))
              .fontSize(this.fs(12))
              .fontColor(this.pal().text2)
          }
          .padding({ top: 12, bottom: 12 })
        } else if (this.previewIsPdf && this.pdfError.length === 0) {
          PdfView({
            controller: this.pdfController,
            pageLayout: pdfService.PageLayout.LAYOUT_SINGLE,
            isContinuous: true,
            showScroll: true,
            pageFit: pdfService.PageFit.FIT_WIDTH
          })
            .width('100%')
            .height(this.pdfFullscreen
              ? '100%'
              : (this.windowHeightVp > 0 ? this.windowHeightVp * 0.62 : 420))
            .borderRadius(this.pdfFullscreen ? 0 : 12)
        } else if (this.previewIsPdf && this.pdfError.length > 0) {
          Text(this.tr('PDF 打开失败：') + this.pdfError)
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .padding({ top: 12, bottom: 12 })
        } else if (this.filePreviewErrorUi.length > 0) {
          Text(this.filePreviewErrorUi)
            .fontSize(this.fs(12))
            .fontColor('#F85749')
            .padding({ top: 12, bottom: 12 })
        } else {
          Scroll() {
            Text(this.filePreviewTextUi)
              .fontSize(this.fs(11))
              .fontColor(this.pal().text)
              .fontFamily('monospace')
              .width('100%')
              .textAlign(TextAlign.Start)
              .copyOption(CopyOptions.LocalDevice)
          }
          .width('100%')
          .scrollable(ScrollDirection.Vertical)
          .scrollBar(BarState.Auto)
          .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.62 : 420 })
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 620 })
      .padding({ left: 16, right: 16, top: 14, bottom: 20 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
  }

  /** 主机详情：把 server 上报的字段摊开，指纹/ID 可以一键复制。 */
  @Builder
  DeviceDetailOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.deviceDetailId = '';
        })
      Column({ space: 10 }) {
        Row() {
          Column({ space: 2 }) {
            Text(this.deviceDetailName())
              .fontSize(this.fs(16))
              .fontWeight(FontWeight.Bold)
              .fontColor(this.pal().text)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.deviceDetailOnlineLabel())
              .fontSize(this.fs(11))
              .fontColor(this.deviceDetailOnline() ? '#34D399' : this.pal().text3)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(this.fs(15))
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.deviceDetailId = '';
            })
        }
        .width('100%')

        this.DetailRow(this.tr('平台'), this.deviceDetailField('platform'))
        this.DetailRow(this.tr('主机版本'), this.deviceDetailField('harnessVersion'))
        this.DetailRow(this.tr('客户端版本'), this.deviceDetailField('clientVersion'))
        this.DetailRow(this.tr('最后在线'), this.deviceDetailLastSeen())
        this.DetailRow(this.tr('设备 ID'), this.deviceDetailId)
        this.DetailRow(this.tr('公钥指纹'), this.deviceDetailFingerprint())

        Text(this.tr('复制全部'))
          .fontSize(this.fs(13))
          .fontColor('#FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
          .borderRadius(12)
          .onClick(() => {
            this.copyDeviceDetail();
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  DetailRow(label: string, value: string) {
    Row({ space: 10 }) {
      Text(label)
        .fontSize(this.fs(11))
        .fontColor(this.pal().text3)
        .width(76)
      Text(value.length > 0 ? value : '—')
        .fontSize(this.fs(12))
        .fontColor(this.pal().text2)
        .fontFamily('monospace')
        .layoutWeight(1)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor(this.pal().inputBg)
    .borderRadius(10)
  }

  /** 新建工作区：主机侧只认绝对路径，名称留空就用路径末段。 */
  /** 定时任务：列表 / 投递历史 / 删除；创建走会话里的官方 schedule_create 工具。 */
  @Builder
  SchedulesOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.55)')
        .onClick(() => {
          this.schedulesOpen = false;
        })
      Column({ space: 10 }) {
        Row({ space: 10 }) {
          Text(this.tr('定时任务'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          if (this.runtime.schedulesLoading) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color('#22D3EE')
          }
          Blank()
          Text(this.tr('刷新'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .onClick(() => {
              this.runtime.loadSchedules();
            })
          Text(this.tr('收起'))
            .fontSize(this.fs(13))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 2, top: 6, bottom: 6 })
            .onClick(() => {
              this.schedulesOpen = false;
            })
        }
        .width('100%')
        Scroll() {
          Column({ space: 8 }) {
            if (!this.runtime.schedulesSupported) {
              Text(this.tr('这台主机没有开启定时任务'))
                .fontSize(this.fs(13))
                .fontColor(this.pal().text2)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.tr('Host 侧的 Remote 插件没有导出 schedule/* 端点，升级插件后这里会自动出现列表。'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
            } else if (this.runtime.schedules.length === 0) {
              Text(this.tr('还没有定时任务'))
                .fontSize(this.fs(13))
                .fontColor(this.pal().text2)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.tr('新建要在会话里说一句，由主机上的 agent 用 schedule_create 工具创建（协议不开放客户端直接创建）。'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.tr('填入示例：每天 9 点跑一次巡检，结果发到这个会话'))
                .fontSize(this.fs(12))
                .fontColor('#22D3EE')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .backgroundColor('rgba(34,211,238,0.10)')
                .borderRadius(10)
                .onClick(() => {
                  this.promptInput = this.tr('每天 9 点跑一次巡检，结果发到这个会话');
                  this.runtime.saveDraft(this.currentSessionId, this.promptInput);
                  this.schedulesOpen = false;
                  promptAction.showToast({ message: this.tr('已填入输入框，发送即可让 agent 创建') });
                })
            }
            ForEach(this.runtime.schedules, (schedule: HarnessSchedule) => {
              Column({ space: 6 }) {
                Row({ space: 8 }) {
                  Text(schedule.title.length > 0 ? schedule.title : schedule.id)
                    .fontSize(this.fs(13))
                    .fontColor(this.pal().text)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  if (schedule.inactive) {
                    Text(this.tr('已停用'))
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                      .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                      .backgroundColor(this.pal().inputBg)
                      .borderRadius(5)
                  }
                }
                .width('100%')
                Text(this.scheduleSummary(schedule))
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text2)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Row({ space: 8 }) {
                  Text(this.tr('历史'))
                    .fontSize(this.fs(11))
                    .fontColor('#22D3EE')
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .onClick(() => {
                      this.runtime.loadScheduleHistory(schedule);
                    })
                  Text(this.tr('删除'))
                    .fontSize(this.fs(11))
                    .fontColor('#F85749')
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .onClick(() => {
                      this.runtime.deleteSchedule(schedule);
                    })
                  Blank()
                }
                .width('100%')
                if (this.runtime.scheduleHistoryId === schedule.id
                  && this.runtime.scheduleHistory.length > 0) {
                  Column({ space: 2 }) {
                    ForEach(this.runtime.scheduleHistory, (delivery: HarnessScheduleDelivery) => {
                      Text(formatSessionTime(delivery.deliveredAt) + ' · '
                        + (delivery.status.length > 0 ? delivery.status : '投递'))
                        .fontSize(this.fs(10))
                        .fontColor(this.pal().text3)
                        .width('100%')
                        .textAlign(TextAlign.Start)
                    }, (delivery: HarnessScheduleDelivery) => delivery.id + delivery.deliveredAt)
                  }
                  .width('100%')
                }
              }
              .width('100%')
              .padding(10)
              .backgroundColor(this.pal().inputBg)
              .borderRadius(12)
              .border({ width: 1, color: this.pal().border })
              .alignItems(HorizontalAlign.Start)
            }, (schedule: HarnessSchedule) => schedule.id + schedule.inactive)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Auto)
      }
      .width('100%')
      .height('66%')
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 340 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 一条定时任务的一行摘要：类型 + 下次时间 + 上次投递。 */
  private scheduleSummary(schedule: HarnessSchedule): string {
    const parts: string[] = [];
    parts.push(schedule.kind.length > 0 ? schedule.kind : '定时');
    if (schedule.expression.length > 0) {
      parts.push(schedule.expression);
    }
    if (schedule.scheduledAt > 0) {
      parts.push(this.tr('下次 ') + formatSessionTime(schedule.scheduledAt));
    }
    if (schedule.lastDeliveredAt > 0) {
      parts.push(this.tr('上次 ') + formatSessionTime(schedule.lastDeliveredAt));
    }
    return parts.join(' · ');
  }

  /** 配色选择：10 套预设（0 默认 + 9 套），每行一个色块 + 名称，点一下立即生效。 */
  @Builder
  TintPickerOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.45)')
        .onClick(() => {
          this.tintPickerOpen = false;
        })
      Column({ space: 6 }) {
        Row() {
          Text(this.tr('配色'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.tr('收起'))
            .fontSize(this.fs(13))
            .fontColor(this.pal().accent)
            .padding({ left: 8, right: 2, top: 6, bottom: 6 })
            .onClick(() => {
              this.tintPickerOpen = false;
            })
        }
        .width('100%')
        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.tintList(), (tint: number) => {
              Row({ space: 10 }) {
                // 色块就是这个预设的强调色，选哪套一眼能看出来
                Column()
                  .width(18)
                  .height(18)
                  .borderRadius(9)
                  .backgroundColor(tintAccent(tint))
                  .border({ width: 1, color: this.pal().borderStrong })
                Text(this.tintName(tint))
                  .fontSize(this.fs(14))
                  .fontColor(this.pal().text)
                Blank()
                if (this.uiThemeTint === tint) {
                  Text('✓')
                    .fontSize(this.fs(14))
                    .fontColor(this.pal().accent)
                }
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 9, bottom: 9 })
              .backgroundColor(this.uiThemeTint === tint ? this.pal().inputBg : Color.Transparent)
              .borderRadius(12)
              .onClick(() => {
                this.tapHaptic();
                this.uiThemeTint = tint;
                this.runtime.setThemeTint(tint);
              })
            }, (tint: number) => 'tint-' + tint)
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: 420 })
        .scrollBar(BarState.Off)
        .width('100%')
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 340 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 配色面板要列的 10 套预设（0 默认 + 9 套）。 */
  private tintList(): number[] {
    const out: number[] = [];
    for (let i = 0; i < TINT_COUNT; i++) {
      out.push(i);
    }
    return out;
  }

  private tintName(tint: number): string {
    if (tint === 1) {
      return this.tr('深海');
    }
    if (tint === 2) {
      return this.tr('森林');
    }
    if (tint === 3) {
      return this.tr('暖沙');
    }
    if (tint === 4) {
      return this.tr('玫紫');
    }
    if (tint === 5) {
      return this.tr('靛蓝');
    }
    if (tint === 6) {
      return this.tr('石墨');
    }
    if (tint === 7) {
      return this.tr('青瓷');
    }
    if (tint === 8) {
      return this.tr('琥珀');
    }
    if (tint === 9) {
      return this.tr('樱粉');
    }
    return this.tr('默认');
  }

  /** 聊天排版：字号（小/标准/大）与行距（紧凑/标准/宽松）两组独立预设，点完立即重排。 */
  @Builder
  TypographyOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.45)')
        .onClick(() => {
          this.typographyOpen = false;
        })
      Column({ space: 12 }) {
        Row() {
          Text(this.tr('聊天排版'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.tr('完成'))
            .fontSize(this.fs(13))
            .fontColor(this.pal().accent)
            .padding({ left: 8, right: 2, top: 6, bottom: 6 })
            .onClick(() => {
              this.typographyOpen = false;
            })
        }
        .width('100%')
        // 字号
        Column({ space: 6 }) {
          Text(this.tr('字号'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
          Row({ space: 8 }) {
            ForEach([0, 1, 2], (step: number) => {
              Text(step === 0 ? this.tr('小') : (step === 2 ? this.tr('大') : this.tr('标准')))
                .fontSize(this.fs(13))
                .fontColor(this.uiChatFontStep === step ? '#FFFFFF' : this.pal().text2)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .padding({ top: 9, bottom: 9 })
                .backgroundColor(this.uiChatFontStep === step ? this.pal().accent2 : this.pal().chip)
                .borderRadius(10)
                .border({ width: 1, color: this.uiChatFontStep === step ? this.pal().accent2 : this.pal().border })
                .onClick(() => {
                  this.tapHaptic();
                  this.uiChatFontStep = step;
                  this.runtime.setChatFontStep(step);
                })
            }, (step: number) => 'chatfont-' + step)
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        // 行距
        Column({ space: 6 }) {
          Text(this.tr('行距'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
          Row({ space: 8 }) {
            ForEach([0, 1, 2], (step: number) => {
              Text(step === 0 ? this.tr('紧凑') : (step === 2 ? this.tr('宽松') : this.tr('标准')))
                .fontSize(this.fs(13))
                .fontColor(this.uiChatLeadingStep === step ? '#FFFFFF' : this.pal().text2)
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .padding({ top: 9, bottom: 9 })
                .backgroundColor(this.uiChatLeadingStep === step ? this.pal().accent2 : this.pal().chip)
                .borderRadius(10)
                .border({ width: 1, color: this.uiChatLeadingStep === step ? this.pal().accent2 : this.pal().border })
                .onClick(() => {
                  this.tapHaptic();
                  this.uiChatLeadingStep = step;
                  this.runtime.setChatLeadingStep(step);
                })
            }, (step: number) => 'chatlead-' + step)
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        // 预览：所见即所得，改完不用退出去看
        Column({ space: 0 }) {
          Text(this.tr('回复预览'))
            .fontSize(this.fs(9))
            .fontColor(this.pal().text3)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(this.tr('这一段用来预览聊天字号与行距，调好再返回会话。'))
            .fontSize(this.chatFs(15))
            .lineHeight(this.chatLineHeight(this.chatFs(15)))
            .fontColor(this.pal().text)
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .width('100%')
        .padding(12)
        .backgroundColor(this.pal().inputBg)
        .borderRadius(12)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .constraintSize({ maxWidth: 480 })
      .padding({ left: 20, right: 20, top: 16, bottom: 22 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 连接详情：传输路径 / 握手耗时 / 测延迟 / 回落原因（点顶栏传输徽标打开）。 */
  @Builder
  LinkDetailOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.45)')
        .onClick(() => {
          this.linkDetailOpen = false;
        })
      Column({ space: 10 }) {
        Row({ space: 10 }) {
          Text(this.tr('连接详情'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.runtime.latencyTesting ? this.tr('测量中…') : this.tr('测延迟'))
            .fontSize(this.fs(12))
            .fontColor(this.runtime.latencyTesting ? this.pal().text3 : '#22D3EE')
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .onClick(() => {
              if (!this.runtime.latencyTesting) {
                this.runtime.measureLatency();
              }
            })
          Text(this.tr('收起'))
            .fontSize(this.fs(13))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 2, top: 6, bottom: 6 })
            .onClick(() => {
              this.linkDetailOpen = false;
            })
        }
        .width('100%')
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.runtime.connectionDetailLines(), (line: string) => {
              Text(line)
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
                .width('100%')
                .textAlign(TextAlign.Start)
            }, (line: string) => line)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Auto)
      }
      .width('100%')
      .constraintSize({ maxHeight: '56%' })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 单个插件的设置：布尔点一下即存，其余用一行输入框编辑后保存。 */
  @Builder
  PluginFormOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.pluginFormTitle)
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .onClick(() => {
            this.pluginFormOpen = false;
          })
      }
      .width('100%')

      List({ space: 8 }) {
        ForEach(this.pluginFormFields, (field: PluginSettingField) => {
          ListItem() {
            Column({ space: 6 }) {
              Row({ space: 8 }) {
                Text(field.key)
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text)
                  .layoutWeight(1)
                Text(field.value)
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text3)
                  .maxLines(1)
                  .constraintSize({ maxWidth: 180 })
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .onClick(() => {
                if (field.kind === 'boolean') {
                  this.savePluginField(field, field.value === 'true' ? 'false' : 'true');
                  return;
                }
                this.pluginFormEditing = field.key;
                this.pluginFormDraft = field.value;
              })
              if (field.description.length > 0) {
                Text(field.description)
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                  .maxLines(2)
              }
              if (this.pluginFormEditing === field.key) {
                Row({ space: 8 }) {
                  TextInput({ text: this.pluginFormDraft, placeholder: this.tr('新值') })
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(this.fs(12))
                    .backgroundColor(this.pal().inputBg)
                    .fontColor(this.pal().text)
                    .borderRadius(8)
                    .padding({ left: 10, right: 10 })
                    .onChange((value: string) => {
                      this.pluginFormDraft = value;
                    })
                  Text(this.tr('保存'))
                    .fontSize(this.fs(12))
                    .fontColor('#22D3EE')
                    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                    .onClick(() => {
                      this.savePluginField(field, this.pluginFormDraft);
                    })
                }
                .width('100%')
              }
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.pal().card)
            .borderRadius(14)
            .border({ width: 1, color: this.pal().border })
            .alignItems(HorizontalAlign.Start)
          }
        }, (field: PluginSettingField) => 'field:' + field.key + ':' + this.pluginFormEditing + ':' + field.value)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }

  /** DS-Bot 设置（只读）：模型供应商、连接器、密钥名、IM、当前 Bot 的记忆。 */
  @Builder
  BotSettingsOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.tr('DS-Bot 设置'))
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
        Blank()
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.botSettingsOpen = false;
          })
      }
      .width('100%')

      Scroll() {
        Column({ space: 12 }) {
          this.BotSettingsSection(this.tr('模型供应商'), this.runtime.botProviderRows())
          // 连接器：可以直接连/断开/重试（以前只列名字）
          Column({ space: 6 }) {
            Row({ space: 8 }) {
              Text(this.tr('连接器'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .layoutWeight(1)
              Text(this.tr('刷新'))
                .fontSize(this.fs(11))
                .fontColor('#22D3EE')
                .onClick(() => {
                  this.runtime.loadBotConnectors().catch(() => undefined);
                })
            }
            .width('100%')
            if (this.runtime.botConnectors.length === 0) {
              Text(this.tr('读取中…（或主机没有连接器）'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .width('100%')
            } else {
              ForEach(this.runtime.botConnectors, (connector: BotConnectorRow) => {
                Column({ space: 4 }) {
                  Row({ space: 8 }) {
                    Text(connector.name.length > 0 ? connector.name : connector.id)
                      .fontSize(this.fs(12))
                      .fontColor(this.pal().text)
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(connector.state.length > 0 ? connector.state : this.tr('未知'))
                      .fontSize(this.fs(10))
                      .fontColor(connector.state === 'connected' ? '#34D399' : this.pal().text3)
                  }
                  .width('100%')
                  if (connector.error.length > 0) {
                    Text(connector.error)
                      .fontSize(this.fs(10))
                      .fontColor('#F85749')
                      .maxLines(2)
                      .width('100%')
                  }
                  Row({ space: 8 }) {
                    Text(this.tr('连接'))
                      .fontSize(this.fs(11))
                      .fontColor('#34D399')
                      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                      .backgroundColor('rgba(52,211,153,0.12)')
                      .borderRadius(8)
                      .onClick(() => {
                        this.runtime.botConnectorAction(connector.id, 'connect').catch(() => undefined);
                      })
                    Text(this.tr('重试'))
                      .fontSize(this.fs(11))
                      .fontColor('#22D3EE')
                      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                      .backgroundColor('rgba(34,211,238,0.12)')
                      .borderRadius(8)
                      .onClick(() => {
                        this.runtime.botConnectorAction(connector.id, 'retry').catch(() => undefined);
                      })
                    Text(this.tr('断开'))
                      .fontSize(this.fs(11))
                      .fontColor(this.pal().text3)
                      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                      .backgroundColor(this.pal().chip)
                      .borderRadius(8)
                      .onClick(() => {
                        this.runtime.botConnectorAction(connector.id, 'disconnect').catch(() => undefined);
                      })
                  }
                  .width('100%')
                }
                .width('100%')
                .padding(8)
                .backgroundColor(this.pal().inputBg)
                .borderRadius(8)
              }, (connector: BotConnectorRow) => 'conn:' + connector.id)
            }
          }
          .width('100%')
          .padding(10)
          .backgroundColor(this.pal().card)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .alignItems(HorizontalAlign.Start)
          this.BotSettingsSection(this.tr('IM 接入'), this.runtime.botImRows())
          this.BotSettingsSection(this.tr('密钥（只列名字）'), this.runtime.botSecretRows())
          if (this.runtime.botTargetId.length > 0) {
            Row({ space: 8 }) {
              Text(this.tr('记忆') + ' · ' + this.runtime.botTargetName)
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
                .layoutWeight(1)
              Text(this.tr('读取'))
                .fontSize(this.fs(11))
                .fontColor('#22D3EE')
                .onClick(() => {
                  this.runtime.loadBotMemory().catch(() => undefined);
                })
            }
            .width('100%')
            this.BotSettingsSection('', this.runtime.botMemory)
          }
        }
        .width('100%')
        .padding({ bottom: 12 })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }

  @Builder
  BotSettingsSection(title: string, rows: string[]) {
    Column({ space: 4 }) {
      if (title.length > 0) {
        Text(title)
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
      }
      if (rows.length === 0) {
        Text('—')
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
      } else {
        ForEach(rows, (row: string) => {
          Text(row)
            .fontSize(this.fs(12))
            .fontColor(this.pal().text)
            .width('100%')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }, (row: string) => title + ':' + row)
      }
    }
    .width('100%')
    .padding(10)
    .backgroundColor(this.pal().card)
    .borderRadius(10)
    .border({ width: 1, color: this.pal().border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  BotsOverlay() {
    Column({ space: 10 }) {
      // 顶部栏与主会话同构：左返回 / 中间标题 / 右侧更多（停止是唯一的例外，红色 pill 留在一级）
      Row() {
        Row() {
          Text('‹')
            .fontSize(22)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
        }
        .width(ChatMetrics.touchTarget)
        .height(ChatMetrics.touchTarget)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          // 显式导航栈：conversation → catalog → source。
          // 判据用 botDepth（显式维护），不用 runtime.botTargetId：
          // 快速换 Bot 时 botTargetId 会短暂为空，用它会误判成「目录 → 关面板」。
          if (this.botDepth === 'conversation') {
            this.runtime.closeBotTarget();
            this.botDepth = 'catalog';
            // 退回目录等于「不在这个 Bot 会话里了」：跨设备取图的来源标记一并复位
            this.collabForBot = false;
            this.collabForBotId = '';
          } else {
            this.closeBotPanel();
            this.collabForBot = false;
            this.collabForBotId = '';
          }
        })
        Text(this.botTargetIdUi.length > 0 ? this.botTargetNameUi : this.tr('DS-Bot'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .padding({ left: 4, right: 4 })
          .onClick(() => {
            // 会话里点标题 = 快速换 Bot（等价于 openBotTarget，草稿逻辑照旧）
            if (this.botTargetIdUi.length > 0) {
              this.botSwitchOpen = true;
            }
          })
        // 停止：只在真的在跑时出现，红色 pill，留在一级
        if (this.botTargetIdUi.length > 0 && this.botRunningUi) {
          Text(this.tr('停止'))
            .fontSize(12)
            .fontColor(this.stopGuardActive() ? this.pal().text3 : this.pal().danger)
            .padding({ left: 12, right: 12, top: 7, bottom: 7 })
            .backgroundColor(this.stopGuardActive() ? this.pal().chip : this.pal().dangerSoft)
            .borderRadius(15)
            .opacity(this.stopGuardActive() ? 0.55 : 1)
            .margin({ right: 2 })
            .onClick(() => {
              if (this.stopGuardActive()) {
                this.stopGuardToast();
                return;
              }
              this.runtime.stopBotTarget().then((stopped: boolean) => {
                if (stopped) {
                  // 宿主语义：停止只中断这一轮，已转后台的 shell 任务还在跑，说清楚免得用户以为没停
                  promptAction.showToast({
                    message: this.tr('已停止本轮；已转到后台的命令仍在主机上跑'),
                    duration: 3200
                  });
                }
              }).catch(() => undefined);
            })
        }
        // 更多：图标按钮，44dp 热区
        Row() {
          Image($r('app.media.ic_more'))
            .width(20)
            .height(20)
            .fillColor(this.pal().text2)
        }
        .width(ChatMetrics.touchTarget)
        .height(ChatMetrics.touchTarget)
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.botMoreOpen = true;
        })
      }
      .width('100%')
      .height(ChatMetrics.touchTarget)
      .alignItems(VerticalAlign.Center)

      if (this.botTargetIdUi.length === 0) {
        if (this.botInboxOpenUi) {
          this.BotInboxList()
        } else {
          this.BotTeamList()
        }
      } else {
        this.BotConversation()
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 220, curve: Curve.Friction }))
  }

  /** 收件箱：错过的提醒，点一条能跳回对应的 Bot / 群。 */
  @Builder
  BotInboxList() {
    if (this.botNoticesUi.length === 0) {
      EmptyState({
        icon: $r('app.media.ic_menu'),
        title: this.tr('暂时没有新的提醒'),
        fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info
      })
    } else {
      List({ space: 6 }) {
        ForEach(this.botNoticesUi, (notice: BotNotice) => {
          ListItem() {
            Row({ space: 8 }) {
              Text(notice.kind === 'approval' ? '!' : (notice.kind === 'question' ? '?' : '·'))
                .fontSize(this.fs(12))
                .fontColor(notice.kind === 'approval' ? '#F85773' : '#22D3EE')
                .width(16)
                .textAlign(TextAlign.Center)
              Column({ space: 2 }) {
                Text((notice.title.length > 0 ? notice.title : notice.name) + ' · ' + notice.kind)
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text2)
                  .maxLines(1)
                Text(notice.text)
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.pal().card)
            .borderRadius(14)
            .border({ width: 1, color: this.pal().border })
            .onClick(() => {
              if (notice.roomId.length > 0) {
                this.runtime.openBotTarget('room', notice.roomId,
                  notice.title.length > 0 ? notice.title : notice.name, notice.sessionId)
                  .catch(() => undefined);
              } else if (notice.botId.length > 0) {
                this.runtime.openBotTarget('bot', notice.botId, notice.name, notice.sessionId)
                  .catch(() => undefined);
              }
            })
          }
        }, (notice: BotNotice) => 'n:' + notice.seq + ':' + notice.kind)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
  }

  /** 按名称过滤后的 Bot 列表（botFilter 为空时原样返回）。 */
  private filteredBotBots(): BotCardRow[] {
    const query: string = this.botFilter.trim().toLowerCase();
    if (query.length === 0) {
      return this.botBotsUi;
    }
    const out: BotCardRow[] = [];
    for (const bot of this.botBotsUi) {
      if (bot.title.toLowerCase().indexOf(query) >= 0 || bot.id.toLowerCase().indexOf(query) >= 0) {
        out.push(bot);
      }
    }
    return out;
  }

  /** 按名称过滤后的群聊列表。 */
  private filteredBotRooms(): BotCardRow[] {
    const query: string = this.botFilter.trim().toLowerCase();
    if (query.length === 0) {
      return this.botRoomsUi;
    }
    const out: BotCardRow[] = [];
    for (const room of this.botRoomsUi) {
      if (room.title.toLowerCase().indexOf(query) >= 0 || room.id.toLowerCase().indexOf(query) >= 0) {
        out.push(room);
      }
    }
    return out;
  }

  /** DS-Bot 目录：机器人 + 群聊。 */
  @Builder
  BotTeamList() {
    if (this.botsLoading) {
      Row({ space: 8 }) {
        LoadingProgress().width(16).height(16).color('#22D3EE')
        Text(this.tr('读取 DS-Bot…')).fontSize(this.fs(12)).fontColor(this.pal().text3)
      }
    } else if (this.botsError.length > 0) {
      // 读取失败：错误文案 + 重试（重跑 openBotsOverlay，team 与 catalog 一起重新拉）
      EmptyState({
        icon: $r('app.media.ic_menu'),
        title: this.tr('读取失败'),
        hint: this.botsError,
        actionLabel: this.tr('重试'),
        fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info,
        onAction: () => {
          this.openBotsOverlay(this.botsOrigin);
        }
      })
    } else if (this.botBotsUi.length === 0 && this.botRoomsUi.length === 0) {
      EmptyState({
        icon: $r('app.media.ic_prompt'),
        title: this.tr('还没有可用的 Bot'),
        hint: this.tr('在主机上创建 Bot 或群之后，这里会列出来'),
        actionLabel: this.tr('刷新'),
        fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info,
        onAction: () => {
          this.openBotsOverlay(this.botsOrigin);
        }
      })
    } else {
      // 顶部主机信息栏：填一下目录页顶部的空白，也让人知道连的是哪台
      Row({ space: 8 }) {
        Column()
          .width(6)
          .height(6)
          .borderRadius(3)
          .backgroundColor(this.runtime.connectedDeviceId.length > 0
            ? this.pal().success : this.pal().warning)
        Text(this.runtime.connectedDeviceId.length > 0
          ? this.runtime.connectedHostDisplayName() : this.tr('未连接主机'))
          .fontSize(12)
          .fontColor(this.pal().text2)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.runtime.connectedDeviceId.length > 0
          ? this.tr('已连接') : this.tr('未连接'))
          .fontSize(11)
          .fontColor(this.runtime.connectedDeviceId.length > 0
            ? this.pal().success : this.pal().warning)
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(this.pal().infoSoft)
      .borderRadius(12)
      // Bot 目录搜索：Bot 多了以后靠翻列表太慢
      TextInput({ text: this.botFilter, placeholder: this.tr('搜索 Bot / 群聊…') })
        .height(36)
        .fontSize(this.fs(13))
        .backgroundColor(this.pal().inputBg)
        .fontColor(this.pal().text)
        .placeholderColor(this.pal().text3)
        .borderRadius(10)
        .border({ width: 1, color: this.pal().border })
        .padding({ left: 12, right: 12 })
        .width('100%')
        .onChange((value: string) => {
          this.botFilter = value;
        })
      List({ space: 8 }) {
        if (this.filteredBotBots().length > 0) {
          ListItem() {
            Text(this.tr('Bot'))
              .fontSize(11)
              .fontColor(this.pal().text3)
              .width('100%')
              .padding({ left: 4, top: 2 })
          }
        }
        ForEach(this.filteredBotBots(), (bot: BotCardRow) => {
          ListItem() {
            this.BotTeamRow('机', bot.title,
              bot.text.length > 0 ? bot.text : this.tr('暂无消息'), this.tr('主 Bot'),
              this.botRowClock(bot.time, false),
              this.runtime.botRunning && this.runtime.botTargetId === bot.id,
              true, () => {
              LinkLog.write('bot', '点击目录行 bot=' + bot.id);
              this.runtime.openBotTarget('bot', bot.id, bot.title, bot.sessionId)
                .then(() => {
                  this.scheduleBotScrollToEnd();
                  if (this.runtime.botError.length > 0) {
                    promptAction.showToast({ message: this.tr('打开会话失败：') + this.runtime.botError });
                  }
                })
                .catch(() => undefined);
            }, bot.id)
          }
        }, (bot: BotCardRow) => 'bot:' + bot.id)
        if (this.botRoomsUi.length > 0) {
          ListItem() {
            Text(this.tr('群聊'))
              .fontSize(11)
              .fontColor(this.pal().text3)
              .width('100%')
              .padding({ left: 4, top: 6 })
          }
        }
        ForEach(this.botRoomsUi, (room: BotCardRow) => {
          ListItem() {
            this.BotTeamRow('群', room.title,
              room.text.length > 0 ? room.text : this.tr('暂无消息'), this.tr('群聊'),
              this.botRowClock(room.time, false),
              this.runtime.botRunning && this.runtime.botTargetId === room.id,
              true, () => {
              LinkLog.write('bot', '点击目录行 room=' + room.id);
              this.runtime.openBotTarget('room', room.id, room.title, room.sessionId)
                .then(() => {
                  this.syncBotRowsUi();
                  this.scheduleBotScrollToEnd();
                  if (this.runtime.botError.length > 0) {
                    promptAction.showToast({ message: this.tr('打开会话失败：') + this.runtime.botError });
                  }
                })
                .catch(() => undefined);
            })
          }
        }, (room: BotCardRow) => 'room:' + room.id)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      Text(this.tr('点一个 Bot 开始对话'))
        .fontSize(11)
        .fontColor(this.pal().text3)
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 6, bottom: 2 })
      // 底部快捷条：收件箱（带未读）+ 设置，样式同 KitButton
      Column({ space: 8 }) {
        KitButton({
          label: this.botNoticesUi.length > 0
            ? this.tr('收件箱') + ' · ' + this.botNoticesUi.length
            : this.tr('收件箱'),
          icon: $r('app.media.ic_menu'),
          fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border,
          dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft,
          onTap: () => {
            this.runtime.botInboxOpen = true;
            this.botInboxOpenUi = true;
            this.runtime.loadBotInbox().catch(() => undefined);
            this.runtime.notify();
          }
        })
        KitButton({
          label: this.tr('设置'),
          icon: $r('app.media.ic_settings'),
          fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border,
          dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft,
          onTap: () => {
            this.botSettingsOpen = true;
          }
        })
      }
      .width('100%')
      .padding({ top: 6 })
    }
  }

  /** 这个 bot 是不是主 Bot（用 state.mainBotId 精确判定，不靠顺序猜）。 */
  private botIsMain(botId: string): boolean {
    if (botId.length === 0) {
      return false;
    }
    const mainId: string = this.runtime.botTeam.mainBotId;
    if (mainId.length > 0) {
      return botId === mainId;
    }
    // 主机没给 mainBotId 时退化成「列表第一个」（DS-Bot 的目录顺序就是主 Bot 在前）
    const bots: BotCardRow[] = this.runtime.botTeam.bots;
    return bots.length > 0 && bots[0].id === botId;
  }

  @Builder
  BotTeamRow(badge: string, name: string, subtitle: string, role: string, timeText: string,
    running: boolean, clickable: boolean, action: () => void, botId: string = '') {
    Row({ space: 12 }) {
      // 44dp 头像位：主 Bot 用「键帽」样式（蓝色圆角方块 + 白字，像 1️⃣ 那种观感），
      // 其他 Bot / 群聊保持浅色圆底占位，一眼能分出主 Bot。
      Stack() {
        Text(name.length > 0 ? name.substring(0, 1) : badge)
          .fontSize(16)
          .fontWeight(this.botIsMain(botId) ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(this.botIsMain(botId) ? '#FFFFFF' : this.pal().info)
      }
      .width(44)
      .height(44)
      .alignContent(Alignment.Center)
      // 主 Bot 固定用品牌蓝（不跟主题色走）：和 1️⃣ 那种蓝键帽一样，一眼分出主 Bot
      .backgroundColor(this.botIsMain(botId) ? '#4D6BFE' : this.pal().infoSoft)
      .borderRadius(this.botIsMain(botId) ? 12 : 22)
      Column({ space: 3 }) {
        Text(name.length > 0 ? name : this.tr('未命名'))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(subtitle.length > 0 ? subtitle : this.tr('暂无消息'))
          .fontSize(12)
          .fontColor(this.pal().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Row({ space: 6 }) {
          Column()
            .width(5)
            .height(5)
            .borderRadius(2.5)
            .backgroundColor(running ? this.pal().success : this.pal().text3)
          Text(role)
            .fontSize(10)
            .fontColor(this.pal().text3)
          Text('·')
            .fontSize(10)
            .fontColor(this.pal().text3)
          Text(running ? this.tr('运行中') : this.tr('空闲'))
            .fontSize(10)
            .fontColor(running ? this.pal().success : this.pal().text3)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Column({ space: 4 }) {
        Text(timeText)
          .fontSize(10)
          .fontColor(this.pal().text3)
        Text('›')
          .fontSize(15)
          .fontColor(this.pal().text3)
      }
      .alignItems(HorizontalAlign.End)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 12, bottom: 12 })
    .backgroundColor(this.pal().card)
    .borderRadius(14)
    .border({ width: 1, color: this.pal().border })
    .onClick(() => {
      if (clickable) {
        action();
      }
    })
  }

  /**
   * Bot 会话的日期分隔：相邻两行跨天时才插，复用主会话的 dayDividerLabel / sameDay。
   * 第一行不插（和主会话一致，只在日期变化处出现）。
   */
  private botShouldShowDayDivider(index: number): boolean {
    const rows: ChatItem[] = this.botChatRowsUi;
    if (index <= 0 || index >= rows.length) {
      return false;
    }
    const current: number = this.botRowMillis(rows[index].timestamp);
    const previous: number = this.botRowMillis(rows[index - 1].timestamp);
    if (current <= 0 || previous <= 0) {
      return false;
    }
    return !sameDay(current, previous);
  }

  /** Bot 错误卡片的标题：按记录下来的失败操作区分「发送失败 / 读取失败」。 */
  private botErrorTitle(): string {
    if (this.botFailureOpUi === 'send') {
      return this.tr('发送失败');
    }
    if (this.botFailureOpUi === 'load') {
      return this.tr('读取失败');
    }
    return this.tr('操作失败');
  }

  /**
   * 输入框里最后一个 @ 的起点：必须位于开头或空白之后，且 @ 后面还没输入空格。
   * 返回 -1 表示当前不该弹候选。
   */
  private botMentionStart(): number {
    const text: string = this.botInput;
    const at: number = text.lastIndexOf('@');
    if (at < 0) {
      return -1;
    }
    if (at > 0) {
      const prev: string = text.charAt(at - 1);
      if (prev !== ' ' && prev !== '\n' && prev !== '\t') {
        return -1;
      }
    }
    const tail: string = text.substring(at + 1);
    if (tail.indexOf(' ') >= 0 || tail.indexOf('\n') >= 0 || tail.indexOf('\t') >= 0) {
      return -1;
    }
    return at;
  }

  /**
   * @ 候选：团队里的 Bot 名 + 当前会话里说过话的成员名。
   * 主机 state 没有单独的群成员表，所以「群成员」用会话里出现过的发言名兜底，
   * 不额外发请求，也不伪造成员。
   */
  private botMentionCandidates(): string[] {
    const start: number = this.botMentionStart();
    if (start < 0) {
      return [];
    }
    const query: string = this.botInput.substring(start + 1).toLowerCase();
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    const push = (raw: string): void => {
      const name: string = raw.trim();
      if (name.length === 0) {
        return;
      }
      const key: string = name.toLowerCase();
      if (seen.has(key)) {
        return;
      }
      if (query.length > 0 && key.indexOf(query) < 0) {
        return;
      }
      seen.add(key);
      out.push(name);
    };
    for (const bot of this.botBotsUi) {
      push(bot.title);
    }
    for (const row of this.botRowsUi) {
      if (row.kind !== 'user') {
        push(row.name);
      }
    }
    return out.slice(0, 8);
  }

  /** 点候选：把输入框里的 @query 替换成 `@名字 `，后面继续输入。 */
  private applyBotMention(name: string): void {
    const start: number = this.botMentionStart();
    if (start < 0) {
      return;
    }
    this.botInput = this.botInput.substring(0, start) + '@' + name + ' ';
  }

  /**
   * 任务胶囊点击：有运行中的 Bot 就跳到它的会话，否则打开收件箱。
   * 已经在该 Bot 会话里时不重开（重开会整页刷新、把滚动位置拉回底部）。
   */
  private jumpToRunningBotOrInbox(): void {
    const running: BotCardRow | undefined = this.runtime.runningBot();
    if (running !== undefined) {
      if (this.botTargetIdUi === running.id) {
        return;
      }
      this.runtime.openBotTarget('bot', running.id, running.title, running.sessionId)
        .then(() => {
          this.syncBotRowsUi();
          this.scheduleBotScrollToEnd();
        })
        .catch(() => undefined);
      return;
    }
    this.runtime.botInboxOpen = true;
    this.botInboxOpenUi = true;
    this.runtime.loadBotInbox().catch(() => undefined);
    this.runtime.notify();
  }

  /** 一个 Bot 私聊 / 群聊的会话页。 */
  @Builder
  BotConversation() {
    // 失败卡片：标题区分发送/读取，正文是主机原话，重试复用 AppRuntime 记下的操作。
    // 之前只有一行红字，用户不知道失败的是发送还是读取，也没有重试入口。
    if (this.botErrorUi.length > 0) {
      Column({ space: 6 }) {
        Row({ space: 6 }) {
          Column()
            .width(3)
            .height(14)
            .borderRadius(1.5)
            .backgroundColor('#F85749')
          Text(this.botErrorTitle())
            .fontSize(this.fs(12))
            .fontWeight(FontWeight.Medium)
            .fontColor('#F85749')
        }
        .width('100%')
        Text(this.botErrorUi)
          .fontSize(this.fs(11))
          .fontColor('#F85749')
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row() {
          Text(this.tr('重试'))
            .fontSize(this.fs(12))
            .fontColor('#FFFFFF')
            .padding({ left: 12, right: 12, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor('#F85749')
            .onClick(() => {
              this.runtime.retryBotFailure().catch(() => undefined);
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding(10)
      .backgroundColor('rgba(248,87,73,0.10)')
      .borderRadius(10)
      .border({ width: 1, color: 'rgba(248,87,73,0.28)' })
    }
    // 必须把 scroller 绑上来：之前只声明了 botListScroller 却没交给 List，
    // scrollEdge 一直是空转，所以发完消息/进会话都停在旧位置，看不到最新回复。
        List({ space: 8, scroller: this.botListScroller }) {
      if (this.botHasMoreUi) {
        ListItem() {
          Text(this.tr('加载更早'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 6, bottom: 6 })
            .onClick(() => {
              this.runtime.loadBotPage(true).catch(() => undefined);
            })
        }
      }
      // 没有消息时给一个空态：以前只有一片空白，看不出是加载完还是卡住了。
      if (this.botChatRowsUi.length === 0 && !this.botLoadingUi) {
        ListItem() {
          EmptyState({
            icon: $r('app.media.ic_prompt'),
            title: this.tr('说句话开始吧'),
            hint: this.tr('在下面输入，Bot 会从这里回复'),
            fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info
          })
        }
      }
      // Bot 行先投影成主会话的 ChatItem，再走主会话同一个行渲染入口 MessageRow：
      // 事件行走 NoticeRow、审批走 ApprovalCard，用户/机器人气泡共用 ChatKit 的规格。
      ForEach(this.botChatRowsUi, (item: ChatItem, index: number) => {
        ListItem() {
          // 日期分隔和主会话会话列表的组头同一套规格：fs(11) / text3 / 左 4。
          Column({ space: 6 }) {
            if (this.botShouldShowDayDivider(index)) {
              Row({ space: 6 }) {
                Text(dayDividerLabel(this.botRowMillis(item.timestamp), this.en()))
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text3)
                Blank()
              }
              .width('100%')
              .padding({ left: 4, right: 4, top: 10, bottom: 4 })
            }
            this.MessageRow(item)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        }
      // key 以解析时补的 seq 打头：主机给的行 id 常常是空串，同一秒里两条正文相同的消息
      // 会撞 key，ForEach 直接丢掉后一条（表现为「最新回复不显示」）。seq 由解析层给，
      // 翻页时也不会重排；本地回显行（seq=0）靠 local: 前缀的 id 区分。
      }, (item: ChatItem) => this.botChatItemKey(item)
        // Bot 会话同主会话：排版档位进 key，改字号/行距立刻重建气泡
        + '|f' + this.uiChatFontStep + 'l' + this.uiChatLeadingStep)
    }
    .layoutWeight(1)
    .width('100%')
    .scrollBar(BarState.Auto)
    // 和主会话同一套贴底判定：只有用户手动拖动才停止跟随（程序化滚动不产生 touch）
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Move && this.botStickToBottom) {
        this.botStickToBottom = false;
      }
    })
    .onReachEnd(() => {
      this.botStickToBottom = true;
    })
    .onAppear(() => {
      this.botStickToBottom = true;
      this.botListScroller.scrollEdge(Edge.Bottom);
    })

    // 用户往上翻历史后给一条回到最新的路（和主会话那颗胶囊同一个语义）
    if (!this.botStickToBottom) {
      Row() {
        Text('↓ ' + this.tr('回到最新'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text2)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .backgroundColor(this.pal().card)
          .borderRadius(12)
          .border({ width: 1, color: this.pal().border })
          .onClick(() => {
            this.botScrollToLatest();
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
    }

    // 旁问面板：不干扰主对话的一问一答
    if (this.botSideOpenUi) {
      Column({ space: 6 }) {
        Text(this.tr('旁问（不进入对话历史）'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')
        Scroll() {
          Column({ space: 4 }) {
            ForEach(this.botSidePairsUi, (line: string) => {
              Text(this.tr(line))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
                .width('100%')
            }, (line: string) => 'side:' + line.length + ':' + line.substring(0, 24))
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: 160 })
        .width('100%')
        .scrollBar(BarState.Auto)
        Row({ space: 8 }) {
          TextInput({ text: this.runtime.sideInput, placeholder: this.tr('旁问一句…') })
            .layoutWeight(1)
            .height(36)
            .fontSize(this.fs(12))
            .backgroundColor(this.pal().inputBg)
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .borderRadius(10)
            .border({ width: 1, color: this.pal().border })
            .padding({ left: 10, right: 10 })
            .onChange((value: string) => {
              this.runtime.sideInput = value;
            })
          Text(this.botSideBusyUi ? '…' : this.tr('提问'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 12, right: 12, top: 7, bottom: 7 })
            .backgroundColor('rgba(34,211,238,0.12)')
            .borderRadius(10)
            .onClick(() => {
              const text: string = this.runtime.sideInput.trim();
              if (text.length === 0) {
                return;
              }
              this.runtime.sideInput = '';
              this.runtime.askSideChat(text).catch(() => undefined);
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(10)
      .backgroundColor(this.pal().card)
      .borderRadius(10)
      .border({ width: 1, color: this.pal().border })
    }
    // 密钥卡片：Bot 在等一个密钥（root 密码、token…），填完直接存进它的保险库
    ForEach(this.runtime.botSecretCards(), (row: BotSecretRow) => {
      Column({ space: 6 }) {
        Text(this.tr('Bot 在等一个密钥') + (row.name.length > 0 ? ' · ' + row.name : ''))
          .fontSize(this.fs(12))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .width('100%')
        if (row.purpose.length > 0) {
          Text(row.purpose)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .maxLines(3)
            .width('100%')
        }
        Row({ space: 8 }) {
          TextInput({ text: this.botSecretDraft[row.id] !== undefined ? this.botSecretDraft[row.id] : '',
            placeholder: this.tr('在这里填入（不会进聊天记录）') })
            .type(InputType.Password)
            .layoutWeight(1)
            .height(36)
            .fontSize(this.fs(12))
            .backgroundColor(this.pal().inputBg)
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .borderRadius(10)
            .border({ width: 1, color: this.pal().border })
            .padding({ left: 10, right: 10 })
            .onChange((value: string) => {
              const next: Record<string, string> = {};
              for (const key of Object.keys(this.botSecretDraft)) {
                next[key] = this.botSecretDraft[key];
              }
              next[row.id] = value;
              this.botSecretDraft = next;
            })
        }
        .width('100%')
        Row({ space: 8 }) {
          Text(this.tr('取消请求'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(this.pal().chip)
            .borderRadius(8)
            .onClick(() => {
              this.runtime.answerBotSecretCancel(row.id).catch(() => undefined);
            })
          Text(this.tr('用已有密钥'))
            .fontSize(this.fs(11))
            .fontColor('#22D3EE')
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor('rgba(34,211,238,0.12)')
            .borderRadius(8)
            .onClick(() => {
              this.runtime.answerBotSecretAllow(row.id).catch(() => undefined);
            })
          Text(this.tr('保存'))
            .fontSize(this.fs(11))
            .fontColor('#34D399')
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .backgroundColor('rgba(52,211,153,0.12)')
            .borderRadius(8)
            .onClick(() => {
              const value: string = this.botSecretDraft[row.id] !== undefined
                ? this.botSecretDraft[row.id] : '';
              if (value.length === 0) {
                return;
              }
              this.runtime.answerBotSecretSet(row.id, value).catch(() => undefined);
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(10)
      .backgroundColor(this.pal().card)
      .borderRadius(10)
      .border({ width: 1, color: 'rgba(245,166,35,0.45)' })
    }, (row: BotSecretRow) => 'sec:' + row.id)

    // 任务胶囊：有活在跑时一条，显示数量与取消
    if (this.botTaskCountUi > 0 || this.botRunningUi) {
      Row({ space: 8 }) {
        LoadingProgress().width(12).height(12).color('#22D3EE')
        Text(this.botTaskCountUi > 0
          ? this.tr('运行中') + ' · ' + this.botTaskCountUi + this.tr(' 个任务')
          : this.tr('运行中'))
          .fontSize(this.fs(11))
          .fontColor('#22D3EE')
          .layoutWeight(1)
        if (this.botSpeakingUi.length > 0) {
          Text(this.botSpeakingUi)
            .fontSize(this.fs(10))
            .fontColor(this.pal().text3)
            .maxLines(1)
            .constraintSize({ maxWidth: 140 })
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        Text('›')
          .fontSize(15)
          .fontColor(this.pal().info)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .backgroundColor(this.pal().infoSoft)
      .borderRadius(14)
      // 可点：有运行中的 Bot 就跳过去，否则打开收件箱（和标题栏的收件箱入口同一语义）
      .onClick(() => {
        this.jumpToRunningBotOrInbox();
      })
    }
    // 等我处理的：审批 / 提问 / 交互卡片
    // 审批卡只共用主会话 ApprovalCard 的外观，回调和数据流仍然是 Bot 自己的：
    // 允许 → answerBotApproval(id, true)，拒绝 → answerBotApproval(id, false)。
    ForEach(this.botApprovalsUi, (row: BotApprovalRow) => {
      this.BotApprovalCard(row)
    }, (row: BotApprovalRow) => 'ap:' + row.id + '|' + row.tool.length + '|' + row.reason.length)

    ForEach(this.botQuestionsUi, (row: BotQuestionRow) => {
      Column({ space: 6 }) {
        Text(row.question.length > 0 ? row.question : this.tr('主机在等你回答'))
          .fontSize(this.fs(12))
          .fontColor(this.pal().text)
          .width('100%')
          .maxLines(4)
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(row.options, (option: string) => {
            Text(option)
              .fontSize(this.fs(11))
              .fontColor('#22D3EE')
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .margin({ right: 6, bottom: 4 })
              .backgroundColor('rgba(34,211,238,0.12)')
              .borderRadius(8)
              .onClick(() => {
                this.runtime.answerBotQuestion(row.sessionId, row.id, option).catch(() => undefined);
              })
          }, (option: string) => 'q:' + row.id + ':' + option)
        }
        .width('100%')
      }
      .width('100%')
      .padding(10)
      .backgroundColor(this.pal().card)
      .borderRadius(10)
      .border({ width: 1, color: 'rgba(34,211,238,0.35)' })
    }, (row: BotQuestionRow) => 'q:' + row.id)

    ForEach(this.botViewsUi, (row: BotViewRow) => {
      Column({ space: 6 }) {
        Text(row.title.length > 0 ? row.title : this.tr('卡片'))
          .fontSize(this.fs(12))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .width('100%')
        if (row.text.length > 0) {
          Text(row.text)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .maxLines(4)
            .width('100%')
        }
        if (row.actions.length > 0 && row.actions[0].multi && row.actions[0].kind === 'options') {
          // 多选卡片：每项是可切换的 chip，勾完点「提交」才一起发出去。
          // 之前所有 option 都渲染成「点一下就提交」的按钮，多选卡片只能选一个。
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(row.actions, (action: BotViewAction) => {
              Text(action.label)
                .fontSize(this.fs(11))
                .fontColor(this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)
                  ? '#FFFFFF' : this.pal().text2)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .margin({ right: 6, bottom: 4 })
                .backgroundColor(this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)
                  ? '#4D6BFE' : 'rgba(34,211,238,0.12)')
                .borderRadius(8)
                .onClick(() => {
                  this.toggleBotViewPick(row.id + '|' + action.id + '|' + action.label);
                })
            }, (action: BotViewAction) => 'vm:' + row.id + ':' + action.id + ':' + action.label)
          }
          .width('100%')
          Button(this.tr('提交'))
            .width('100%')
            .height(32)
            .fontSize(this.fs(12))
            .fontColor('#FFFFFF')
            .backgroundColor('#4D6BFE')
            .borderRadius(8)
            .enabled(this.botViewPicked.length > 0)
            .onClick(() => {
              const picked: string[] = [];
              let nodeId: string = '';
              for (const action of row.actions) {
                if (this.botViewPicked.includes(row.id + '|' + action.id + '|' + action.label)) {
                  picked.push(action.label);
                  if (nodeId.length === 0) {
                    nodeId = action.id;
                  }
                }
              }
              if (picked.length === 0 || nodeId.length === 0) {
                return;
              }
              const values: Record<string, Object> = {};
              values['selected'] = picked as Object;
              this.runtime.replyBotView(row.sessionId, row.id, nodeId, values).catch(() => undefined);
              this.botViewPicked = [];
            })
        } else {
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(row.actions, (action: BotViewAction) => {
              Text(action.label)
                .fontSize(this.fs(11))
                .fontColor(action.kind === 'cancel' ? this.pal().text2 : '#22D3EE')
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .margin({ right: 6, bottom: 4 })
                .backgroundColor('rgba(34,211,238,0.12)')
                .borderRadius(8)
                .onClick(() => {
                  // 主机的 view-reply 要 action = 交互节点 id，values 按控件类型给：
                  // options → { selected: [label] }；confirm/cancel → { confirmed }；submit → {}
                  const values: Record<string, Object> = {};
                  if (action.kind === 'options') {
                    values['selected'] = [action.label as Object];
                  } else if (action.kind === 'confirm') {
                    values['confirmed'] = true;
                  } else if (action.kind === 'cancel') {
                    values['confirmed'] = false;
                  }
                  this.runtime.replyBotView(row.sessionId, row.id, action.id, values).catch(() => undefined);
                })
            }, (action: BotViewAction) => 'v:' + row.id + ':' + action.id + ':' + action.label)
          }
          .width('100%')
        }
        if (row.actions.length === 0) {
          Text(this.tr('这张卡片需要在电脑上打开（客户端只支持按钮/选项卡）'))
            .fontSize(this.fs(10))
            .fontColor(this.pal().text3)
            .width('100%')
        }
      }
      .width('100%')
      .padding(10)
      .backgroundColor(this.pal().card)
      .borderRadius(10)
      .border({ width: 1, color: this.pal().border })
    }, (row: BotViewRow) => 'v:' + row.id)

    // 主会话里的 DS-Bot 密钥卡片：Bot 等密钥时不用切到 Bot 面板就能直接填
    ForEach(this.runtime.sessionSecretCards(), (row: BotSecretRow) => {
      Column({ space: 6 }) {
        Text(this.tr('Bot 在等一个密钥') + (row.name.length > 0 ? ' · ' + row.name : ''))
          .fontSize(this.fs(12))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
          .width('100%')
        if (row.purpose.length > 0) {
          Text(row.purpose)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text2)
            .maxLines(2)
            .width('100%')
        }
        TextInput({ text: this.botSecretDraft[row.id] !== undefined ? this.botSecretDraft[row.id] : '',
          placeholder: this.tr('在这里填入（不会进聊天记录）') })
          .type(InputType.Password)
          .height(36)
          .fontSize(this.fs(12))
          .width('100%')
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 10, right: 10 })
          .onChange((value: string) => {
            const next: Record<string, string> = {};
            for (const key of Object.keys(this.botSecretDraft)) {
              next[key] = this.botSecretDraft[key];
            }
            next[row.id] = value;
            this.botSecretDraft = next;
          })
        Row({ space: 8 }) {
          Text(this.tr('取消请求'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(this.pal().chip)
            .borderRadius(8)
            .onClick(() => {
              this.runtime.answerBotSecretCancel(row.id).catch(() => undefined);
            })
          Text(this.tr('用已有密钥'))
            .fontSize(this.fs(11))
            .fontColor('#22D3EE')
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor('rgba(34,211,238,0.12)')
            .borderRadius(8)
            .onClick(() => {
              this.runtime.answerBotSecretAllow(row.id).catch(() => undefined);
            })
          Text(this.tr('保存'))
            .fontSize(this.fs(11))
            .fontColor('#34D399')
            .padding({ left: 12, right: 12, top: 5, bottom: 5 })
            .backgroundColor('rgba(52,211,153,0.12)')
            .borderRadius(8)
            .onClick(() => {
              const value: string = this.botSecretDraft[row.id] !== undefined
                ? this.botSecretDraft[row.id] : '';
              if (value.length > 0) {
                this.runtime.answerBotSecretSet(row.id, value).catch(() => undefined);
              }
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(10)
      .backgroundColor(this.pal().card)
      .borderRadius(10)
      .border({ width: 1, color: 'rgba(245,166,35,0.45)' })
    }, (row: BotSecretRow) => 'ssec:' + row.id)

    // 待发送图片：先挂在输入框上方，跟文字一起发（和主会话一致）
    if (this.botPendingImages.length > 0) {
      Row({ space: 8 }) {
        ForEach(this.botPendingImages, (pending: PickedImage, index: number) => {
          Stack({ alignContent: Alignment.TopEnd }) {
            Image('data:' + pending.mediaType + ';base64,' + pending.base64)
              .width(56)
              .height(56)
              .borderRadius(8)
              .objectFit(ImageFit.Cover)
            Text('✕')
              .fontSize(this.fs(9))
              .fontColor('#FFFFFF')
              .width(16)
              .height(16)
              .textAlign(TextAlign.Center)
              .backgroundColor('rgba(0,0,0,0.55)')
              .borderRadius(8)
              .onClick(() => {
                this.botPendingImages = this.botPendingImages.filter(
                  (one: PickedImage, at: number) => at !== index);
              })
          }
        }, (pending: PickedImage, index: number) => 'bpi:' + index + ':' + pending.bytes)
        Text(this.tr('这些图会跟下一条消息一起发'))
          .fontSize(this.fs(10))
          .fontColor(this.pal().text3)
          .layoutWeight(1)
      }
      .width('100%')
    }
    // @ 提及：输入 @ 后弹候选（团队 Bot + 当前会话里出现过的成员名）。
    // 主会话只有 / 命令候选，这里复用它的横排 chip 样式，接在 Bot 输入坞上方。
    if (this.botMentionStart() >= 0 && this.botMentionCandidates().length > 0) {
      Scroll() {
        Row({ space: 8 }) {
          ForEach(this.botMentionCandidates(), (name: string) => {
            Text('@' + name)
              .fontSize(this.fs(12))
              .fontColor('#22D3EE')
              .maxLines(1)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(this.pal().inputBg)
              .borderRadius(9)
              .border({ width: 1, color: this.pal().border })
              .onClick(() => {
                this.applyBotMention(name);
              })
          }, (name: string) => 'bm:' + name)
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .padding({ top: 4, bottom: 2 })
    }
    // 输入坞与主会话同一套（圆角输入框 + 圆形发送键），Bot 侧只换发送目标
    ChatDock({
      value: this.botInput,
      placeholder: this.botRunningUi
        ? this.tr('这一轮在跑，可以先说下一句…')
        : this.tr('对 ') + this.botTargetNameUi + this.tr(' 说点什么'),
      sending: this.botSendingUi,
      inputBg: this.pal().inputBg,
      fg: this.pal().text,
      placeholderColor: this.pal().text3,
      accent: this.pal().accent,
      dockBorder: this.pal().border,
      chip: this.pal().chip,
      actions: [
        new DockAction($r('app.media.ic_image'), 'image', () => {
          this.sendBotImages();
        }),
        new DockAction($r('app.media.ic_attach_file'), 'file', () => {
          this.sendBotFiles();
        }),
        new DockAction($r('app.media.ic_prompt'), 'prompt', () => {
          this.botMoreOpen = false;
          this.botSkillsOpen = true;
          this.runtime.loadHostSkills().catch(() => undefined);
        })
      ],
      onChange: (value: string) => {
        this.botInput = value;
      },
      onSend: () => {
        this.sendBotInput();
      }
    })
    .width('100%')
  }

  /** Bot 行时间统一成毫秒：主机可能给秒（10 位）也可能给毫秒（13 位）。 */
  private botRowMillis(time: number): number {
    if (!Number.isFinite(time) || time <= 0) {
      return 0;
    }
    return time > 1e12 ? time : (time > 1e9 ? time * 1000 : 0);
  }

  /** Bot 行的时间戳：主机可能给秒也可能给毫秒，统一成 HH:MM；没有时间就不显示。 */
  private botRowClock(time: number, live: boolean): string {
    if (live === true) {
      return '';
    }
    const ms: number = this.botRowMillis(time);
    if (ms <= 0) {
      return '';
    }
    return formatClock(ms);
  }

  /**
   * Bot 行的渲染分支（主会话 MessageRow 的 Bot 分支，入口仍是 MessageRow）。
   * 事件行 / 审批走主会话同一套 NoticeRow / ApprovalCard；用户与机器人气泡共用
   * ChatKit 的 ChatBubbleView、主会话的 MarkdownText 与 MessageFileCards，
   * 但保留 Bot 特有的名字、头像、图片引用与 live 时间语义。
   */
  @Builder
  BotMessageRow(item: ChatItem) {
    if (item.kind === 'notice') {
      this.NoticeRow(item)
    } else if (item.kind === 'approval') {
      // 这里通常不会走到（Bot 审批在列表下方单独渲染），留着是为了「审批被塞进行列表」时也不错
      this.ApprovalCard(item,
        () => {
          this.runtime.answerBotApproval(item.id, true).catch(() => undefined);
        },
        () => {
          this.runtime.answerBotApproval(item.id, false).catch(() => undefined);
        })
    } else {
      // 单列结构：图片 + 名字 + 气泡（气泡走公共 builder，尺寸与主会话同一套）
      Column({ space: 4 }) {
        if (item.botImageRefs.length > 0) {
          this.BotRowImages(item)
        }
        if (item.kind === 'assistant' && item.role.length > 0) {
          Row({ space: 6 }) {
            if (this.botAvatarsUi[item.botId] !== undefined) {
              Image(this.botAvatarsUi[item.botId])
                .width(18)
                .height(18)
                .borderRadius(9)
                .objectFit(ImageFit.Cover)
            }
            Text(item.role)
              .fontSize(ChatMetrics.metaFont)
              .fontColor(item.botColor.length > 0 ? item.botColor : '#22D3EE')
          }
        }
        if (item.kind === 'user') {
          ChatBubbleView('user', item.text,
            this.botRowClock(item.timestamp, item.botLive), item.fileNames,
            this.pal().text, this.pal().inputBg, this.pal().text2, this.pal().text3,
            this.pal().accent, this.pal().accent2,
            this.chatFs(ChatMetrics.bubbleFont) / ChatMetrics.bubbleFont,
            this.chatLineHeight(this.chatFs(ChatMetrics.bubbleFont)))
        } else {
          // Bot 的回复走主会话同一个正文消息体（Markdown/表格/代码块 + 文件卡 + 长文折叠）
          Column({ space: 2 }) {
            Column() {
              this.AssistantTextBody(item, item.botLive)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 9, bottom: 9 })
            .backgroundColor(this.chatBubbleSurface())
            .borderRadius(14)
            .border({ width: 1, color: this.pal().border })
            .alignItems(HorizontalAlign.Start)
            Text(this.botRowClock(item.timestamp, item.botLive))
              .fontSize(this.fs(9))
              .fontColor(this.pal().text3)
              .padding({ left: 4 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .alignItems(item.kind === 'user' ? HorizontalAlign.End : HorizontalAlign.Start)
      // 长按复制这条消息（Bot 会话以前没有任何消息级操作）
      .gesture(LongPressGesture({ repeat: false, duration: 400 })
        .onAction(() => {
          const payload: string = item.text;
          if (payload.length === 0) {
            return;
          }
          const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, payload);
          pasteboard.getSystemPasteboard().setData(data).then(() => {
            promptAction.showToast({ message: this.tr('已复制') });
          }).catch(() => undefined);
        }))
    }
  }

  /** Bot 行带的图片：引用是 attachmentId，实际字节在 runtime.botImages 里按引用缓存。 */
  @Builder
  BotRowImages(item: ChatItem) {
    Column({ space: 4 }) {
      ForEach(item.botImageRefs, (ref: string) => {
        if (this.botImagesUi[ref] !== undefined) {
          Image(this.botImagesUi[ref])
            .width(160)
            .height(160)
            .borderRadius(10)
            .objectFit(ImageFit.Cover)
            .onClick(() => {
              this.openPreview(this.botImagesUi[ref]);
            })
        } else {
          Row({ space: 6 }) {
            LoadingProgress().width(12).height(12).color('#22D3EE')
            Text(this.tr('图片加载中…'))
              .fontSize(this.fs(10))
              .fontColor(this.pal().text3)
          }
        }
      }, (ref: string) => 'img:' + ref)
    }
  }

  /**
   * DS-Bot 会话里发图：复用主会话的图片选择器 + AppRuntime.sendBotMessage（内部走
   * stage-image → send { images }），不另写一套上传。
   */
  private sendBotImages(): void {
    if (this.runtime.botSending) {
      promptAction.showToast({ message: this.tr('正在发送上一条，稍等一下') });
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    pickImages(6, context).then((picked: PickedImage[]) => {
      if (picked.length === 0) {
        return;
      }
      // 和主会话一致：先挂到输入框上方，等用户点发送再一起发出去
      this.botPendingImages = this.botPendingImages.concat(picked);
    }).catch((error: Error) => {
      // 以前这儿吞掉异常，手机上一按「从相册选」就静默失败
      promptAction.showToast({ message: this.tr('打不开相册：') + error.message });
    });
  }

  /** DS-Bot 会话里拍照：cameraPicker，拍完直接发进当前 Bot 会话。 */
  private captureBotPhoto(): void {
    this.botImageMenuOpen = false;
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    captureImage(context).then((picked: PickedImage | undefined) => {
      if (picked === undefined) {
        return;
      }
      this.markSendJustNow();
      // 同 sendBotImages：主动发消息恢复贴底
      this.botStickToBottom = true;
      this.runtime.sendBotMessage('', [picked]).then(() => {
        this.scheduleBotScrollToEnd();
      }).catch((error: Error) => {
        promptAction.showToast({ message: this.tr('发送失败：') + error.message });
      });
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('拍照失败：') + error.message });
    });
  }

  /** 文件没能加进来的统一提示：几个、哪几个（带大小）、为什么。 */
  private fileSkippedText(list: SkippedFile[]): string {
    const names: string[] = [];
    let tooLarge: number = 0;
    let unreadable: number = 0;
    for (const one of list) {
      const size: string = one.bytes > 0 ? '（' + AppRuntime.sizeText(one.bytes) + '）' : '';
      names.push(one.name + size);
      if (one.reason === SKIP_TOO_LARGE) {
        tooLarge += 1;
      } else {
        unreadable += 1;
      }
    }
    // 按 10^6 算 MB：常量写的就是 2.6MB，用 1024 进制会显示成 2.5MB，跟代码/文档对不上
    const mb: string = (MAX_FILE_BYTES / 1000 / 1000).toFixed(1);
    const why: string[] = [];
    if (tooLarge > 0) {
      why.push(tooLarge + this.tr(' 个超过 ') + mb + this.tr(' MB 上限'));
    }
    if (unreadable > 0) {
      why.push(unreadable + this.tr(' 个读不出来'));
    }
    return this.tr('共 ') + list.length + this.tr(' 个文件未能加入：') + names.join('、')
      + '（' + why.join(' · ') + '）';
  }

  /**
   * DS-Bot 会话里发文件：鸿蒙系统文件选择器 DocumentViewPicker → 主机 stage-file → send { files }。
   * 主机 stage-file 单文件上限 16MB，客户端按协议单条上限再挡一层（FilePicker.MAX_FILE_BYTES）。
   */
  private sendBotFiles(): void {
    if (this.runtime.botSending) {
      promptAction.showToast({ message: this.tr('正在发送上一条，稍等一下') });
      return;
    }
    pickFiles(4).then((outcome: FilePickOutcome) => {
      if (outcome.skipped.length > 0) {
        promptAction.showToast({ message: this.fileSkippedText(outcome.skipped) });
      }
      const files: PickedFile[] = outcome.files;
      if (files.length === 0) {
        return;
      }
      this.markSendJustNow();
      // 同 sendBotImages：主动发文件恢复贴底
      this.botStickToBottom = true;
      this.runtime.sendBotMessage('', [], files).then(() => {
        this.scheduleBotScrollToEnd();
        promptAction.showToast({ message: this.tr('已发送文件：') + files[0].name });
      }).catch((error: Error) => {
        promptAction.showToast({ message: this.botFileErrorText(error.message) });
      });
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.botFileErrorText(error.message) });
    });
  }

  /**
   * 文件发送失败的原因分两类：
   * - 远端通道白名单里没有 stage-file（ds-harness-remote 的 BOT_REMOTE_OPERATIONS），
   *   RPC 直接判 INVALID_MESSAGE，需要主机侧放行；
   * - 主机没开 fileUploads 能力（bot/refused），需要主机安装/启用文件上传。
   * 两种都如实说明，不假装成功。
   */
  private botFileErrorText(raw: string): string {
    if (raw.indexOf('invalid for the remote channel') >= 0) {
      return this.tr('主机通道还不允许传文件（缺 stage-file 放行），需要主机侧启用');
    }
    if (raw.indexOf('File uploads are not available') >= 0) {
      return this.tr('主机关闭了文件上传能力');
    }
    if (raw.indexOf('too large') >= 0) {
      return this.tr('文件超过主机上限（16MB）');
    }
    return this.tr('文件发送失败：') + raw;
  }

  /** 技能弹层：列出主机技能，点一条把提示词插进输入框（不直接发送）。 */
  @Builder
  BotSkillsSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.botSkillsOpen = false;
        })
      Column({ space: 8 }) {
        Text(this.tr('技能'))
          .fontSize(12)
          .fontColor(this.pal().text3)
          .width('100%')
          .padding({ left: 4, bottom: 2 })
        if (this.runtime.hostSkillsError.length > 0) {
          Text(this.tr('读取技能失败：') + this.runtime.hostSkillsError)
            .fontSize(12)
            .fontColor(this.pal().danger)
            .width('100%')
            .padding({ left: 4, bottom: 4 })
        } else if (this.runtime.hostSkills.length === 0) {
          EmptyState({
            icon: $r('app.media.ic_prompt'),
            title: this.tr('主机上还没有可用技能'),
            fg: this.pal().text, text2: this.pal().text2, accent: this.pal().info
          })
        } else {
          List({ space: 8 }) {
            ForEach(this.runtime.hostSkills, (skill: HostSkill) => {
              ListItem() {
                KitButton({
                  label: skill.description.length > 0
                    ? skill.name + ' · ' + skill.description : skill.name,
                  icon: $r('app.media.ic_prompt'),
                  fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border,
                  dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft,
                  onTap: () => {
                    this.botSkillsOpen = false;
                    this.botInput = this.tr('请使用 ') + skill.name + this.tr(' 技能：');
                  }
                })
              }
            }, (skill: HostSkill) => 'skill:' + skill.name)
          }
          .constraintSize({ maxHeight: 420 })
          .scrollBar(BarState.Off)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 14, right: 14, top: 12, bottom: 16 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 会话内快速换 Bot：底部弹层，当前 Bot 打勾，点一个直接切过去。 */
  @Builder
  BotSwitchSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.botSwitchOpen = false;
        })
      Column({ space: 8 }) {
        Text(this.tr('切换 Bot'))
          .fontSize(12)
          .fontColor(this.pal().text3)
          .width('100%')
          .padding({ left: 4, bottom: 2 })
        List({ space: 8 }) {
          ForEach(this.botBotsUi, (bot: BotCardRow) => {
            ListItem() {
              this.BotSwitchRow('bot', bot.id, bot.title.length > 0 ? bot.title : bot.id, bot.sessionId,
                $r('app.media.ic_prompt'))
            }
          }, (bot: BotCardRow) => 'swB:' + bot.id)
          ForEach(this.botRoomsUi, (room: BotCardRow) => {
            ListItem() {
              this.BotSwitchRow('room', room.id, room.title.length > 0 ? room.title : room.id,
                room.sessionId, $r('app.media.ic_menu'))
            }
          }, (room: BotCardRow) => 'swR:' + room.id)
        }
        .constraintSize({ maxHeight: 420 })
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 14, right: 14, top: 12, bottom: 16 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 快速换 Bot 里的一行：当前目标打勾。 */
  @Builder
  BotSwitchRow(kind: string, id: string, label: string, sessionId: string, icon: Resource) {
    Row({ space: 12 }) {
      Image(icon)
        .width(20)
        .height(20)
        .fillColor(this.pal().text2)
      Text(label)
        .fontSize(14)
        .fontColor(this.pal().text)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.botTargetIdUi === id) {
        Text('✓')
          .fontSize(15)
          .fontColor(this.pal().info)
      }
    }
    .width('100%')
    .height(48)
    .padding({ left: 14, right: 14 })
    .backgroundColor(this.pal().card)
    .borderRadius(14)
    .border({ width: 1, color: this.pal().border })
    .onClick(() => {
      this.botSwitchOpen = false;
      if (this.botTargetIdUi === id) {
        return;
      }
      this.runtime.openBotTarget(kind, id, label, sessionId).then(() => {
        // 换会话：重新贴底（syncBotState 里目标变化时也会复位）
        this.botStickToBottom = true;
        this.scheduleBotScrollToEnd();
      }).catch(() => undefined);
    })
  }

  /** 顶部「⋯」的底部弹层：把原来那一排文字链收进来，入口一个不少。 */
  @Builder
  BotMoreSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.botMoreOpen = false;
        })
      Column({ space: 8 }) {
        Text(this.botTargetIdUi.length > 0 ? this.botTargetNameUi : this.tr('DS-Bot'))
          .fontSize(12)
          .fontColor(this.pal().text3)
          .width('100%')
          .padding({ left: 4, bottom: 2 })
        if (this.botTargetIdUi.length > 0) {
          KitButton({ label: this.tr('工作区'), icon: $r('app.media.ic_attach_file'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
            this.botMoreOpen = false;
            this.runtime.openBotWorkspaceBrowser().then(() => {
              this.showBrowser = true;
            }).catch((error: Error) => {
              promptAction.showToast({ message: this.tr('打不开工作区：') + error.message });
            });
          }})
          KitButton({ label: this.tr('技能'), icon: $r('app.media.ic_mic'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
            this.botMoreOpen = false;
            this.botSkillsOpen = true;
            this.runtime.loadHostSkills().catch(() => undefined);
          }})
          KitButton({ label: this.tr('旁问'), icon: $r('app.media.ic_prompt'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
            this.botMoreOpen = false;
            this.runtime.sideOpen = !this.runtime.sideOpen;
            this.botSideOpenUi = this.runtime.sideOpen;
            this.runtime.notify();
          }})
        } else {
          KitButton({ label: this.botInboxOpenUi ? this.tr('队伍') : this.tr('收件箱'), icon: $r('app.media.ic_menu'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
            this.botMoreOpen = false;
            this.runtime.botInboxOpen = !this.runtime.botInboxOpen;
            this.botInboxOpenUi = this.runtime.botInboxOpen;
            if (this.runtime.botInboxOpen) {
              this.runtime.loadBotInbox().catch(() => undefined);
            }
            this.runtime.notify();
          }})
          KitButton({ label: this.tr('设置'), icon: $r('app.media.ic_settings'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
            this.botMoreOpen = false;
            this.botSettingsOpen = true;
          }})
        }
        KitButton({ label: this.tr('刷新'), icon: $r('app.media.ic_refresh'), fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
          this.botMoreOpen = false;
          if (this.botTargetIdUi.length > 0) {
            this.runtime.loadBotPage(false).catch(() => undefined);
          } else {
            this.openBotsOverlay(this.botsOrigin);
          }
        }})
        KitButton({ label: this.tr('收起'), icon: $r('app.media.ic_expand'), tone: 'danger', fg: this.pal().text, bg: this.pal().card, stroke: this.pal().border, dangerFg: this.pal().danger, dangerBg: this.pal().dangerSoft, onTap: () => {
          this.botMoreOpen = false;
          this.runtime.closeBotTarget();
          this.closeBotPanel();
          this.collabForBot = false;
          this.collabForBotId = '';
        }})
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 14, right: 14, top: 12, bottom: 16 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** DS-Bot 会话页的「图」菜单：拍照 / 相册 / 从其他设备（跨设备走 CollabMenu）。 */
  @Builder
  BotImageSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.botImageMenuOpen = false;
          this.collabForBot = false;
          this.collabForBotId = '';
        })
      Column({ space: 8 }) {
        Text(this.tr('添加图片'))
          .fontSize(this.fs(12))
          .fontColor(this.pal().text3)
          .width('100%')
          .padding({ left: 4, bottom: 2 })
        Button() {
          Row({ space: 10 }) {
            Text(this.tr('从其他设备获取'))
              .fontSize(14)
              .fontColor(this.pal().text)
            Blank()
            Text(this.collabMsg.length > 0
              ? this.collabMsg
              : (this.nearbyDevices.length > 0
                ? this.nearbyDevices.join('、')
                : this.tr('拍照 / 扫描 / 相册')))
              .fontSize(11)
              .fontColor(this.collabMsg.length > 0 ? '#22D3EE' : this.pal().text3)
              .maxLines(1)
              .constraintSize({ maxWidth: 200 })
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('›')
              .fontSize(15)
              .fontColor(this.pal().text3)
          }
          .width('100%')
        }
        .width('100%')
        .padding({ top: 13, bottom: 13, left: 14, right: 14 })
        .backgroundColor(this.pal().card)
        .borderRadius(12)
        .border({ width: 1, color: this.pal().border })
        .bindMenu(this.CollabMenu, { placement: Placement.Top })
        this.SettingsRow(this.tr('从相册选'), '', false, () => {
          this.botImageMenuOpen = false;
          this.sendBotImages();
        })
        this.SettingsRow(this.tr('拍照'), this.pcHasCameraHint(), false, () => {
          this.captureBotPhoto();
        })
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 14, right: 14, top: 12, bottom: 16 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 300 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 思考时的字符雨：固定两行，每 90ms 随机换掉一部分字符。 */
  private startThinkingRain(): void {
    if (this.rainTimer >= 0) {
      return;
    }
    this.refreshThinkingRain();
    this.rainTimer = setInterval(() => {
      this.refreshThinkingRain();
    }, 70);
  }

  private stopThinkingRain(): void {
    if (this.rainTimer >= 0) {
      clearInterval(this.rainTimer);
      this.rainTimer = -1;
    }
    this.thinkingRain = ['', ''];
  }

  /**
   * 生成两行「解码中」的字符：内容就是真实思考文本（最后两行，各取尾部），
   * 只有一部分位置在当前帧被临时替换成随机字符 —— 看起来像字符在不断被解码定下来，
   * 但读到的是真实内容，不是乱码。
   */
  private refreshThinkingRain(): void {
    const NOISE: string = '0123456789ABCDEF<>/\\|_-=+*#%&';
    const width: number = this.isLandscape ? 72 : 38;
    this.rainTick = this.rainTick + 1;
    this.rainShift += 2.5;
    const text: string = this.currentThinkingText();
    if (text.length === 0) {
      return;
    }
    // 取一段足够长的真实文本，然后让窗口每帧往左移一个字 —— 这才有“滚动”的感觉，
    // 而不是字符在原地闪。
    const pool: number = width * 4;
    const source: string = text.length > pool ? text.substring(text.length - pool) : text;
    if (source.length === 0) {
      return;
    }
    const lines: string[] = ['', ''];
    for (let row = 0; row < 2; row++) {
      // 下行比上行滞后半行，两行连起来像一条流动的字符带
      // 每帧左移 2 个字符（比原来快一倍）；下行再错开 3/4 行，两行的流动感更明显
      // 每帧 2.5 字：用浮点累加再取整，避免只能按整数速度走
      const offset: number = (Math.floor(this.rainShift) + row * Math.floor(width * 0.75)) % source.length;
      let out: string = '';
      for (let i = 0; i < width; i++) {
        const ch: string = source.charAt((offset + i) % source.length);
        // 随机（不是按位置取模）决定这个字这一帧是否还是“乱码”，避免 123321 那种规律
        const scrambling: boolean = ch !== ' ' && Math.random() < 0.35;
        out += scrambling ? NOISE.charAt(Math.floor(Math.random() * NOISE.length)) : ch;
      }
      lines[row] = out;
    }
    this.thinkingRain = lines;
  }

  /** 取真实思考文本的倒数第 row+1 行（1 = 最后一行），压成单行并截尾。 */
  private thinkingLineOf(row: number): string {
    const text: string = this.currentThinkingText();
    if (text.length === 0) {
      return '';
    }
    const parts: string[] = text.split('\n');
    let seen: number = 0;
    for (let i = parts.length - 1; i >= 0; i--) {
      const line: string = parts[i].trim();
      if (line.length === 0) {
        continue;
      }
      if (seen === row) {
        return line;
      }
      seen += 1;
    }
    return '';
  }

  /** 当前正在流式输出的那条助手消息的思考文本（没有就给空）。 */
  private currentThinkingText(): string {
    for (let i = this.messages.length - 1; i >= 0; i--) {
      const item: ChatItem = this.messages[i];
      if (item.kind === 'assistant' && item.reasoning.length > 0) {
        return item.reasoning.replace(/\s+/g, ' ');
      }
    }
    return '';
  }

  /** 思考文本的倒数第 n 行（1 = 最后一行），只留尾部，给跑马灯用。 */
  private reasonLine(text: string, n: number): string {
    const lines: string[] = text.split('\n');
    let seen: number = 0;
    for (let i = lines.length - 1; i >= 0; i--) {
      const line: string = lines[i].trim();
      if (line.length === 0) {
        continue;
      }
      seen += 1;
      if (seen === n) {
        return this.tailText(line, 140);
      }
    }
    return '';
  }

  /** 工具行第一行：bash 取命令本身，其它取首行。 */
  private toolFirstLine(item: ChatItem): string {
    const name: string = item.toolName.toLowerCase();
    if ((name === 'bash' || name === 'pwsh' || name === 'sh') && item.toolState === 'running') {
      try {
        const parsed: Record<string, Object> = JSON.parse(item.text) as Record<string, Object>;
        const command: string = typeof parsed['command'] === 'string' ? parsed['command'] as string : '';
        if (command.length > 0) {
          return '$ ' + this.tailText(command.split('\n')[0], 160);
        }
      } catch (error) {
        // 不是 JSON 就按原样显示
      }
    }
    const lines: string[] = item.text.split('\n');
    return this.tailText(lines.length > 0 ? lines[0] : item.text, 160);
  }

  /**
   * 只留「后面的部分」：不截断前段加省略号，而是直接给出末尾。
   * 命令/输出太长时，看得见最新的尾部才有用。
   */
  private tailText(text: string, limit: number): string {
    if (text.length <= limit) {
      return text;
    }
    return text.substring(text.length - limit);
  }

  /** 工具行第二行：跑着就写「运行中…」，跑完取结果最后一行非空内容的尾部。 */
  private toolSecondLine(item: ChatItem): string {
    if (item.toolState === 'running') {
      return this.tr('运行中…');
    }
    const lines: string[] = item.text.split('\n');
    for (let i = lines.length - 1; i >= 0; i--) {
      const line: string = lines[i].trim();
      if (line.length > 0) {
        return this.tailText(line, 160);
      }
    }
    return '';
  }

  private sendBotInput(): void {
    const text: string = this.botInput.trim();
    const images: PickedImage[] = this.botPendingImages;
    if (text.length === 0 && images.length === 0) {
      // 连点两次发送：第一次已经把输入框清空、还在等主机回，第二次会落到这里。
      // 不给提示的话用户看到的就是「点了没反应」，所以这里也要说一声。
      // 这行日志是「连点被拦」的唯一硬证据：toast 只有 2 秒且不一定进截图。
      if (this.runtime.botSending) {
        LinkLog.write('bot', '连点发送被拦：正在发送上一条');
        promptAction.showToast({ message: this.tr('正在发送上一条，稍等一下') });
      }
      return;
    }
    if (this.runtime.botSending) {
      LinkLog.write('bot', '连点发送被拦：正在发送上一条（还有 ' + text.length + ' 字未发）');
      promptAction.showToast({ message: this.tr('正在发送上一条，稍等一下') });
      return;
    }
    const targetId: string = this.runtime.botTargetId;
    this.markSendJustNow();
    // 主动发消息恢复贴底，再走统一判定（不再直接 scrollEdge 绕过 botStickToBottom）
    this.botStickToBottom = true;
    // 主机确认接收前不清空输入：未确认时保留草稿和待发图片，避免用户以为丢了；
    // 只有确认接收、且输入没被用户改过，才清掉提交时那一份。
    this.runtime.sendBotMessage(text, images).then((confirmed: boolean) => {
      this.scheduleBotScrollToEnd();
      if (!confirmed) {
        return;
      }
      if (targetId !== this.runtime.botTargetId) {
        // 已经切到别的 Bot：把旧目标暂存的那份草稿也清掉，别切回来又冒出来
        if (this.botDrafts[targetId] === text) {
          this.botDrafts[targetId] = '';
        }
        return;
      }
      if (this.botInput.trim() === text) {
        this.botInput = '';
      }
      if (this.botPendingImages === images) {
        this.botPendingImages = [];
      }
    }).catch((error: Error) => {
      promptAction.showToast({ message: this.tr('发送失败：') + error.message });
    });
  }

  /** Git 审查：左边改动清单（可勾选），右边/下方看单个文件 diff。 */
  @Builder
  GitOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.tr('Git 审查'))
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
        if (this.gitBranch.length > 0) {
          Text(this.gitBranch)
            .fontSize(this.fs(10))
            .fontColor(this.pal().text3)
        }
        Blank()
        Text(this.tr('刷新'))
          .fontSize(this.fs(12))
          .fontColor('#22D3EE')
          .onClick(() => {
            this.openGitOverlay();
          })
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.gitOpen = false;
          })
      }
      .width('100%')

      if (this.gitLoading) {
        Row({ space: 8 }) {
          LoadingProgress().width(16).height(16).color('#22D3EE')
          Text(this.tr('读取工作区改动…')).fontSize(this.fs(12)).fontColor(this.pal().text3)
        }
      } else if (this.gitError.length > 0) {
        Text(this.gitError)
          .fontSize(this.fs(12))
          .fontColor('#F5A623')
          .width('100%')
      } else if (this.gitFiles.length === 0) {
        Text(this.tr('工作区没有未提交的改动'))
          .fontSize(this.fs(12))
          .fontColor(this.pal().text3)
      } else {
        Row({ space: 8 }) {
          Text(this.gitSummary)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.gitSelected.length > 0) {
            Text(this.tr('回传') + ' ' + this.gitSelected.length)
              .fontSize(this.fs(11))
              .fontColor('#22D3EE')
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .backgroundColor('rgba(34,211,238,0.12)')
              .borderRadius(8)
              .onClick(() => {
                this.sendGitSelection();
              })
          }
        }
        .width('100%')

        List({ space: 6 }) {
          ForEach(this.gitFiles, (file: WorkspaceGitFile) => {
            ListItem() {
              Row({ space: 8 }) {
                Text(this.gitSelected.includes(file.path) ? '☑' : '☐')
                  .fontSize(this.fs(12))
                  .fontColor(this.gitSelected.includes(file.path) ? '#22D3EE' : this.pal().text3)
                  .onClick(() => {
                    this.toggleGitFile(file.path);
                  })
                Text(file.status.length > 0 ? file.status : 'M')
                  .fontSize(this.fs(10))
                  .fontColor(file.status === 'D' ? '#F85749' : (file.status === 'A' ? '#34D399' : '#F0A020'))
                  .width(14)
                Text(file.path)
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text2)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                  .onClick(() => {
                    this.openGitDiff(file.path);
                  })
                Text('+' + file.additions + ' −' + file.deletions)
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 7, bottom: 7 })
              .backgroundColor(this.gitDiffPath === file.path ? this.pal().inputBg : this.pal().card)
              .borderRadius(8)
              .border({ width: 1, color: this.gitDiffPath === file.path
                ? 'rgba(34,211,238,0.45)' : this.pal().border })
              .onClick(() => {
                this.openGitDiff(file.path);
              })
            }
          }, (file: WorkspaceGitFile) => 'git:' + file.path + ':' + file.status
            + ':' + this.gitSelected.includes(file.path))
        }
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.32 : 240 })
        .width('100%')
        .scrollBar(BarState.Off)

        if (this.gitDiffPath.length > 0) {
          Text(this.gitDiffPath)
            .fontSize(this.fs(10))
            .fontColor(this.pal().text3)
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.gitDiffError.length > 0) {
            Text(this.gitDiffError)
              .fontSize(this.fs(11))
              .fontColor('#F85749')
          } else {
            Scroll() {
              Text(this.gitDiffText)
                .fontSize(this.fs(10))
                .fontFamily('monospace')
                .fontColor(this.pal().text2)
                .width('100%')
                .textAlign(TextAlign.Start)
                .copyOption(CopyOptions.LocalDevice)
            }
            .layoutWeight(1)
            .width('100%')
            .align(Alignment.TopStart)
            .backgroundColor(this.pal().inputBg)
            .borderRadius(8)
            .padding(8)
          }
        }
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }

  /** 顶栏主机名点开的主机切换面板：直接连另一台，不用退回设备页。 */
  @Builder
  HostSwitcherOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.hostSwitcherOpen = false;
        })
      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Text(this.tr('切换主机'))
            .fontSize(this.fs(15))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.tr('收起'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .onClick(() => {
              this.hostSwitcherOpen = false;
            })
        }
        .width('100%')
        if (this.runtime.devices.length === 0) {
          Text(this.tr('还没有主机，先回上一页刷新'))
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .width('100%')
            .padding({ top: 10, bottom: 10 })
        } else {
          List({ space: 8 }) {
            ForEach(this.runtime.devices, (device: RemoteHostDevice) => {
              ListItem() {
                Row({ space: 10 }) {
                  Column()
                    .width(6)
                    .height(6)
                    .borderRadius(3)
                    .backgroundColor(device.online ? '#34D399' : this.pal().text3)
                  Column({ space: 2 }) {
                    Text(this.displayNameFor(device).length > 0 ? this.displayNameFor(device) : device.deviceId)
                      .fontSize(this.fs(13))
                      .fontColor(this.pal().text)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(this.hostSubtitle(device))
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (device.deviceId === this.runtime.connectedDeviceId) {
                    Text(this.tr('当前'))
                      .fontSize(this.fs(10))
                      .fontColor('#22D3EE')
                  }
                }
                .width('100%')
                .padding(10)
                .backgroundColor(this.pal().card)
                .borderRadius(10)
                .border({ width: 1, color: device.deviceId === this.runtime.connectedDeviceId
                  ? 'rgba(34,211,238,0.45)' : this.pal().border })
                .onClick(() => {
                  this.hostSwitcherOpen = false;
                  if (device.deviceId === this.runtime.connectedDeviceId) {
                    return;
                  }
                  promptAction.showToast({ message: this.tr('正在切换到 ') + this.displayNameFor(device) });
                  this.runtime.switchHost(device.deviceId).catch((error: Error) => {
                    promptAction.showToast({ message: this.tr('切换失败：') + error.message });
                  });
                })
              }
            }, (device: RemoteHostDevice) => 'switch:' + device.deviceId + ':' + device.online)
          }
          .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.5 : 360 })
          .width('100%')
          .scrollBar(BarState.Off)
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 14, right: 14, top: 12, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
  }

  /** 插件管理：列出主机插件包与其中的插件，可启停（写操作交给宿主裁决）。 */
  @Builder
  PluginsOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.tr('插件管理'))
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
        Blank()
        Text(this.tr('刷新'))
          .fontSize(this.fs(12))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.openPluginsOverlay();
          })
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.pluginsOpen = false;
          })
      }
      .width('100%')

      if (this.pluginsLoading) {
        Row({ space: 8 }) {
          LoadingProgress().width(16).height(16).color('#22D3EE')
          Text(this.tr('读取主机插件…')).fontSize(this.fs(12)).fontColor(this.pal().text3)
        }
      } else if (this.pluginsError.length > 0) {
        Text(this.tr('无法读取主机插件：') + this.pluginsError)
          .fontSize(this.fs(12))
          .fontColor('#F85749')
          .width('100%')
      } else if (this.hostPlugins.length === 0) {
        Text(this.tr('主机没有可管理的插件'))
          .fontSize(this.fs(12))
          .fontColor(this.pal().text3)
      } else {
        List({ space: 8 }) {
          ForEach(this.hostPlugins, (bundle: HostPluginBundle) => {
            ListItem() {
              Column({ space: 6 }) {
                Row({ space: 8 }) {
                  Text(bundle.title.length > 0 ? bundle.title : bundle.name)
                    .fontSize(this.fs(14))
                    .fontColor(this.pal().text)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  if (bundle.version.length > 0) {
                    Text(bundle.version)
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                  }
                  Text(bundle.enabled ? this.tr('已启用') : this.tr('未启用'))
                    .fontSize(this.fs(10))
                    .fontColor(bundle.enabled ? '#34D399' : this.pal().text3)
                    .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                    .backgroundColor(bundle.enabled ? 'rgba(52,211,153,0.14)' : this.pal().inputBg)
                    .borderRadius(6)
                    .onClick(() => {
                      if (!bundle.writable) {
                        this.toastPluginReadOnly();
                        return;
                      }
                      this.toggleHostPlugin(bundle.name, !bundle.enabled, true);
                    })
                }
                .width('100%')
                ForEach(bundle.rows, (row: HostPluginRow) => {
                  Row({ space: 8 }) {
                    Text(row.title.length > 0 ? row.title : row.name)
                      .fontSize(this.fs(12))
                      .fontColor(this.pal().text2)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    if (row.settings !== undefined && row.settings.fields.length > 0) {
                      Text(this.tr('设置'))
                        .fontSize(this.fs(10))
                        .fontColor('#22D3EE')
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .onClick(() => {
                          this.openPluginForm(row.title.length > 0 ? row.title : row.name, row.settings);
                        })
                    }
                    Text(row.enabled ? this.tr('已启用') : this.tr('未启用'))
                      .fontSize(this.fs(10))
                      .fontColor(row.enabled ? '#34D399' : this.pal().text3)
                      .onClick(() => {
                        if (!row.writable) {
                          this.toastPluginReadOnly();
                          return;
                        }
                        this.toggleHostPlugin(row.entryId, !row.enabled, false);
                      })
                  }
                  .width('100%')
                  .padding({ top: 2 })
                }, (row: HostPluginRow) => 'row:' + row.entryId + ':' + row.enabled)
              }
              .width('100%')
              .padding(10)
              .backgroundColor(this.pal().card)
              .borderRadius(10)
              .border({ width: 1, color: this.pal().border })
            }
          }, (bundle: HostPluginBundle) => 'bundle:' + bundle.name + ':' + bundle.enabled + ':' + this.pluginsRev)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }

  /** 打开 Web 控制台：没配过地址就先给个默认猜测（局域网 + 3080），用户可改。 */
  private openWebConsole(): void {
    const saved: string = this.runtime.webConsoleUrl;
    this.webConsoleInput = saved.length > 0 ? saved : 'http://';
    this.webConsoleOpen = true;
    this.webConsoleError = '';
    if (saved.length > 0) {
      this.loadWebConsole(saved);
    } else {
      this.webConsoleSrc = '';
    }
  }

  /**
   * 用主机下发的「局域网 + 一次性授权」直接打开网页版：
   * 先 POST browserGrant 到 /__remote/session 换 cookie，再进正页。
   * 拿不到授权（非 LAN / 主机不支持 / 形状不对）就退回手动填地址。
   */
  private openLanWebConsole(): void {
    this.runtime.openLanWeb().then((grant: DshWebGrant) => {
      if (!this.webConsoleOpen) {
        this.runtime.closeLanWeb().catch(() => undefined);
        return;
      }
      this.webConsoleInput = grant.webUrl;
      this.webConsoleSrc = grant.webUrl;
      this.webConsoleError = '';
      this.webConsoleLoading = true;
      const html: string = '<!doctype html><meta name="referrer" content="same-origin">'
        + '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; '
        + 'script-src \'unsafe-inline\'; form-action \'self\'">'
        + '<form method="post" action="/__remote/session">'
        + '<input type="hidden" name="browserGrant" value="' + grant.browserGrant + '"></form>'
        + '<script>document.forms[0].submit()</script>';
      this.webConsoleController.loadData(html, 'text/html', 'UTF-8',
        grant.webUrl + '__remote/session-bootstrap', '');
    }).catch((error: Error) => {
      this.webConsoleLoading = false;
      this.webConsoleError = this.tr('主机没有提供局域网地址（') + error.message
        + this.tr('），请手动填写');
    });
  }

  private loadWebConsole(url: string): void {
    let normalized: string = url.trim();
    if (normalized.length === 0) {
      return;
    }
    if (!normalized.startsWith('http://') && !normalized.startsWith('https://')) {
      normalized = 'http://' + normalized;
    }
    this.webConsoleInput = normalized;
    this.webConsoleSrc = normalized;
    this.webConsoleError = '';
    this.webConsoleLoading = true;
    this.runtime.setWebConsoleUrl(normalized);
  }

  /** 说明为什么可能打不开：宿主机的 dsh web 默认只听 127.0.0.1。 */
  private webConsoleHint(): string {
    return this.tr('宿主机要能被手机访问：用 dsh web --host 你的局域网IP 启动，并在防火墙放行端口');
  }

  /** 应用内 Web 控制台：内嵌宿主机的 dsh web 页面（网页版），地址可改、可外部打开。 */
  @Builder
  WebConsoleOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.tr('Web 控制台'))
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
        Blank()
        if (this.runtime.canOpenLanWeb()) {
          Text(this.tr('用主机地址'))
            .fontSize(this.fs(13))
            .fontColor('#22D3EE')
            .padding({ left: 8 })
            .onClick(() => {
              this.openLanWebConsole();
            })
        }
        Text(this.tr('刷新'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            if (this.webConsoleSrc.length > 0) {
              this.webConsoleController.refresh();
            }
          })
        Text(this.tr('浏览器打开'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.openInBrowser(this.webConsoleSrc.length > 0
              ? this.webConsoleSrc : this.webConsoleInput);
          })
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.webConsoleOpen = false;
            this.webConsoleSrc = '';
            this.runtime.closeLanWeb().catch(() => undefined);
          })
      }
      .width('100%')

      Row({ space: 8 }) {
        TextInput({ text: this.webConsoleInput, placeholder: 'http://192.168.3.2:3080' })
          .layoutWeight(1)
          .height(38)
          .fontSize(this.fs(13))
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 12, right: 12 })
          .onChange((value: string) => {
            this.webConsoleInput = value;
          })
          .onSubmit(() => {
            this.loadWebConsole(this.webConsoleInput);
          })
        Text(this.tr('打开'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 14, right: 14, top: 8, bottom: 8 })
          .borderRadius(10)
          .backgroundColor(this.isDarkUi ? 'rgba(34,211,238,0.14)' : 'rgba(34,211,238,0.12)')
          .onClick(() => {
            this.loadWebConsole(this.webConsoleInput);
          })
      }
      .width('100%')

      if (this.webConsoleSrc.length === 0) {
        Column({ space: 6 }) {
          Text(this.tr('填宿主机的局域网地址，App 里直接开网页版 DSH'))
            .fontSize(this.fs(12))
            .fontColor(this.pal().text2)
          Text(this.webConsoleHint())
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .padding(12)
        .backgroundColor(this.pal().card)
        .borderRadius(10)
        .alignItems(HorizontalAlign.Start)
      } else {
        if (this.webConsoleError.length > 0) {
          Text(this.webConsoleError)
            .fontSize(this.fs(11))
            .fontColor('#F85749')
            .maxLines(2)
            .width('100%')
        }
        Stack() {
          Web({ src: this.webConsoleSrc, controller: this.webConsoleController })
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .fileAccess(false)
            .onPageBegin(() => {
              this.webConsoleLoading = true;
              this.webConsoleError = '';
            })
            .onPageEnd(() => {
              this.webConsoleLoading = false;
            })
            .onErrorReceive((event: OnErrorReceiveEvent) => {
              this.webConsoleLoading = false;
              if (!event.request.isMainFrame) {
                return;
              }
              this.webConsoleError = this.tr('打不开：') + event.error.getErrorInfo()
                + ' · ' + this.webConsoleHint();
            })
            .width('100%')
            .height('100%')
            .backgroundColor(this.pal().bg)
          if (this.webConsoleLoading) {
            LoadingProgress()
              .width(28)
              .height(28)
              .color('#22D3EE')
          }
        }
        .layoutWeight(1)
        .width('100%')
        .borderRadius(12)
        .clip(true)
        .border({ width: 1, color: this.pal().border })
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 14 })
    .backgroundColor(this.pal().bg)
  }

  /** 会话终端：xterm.js 渲染（ANSI 颜色/清屏都支持），输入走宿主页的输入框。 */
  @Builder
  TerminalOverlay() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(this.tr('终端'))
          .fontSize(this.fs(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.pal().text)
        if (this.terminalTitle.length > 0) {
          Text(this.terminalTitle)
            .fontSize(this.fs(10))
            .fontColor(this.pal().text3)
            .maxLines(1)
            .constraintSize({ maxWidth: 140 })
        }
        Blank()
        Text(this.terminalWritable ? this.tr('可输入') : this.tr('只读'))
          .fontSize(this.fs(10))
          .fontColor(this.terminalWritable ? '#34D399' : this.pal().text3)
        Text(this.tr('收起'))
          .fontSize(this.fs(13))
          .fontColor('#22D3EE')
          .padding({ left: 8 })
          .onClick(() => {
            this.closeTerminalOverlay();
          })
      }
      .width('100%')

      Web({ src: $rawfile('terminal.html'), controller: this.terminalController })
        .javaScriptAccess(true)
        .domStorageAccess(false)
        .fileAccess(false)
        .javaScriptProxy({
          object: this.terminalBridge,
          name: 'dshTermBridge',
          methodList: ['onTerminalData', 'onTerminalReady'],
          controller: this.terminalController
        })
        .onPageEnd(() => {
          this.terminalReady = true;
          this.flushTerminalPending();
        })
        .layoutWeight(1)
        .width('100%')
        .borderRadius(10)
        .backgroundColor('#0b1220')

      Row({ space: 8 }) {
        TextInput({ text: this.terminalInput, placeholder: this.tr('输入命令后回车') })
          .layoutWeight(1)
          .height(40)
          .fontSize(this.fs(13))
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 12, right: 12 })
          .enabled(this.terminalWritable)
          .onChange((value: string) => {
            this.terminalInput = value;
          })
          .onSubmit(() => {
            this.sendTerminalInput();
          })
        Text(this.tr('发送'))
          .fontSize(this.fs(13))
          .fontColor(this.terminalWritable ? '#22D3EE' : this.pal().text3)
          .padding({ left: 14, right: 14, top: 8, bottom: 8 })
          .backgroundColor('rgba(34,211,238,0.10)')
          .borderRadius(10)
          .onClick(() => {
            this.sendTerminalInput();
          })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 18 })
    .backgroundColor(this.pal().bg)
  }
  @Builder
  DiagnosticsOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.55)')
        .onClick(() => {
          this.diagnosticsOpen = false;
        })
      Column({ space: 10 }) {
        Row({ space: 10 }) {
          Text(this.tr('连接诊断'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.tr('自检'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .onClick(() => {
              this.runtime.runSelfCheck().then((lines: string[]) => {
                this.selfCheckLines = lines;
              }).catch(() => {
                this.selfCheckLines = [this.tr('自检失败：读不到运行时状态')];
              });
            })
          Text(this.tr('存文件'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .onClick(() => {
              const path: string = this.runtime.exportDiagnosticsToFile();
              promptAction.showToast({ message: path.length > 0
                ? this.tr('已保存，可用 hdc file recv 拉走') + '\n' + path
                : this.tr('导出失败（存储不可用）') });
            })
          Text(this.tr('复制'))
            .fontSize(this.fs(12))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            .onClick(() => {
              const lines: string[] = this.runtime.diagnosticsLines()
                .concat(['', this.tr('最近事件：')])
                .concat(this.runtime.linkEvents)
                .concat(['', 'link.log: ' + this.runtime.linkLogPath()])
                .concat(this.runtime.linkLogTail());
              const data: pasteboard.PasteData = pasteboard.createData(
                pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'));
              pasteboard.getSystemPasteboard().setData(data).then(() => {
                promptAction.showToast({ message: this.tr('诊断信息已复制') });
              }).catch(() => undefined);
            })
          Text(this.tr('收起'))
            .fontSize(this.fs(13))
            .fontColor('#22D3EE')
            .padding({ left: 8, right: 2, top: 6, bottom: 6 })
            .onClick(() => {
              this.diagnosticsOpen = false;
            })
        }
        .width('100%')
        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.runtime.diagnosticsLines(), (line: string) => {
              Text(line)
                .fontSize(this.fs(12))
                .fontColor(this.pal().text2)
                .width('100%')
                .textAlign(TextAlign.Start)
            }, (line: string) => line)
            if (this.selfCheckLines.length > 0) {
              Column()
                .width('100%')
                .height(0.5)
                .backgroundColor(this.pal().border)
                .margin({ top: 4, bottom: 4 })
              Text(this.tr('自检结果'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
              ForEach(this.selfCheckLines, (line: string) => {
                Text(line)
                  .fontSize(this.fs(12))
                  .fontColor(line.startsWith('✓') ? '#3FCF8E'
                    : (line.startsWith('!') ? '#F5A623' : this.pal().text2))
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }, (line: string, index: number) => `check:${index}:${line}`)
            }
            Column()
              .width('100%')
              .height(0.5)
              .backgroundColor(this.pal().border)
              .margin({ top: 4, bottom: 4 })
            Text(this.tr('最近事件'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .width('100%')
              .textAlign(TextAlign.Start)
            if (this.runtime.linkEvents.length === 0) {
              Text(this.tr('还没有记录'))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
            } else {
              ForEach(this.runtime.linkEvents, (line: string) => {
                Text(line)
                  .fontSize(this.fs(11))
                  .fontColor(this.pal().text2)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }, (line: string) => line)
            }
            Column()
              .width('100%')
              .height(0.5)
              .backgroundColor(this.pal().border)
              .margin({ top: 4, bottom: 4 })
            Text(this.tr('链路日志（已落盘，重启 App 也保留）'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .width('100%')
              .textAlign(TextAlign.Start)
            if (this.runtime.linkLogTail().length === 0) {
              Text(this.tr('还没有记录'))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text3)
                .width('100%')
                .textAlign(TextAlign.Start)
            } else {
              ForEach(this.runtime.linkLogTail(), (line: string) => {
                Text(line)
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }, (line: string) => line)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Auto)
      }
      .width('100%')
      .height('62%')
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 全屏编辑：写长 prompt 时不受输入坞高度和候选条限制。 */
  @Builder
  ExpandedComposerOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(8,12,24,0.55)')
        .onClick(() => {
          this.composerExpanded = false;
        })
      Column({ space: 10 }) {
        Row({ space: 10 }) {
          Text(this.tr('编辑消息'))
            .fontSize(this.fs(16))
            .fontWeight(FontWeight.Medium)
            .fontColor(this.pal().text)
          Blank()
          Text(this.promptInput.length + this.tr(' 字'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
          Text(this.tr('收起'))
            .fontSize(this.fs(13))
            .fontColor('#22D3EE')
            .padding({ left: 10, right: 4, top: 6, bottom: 6 })
            .onClick(() => {
              this.composerExpanded = false;
            })
        }
        .width('100%')
        TextArea({ text: this.promptInput,
          placeholder: this.tr('在这里写长消息（Enter 发送 · Shift+Enter 换行）') })
          .layoutWeight(1)
          .width('100%')
          .onKeyEvent((event: KeyEvent) => {
            if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_ENTER) {
              return;
            }
            try {
              if (this.enterSends()) {
                if (this.modifierPressed(event, 'Shift')) {
                  return;
                }
                this.composerExpanded = false;
                this.sendTap();
              } else if (this.ctrlEnterPressed(event)) {
                this.composerExpanded = false;
                this.sendTap();
              }
            } catch (error) {
              LinkLog.write('key', '回车发送异常（长编辑）：' + errorMessage(error));
            }
          })
          .enterKeyType(this.enterSends() ? EnterKeyType.Send : EnterKeyType.NEW_LINE)
          .onSubmit(() => {
            if (this.enterSends()) {
              this.composerExpanded = false;
              this.sendTap();
            }
          })
          .backgroundColor(this.pal().inputBg)
          .fontColor(this.pal().text)
          .fontSize(this.fs(15))
          .borderRadius(14)
          .border({ width: 1, color: this.pal().border })
          .padding(12)
          .onChange((value: string) => {
            this.promptInput = value;
            this.runtime.saveDraft(this.currentSessionId, value);
          })
        Row({ space: 10 }) {
          if (this.pendingImages.length > 0) {
            Text(this.pendingImages.length + this.tr(' 张图待发'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
          }
          Blank()
          Button(this.tr('发送'))
            .height(40)
            .fontSize(this.fs(14))
            .fontColor('#FFFFFF')
            .padding({ left: 26, right: 26 })
            .borderRadius(20)
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .enabled(this.promptInput.trim().length > 0 || this.pendingImages.length > 0)
            .onClick(() => {
              this.composerExpanded = false;
              this.sendTap();
            })
        }
        .width('100%')
      }
      .width('100%')
      .height('78%')
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 380 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 200, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 新建会话前选工作区：默认沿用当前会话，也可以从主机工作区列表里挑。 */
  @Builder
  NewSessionWorkspaceOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.newSessionSheetOpen = false;
        })
      Column({ space: 12 }) {
        Row() {
          Text(this.tr('新建会话'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.newSessionSheetOpen = false;
            })
        }
        .width('100%')

        Text(this.tr('选择工作区（会话创建后不能修改）'))
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .width('100%')

        // 兜底选项永远在：主机不支持工作区列表时也能照常新建会话。
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.tr('当前工作区'))
              .fontSize(this.fs(14))
              .fontWeight(FontWeight.Medium)
              .fontColor(this.pal().text)
            Text(this.tr('沿用上一个会话的目录'))
              .fontSize(this.fs(11))
              .fontColor(this.pal().text3)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Text('›')
            .fontSize(this.fs(16))
            .fontColor(this.pal().text3)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .backgroundColor(this.pal().inputBg)
        .borderRadius(12)
        .onClick(() => {
          this.startNewSession('');
        })

        if (this.workspaces.length > 0) {
          Scroll() {
            Column({ space: 6 }) {
              ForEach(this.workspaces, (ws: HarnessWorkspace) => {
                Row({ space: 10 }) {
                  Column({ space: 2 }) {
                    Text(ws.title.length > 0 ? ws.title : ws.path)
                      .fontSize(this.fs(14))
                      .fontColor(this.pal().text)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                    Text(ws.path)
                      .fontSize(this.fs(11))
                      .fontColor(this.pal().text3)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  if (ws.workspaceId === this.selectedWorkspaceId) {
                    Text('✓')
                      .fontSize(this.fs(14))
                      .fontColor('#22D3EE')
                  }
                }
                .width('100%')
                .padding({ left: 14, right: 14, top: 10, bottom: 10 })
                .backgroundColor(this.pal().inputBg)
                .borderRadius(12)
                .border({ width: 1, color: ws.workspaceId === this.selectedWorkspaceId
                  ? 'rgba(34,211,238,0.45)' : this.pal().border })
                .onClick(() => {
                  this.startNewSession(ws.workspaceId);
                })
              }, (ws: HarnessWorkspace) =>
                `${ws.workspaceId}#${this.languageMode}#${ws.title}#${ws.path}#`
                + `${this.selectedWorkspaceId === ws.workspaceId ? '1' : '0'}`)
            }
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxHeight: 300 })
          .scrollBar(BarState.Off)
        } else {
          Text(this.tr('主机还没配置工作区，将沿用当前工作区'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  WorkspaceCreateOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.workspaceCreateOpen = false;
        })
      Column({ space: 12 }) {
        Row() {
          Text(this.tr('新建工作区'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.workspaceCreateOpen = false;
            })
        }
        .width('100%')

        Column({ space: 6 }) {
          Text(this.tr('主机上的目录（绝对路径）'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
          TextInput({ text: this.workspacePathInput, placeholder: '/home/user/project' })
            .width('100%')
            .height(46)
            .fontSize(this.fs(14))
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .backgroundColor(this.pal().inputBg)
            .borderRadius(12)
            .border({ width: 1, color: this.pal().border })
            .padding({ left: 14, right: 14 })
            .onChange((value: string) => {
              this.workspacePathInput = value;
            })
          if (this.runtime.browsePath.length > 0) {
            Text(this.tr('填入当前浏览目录') + '：' + this.runtime.browsePath)
              .fontSize(this.fs(10))
              .fontColor('#22D3EE')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .onClick(() => {
                this.workspacePathInput = this.runtime.browsePath;
              })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          Text(this.tr('显示名称（可留空）'))
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .width('100%')
          TextInput({ text: this.workspaceNameDraft, placeholder: this.tr('留空则用目录名') })
            .width('100%')
            .height(46)
            .fontSize(this.fs(14))
            .fontColor(this.pal().text)
            .placeholderColor(this.pal().text3)
            .backgroundColor(this.pal().inputBg)
            .borderRadius(12)
            .border({ width: 1, color: this.pal().border })
            .padding({ left: 14, right: 14 })
            .onChange((value: string) => {
              this.workspaceNameDraft = value;
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Text(this.tr('创建'))
          .fontSize(this.fs(14))
          .fontColor('#FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 13, bottom: 13 })
          .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
          .borderRadius(12)
          .onClick(() => {
            const path: string = this.workspacePathInput.trim();
            if (path.length === 0) {
              promptAction.showToast({ message: this.tr('先填一个主机上的绝对路径') });
              return;
            }
            this.runtime.createWorkspace(path, this.workspaceNameDraft.trim());
            this.workspaceCreateOpen = false;
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 轨迹条目：只挑工具调用，按 seq 升序。 */
  private trajectoryItems(): ChatItem[] {
    const out: ChatItem[] = [];
    for (const item of this.messages) {
      if (item.kind === 'tool') {
        out.push(item);
      }
    }
    out.sort((a: ChatItem, b: ChatItem) => a.seq - b.seq);
    return out;
  }

  /** 执行轨迹：整个会话的工具调用时间线，点开可看完整参数。 */
  @Builder
  TrajectoryOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.trajectoryOpen = false;
        })
      Column({ space: 8 }) {
        Row() {
          Text(this.tr('执行轨迹'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Text(' ' + this.trajectoryItems().length + '')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.trajectoryOpen = false;
            })
        }
        .width('100%')
        .padding({ bottom: 4 })

        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.trajectoryItems(), (item: ChatItem) => {
              Row({ space: 10 }) {
                Column()
                  .width(2)
                  .height(34)
                  .borderRadius(1)
                  .backgroundColor(item.toolState === 'failed'
                    ? 'rgba(248,87,73,0.55)' : this.pal().border)
                Column({ space: 3 }) {
                  Row({ space: 6 }) {
                    Text(item.toolName.length > 0 ? item.toolName : this.tr('工具'))
                      .fontSize(this.fs(13))
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.pal().text)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(item.toolState === 'failed' ? this.tr('失败')
                      : (item.toolState === 'running' ? this.tr('运行中') : this.tr('完成')))
                      .fontSize(this.fs(10))
                      .fontColor(item.toolState === 'failed' ? '#F85749'
                        : (item.toolState === 'running' ? '#22D3EE' : this.pal().text3))
                  }
                  .width('100%')
                  if (item.summary.length > 0) {
                    Text(item.summary)
                      .fontSize(this.fs(11))
                      .fontColor(this.pal().text2)
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  if (item.text.length > 0) {
                    Text(item.text)
                      .fontSize(this.fs(10))
                      .fontColor(this.pal().text3)
                      .fontFamily('monospace')
                      .maxLines(3)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .backgroundColor(this.pal().card)
              .borderRadius(12)
              .border({ width: 1, color: this.pal().border })
            }, (item: ChatItem) => 'traj-' + item.id + '-' + item.rev)
            if (this.trajectoryItems().length === 0) {
              Text(this.tr('本次会话还没有工具调用'))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text3)
                .padding({ top: 12, bottom: 12 })
            }
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.62 : 420 })
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Auto)
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: 560 })
      .padding({ left: 20, right: 20, top: 16, bottom: 22 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 22, topRight: 22 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 340 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 当前会话里搜消息：命中片段列表，点一条滚过去。 */
  private inSessionHits(): ChatItem[] {
    const query: string = this.inSessionQuery.trim().toLowerCase();
    if (query.length === 0) {
      return [];
    }
    const out: ChatItem[] = [];
    for (const item of this.messages) {
      if (item.text.toLowerCase().indexOf(query) >= 0) {
        out.push(item);
      }
    }
    return out.slice(0, 40);
  }

  private scrollToMessage(messageId: string): void {
    const rows: ChatItem[] = this.chatRows();
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].id === messageId) {
        this.stickToBottom = false;
        this.scroller.scrollToIndex(i, true);
        return;
      }
    }
  }

  /** 命中片段拆成「前缀 / 命中词 / 后缀」三段，方便分别上色。 */
  private hitParts(text: string): string[] {
    const query: string = this.inSessionQuery.trim();
    const lower: string = text.toLowerCase();
    const index: number = query.length === 0 ? -1 : lower.indexOf(query.toLowerCase());
    if (index < 0) {
      const head: string = text.length > 60 ? text.substring(0, 60) + '…' : text;
      return [head, '', ''];
    }
    const start: number = Math.max(0, index - 20);
    const end: number = Math.min(text.length, index + query.length + 30);
    const before: string = (start > 0 ? '…' : '') + text.substring(start, index);
    const hit: string = text.substring(index, index + query.length);
    const after: string = text.substring(index + query.length, end) + (end < text.length ? '…' : '');
    return [before, hit, after];
  }

  @Builder
  InSessionSearchOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.inSessionSearchOpen = false;
        })
      Column({ space: 8 }) {
        Row() {
          Text(this.tr('搜索本会话'))
            .fontSize(this.fs(15))
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('✕')
            .fontSize(this.fs(15))
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.inSessionSearchOpen = false;
            })
        }
        .width('100%')
        TextInput({ text: this.inSessionQuery, placeholder: this.tr('输入关键词…') })
          .width('100%')
          .height(42)
          .fontSize(this.fs(13))
          .fontColor(this.pal().text)
          .placeholderColor(this.pal().text3)
          .backgroundColor(this.pal().inputBg)
          .borderRadius(10)
          .border({ width: 1, color: this.pal().border })
          .padding({ left: 12, right: 12 })
          .onChange((value: string) => {
            this.inSessionQuery = value;
          })
        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.inSessionHits(), (item: ChatItem) => {
              Row({ space: 8 }) {
                Text(item.kind === 'user' ? '我' : '答')
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
                  .width(16)
                Text() {
                  Span(this.hitParts(item.text)[0])
                    .fontColor(this.pal().text2)
                  Span(this.hitParts(item.text)[1])
                    .fontColor('#22D3EE')
                    .fontWeight(FontWeight.Medium)
                  Span(this.hitParts(item.text)[2])
                    .fontColor(this.pal().text2)
                }
                .fontSize(this.fs(11))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
                Text(item.timestamp > 0 ? formatClock(item.timestamp) : '')
                  .fontSize(this.fs(10))
                  .fontColor(this.pal().text3)
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .backgroundColor(this.pal().card)
              .borderRadius(10)
              .border({ width: 1, color: this.pal().border })
              .onClick(() => {
                this.inSessionSearchOpen = false;
                this.scrollToMessage(item.id);
              })
            }, (item: ChatItem) => 'hit-' + item.id)
            if (this.inSessionQuery.trim().length > 0 && this.inSessionHits().length === 0) {
              Text(this.tr('没有匹配的消息'))
                .fontSize(this.fs(11))
                .fontColor(this.pal().text3)
                .padding({ top: 10, bottom: 10 })
            }
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.5 : 320 })
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Off)
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: 420 })
      .padding({ left: 16, right: 16, top: 14, bottom: 18 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
    }
    .width('100%')
    .height('100%')
  }

  /** 本地提示词库：点一条就填进输入框，也可以就地增删。 */
  @Builder
  PromptPanelOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.dialogScrim())
        .onClick(() => {
          this.promptPanelOpen = false;
        })
      Column({ space: 10 }) {
        Row() {
          Text(this.tr('提示词'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.pal().text)
          Blank()
          Text('✕')
            .fontSize(15)
            .fontColor(this.pal().text3)
            .width(30)
            .height(30)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.promptPanelOpen = false;
            })
        }
        .width('100%')

        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.runtime.prompts, (item: string) => {
              Row({ space: 10 }) {
                Text(item)
                  .fontSize(this.fs(13))
                  .fontColor(this.pal().text)
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text('✕')
                  .fontSize(this.fs(12))
                  .fontColor(this.pal().text3)
                  .padding({ left: 6, right: 6, top: 4, bottom: 4 })
                  .onClick(() => {
                    this.runtime.removePrompt(item);
                  })
              }
              .width('100%')
              .padding({ left: 12, right: 10, top: 10, bottom: 10 })
              .backgroundColor(this.pal().card)
              .borderRadius(12)
              .border({ width: 1, color: this.pal().border })
              .onClick(() => {
                this.promptInput = item;
                this.runtime.saveDraft(this.currentSessionId, item);
                this.promptPanelOpen = false;
              })
            }, (item: string) => 'prompt-' + item)
            if (this.runtime.prompts.length === 0) {
              Text(this.tr('还没有提示词，下面加一条'))
                .fontSize(this.fs(12))
                .fontColor(this.pal().text3)
                .padding({ top: 6, bottom: 6 })
            }
          }
          .width('100%')
        }
        .constraintSize({ maxHeight: this.windowHeightVp > 0 ? this.windowHeightVp * 0.42 : 300 })
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Off)
        .width('100%')

        Row({ space: 8 }) {
          TextInput({ text: this.promptDraftInput, placeholder: this.tr('新增一条提示词…') })
            .layoutWeight(1)
            .height(42)
            .backgroundColor(this.pal().inputBg)
            .fontColor(this.pal().text)
            .fontSize(this.fs(14))
            .placeholderColor(this.pal().text3)
            .borderRadius(12)
            .padding({ left: 14, right: 14 })
            .onChange((value: string) => {
              this.promptDraftInput = value;
            })
          Text(this.tr('添加'))
            .fontSize(this.fs(13))
            .fontColor('#FFFFFF')
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .borderRadius(12)
            .onClick(() => {
              this.runtime.addPrompt(this.promptDraftInput);
              this.promptDraftInput = '';
            })
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: 520 })
      .padding({ left: 20, right: 20, top: 16, bottom: 22 })
      .backgroundColor(this.overlayGlass())
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDarkUi ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
        adaptiveColor: AdaptiveColor.DEFAULT,
        blurOptions: { grayscale: [0, 12] }
      })
      .borderRadius({ topLeft: 22, topRight: 22 })
      .border({ width: { top: 0.5 }, color: this.pal().borderStrong })
      .transition(TransitionEffect.translate({ y: 320 })
        .combine(TransitionEffect.opacity(0))
        .animation({ duration: 220, curve: Curve.Friction }))
    }
    .width('100%')
    .height('100%')
  }

  /** 底部弹层的统一底色：半透明 + 背景磨砂，透出后面的会话内容。 */
  /** 窄屏（手机竖屏）顶栏空间紧：隐藏「切换」二字，只留主机名与箭头。 */
  /**
   * 顶栏标题的最大宽度：整行里居中，右侧固定占 120vp 按钮，
   * 不扣掉就会压到齿轮上（手机上尤其明显）。两侧各留 130 的余量。
   */
  private headerTitleCap(): number {
    const width: number = this.windowWidthVp > 0 ? this.windowWidthVp : 360;
    // 右侧 3 颗按钮各 40vp + 8 边距；左侧返回键 38vp。标题居中，两侧都要让出来，
    // 再减掉胶囊自身左右内边距 20，才是文字能用的宽度。
    const cap: number = width - 2 * 128 - 20;
    return Math.max(72, Math.min(200, cap));
  }

  private compactHeader(): boolean {
    return this.windowWidthVp > 0 && this.windowWidthVp < 520;
  }

  private overlayGlass(): string {
    // 透一点才看得出是磨砂：弹层背后的会话内容要能隐约透出来
    return this.isDarkUi ? 'rgba(26,32,48,0.38)' : 'rgba(252,253,255,0.55)';
  }

  /** 弹层背后的遮罩：比面板更淡，避免整体压成一块黑。 */
  private dialogScrim(): string {
    return this.isDarkUi ? 'rgba(4,8,16,0.18)' : 'rgba(20,30,50,0.10)';
  }

  /** 输入框聚焦时的一层柔光：左右两端各留一点扩散，视觉上和两侧按键的光连成一条。 */
  @Builder
  InputGlow() {
    // 宽屏输入框已经并入统一圆角底板：这层柔光没了胶囊边框约束会糊成一块白方块，直接不画。
    if (!this.isWideLayout()) {
      Column()
        .width('100%')
        .height('100%')
        .radialGradient({
          center: ['50%', '42%'],
          radius: 220,
          colors: [
            ['rgba(255,255,255,0.58)', 0],
            ['rgba(255,255,255,0.26)', 0.45],
            ['rgba(255,255,255,0.08)', 0.75],
            ['rgba(255,255,255,0)', 1]
          ]
        })
        .opacity(this.inputFocused ? 1 : 0.72)
        .animation({ duration: 220, curve: Curve.EaseOut })
        .hitTestBehavior(HitTestMode.None)
    }
  }

  /** 单块玻璃上的跟手光斑：谁被按就亮谁，坐标就是那一块自己的局部坐标。 */
  @Builder
  DockSpot(radius: number) {
    // 宽屏按钮已平铺进统一底板，没有圆形玻璃可依附，光斑会露出方角，同样不画。
    if (!this.isWideLayout()) {
      Column()
        .width('100%')
        .height('100%')
        .radialGradient({
          center: [this.dockLightX, this.dockLightY],
          radius: radius,
          colors: [
            ['rgba(255,255,255,0.62)', 0],
            ['rgba(255,255,255,0.20)', 0.45],
            ['rgba(255,255,255,0)', 1]
          ]
        })
        .opacity(this.dockLightOpacity)
        .hitTestBehavior(HitTestMode.None)
    }
  }

  /** 顶栏图标：22 的图形 + 40 的点击区，齿轮/加号/三横摆在一起比例才一致。 */
  @Builder
  TopIcon(icon: Resource, action: () => void) {
    Row() {
      Image(icon)
        .width(22)
        .height(22)
        .fillColor(this.pal().text2)
    }
    .width(40)
    .height(40)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    // PC/大屏：Tab 能走到、Enter/Space 能按下去（官方无障碍与键盘操作要求）
    .focusable(true)
    .onClick(() => {
      action();
    })
    .onKeyEvent((event: KeyEvent) => {
      if (event.type === KeyType.Down
        && (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_SPACE)) {
        action();
      }
    })
  }

  /**
   * 折叠后的连续工具调用：左边一条竖线当时间轴，一行「N 步」，点一下摊开。
   * 不再套整块卡片，聊天流里不抢视线。
   */
  @Builder
  ToolRunRow(item: ChatItem) {
    Row({ space: 10 }) {
      Column()
        .width(2)
        .height(22)
        .borderRadius(1)
        .backgroundColor(item.toolState === 'failed'
          ? 'rgba(248,87,73,0.55)' : this.pal().border)
      if (item.toolState === 'running') {
        LoadingProgress()
          .width(12)
          .height(12)
          .color('#22D3EE')
      } else {
        Column()
          .width(6)
          .height(6)
          .borderRadius(3)
          .backgroundColor(item.toolState === 'failed' ? '#F85749' : '#34D399')
      }
      Text(item.text)
        .fontSize(this.fs(12))
        .fontColor(this.pal().text2)
      if (item.summary.length > 0) {
        Text(item.summary)
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      } else {
        Blank()
      }
      Text(item.rev === 1 ? '⌃' : '⌄')
        .fontSize(this.fs(12))
        .fontColor(this.pal().text3)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.toggleRun(item.requestRpcId);
    })
  }

  /** 摊开后的单条工具调用：缩进对齐时间轴，只留一行摘要，不再是一块厚卡片。 */
  @Builder
  ToolRow(item: ChatItem) {
    Row({ space: 8 }) {
      if (item.toolState === 'running') {
        LoadingProgress()
          .width(10)
          .height(10)
          .color('#22D3EE')
      } else {
        Column()
          .width(4)
          .height(4)
          .borderRadius(2)
          .backgroundColor(item.toolState === 'failed' ? '#F85749' : this.pal().text3)
      }
      Text(item.toolName)
        .fontSize(this.fs(12))
        .fontColor(this.pal().text2)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      // 两行预览（参考 dsh-go）：第一行命令、第二行结果末行；运行中第二行显示「运行中…」
      if (item.summary.length > 0) {
        Text(item.summary)
          .fontSize(this.fs(11))
          .fontColor(this.pal().text3)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      } else if (item.text.length > 0) {
        Text(item.summary.length > 0 ? item.summary : item.text)
          .fontSize(this.fs(10))
          .fontColor(item.toolState === 'failed' ? '#F85749' : this.pal().text3)
          .fontFamily('monospace')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      } else {
        Blank()
      }
    }
    .width('100%')
    .padding({ top: 3, bottom: 3, left: 24, right: 6 })
    .onClick(() => {
      const payload: string = item.text.length > 0 ? item.text : item.summary;
      if (payload.length === 0) {
        return;
      }
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, payload);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        promptAction.showToast({ message: this.tr('已复制该条命令') });
      }).catch(() => undefined);
    })
  }

  /**
   * 审批卡外观：主会话与 Bot 共用同一个抽屉、同一对按钮，只有回调不同。
   * - 主会话：ApprovalRow 注入帧驱动的 respondApproval
   * - Bot：BotApprovalCard 注入 answerBotApproval
   * 数据流不在这里，两个会话各走各的。
   */
  @Builder
  ApprovalCard(item: ChatItem, onAllow: () => void, onDeny: () => void) {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        Text('!')
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor('#F5A623')
        Text(this.tr('需要批准'))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F5A623')
          .letterSpacing(1)
      }
      Text(item.toolName)
        .fontSize(14)
        .fontColor(this.pal().text)
        .textAlign(TextAlign.Start)
      if (item.reason.length > 0) {
        Text(item.reason)
          .fontSize(12)
          .fontColor(this.pal().text2)
          .textAlign(TextAlign.Start)
      }
      if (item.staleHint.length > 0 && item.approvalOutcome.length === 0) {
        Text(item.staleHint)
          .fontSize(11)
          .fontColor('#F5A623')
          .textAlign(TextAlign.Start)
      }
      if (item.approvalOutcome.length === 0 && item.timestamp > 0) {
        Text(waitLabel(item.timestamp, this.en()) + (waitLooksStale(item.timestamp)
          ? (this.en() ? ' · host may have timed out' : ' · 主机可能已超时') : ''))
          .fontSize(11)
          .fontColor(waitLooksStale(item.timestamp) ? '#F85749' : this.pal().text3)
          .textAlign(TextAlign.Start)
      }
      if (item.approvalOutcome.length === 0) {
        Row({ space: 8 }) {
          Button(this.tr('允许'))
            .layoutWeight(1)
            .height(36)
            .fontSize(14)
            .backgroundColor(Color.Transparent)
            .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
            .fontColor('#FFFFFF')
            .borderRadius(12)
            .onClick(() => {
              onAllow();
            })
          Button(this.tr('拒绝'))
            .layoutWeight(1)
            .height(36)
            .fontSize(14)
            .backgroundColor('rgba(248,87,73,0.12)')
            .fontColor('#F85749')
            .borderRadius(12)
            .border({ width: 1, color: 'rgba(248,87,73,0.35)' })
            .onClick(() => {
              onDeny();
            })
        }
        .width('100%')
      } else {
        Text(approvalOutcomeLabel(item.approvalOutcome))
          .fontSize(12)
          .fontColor(this.pal().text2)
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor('rgba(245,166,35,0.09)')
    .borderRadius(14)
    .border({ width: 1, color: 'rgba(245,166,35,0.28)' })
    .alignItems(HorizontalAlign.Start)
  }

  /** 主会话审批卡：外观走 ApprovalCard，回调是原来的帧驱动 respondApproval。 */
  @Builder
  ApprovalRow(item: ChatItem) {
    this.ApprovalCard(item,
      () => {
        this.runtime.respondApproval(item, true);
      },
      () => {
        this.runtime.respondApproval(item, false);
      })
  }

  /** Bot 审批卡：同一副外观，回调换成 runtime.answerBotApproval（数据流仍是 Bot 自己的）。 */
  @Builder
  BotApprovalCard(row: BotApprovalRow) {
    this.ApprovalCard(botApprovalToChatItem(row),
      () => {
        this.runtime.answerBotApproval(row.id, true).catch(() => undefined);
      },
      () => {
        this.runtime.answerBotApproval(row.id, false).catch(() => undefined);
      })
  }

  /** 从运行时消息里找「助手文字选择题」并镜像到 @State（只在内容变化时写，避免每 2 秒 poll 重绘）。 */
  private syncReplyOptions(): void {
    const found: TextReplyQuestion | undefined = textReplyOptions(this.runtime.messages);
    if (found === undefined) {
      if (this.replyQuestionKey.length > 0) {
        this.replyQuestionKey = '';
        this.replyQuestionText = '';
        this.replyOptions = [];
      }
      return;
    }
    const key: string = found.id + '|' + found.question + '|' + found.options.length + '|' + found.options.join('|');
    if (key === this.replyQuestionKey) {
      return;
    }
    this.replyQuestionKey = key;
    this.replyQuestionText = found.question;
    this.replyOptions = found.options.slice();
  }

  /** 问答卡当前页：存在 ChatItem.questionPage 上（运行时 clone + rev 才触发列表重建）。 */
  private questionPageFor(item: ChatItem): number {
    const max: number = item.questions.length > 0 ? item.questions.length - 1 : 0;
    const page: number = item.questionPage;
    if (page < 0) {
      return 0;
    }
    return page > max ? max : page;
  }

  private setQuestionPage(item: ChatItem, page: number): void {
    this.runtime.setQuestionPage(item, page);
  }

  private questionCustomFor(item: ChatItem, question: ChatQuestion): string {
    const value: string | undefined = this.questionCustoms[item.id + ':' + question.id];
    return value !== undefined ? value : '';
  }

  private setQuestionCustom(item: ChatItem, question: ChatQuestion, text: string): void {
    const next: Record<string, string> = {};
    const keys: string[] = Object.keys(this.questionCustoms);
    for (const key of keys) {
      next[key] = this.questionCustoms[key];
    }
    next[item.id + ':' + question.id] = text;
    this.questionCustoms = next;
  }

  private clearQuestionCustom(item: ChatItem, question: ChatQuestion): void {
    const field: string = item.id + ':' + question.id;
    const existing: string | undefined = this.questionCustoms[field];
    if (existing === undefined || existing.length === 0) {
      return;
    }
    const next: Record<string, string> = {};
    const keys: string[] = Object.keys(this.questionCustoms);
    for (const key of keys) {
      if (key !== field) {
        next[key] = this.questionCustoms[key];
      }
    }
    this.questionCustoms = next;
  }

  /** 这一题算不算已答：有选中项或自由文本非空。 */
  private questionAnswered(item: ChatItem, question: ChatQuestion): boolean {
    return question.selectedLabels.length > 0 || this.questionCustomFor(item, question).trim().length > 0;
  }

  private allQuestionsAnswered(item: ChatItem): boolean {
    if (item.questions.length === 0) {
      return false;
    }
    for (const question of item.questions) {
      if (!this.questionAnswered(item, question)) {
        return false;
      }
    }
    return true;
  }

  private isLastQuestionPage(item: ChatItem): boolean {
    return item.questions.length <= 1 || this.questionPageFor(item) >= item.questions.length - 1;
  }

  private currentQuestionAnswered(item: ChatItem): boolean {
    const index: number = this.questionPageFor(item);
    if (item.questions.length === 0 || index < 0 || index >= item.questions.length) {
      return false;
    }
    return this.questionAnswered(item, item.questions[index]);
  }

  /** 文字选择题点一下：把该选项当普通消息发出去（不解析审批/工具）。 */
  private sendQuickReply(text: string): void {
    const trimmed: string = text.trim();
    if (trimmed.length === 0 || this.reconnecting || this.runtime.phase !== PHASE_CHAT) {
      return;
    }
    this.replyDismissedKey = this.replyQuestionKey;
    this.promptInput = '';
    this.runtime.saveDraft(this.currentSessionId, '');
    this.runtime.sendPrompt(trimmed, [], [], []);
    this.markSendJustNow();
    this.stickToBottom = true;
    setTimeout(() => {
      this.scrollChatToBottom();
    }, 80);
  }

  /** 助手文字选择题卡片：贴输入坞上方，点选项 = 发一条普通消息。 */
  @Builder
  ReplyOptionsDock() {
    if (this.replyQuestionKey.length > 0 && this.replyDismissedKey !== this.replyQuestionKey
      && this.replyOptions.length > 0
      && this.promptInput.length === 0 && this.pendingImages.length === 0 && this.pendingFiles.length === 0) {
      Column({ space: 6 }) {
        Row({ space: 6 }) {
          Text('💬')
            .fontSize(this.fs(12))
          Text(this.replyQuestionText)
            .fontSize(this.fs(12))
            .fontColor(this.pal().text2)
            .layoutWeight(1)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('✕')
            .fontSize(this.fs(12))
            .fontColor(this.pal().text3)
            .padding({ left: 8, right: 2, top: 2, bottom: 2 })
            .onClick(() => {
              this.replyDismissedKey = this.replyQuestionKey;
            })
        }
        .width('100%')
        Flex({ wrap: FlexWrap.Wrap, direction: FlexDirection.Row }) {
          ForEach(this.replyOptions, (option: string) => {
            Text(option)
              .fontSize(this.fs(12))
              .fontColor(this.pal().text)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor(this.pal().chip)
              .borderRadius(14)
              .border({ width: 1, color: this.pal().borderStrong })
              .margin({ right: 6, bottom: 6 })
              .onClick(() => {
                this.sendQuickReply(option);
              })
          }, (option: string) => 'reply-option:' + option)
        }
        .width('100%')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .backgroundColor(this.pal().panel)
      .borderRadius(14)
      .border({ width: 1, color: this.pal().border })
      .margin({ bottom: 6 })
    }
  }

  @Builder
  QuestionRow(item: ChatItem) {
    Column({ space: 10 }) {
      Row({ space: 6 }) {
        Text('?')
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor('#22D3EE')
        Text('需要回答')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#22D3EE')
          .letterSpacing(1)
        if (item.questions.length > 1) {
          Text((this.questionPageFor(item) + 1) + ' / ' + item.questions.length)
            .fontSize(this.fs(11))
            .fontColor(this.pal().text3)
            .margin({ left: 6 })
        }
      }
      if (item.questions.length > 0) {
        this.QuestionPageContent(item, item.questions[this.questionPageFor(item)])
      }
      if (item.staleHint.length > 0 && item.questionOutcome.length === 0) {
        Text(item.staleHint)
          .fontSize(11)
          .fontColor('#F5A623')
          .textAlign(TextAlign.Start)
      }
      if (item.questionOutcome.length === 0 && item.timestamp > 0) {
        Text(waitLabel(item.timestamp, this.en()) + (waitLooksStale(item.timestamp)
          ? (this.en() ? ' · host may have timed out' : ' · 主机可能已超时') : ''))
          .fontSize(11)
          .fontColor(waitLooksStale(item.timestamp) ? '#F85749' : this.pal().text3)
          .textAlign(TextAlign.Start)
      }
      if (item.questionOutcome.length === 0 && item.questions.length > 1) {
        Row({ space: 8 }) {
          Text('‹ ' + this.tr('上一题'))
            .fontSize(this.fs(11))
            .fontColor(this.questionPageFor(item) > 0 ? this.pal().text2 : this.pal().text3)
            .padding({ left: 6, right: 6, top: 4, bottom: 4 })
            .onClick(() => {
              if (this.questionPageFor(item) > 0) {
                this.setQuestionPage(item, this.questionPageFor(item) - 1);
              }
            })
          Blank()
          Text(this.tr('下一题') + ' ›')
            .fontSize(this.fs(11))
            .fontColor(!this.isLastQuestionPage(item) ? this.pal().text2 : this.pal().text3)
            .padding({ left: 6, right: 6, top: 4, bottom: 4 })
            .onClick(() => {
              if (!this.isLastQuestionPage(item)) {
                this.setQuestionPage(item, this.questionPageFor(item) + 1);
              }
            })
        }
        .width('100%')
      }
      if (item.questionOutcome.length === 0) {
        Button(item.questions.length > 1 && !this.isLastQuestionPage(item)
          ? this.tr('下一步') : this.tr('提交回答'))
          .width('100%')
          .height(38)
          .fontSize(14)
          .backgroundColor(Color.Transparent)
          .linearGradient({ angle: 135, colors: [[this.pal().accent2, 0], [this.pal().accent, 1]] })
          .fontColor('#FFFFFF')
          .borderRadius(12)
          .enabled(this.busyAction.length === 0
            && (item.questions.length > 1 && !this.isLastQuestionPage(item)
              ? this.currentQuestionAnswered(item)
              : this.allQuestionsAnswered(item)))
          .onClick(() => {
            if (item.questions.length > 1 && !this.isLastQuestionPage(item)) {
              this.setQuestionPage(item, this.questionPageFor(item) + 1);
              return;
            }
            this.runtime.submitQuestion(item, this.questionCustoms);
          })
      } else {
        Text(questionOutcomeLabel(item.questionOutcome))
          .fontSize(12)
          .fontColor(this.pal().text2)
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor('rgba(77,107,254,0.08)')
    .borderRadius(14)
    .border({ width: 1, color: 'rgba(77,107,254,0.25)' })
    .alignItems(HorizontalAlign.Start)
  }

  /** 问答卡的一页：只渲染当前这一题（多题时配合「上一题/下一题/下一步」分页）。 */
  @Builder
  QuestionPageContent(item: ChatItem, question: ChatQuestion) {
    Column({ space: 6 }) {
      if (question.header.length > 0) {
        Text(question.header)
          .fontSize(11)
          .fontColor(this.pal().text2)
          .letterSpacing(0.5)
      }
      Text(question.question)
        .fontSize(14)
        .fontColor(this.pal().text)
        .textAlign(TextAlign.Start)
      if (question.detail.length > 0) {
        Text(question.detail)
          .fontSize(12)
          .fontColor(this.pal().text2)
          .textAlign(TextAlign.Start)
      }
      Flex({ wrap: FlexWrap.Wrap, direction: FlexDirection.Row }) {
        ForEach(question.options, (label: string) => {
          Text(label)
            .fontSize(13)
            .fontColor(question.selectedLabels.includes(label) ? '#FFFFFF' : this.pal().text2)
            .backgroundColor(question.selectedLabels.includes(label) ? '#4D6BFE' : this.pal().chip)
            .borderRadius(14)
            .border({ width: 1,
              color: question.selectedLabels.includes(label) ? 'rgba(77,107,254,0.8)' : this.pal().borderStrong })
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .margin({ right: 6, bottom: 6 })
            .onClick(() => {
              // 单选选中后运行时自动翻到下一题（再点一次取消选中则不翻）；这里只清自由文本。
              this.runtime.toggleQuestionOption(item, question, label);
              if (!question.multiSelect) {
                this.clearQuestionCustom(item, question);
              }
            })
        }, (label: string) => `${question.id}:${label}`)
      }
      .width('100%')
      if (question.multiSelect) {
        Text(this.tr('可多选'))
          .fontSize(11)
          .fontColor(this.pal().text3)
      }
      TextInput({ text: this.questionCustomFor(item, question), placeholder: this.tr('补充你的回答…') })
        .width('100%')
        .height(38)
        .fontSize(this.fs(12))
        .backgroundColor(this.pal().inputBg)
        .fontColor(this.pal().text)
        .placeholderColor(this.pal().text3)
        .borderRadius(10)
        .border({ width: 1, color: this.pal().border })
        .onChange((value: string) => {
          this.setQuestionCustom(item, question, value);
          if (!question.multiSelect && value.trim().length > 0) {
            this.runtime.clearQuestionSelection(item, question);
          }
        })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

function deviceAvatarLabel(device: RemoteHostDevice, displayName: string): string {
  const name: string = displayName.trim();
  if (name.length > 0) {
    return name.substring(0, 1).toUpperCase();
  }
  return 'H';
}

/** Last path segment of the session workspace, e.g. '/a/WorkBuddy' -> 'WorkBuddy'. */
function cwdLabel(cwd: string): string {
  let trimmed: string = cwd;
  while (trimmed.length > 1 && trimmed.charAt(trimmed.length - 1) === '/') {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  if (trimmed.length === 0) {
    return '';
  }
  const slash: number = trimmed.lastIndexOf('/');
  return slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
}

/** Human label of the server base URL: strip the scheme and any trailing slash. */
function serverHostLabel(url: string): string {
  let label: string = url;
  if (label.startsWith('https://')) {
    label = label.substring(8);
  } else if (label.startsWith('http://')) {
    label = label.substring(7);
  }
  while (label.length > 0 && label.charAt(label.length - 1) === '/') {
    label = label.substring(0, label.length - 1);
  }
  return label.length > 0 ? label : t('未配置服务器');
}

function formatSessionTitle(session: HarnessRemoteSession): string {
  const title: string = session.title.trim();
  if (title.length > 0) {
    return title;
  }
  if (session.blank) {
    return t('新会话');
  }
  const shortId: string = session.sessionId.substring(0, 8);
  return english() ? `Session ${shortId}` : `会话 ${shortId}`;
}

/** 会话行的 Agent 后端徽标：按 sessionId 前缀投影（与上游 Android backend-groups 同口径）。 */
function sessionBackendBadge(sessionId: string): string {
  if (sessionId.startsWith('codex:')) {
    return 'Codex';
  }
  if (sessionId.startsWith('claude:')) {
    return 'Claude';
  }
  if (sessionId.startsWith('cursor:')) {
    return 'Cursor';
  }
  if (sessionId.startsWith('opencode:')) {
    return 'OpenCode';
  }
  if (sessionId.startsWith('antigravity:')) {
    return 'AntiGravity';
  }
  if (sessionId.startsWith('hermes:')) {
    return 'Hermes';
  }
  if (sessionId.startsWith('pi:')) {
    return 'Pi';
  }
  return '';
}

/** 今天 / 昨天 / 更早 —— 会话列表分组用。 */
function sessionGroupLabel(updatedAt: number): string {
  if (updatedAt <= 0) {
    return t('更早');
  }
  const now: Date = new Date();
  const then: Date = new Date(updatedAt);
  const startOfToday: number = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  if (updatedAt >= startOfToday) {
    return t('今天');
  }
  if (updatedAt >= startOfToday - 86400000) {
    return t('昨天');
  }
  return t('更早');
}

function formatSessionTime(updatedAt: number): string {
  if (updatedAt <= 0) {
    return '';
  }
  const date: Date = new Date(updatedAt);
  const now: Date = new Date();
  const month: number = date.getMonth() + 1;
  const day: number = date.getDate();
  const hour: number = date.getHours();
  const minute: number = date.getMinutes();
  const minuteText: string = minute < 10 ? `0${minute}` : `${minute}`;
  if (date.getFullYear() === now.getFullYear() && date.getMonth() === now.getMonth() && date.getDate() === now.getDate()) {
    return `${hour}:${minuteText}`;
  }
  if (english()) {
    const monthNames: string[] = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    const monthName: string = monthNames[month - 1];
    if (date.getFullYear() === now.getFullYear()) {
      return `${monthName} ${day} ${hour}:${minuteText}`;
    }
    return `${monthName} ${day}, ${date.getFullYear()}`;
  }
  if (date.getFullYear() === now.getFullYear()) {
    return `${month}月${day}日 ${hour}:${minuteText}`;
  }
  return `${date.getFullYear()}年${month}月${day}日`;
}

function approvalOutcomeLabel(outcome: string): string {
  if (outcome === 'allowed-once') {
    return t('已允许');
  }
  if (outcome === 'rejected') {
    return t('已拒绝');
  }
  if (outcome === 'cancelled') {
    return t('已取消');
  }
  return t('已失效');
}

function questionOutcomeLabel(outcome: string): string {
  if (outcome === 'answered') {
    return t('已回答');
  }
  if (outcome === 'queued') {
    return t('已提交');
  }
  return t('已取消');
}


/** 消息图片的小缓存：按 src 存解码好的 PixelMap，失败也记下来避免反复请求。 */
class MarkdownImageCache {
  private pixels: Map<string, PixelMap> = new Map<string, PixelMap>();
  private failures: Map<string, string> = new Map<string, string>();
  /** 在途任务持有 ImageLoad：页面离开时可逐个取消，超时也会主动关掉 loopback 句柄。 */
  private pending: Map<string, ImageLoad> = new Map<string, ImageLoad>();

  has(key: string): boolean {
    return this.pixels.has(key);
  }

  /** 调用方先用 has() 判过；这里取不到就是逻辑错误，直接抛出去暴露。 */
  pixel(key: string): PixelMap {
    const hit: PixelMap | undefined = this.pixels.get(key);
    if (hit === undefined) {
      throw new Error('image not cached: ' + key);
    }
    return hit;
  }

  errorOf(key: string): string {
    const hit: string | undefined = this.failures.get(key);
    return hit === undefined ? '' : hit;
  }

  isPending(key: string): boolean {
    return this.pending.has(key);
  }

  markPending(key: string, task: ImageLoad): void {
    this.pending.set(key, task);
  }

  /** 页面离开/切会话：取消所有在途读取（取消后它们不会再回写失败状态）。 */
  cancelPending(): void {
    this.pending.forEach((task: ImageLoad) => {
      task.cancel();
    });
    this.pending.clear();
  }

  put(key: string, pixel: PixelMap): void {
    this.pending.delete(key);
    this.failures.delete(key);
    this.pixels.set(key, pixel);
    // LRU：一张手机截图解码后约 8~10MB，长会话里不设上限会吃满内存
    while (this.pixels.size > 20) {
      const oldest: string | undefined = this.pixels.keys().next().value;
      if (oldest === undefined || oldest === key) {
        break;
      }
      this.pixels.delete(oldest);
    }
  }

  fail(key: string, reason: string): void {
    this.pending.delete(key);
    this.failures.set(key, reason);
  }

  forget(key: string): void {
    this.pending.delete(key);
    this.failures.delete(key);
    this.pixels.delete(key);
  }
}

/** 本地图片以 data URI 交给 Image / 预览层，省掉一次 PixelMap 编解码。 */
function imageDataUri(base64: string): string {
  return base64.startsWith('data:') ? base64 : 'data:image/jpeg;base64,' + base64;
}

function isRemoteImage(src: string): boolean {
  return src.startsWith('http://') || src.startsWith('https://') || src.startsWith('data:');
}

/** Host 本机图片地址（`http://127.0.0.1:<port>/…` 或 localhost），须经 loopback 通道拉取。 */
class HostImageTarget {
  port: number = 0;
  path: string = '';
}

function parseHostImage(src: string): HostImageTarget | undefined {
  const prefix: string = 'http://';
  if (!src.startsWith(prefix)) {
    return undefined;
  }
  const rest: string = src.substring(prefix.length);
  const slash: number = rest.indexOf('/');
  if (slash < 0) {
    return undefined;
  }
  const hostPort: string = rest.substring(0, slash);
  const colon: number = hostPort.lastIndexOf(':');
  if (colon < 0) {
    return undefined;
  }
  const host: string = hostPort.substring(0, colon);
  if (host !== '127.0.0.1' && host !== 'localhost') {
    return undefined;
  }
  const portText: string = hostPort.substring(colon + 1);
  if (!/^\d+$/.test(portText)) {
    return undefined;
  }
  const port: number = Number(portText);
  if (port < 1024 || port > 65535) {
    return undefined;
  }
  const target: HostImageTarget = new HostImageTarget();
  target.port = port;
  target.path = '/' + rest.substring(slash + 1);
  return target;
}

/** base64 → PixelMap；主机 readBytes 给的是标准 base64。 */
function decodeBase64Image(base64: string): Promise<PixelMap> {
  const bytes: Uint8Array = new util.Base64Helper().decodeSync(base64);
  const source: image.ImageSource = image.createImageSource(bytes.buffer as ArrayBuffer);
  return source.createPixelMap();
}

/** 服务器切换面板的一行。 */
class ServerChoice {
  url: string = '';
  /** 显示用的短账号（截断过）。 */
  account: string = '';
  /** 完整账号，用来判定「是不是当前这条」。 */
  accountFull: string = '';
  label: string = '';
  host: string = '';
  active: boolean = false;
  profile: SavedProfile | undefined = undefined;
}

/** 设置面板里的一项主题选择。 */
/** 跨智能体移交信封的解析结果（`<!-- dsh-handoff:v1 {…} -->` + `<handoff_context>`）。 */
class HandoffInfo {
  sourceBackend: string = '';
  targetBackend: string = '';
  sourceTitle: string = '';
  preset: string = '';
  turns: number = 0;
  files: number = 0;
  contextBody: string = '';
  instruction: string = '';
}

function handoffStringField(record: Record<string, Object>, key: string): string {
  const value: Object | undefined = record[key];
  return typeof value === 'string' ? value as string : '';
}

function handoffNumberField(record: Record<string, Object>, key: string): number {
  const value: Object | undefined = record[key];
  return typeof value === 'number' ? value as number : 0;
}

/**
 * 解析主机发来的跨智能体移交消息。只认严格信封（必须以信封开头），
 * 避免把普通对话里恰好出现的 `dsh-handoff` 字样误判成卡片。
 */
function parseHandoffMessage(text: string): HandoffInfo | undefined {
  const prefix: string = '<!-- dsh-handoff:v1 ';
  const start: number = text.indexOf(prefix);
  if (start < 0 || text.substring(0, start).trim().length > 0) {
    return undefined;
  }
  const headerEnd: number = text.indexOf(' -->', start + prefix.length);
  if (headerEnd < 0) {
    return undefined;
  }
  const bodyOpen: number = text.indexOf('<handoff_context>', headerEnd);
  const bodyClose: number = text.indexOf('</handoff_context>', bodyOpen);
  if (bodyOpen < 0 || bodyClose < 0) {
    return undefined;
  }
  let meta: Record<string, Object> | undefined = undefined;
  try {
    meta = JSON.parse(text.substring(start + prefix.length, headerEnd)) as Record<string, Object>;
  } catch (error) {
    return undefined;
  }
  if (meta === undefined) {
    return undefined;
  }
  const info: HandoffInfo = new HandoffInfo();
  info.sourceBackend = handoffStringField(meta, 'sourceBackend');
  info.targetBackend = handoffStringField(meta, 'targetBackend');
  if (info.sourceBackend.length === 0 || info.targetBackend.length === 0) {
    return undefined;
  }
  info.sourceTitle = handoffStringField(meta, 'sourceTitle');
  info.preset = handoffStringField(meta, 'preset');
  info.turns = handoffNumberField(meta, 'turnsCount');
  info.files = handoffNumberField(meta, 'filesCount');
  info.contextBody = text.substring(bodyOpen + 18, bodyClose).trim();
  info.instruction = text.substring(bodyClose + 19).trim();
  return info;
}

class ThemeChoice {
  value: number = 0;
  label: string = '';
  hint: string = '';

  constructor(value: number, label: string, hint: string) {
    this.value = value;
    this.label = label;
    this.hint = hint;
  }
}

/** 一行可直接渲染的 Markdown 内容。 */
/** 只取时分，用于消息操作面板这类小地方。 */
/** 把 markdown 里所有 ``` 代码块内容拼出来（不含围栏），没有就返回空串。 */
function extractCodeBlocks(text: string): string {
  const out: string[] = [];
  const lines: string[] = text.split('\n');
  let inside: boolean = false;
  let buffer: string[] = [];
  for (const line of lines) {
    if (line.trimStart().startsWith('```')) {
      if (inside) {
        out.push(buffer.join('\n'));
        buffer = [];
      }
      inside = !inside;
      continue;
    }
    if (inside) {
      buffer.push(line);
    }
  }
  return out.join('\n\n');
}

/** 两个时间戳是否同一天。 */
function sameDay(a: number, b: number): boolean {
  const da: Date = new Date(a);
  const db: Date = new Date(b);
  return da.getFullYear() === db.getFullYear()
    && da.getMonth() === db.getMonth()
    && da.getDate() === db.getDate();
}

/** 日期分隔文案：今天 / 昨天 / M月d日。 */
function dayDividerLabel(timestamp: number, english: boolean): string {
  if (timestamp <= 0) {
    return '';
  }
  const target: Date = new Date(timestamp);
  const now: Date = new Date();
  const sameAsToday: boolean = sameDay(timestamp, now.getTime());
  const yesterday: Date = new Date(now.getTime() - 86400000);
  const sameAsYesterday: boolean = sameDay(timestamp, yesterday.getTime());
  if (sameAsToday) {
    return english ? 'Today' : '今天';
  }
  if (sameAsYesterday) {
    return english ? 'Yesterday' : '昨天';
  }
  const month: number = target.getMonth() + 1;
  const day: number = target.getDate();
  // 超过一年（跨自然年）补年份，避免「1月5日」看不出是哪一年
  if (target.getFullYear() !== now.getFullYear()) {
    return english
      ? `${month}/${day}/${target.getFullYear()}`
      : `${target.getFullYear()}年${month}月${day}日`;
  }
  return english ? `${month}/${day}` : `${month}月${day}日`;
}

/** 取工作区路径的末段，作为会话行的目录提示。 */
function cwdTail(cwd: string): string {
  if (cwd.length === 0) {
    return '';
  }
  const trimmed: string = cwd.endsWith('/') ? cwd.substring(0, cwd.length - 1) : cwd;
  const cut: number = trimmed.lastIndexOf('/');
  return cut >= 0 ? trimmed.substring(cut + 1) : trimmed;
}

/** 文件大小文案：留一位小数，KB 以下按 B 显示。 */
function sizeLabel(bytes: number): string {
  if (bytes <= 0) {
    return '';
  }
  if (bytes < 1024) {
    return bytes + ' B';
  }
  if (bytes < 1024 * 1024) {
    return Math.round(bytes / 102.4) / 10 + ' KB';
  }
  return Math.round(bytes / 1024 / 102.4) / 10 + ' MB';
}

function waitLabel(since: number, english: boolean): string {
  if (since <= 0) {
    return '';
  }
  const minutes: number = Math.floor((Date.now() - since) / 60000);
  if (minutes < 1) {
    return english ? 'just arrived' : '刚刚到达';
  }
  if (minutes < 60) {
    return (english ? 'waiting ' : '已等待 ') + minutes + (english ? ' min' : ' 分钟');
  }
  const hours: number = Math.floor(minutes / 60);
  const rest: number = minutes % 60;
  return (english ? 'waiting ' : '已等待 ') + hours + (english ? 'h ' : ' 小时 ') + rest
    + (english ? ' min' : ' 分钟');
}

/** 等太久（10 分钟以上）就提醒一句主机可能已经超时。 */
function waitLooksStale(since: number): boolean {
  return since > 0 && Date.now() - since > 10 * 60 * 1000;
}

/** 只到天的日期：会员到期日这类文案用。 */
function formatDateOnly(timestamp: number): string {
  if (timestamp <= 0) {
    return '';
  }
  const date: Date = new Date(timestamp);
  const month: string = date.getMonth() + 1 < 10 ? '0' + (date.getMonth() + 1) : '' + (date.getMonth() + 1);
  const day: string = date.getDate() < 10 ? '0' + date.getDate() : '' + date.getDate();
  return date.getFullYear() + '-' + month + '-' + day;
}

function formatClock(timestamp: number): string {
  if (timestamp <= 0) {
    return '';
  }
  const date: Date = new Date(timestamp);
  const hh: string = date.getHours() < 10 ? '0' + date.getHours() : '' + date.getHours();
  const mm: string = date.getMinutes() < 10 ? '0' + date.getMinutes() : '' + date.getMinutes();
  return hh + ':' + mm;
}

class TerminalBridge {
  onData: (data: string) => void = () => {};
  onReady: () => void = () => {};

  onTerminalData(data: string): void {
    this.onData(data);
  }

  onTerminalReady(): void {
    this.onReady();
  }
}

/** 行内片段：一段文字 + 可叠加的样式；href 非空表示是链接。 */
class MdSpan {
  text: string = '';
  bold: boolean = false;
  italic: boolean = false;
  strike: boolean = false;
  code: boolean = false;
  href: string = '';
}

class MdLine {
  text: string = '';
  /** 行内样式片段（解析出来就一定有，渲染以它为准）。 */
  spans: MdSpan[] = [];
  /** 引用块（行首 >）。 */
  quote: boolean = false;
  /** 分隔线（--- / *** / ___）。 */
  hr: boolean = false;
  code: boolean = false;
  heading: boolean = false;
  bullet: boolean = false;
  /** 非空表示这一行是图片，值是 markdown 里的 src。 */
  imageSrc: string = '';
  imageAlt: string = '';
  /** 非空表示这一行整行就是一个链接。 */
  linkUrl: string = '';
  /** 非空表示这一段是整块代码（不再逐行切成小块）。 */
  codeLines: string[] = [];
  /** 代码块语言标注（```bash 里的 bash），没有就是空串。 */
  codeLang: string = '';
  /** 非空表示这一块是 GFM 表格：表头 + 数据行（每行是单元格文本）。 */
  tableHeader: string[] = [];
  tableRows: string[][] = [];
}

/** 一行里切出来的片段：要么是文字，要么是一张图。 */
class MdSegment {
  text: string = '';
  imageSrc: string = '';
  imageAlt: string = '';
  isImage: boolean = false;
}

/**
 * 助手回复里可以点开的本机文件。
 * size 解析时留 0（不额外发 RPC），点开时由 routeFilePreview 自己按需 stat。
 */
class ChatFileCard {
  path: string = '';
  name: string = '';
  size: number = 0;
}

/** 预览拖动的基准倍数：这个放大倍数下 1:1 的手感已被确认舒服。 */
const PREVIEW_PAN_REFERENCE_SCALE: number = 1.5;
/** 放大后拖动速度的上限倍数，避免高倍时过于灵敏。 */
const PREVIEW_PAN_MAX_GAIN: number = 4;

/**
 * 把一行文本切成「普通 / 加粗 / 斜体 / 删除线 / 行内代码 / 链接」片段。
 *
 * 规则刻意保守：不递归、不嵌套，按最左匹配找闭合符；找不到闭合就整段退化为普通文本，
 * 保证任何输入都不会丢字符（之前直接删掉 `**`、`` ` `` 会啃掉正文里的字面量）。
 */
function parseInlineSpans(text: string): MdSpan[] {
  const out: MdSpan[] = [];
  let plain: string = '';
  let cursor: number = 0;
  const flush = (): void => {
    if (plain.length > 0) {
      const span: MdSpan = new MdSpan();
      span.text = plain;
      out.push(span);
      plain = '';
    }
  };
  while (cursor < text.length) {
    const ch: string = text.charAt(cursor);
    // 行内代码：`...`
    if (ch === '`') {
      const end: number = text.indexOf('`', cursor + 1);
      if (end > cursor + 1) {
        flush();
        const span: MdSpan = new MdSpan();
        span.text = text.substring(cursor + 1, end);
        span.code = true;
        out.push(span);
        cursor = end + 1;
        continue;
      }
    }
    // 链接：[文字](目标)
    if (ch === '[') {
      const labelEnd: number = text.indexOf('](', cursor + 1);
      if (labelEnd > cursor + 1) {
        const urlEnd: number = text.indexOf(')', labelEnd + 2);
        if (urlEnd > labelEnd + 2) {
          flush();
          const span: MdSpan = new MdSpan();
          span.text = text.substring(cursor + 1, labelEnd);
          span.href = text.substring(labelEnd + 2, urlEnd).trim();
          out.push(span);
          cursor = urlEnd + 1;
          continue;
        }
      }
    }
    // 删除线：~~...~~
    if (ch === '~' && text.charAt(cursor + 1) === '~') {
      const end: number = text.indexOf('~~', cursor + 2);
      if (end > cursor + 2) {
        flush();
        const span: MdSpan = new MdSpan();
        span.text = text.substring(cursor + 2, end);
        span.strike = true;
        out.push(span);
        cursor = end + 2;
        continue;
      }
    }
    // 加粗：**...**
    if (ch === '*' && text.charAt(cursor + 1) === '*') {
      const end: number = text.indexOf('**', cursor + 2);
      if (end > cursor + 2) {
        flush();
        const span: MdSpan = new MdSpan();
        span.text = text.substring(cursor + 2, end);
        span.bold = true;
        out.push(span);
        cursor = end + 2;
        continue;
      }
    }
    // 斜体：*...*（不跟 ** 抢）
    if (ch === '*') {
      const end: number = text.indexOf('*', cursor + 1);
      if (end > cursor + 1) {
        flush();
        const span: MdSpan = new MdSpan();
        span.text = text.substring(cursor + 1, end);
        span.italic = true;
        out.push(span);
        cursor = end + 1;
        continue;
      }
    }
    plain += ch;
    cursor += 1;
  }
  flush();
  return out;
}

/** 把行内代码的占位符还原回原文（这些片段已排除在图片解析之外）。 */
function restoreCodeSpans(text: string, spans: string[]): string {
  let out: string = text;
  for (let i = 0; i < spans.length; i += 1) {
    out = out.split('\u0001' + String(i) + '\u0001').join(spans[i]);
  }
  return out;
}

/** 把一行里的 ![](src) 逐个切出来，其余当文字。 */
function splitMdImages(body: string): MdSegment[] {
  const out: MdSegment[] = [];
  let cursor: number = 0;
  while (cursor < body.length) {
    const start: number = body.indexOf('![', cursor);
    if (start < 0) {
      break;
    }
    const labelEnd: number = body.indexOf('](', start + 2);
    if (labelEnd < 0) {
      break;
    }
    const urlEnd: number = body.indexOf(')', labelEnd + 2);
    if (urlEnd < 0) {
      break;
    }
    // Markdown 允许用尖括号包住带空格的地址：`![x](</path with space.png>)`。
    // 以前直接把 `<...>` 当成路径，主机自然读不到（截图里那个前导 `<` 就是它）。
    let src: string = body.substring(labelEnd + 2, urlEnd).trim();
    if (src.startsWith('<') && src.endsWith('>')) {
      src = src.substring(1, src.length - 1).trim();
    }
    // file:// 前缀和百分号编码（%20 之类）也一并归一，主机只认真实路径
    if (src.startsWith('file://')) {
      src = src.substring('file://'.length);
    }
    if (src.indexOf('%') >= 0) {
      try {
        src = decodeURIComponent(src);
      } catch (error) {
        // 不是合法编码就按原样用
      }
    }
    if (src.length === 0) {
      cursor = urlEnd + 1;
      continue;
    }
    const before: string = body.substring(cursor, start).trim();
    if (before.length > 0) {
      const textSeg: MdSegment = new MdSegment();
      textSeg.text = before;
      out.push(textSeg);
    }
    const imageSeg: MdSegment = new MdSegment();
    imageSeg.isImage = true;
    imageSeg.imageSrc = src;
    imageSeg.imageAlt = body.substring(start + 2, labelEnd).trim();
    out.push(imageSeg);
    cursor = urlEnd + 1;
  }
  const rest: string = body.substring(cursor).trim();
  if (rest.length > 0) {
    const textSeg: MdSegment = new MdSegment();
    textSeg.text = rest;
    out.push(textSeg);
  }
  return out;
}

/** 图片继续走现有图片渲染，不在文件卡里重复出现。 */
const CHAT_FILE_IMAGE_EXTS: string[] = [
  'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'svg', 'ico', 'heic', 'heif', 'avif'
];

/**
 * 去掉 ``` 围栏里的整段内容：代码块是命令/日志，里面的路径不当成交付文件。
 * 没闭合的围栏把后面都当代码（保守，不硬猜）。
 */
function stripFencedCode(source: string): string {
  const out: string[] = [];
  let inFence: boolean = false;
  for (const line of source.split(String.fromCharCode(10))) {
    if (line.trim().startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (!inFence) {
      out.push(line);
    }
  }
  return out.join(String.fromCharCode(10));
}

/** 只认绝对路径 + 带扩展名的文件；目录、URL、超长扩展名一律不认。 */
function plausibleChatFilePath(path: string): boolean {
  if (path.length < 4 || !path.startsWith('/') || path.startsWith('//')) {
    return false;
  }
  if (path.indexOf('://') >= 0 || path.indexOf('`') >= 0) {
    return false;
  }
  if (path.indexOf(String.fromCharCode(10)) >= 0 || path.indexOf(String.fromCharCode(13)) >= 0
    || path.indexOf(String.fromCharCode(9)) >= 0) {
    return false;
  }
  const name: string = path.substring(path.lastIndexOf('/') + 1);
  if (name.length === 0 || name === '.' || name === '..') {
    return false;
  }
  const dot: number = name.lastIndexOf('.');
  if (dot <= 0 || dot === name.length - 1) {
    return false;
  }
  const ext: string = name.substring(dot + 1).toLowerCase();
  return /^[a-z0-9]{1,8}$/.test(ext);
}

/** 收一张卡：先规范化（file://、百分号编码），再校验、去重。 */
function collectChatFileCard(raw: string, cards: ChatFileCard[], seen: Set<string>): void {
  let target: string = raw.trim();
  if (target.startsWith('<') && target.endsWith('>')) {
    target = target.substring(1, target.length - 1);
  }
  if (target.toLowerCase().startsWith('file://')) {
    target = target.substring('file://'.length);
  }
  // 本地路径偶尔带 ?query / #anchor：截掉再判断
  const cutAt: number = target.search(/[?#]/);
  if (cutAt >= 0) {
    target = target.substring(0, cutAt);
  }
  try {
    target = decodeURIComponent(target);
  } catch (error) {
    // 文件名里本来就有 % 时 decode 会抛，保留原样即可
  }
  if (!plausibleChatFilePath(target)) {
    return;
  }
  const ext: string = AppRuntime.extOf(target);
  if (CHAT_FILE_IMAGE_EXTS.indexOf(ext) >= 0) {
    return;
  }
  if (seen.has(target)) {
    return;
  }
  seen.add(target);
  const card: ChatFileCard = new ChatFileCard();
  card.path = target;
  card.name = target.substring(target.lastIndexOf('/') + 1);
  cards.push(card);
}

/**
 * 从助手回复里抽文件卡。
 *
 * 规则刻意保守：只认「行内代码里的绝对路径」与「markdown 链接指向的本地路径」，
 * 普通句子里的路径不成卡；同一条消息同一路径只出一张。
 */
function assistantFileCards(source: string): ChatFileCard[] {
  const cards: ChatFileCard[] = [];
  const seen: Set<string> = new Set<string>();
  const body: string = stripFencedCode(source);
  const inline: RegExp = /`([^`\n]+)`/g;
  let match: RegExpExecArray | null = inline.exec(body);
  while (match !== null) {
    collectChatFileCard(match[1], cards, seen);
    match = inline.exec(body);
  }
  const links: RegExp = /\[([^\]\n]*)\]\(([^)\s]+)\)/g;
  // 行内代码里的方括号/圆括号是字面量，先剔掉再认链接（避免把示例文本当成交付文件）。
  const plain: string = body.replace(/`[^`\n]+`/g, '');
  match = links.exec(plain);
  while (match !== null) {
    // 前面紧挨着 ! 的是图片语法（![alt](src)），跳过
    const at: number = match.index - 1;
    if (at < 0 || plain.charAt(at) !== '!') {
      collectChatFileCard(match[2], cards, seen);
    }
    match = links.exec(plain);
  }
  return cards;
}

/** 文件卡图标：按扩展名给一个，不额外加载资源。 */
function fileCardGlyph(name: string): string {
  const ext: string = AppRuntime.extOf(name);
  if (ext === 'pdf') {
    return '📕';
  }
  if (['doc', 'docx', 'odt', 'rtf'].indexOf(ext) >= 0) {
    return '📄';
  }
  if (['xls', 'xlsx', 'csv', 'ods'].indexOf(ext) >= 0) {
    return '📊';
  }
  if (['ppt', 'pptx', 'odp'].indexOf(ext) >= 0) {
    return '📽';
  }
  if (['zip', 'tar', 'gz', 'tgz', '7z', 'rar', 'bz2', 'xz'].indexOf(ext) >= 0) {
    return '🗜';
  }
  if (['md', 'markdown', 'txt', 'log', 'rst'].indexOf(ext) >= 0) {
    return '📝';
  }
  return '📄';
}

/** 把 Markdown 拆成可渲染的行，并去掉会裸露的标记符号。 */
function markdownLines(source: string): MdLine[] {
  const out: MdLine[] = [];
  const raw: string[] = source.split(String.fromCharCode(10));
  let inCode: boolean = false;
  let codeLang: string = '';
  let codeBuffer: string[] = [];
  for (const original of raw) {
    const line: string = original.trimEnd();
    if (line.trim().startsWith('```')) {
      if (inCode) {
        // 收尾：把缓冲的代码行合成一个整块，保留缩进（不再 trimStart）
        if (codeBuffer.length > 0) {
          const block: MdLine = new MdLine();
          block.codeLines = codeBuffer.slice();
          block.codeLang = codeLang;
          out.push(block);
        }
        codeBuffer = [];
        codeLang = '';
        inCode = false;
      } else {
        inCode = true;
        codeLang = line.trim().substring(3).trim();
      }
      continue;
    }
    if (inCode) {
      codeBuffer.push(original);
      continue;
    }
    if (line.trim().length === 0) {
      continue;
    }
    // GFM 表格：连续的 | 行合成一张表，第二行是 ---|--- 分隔行
    if (line.trim().startsWith('|') && line.indexOf('|', line.indexOf('|') + 1) > 0) {
      const rows: string[][] = [];
      let cursor: number = raw.indexOf(original);
      while (cursor < raw.length) {
        const candidate: string = raw[cursor].trim();
        if (!candidate.startsWith('|')) {
          break;
        }
        const cells: string[] = [];
        for (const cell of candidate.split('|')) {
          cells.push(cell.trim());
        }
        // 首尾一定是空串（行首/行尾的竖线），去掉
        if (cells.length > 0 && cells[0].length === 0) {
          cells.shift();
        }
        if (cells.length > 0 && cells[cells.length - 1].length === 0) {
          cells.pop();
        }
        rows.push(cells);
        cursor += 1;
      }
      // 至少要表头 + 分隔行
      if (rows.length >= 2) {
        let dataStart: number = 1;
        const separator: string = rows[1].join('');
        if (/^[-: ]+$/.test(separator)) {
          dataStart = 2;
        }
        const table: MdLine = new MdLine();
        table.tableHeader = rows[0];
        for (let i = dataStart; i < rows.length; i++) {
          table.tableRows.push(rows[i]);
        }
        out.push(table);
        // 跳过已经吃掉的表格行
        for (let i = 0; i < cursor - 1; i++) {
          raw.shift();
        }
        continue;
      }
    }
    // 分隔线：整行只有 --- / *** / ___（三个以上）
    if (!inCode && /^[-*_]{3,}$/.test(line.trim())) {
      const rule: MdLine = new MdLine();
      rule.hr = true;
      out.push(rule);
      continue;
    }
    const entry: MdLine = new MdLine();
    let body: string = line.trim();
    // 引用块：行首一个或多个 >
    while (body.startsWith('>')) {
      entry.quote = true;
      body = body.substring(1).trim();
    }
    if (body.length === 0) {
      continue;
    }
    if (body.startsWith('### ')) {
      entry.heading = true;
      body = body.substring(4);
    } else if (body.startsWith('## ')) {
      entry.heading = true;
      body = body.substring(3);
    } else if (body.startsWith('# ')) {
      entry.heading = true;
      body = body.substring(2);
    } else if (body.startsWith('- ') || body.startsWith('* ')) {
      entry.bullet = true;
      body = body.substring(2);
    }
    // 行内代码里的字面量不是 Markdown：先摘出来，否则 `![](/x.png)` 会被当成图片去主机取文件。
    const codeSpans: string[] = [];
    body = body.replace(/`([^`]*)`/g, (match: string, inner: string) => {
      // 存整段（含反引号）：还原后还要交给 parseInlineSpans 认成行内代码
      codeSpans.push(match);
      return '\u0001' + String(codeSpans.length - 1) + '\u0001';
    });
    // 注意：这里不再粗暴删掉 `**` / `` ` ``，否则会啃掉正文里的字面量；
    // 行内样式交给 parseInlineSpans 按片段处理。
    // 图片单独出行：文字段沿用当前标记（标题/列表），图片段单独成行
    const segments: MdSegment[] = splitMdImages(body);
    if (segments.length === 0) {
      continue;
    }
    for (const segment of segments) {
      if (segment.isImage) {
        const imageLine: MdLine = new MdLine();
        imageLine.imageSrc = segment.imageSrc;
        imageLine.imageAlt = segment.imageAlt;
        out.push(imageLine);
        continue;
      }
      const textLine: MdLine = new MdLine();
      textLine.heading = entry.heading;
      textLine.bullet = entry.bullet;
      textLine.quote = entry.quote;
      const restored: string = restoreCodeSpans(segment.text, codeSpans);
      textLine.text = restored;
      textLine.spans = parseInlineSpans(restored);
      if (textLine.text.length > 0) {
        out.push(textLine);
      }
    }
  }
  return out;
}
