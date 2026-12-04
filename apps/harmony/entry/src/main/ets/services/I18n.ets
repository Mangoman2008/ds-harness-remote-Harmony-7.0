/**
 * 极轻量的界面文案表。
 *
 * 这里刻意不走 `$r('app.string.*')`：客户端大量文案是在方法里拼出来的
 * （相对时间、步骤数、版本号），Resource 只能在 build 里用，返回不了 string。
 * 所以以「中文原文」为 key，英文命中就替换，未命中回落中文——
 * 这样新增文案不用先建资源条目，也不会因为漏翻而显示成空白。
 */

import { i18n } from '@kit.LocalizationKit';

/** 语言偏好：0 跟随系统，1 中文，2 English。 */
export const LANG_SYSTEM: number = 0;
export const LANG_ZH: number = 1;
export const LANG_EN: number = 2;

let englishActive: boolean = false;

/** 系统是不是英文环境（取不到时按中文处理）。 */
export function systemEnglish(): boolean {
  try {
    const tag: string = i18n.System.getSystemLanguage().toLowerCase();
    return tag.startsWith('en');
  } catch (error) {
    return false;
  }
}

export function resolveEnglish(mode: number, systemIsEnglish: boolean): boolean {
  if (mode === LANG_ZH) {
    return false;
  }
  if (mode === LANG_EN) {
    return true;
  }
  return systemIsEnglish;
}

export function setEnglish(value: boolean): void {
  englishActive = value;
}

export function english(): boolean {
  return englishActive;
}

export function t(zh: string): string {
  if (!englishActive) {
    return zh;
  }
  const hit: string | undefined = EN.get(zh);
  return hit === undefined ? zh : hit;
}

function buildEnglish(): Map<string, string> {
  const map: Map<string, string> = new Map<string, string>();
  // —— 登录 / 授权 ——
  map.set('连接你的 DEEPSEEK HARNESS 主机', 'Connect to your DEEPSEEK HARNESS host');
  map.set('服务器地址（https://…）', 'Server URL (https://…)');
  map.set('服务器地址（http://…）', 'Server URL (http://…)');
  map.set('邮箱', 'Email');
  map.set('密码', 'Password');
  map.set('登录', 'Sign in');
  map.set('扫码 / 浏览器授权登录', 'Sign in with QR / browser');
  map.set('扫码 / 浏览器授权登录（选账号对应的提供商）', 'Sign in with QR / browser (pick your provider)');
  map.set('用已登录同一账号的浏览器扫码或点按钮授权', 'Scan with a browser signed in to the same account, or tap to authorize');
  map.set('在浏览器中打开授权页', 'Open the authorization page in a browser');
  map.set('复制授权链接', 'Copy authorization link');
  map.set('等待浏览器授权…', 'Waiting for browser authorization…');
  // —— 通用动作 ——
  map.set('取消', 'Cancel');
  map.set('确定', 'OK');
  map.set('完成', 'Done');
  map.set('连接', 'Connect');
  map.set('改名', 'Rename');
  map.set('重试', 'Retry');
  map.set('这个类型暂不支持预览，请到电脑上打开', 'This file type cannot be previewed here; open it on the computer');
  map.set('图片预览失败：', 'Could not preview the image: ');
  map.set('PDF 渲染器仍占用上一份文档（已尝试释放），请关掉预览重新打开',
    'The PDF reader is still holding the previous document; close the preview and open it again');
  map.set('正在发送上一条，稍等一下', 'Still sending the previous message, one moment');
  map.set('共 ', 'Could not add ');
  map.set(' 个文件未能加入：', ' file(s): ');
  map.set(' 个超过 ', ' over the ');
  map.set(' MB 上限', ' MB limit');
  map.set(' 个读不出来', ' unreadable');
  map.set('打开会话失败：', 'Could not open the conversation: ');
  map.set('Bot 团队', 'Bot team');
  map.set('已连接', 'Connected');
  map.set('未连接', 'Not connected');
  map.set('主 Bot', 'Main bot');
  map.set('群聊', 'Group');
  map.set('点一个 Bot 开始对话', 'Tap a bot to start chatting');
  map.set('（已提交；旁问回答目前只能在主机端查看）',
    'Sent — side answers are only visible on the host for now');
  map.set('暂无消息', 'No messages yet');
  map.set('运行中', 'Running');
  map.set('空闲', 'Idle');
  map.set('Bot', 'Bots');
  map.set('连接主机后可查看 Bot', 'Connect to a host to see your bots');
  map.set('还没有 Bot', 'No bots yet');
  map.set('在主机上创建一个 Bot 或群，这里就会出现',
    'Create a bot or a room on the host and it will show up here');
  map.set('切换 Bot', 'Switch bot');
  map.set('技能', 'Skills');
  map.set('主机上还没有可用技能', 'No skills available on the host');
  map.set('读取技能失败：', 'Could not load skills: ');
  map.set('请使用 ', 'Please use the ');
  map.set(' 技能：', ' skill: ');
  map.set('未连接主机', 'No host connected');
  map.set('查看 Bot 团队', 'Open the bot team');
  map.set(' 个 Bot', ' bots');
  map.set(' · 运行中', ' · running');
  map.set('先连接一台主机再打开 Bot 团队', 'Connect to a host before opening the bot team');
  map.set('还没有可用的 Bot', 'No bots yet');
  map.set('在主机上创建 Bot 或群之后，这里会列出来',
    'Bots and rooms created on the host will show up here');
  map.set('正在重连（第 ', 'Reconnecting (attempt ');
  map.set(' 次，', ', retrying in ');
  map.set(' 秒后重试）', 's)');
  map.set(' 次）…', ')…');
  map.set('已恢复连接 · 用时 ', 'Reconnected · took ');
  map.set(' 秒', 's');
  // —— 设备页 ——
  map.set('DSH主机列表', 'DSH hosts');
  map.set('选一台主机，继续上次的工作', 'Pick a host and pick up where you left off');
  map.set('远程主机', 'Remote hosts');
  map.set('在线', 'online');
  map.set('离线', 'offline');
  map.set('正在刷新设备…', 'Refreshing hosts…');
  map.set('暂无远程主机，请先在服务器上注册主机设备', 'No remote host yet — register one on the server first');
  map.set('输入主机名称', 'Host name');
  map.set('该主机已固定公钥', 'This host is pinned');
  map.set('清除后下次连接将重新信任首次看到的公钥。',
    'After clearing, the next connection trusts whatever key it sees first.');
  map.set('清除固定记录', 'Clear pin');
  map.set('已清除该主机的公钥固定记录', 'Host key pin cleared');
  map.set('此刻在线', 'online now');
  map.set('离线 · 无活动记录', 'offline · no activity');
  map.set('离线 · 刚刚还在', 'offline · just now');
  map.set('主机', 'host');
  map.set('插件', 'plugin');
  map.set('退出登录', 'Sign out');
  map.set('将清除本机保存的主机凭据，需要重新绑定才能连接。',
    'This clears the saved host credentials on this device; you will need to pair again.');
  map.set('退出', 'Sign out');
  // —— 设置面板 ——
  map.set('设置', 'Settings');
  map.set('外观', 'Appearance');
  map.set('语言', 'Language');
  map.set('跟随系统', 'Follow system');
  map.set('浅色', 'Light');
  map.set('深色', 'Dark');
  map.set('中文', '中文');
  map.set('跟着系统的深浅色走', 'Match the system light/dark setting');
  map.set('始终使用浅色界面', 'Always use the light theme');
  map.set('始终使用深色界面', 'Always use the dark theme');
  map.set('跟着系统语言走', 'Match the system language');
  map.set('始终使用中文界面', 'Always use Chinese');
  map.set('始终使用英文界面', 'Always use English');
  // —— 语音输入 ——
  map.set('正在听…', 'Listening…');
  map.set('松开发送 · 上滑取消', 'Release to send · swipe up to cancel');
  map.set('松开取消', 'Release to cancel');
  map.set('主机未启用语音转写（缺 speech-to-text 插件），先用键盘输入',
    'Voice transcription is not enabled on the host (speech-to-text plugin missing)');
  map.set('正在转写…', 'Transcribing…');
  map.set('没有麦克风权限，去系统设置里允许后再试',
    'No microphone permission — allow it in Settings and try again');
  map.set('录音启动失败：', 'Could not start recording: ');
  map.set('太短了，没听清', 'Too short — nothing captured');
  map.set('没识别出内容', 'No speech recognised');
  map.set('语音转写失败：', 'Transcription failed: ');
  // —— 连接过程 ——
  map.set('正在初始化…', 'Starting up…');
  map.set('正在建立安全连接…', 'Establishing secure connection…');
  map.set('NOISE IK 握手 · 能力协商需要几秒', 'Noise IK handshake · negotiating capabilities takes a few seconds');
  // —— 会话面板 ——
  map.set('搜索会话…', 'Search sessions…');
  map.set('会话名称', 'Session name');
  map.set('新会话', 'New session');
  map.set('今天', 'Today');
  map.set('昨天', 'Yesterday');
  map.set('更早', 'Earlier');
  map.set('会话列表加载失败', 'Could not load sessions');
  map.set('正在重新加载…', 'Reloading…');
  map.set('正在加载会话…', 'Loading sessions…');
  map.set('发送第一条消息开始对话', 'Send the first message to start');
  map.set('工作区名称', 'Workspace name');
  map.set('浏览文件', 'Browse files');
  map.set('重命名', 'Rename');
  map.set('删除工作区', 'Delete workspace');
  // —— 聊天页 ——
  map.set('正在生成…', 'Generating…');
  map.set('会话信息', 'Session info');
  map.set('模型', 'Model');
  map.set('上下文', 'context');
  map.set('未选择', 'none');
  map.set('切换模型', 'Switch model');
  map.set('权限', 'Perm');
  map.set('只读', 'Read');
  map.set('可写', 'Write');
  map.set('完全', 'Full');
  map.set('权限：只读', 'Permission: read-only');
  map.set('权限：工作区可写', 'Permission: workspace write');
  map.set('权限：完全权限', 'Permission: full access');
  map.set(' 步 · ', ' steps · ');
  map.set('桌宠素材', 'Pet assets');
  map.set('桌宠素材规格', 'Pet asset spec');
  map.set('未安装（用 emoji）', 'Not installed (emoji)');
  map.set('素材说明', 'Assets');
  map.set('目录', 'Folder');
  map.set('清单', 'Manifest');
  map.set('结构同内置包', 'same shape as the built-in pack');
  map.set('字段', 'Fields');
  map.set('每项含 sheet / frameW / frameH / frames[{i,ms}]', 'each entry has sheet / frameW / frameH / frames[{i,ms}]');
  map.set('图片', 'Images');
  map.set('建议单帧 128–256px、整图不超过 4096px 宽', 'suggest 128–256px per frame, sheet no wider than 4096px');
  map.set('可选', 'Optional');
  map.set('重新加载', 'Reload');
  map.set('关闭', 'Close');
  map.set('已加载：', 'Loaded: ');
  map.set('没有找到可用素材，继续用 emoji', 'No usable assets found, staying on emoji');
  map.set('思考', 'Thinking');
  map.set('保存', 'Save');
  map.set('已保存', 'Saved');
  map.set('保存失败：', 'Save failed: ');
  map.set('读取图片失败：', 'Could not read the image: ');
  map.set('已复制整段代码', 'Code block copied');
  map.set('复制回复', 'Copy reply');
  map.set('未分组', 'Ungrouped');
  map.set('已复制回复', 'Reply copied');
  map.set('收起', 'collapse');
  map.set('展开', 'expand');
  map.set('回到最新', 'Jump to latest');
  map.set('发送消息…', 'Send a message…');
  map.set('正在生成，可插话…', 'Generating — you can steer…');
  map.set('插话发送（长按发送键切换）', 'Steer (long-press send to switch)');
  map.set('发送方式', 'Send mode');
  map.set('当前：插话（立刻打断当前轮）', 'Now: steer (interrupts this turn)');
  map.set('当前：排队（本轮结束后再发）', 'Now: queued (sent after this turn)');
  map.set('排队发送', 'Queue');
  map.set('插话打断', 'Steer');
  map.set('允许', 'Allow');
  map.set('拒绝', 'Reject');
  map.set('可多选', 'multi-select');
  map.set('提交回答', 'Submit answer');
  map.set('已允许', 'allowed');
  map.set('已拒绝', 'rejected');
  map.set('已取消', 'cancelled');
  map.set('已失效', 'expired');
  map.set('已回答', 'answered');
  map.set('已提交', 'submitted');
  map.set('消息操作', 'Message actions');
  map.set('复制文本', 'Copy text');
  map.set('已复制', 'Copied');
  map.set('复制失败', 'Copy failed');
  map.set('从这里分叉', 'Fork from here');
  map.set('你发送的消息', 'Your message');
  map.set('助手回复', 'Assistant reply');
  map.set('图片加载中…', 'Loading image…');
  map.set('图片加载失败', 'Image failed to load');
  map.set('无法打开链接', 'Could not open link');
  // —— 登录 / 设备页补漏 ——
  map.set('未配置服务器', 'No server configured');
  map.set('授权链接已复制', 'Authorization link copied');
  map.set('复制失败，可长按链接手动复制', 'Copy failed — long-press the link to copy it');
  map.set('重置设备身份', 'Reset device identity');
  map.set('重置', 'Reset');
  // —— 失败提示（上下文超窗等）——
  map.set('上下文已超出模型窗口，这一轮没有执行',
    'The context exceeded the model window, so this turn did not run');
  map.set('先压缩上下文（/compact）再重新发送，或新开一个会话',
    'Compact the context (/compact) and send again, or start a new session');
  map.set('压缩上下文', 'Compact context');
  map.set('本轮输出达到模型上限，内容被截断', 'This turn hit the output ceiling and was truncated');
  map.set('输出达到上限，可以让我继续或拆小一点',
    'Output was capped — ask me to continue, or split the task');
  map.set('本轮失败', 'Turn failed');
  map.set('未知原因', 'unknown reason');
  map.set('主机没有给出失败原因', 'the host gave no failure reason');
  map.set('图片读取失败：', 'Could not read the image: ');
  // —— 顶栏齿轮面板 ——
  map.set('会话设置', 'Session settings');
  map.set('服务器', 'Server');
  map.set('切换账号', 'Switch account');
  map.set('已保存的登录（一键进入）', 'Saved sign-ins (one tap)');
  map.set('进入', 'Enter');
  map.set('切换服务器', 'Switch server');
  map.set('更多', 'More');
  map.set('常用', 'Presets');
  map.set('本地', 'Local');
  map.set('官方服务器', 'Official server');
  map.set('本地服务器', 'Local server');
  map.set('自定义服务器', 'Custom server');
  map.set('点一下即切换，不用重输密码', 'Tap to switch — no password needed');
  map.set('登录其他服务器…', 'Sign in to another server…');
  map.set('已保存的登录态，点一下就切（无需重新输密码）',
    'Saved sign-ins — tap one to switch, no password needed');
  map.set('切换', 'Switch');
  map.set('当前', 'Current');
  map.set('Git 审查', 'Git review');
  map.set('查看工作区改动', 'Review workspace changes');
  map.set(' 个文件 · +', ' files · +');
  map.set('工作区没有未提交的改动', 'No uncommitted changes');
  map.set('读取工作区改动…', 'Reading workspace changes…');
  map.set('二进制文件，没有文本 diff', 'Binary file — no text diff');
  map.set('没有差异内容', 'No diff content');
  map.set('先勾选要处理的文件', 'Select files first');
  map.set('回传', 'Send');
  map.set('请针对下面这些工作区改动继续修改：', 'Please continue working on these workspace changes:');
  map.set('更换', 'Change');
  map.set('推理等级', 'Reasoning');
  map.set('正在读取模型目录…', 'Loading model catalog…');
  map.set('连接状态', 'Connection');
  map.set('断开连接', 'Disconnect');
  map.set('新会话', 'New session');

  // —— 诊断导出（0.17.97）——
  map.set('存文件', 'Save to file');
  map.set('合计', 'Total');
  map.set('验证码或恢复码', 'Verification or recovery code');
  map.set('重新输入密码', 'Enter password again');
  map.set('设置', 'Settings');
  map.set('新值', 'New value');
  map.set('保存', 'Save');
  map.set('已保存', 'Saved');
  map.set('格式不对，检查一下再存', 'Invalid value, check the format');
  map.set('DS-Bot', 'DS-Bot');
  map.set('查看机器人/群组', 'View bots / rooms');
  map.set('读取 DS-Bot…', 'Reading DS-Bot…');
  map.set('此主机未安装 DS-Bot', 'DS-Bot is not installed on this Host');
  map.set('此主机未开放 DS-Bot', 'DS-Bot is not enabled on this Host');
  map.set('暂无机器人或群组', 'No bots or rooms yet');
  map.set('个成员', 'members');
  map.set('个', '');
  map.set('机器人', 'Bot');
  map.set('账号与服务器', 'Account & Server');
  map.set('列表与布局', 'List & Layout');
  map.set('桌宠与外观', 'Pet & Appearance');
  map.set('远程与主机', 'Remote & Host');
  map.set('通知与提醒', 'Notifications');
  map.set('外观与语言', 'Appearance & Language');
  map.set('高级', 'Advanced');
  map.set('会员', 'Membership');
  map.set('有效', 'Active');
  map.set('有效 · 到期 ', 'Active · renews ');
  map.set('已过期', 'Expired');
  map.set('已撤销', 'Revoked');
  map.set('未开通', 'Not subscribed');
  map.set('点此查询', 'Tap to check');
  map.set('正在刷新会员状态…', 'Refreshing membership…');
  map.set('插件管理', 'Plugins');
  map.set('个插件包', 'bundles');
  map.set('查看主机插件', 'View Host plugins');
  map.set('刷新', 'Refresh');
  map.set('读取主机插件…', 'Reading Host plugins…');
  map.set('无法读取主机插件：', 'Cannot read Host plugins: ');
  map.set('主机没有可管理的插件', 'Host has no manageable plugins');
  map.set('已启用', 'Enabled');
  map.set('未启用', 'Disabled');
  map.set('这个插件被宿主标记为只读', 'This plugin is read-only on the Host');
  map.set('已修改，重启 Harness 生效', 'Changed — restart Harness to apply');
  map.set('终端', 'Terminal');
  map.set('可输入', 'Writable');
  map.set('打开会话终端', 'Open session terminal');
  map.set('无法打开终端', 'Cannot open terminal');
  map.set('正在连接终端…', 'Connecting terminal…');
  map.set('输入命令后回车', 'Type a command and press Enter');
  map.set('发送', 'Send');
  map.set('首页动态图', 'Home illustration');
  map.set('自定义图片', 'Custom image');
  map.set('内置立绘', 'Built-in art');
  map.set('首页立绘已更新', 'Home illustration updated');
  map.set('选图失败，换一张试试', 'Could not load that image, try another');
  map.set('使用内置立绘', 'Use built-in art');
  map.set('选择自定义图片', 'Choose custom image');
  map.set('关闭（不显示）', 'Turn off (hide)');
  map.set('显示桌宠', 'Show pet');
  map.set('显示中', 'Visible');
  map.set('已隐藏', 'Hidden');
  map.set('发送失败', 'Send failed');
  map.set('断线排队中 · 重连后自动发送', 'Queued offline · sends after reconnect');
  map.set('排队中 · 等当前回合结束', 'Queued · waits for the running turn');
  map.set('插队', 'Jump queue');
  map.set('撤回', 'Withdraw');
  map.set('切换', 'Switch');
  map.set('切换主机', 'Switch Host');
  map.set('当前', 'Current');
  map.set('还没有主机，先回上一页刷新', 'No hosts yet — refresh on the previous page');
  map.set('全屏', 'Full screen');
  map.set('还原', 'Restore');
  map.set('排队中', 'Queued');
  map.set('已插队', 'Steered');
  map.set('已撤回', 'Withdrawn');
  map.set('已插入当前回合', 'Steered into the running turn');
  map.set('自检', 'Self-check');
  map.set('自检结果', 'Self-check result');
  map.set('自检失败：读不到运行时状态', 'Self-check failed: runtime state unavailable');
  map.set('导出失败（存储不可用）', 'Export failed (storage unavailable)');
  map.set('已保存，可用 hdc file recv 拉走', 'Saved — pull it with hdc file recv');
  map.set('诊断已导出，可 hdc file recv 拉走', 'Diagnostics exported — pull it with hdc file recv');

  // —— A 组 / 稳定性 / 诊断 新增文案（0.17.81–0.17.88）——
  map.set(' 个', '');
  map.set(' 字', ' chars');
  map.set(' 行', ' lines');
  map.set(' 轮', ' turns');
  map.set('上次 ', 'Last ');
  map.set('下次 ', 'Next ');
  map.set('会话', 'Sessions');
  map.set('停止', 'Stop');
  map.set('全部', 'All');
  map.set('关', 'Off');
  map.set('分享', 'Share');
  map.set('分叉', 'Fork');
  map.set('创建', 'Create');
  map.set('删除', 'Delete');
  map.set('刷新', 'Refresh');
  map.set('历史', 'History');
  map.set('发送', 'Send');
  map.set('复制', 'Copy');
  map.set('大', 'Large');
  map.set('失败', 'Failed');
  map.set('官方', 'Official');
  map.set('导出', 'Export');
  map.set('小', 'Small');
  map.set('工具', 'Tools');
  map.set('布局', 'Layout');
  map.set('平台', 'Platform');
  map.set('开', 'On');
  map.set('引用', 'Quote');
  map.set('归档', 'Archive');
  map.set('收藏', 'Favorite');
  map.set('新建', 'New');
  map.set('显示', 'Shown');
  map.set('暖沙', 'Sand');
  map.set('最近', 'Recent');
  map.set('有 ', 'Has ');
  map.set('标准', 'Standard');
  map.set('桌宠', 'Desk pet');
  map.set('文件上传失败', 'File upload failed');
  map.set('文件上传失败：', 'File upload failed: ');
  map.set('文件超过 2.6MB，暂时发不了', 'File is over 2.6 MB and cannot be sent yet');
  map.set('森林', 'Forest');
  map.set('深海', 'Deep sea');
  map.set('添加', 'Add');
  map.set('清空', 'Clear');
  map.set('特大', 'Extra large');
  map.set('玫紫', 'Rose');
  map.set('管理', 'Manage');
  map.set('紧凑', 'Compact');
  map.set('置顶', 'Pin');
  map.set('自动', 'Auto');
  map.set('草稿', 'Drafts');
  map.set('诊断', 'Diagnostics');
  map.set('账号', 'Account');
  map.set('选择', 'Choose');
  map.set('通用', 'General');
  map.set('隐藏', 'Hidden');
  map.set('默认', 'Default');
  map.set(' 个任务', ' tasks');
  map.set(' 张图待发', ' image(s) queued');
  map.set(' 张图片过大已跳过（单张上限约 3.5MB）', ' image(s) skipped: too large (max ~3.5 MB each)');
  map.set('Host 侧的 Remote 插件没有导出 schedule/* 端点，升级插件后这里会自动出现列表。', 'The Host Remote plugin does not expose schedule/* yet; upgrade the plugin and the list appears here.');
  map.set('PDF 打开失败：', 'Failed to open PDF: ');
  map.set('· DeepSeek 账号请用上面的扫码/授权', '· For a DeepSeek account, use the QR/authorization above');
  map.set('主机上的目录（绝对路径）', 'Directory on the host (absolute path)');
  map.set('主机操作', 'Host actions');
  map.set('主机版本', 'Host version');
  map.set('会话壁纸', 'Chat wallpaper');
  map.set('壁纸强度', 'Wallpaper strength');
  map.set('淡 · 壁纸更明显', 'Light · wallpaper shows more');
  map.set('浓 · 更接近纯色', 'Strong · closer to solid');
  map.set('中 · 平衡', 'Medium · balanced');
  map.set('壁纸已更新', 'Wallpaper updated');
  map.set('壁纸已移除', 'Wallpaper removed');
  map.set('已设置 · 自动虚化', 'Set · auto-blurred');
  map.set('移除', 'Remove');
  map.set('无', 'None');
  map.set('主题色', 'Accent theme');
  map.set('会删除本机的草稿、提示词、收藏与最近访问，登录态和主机凭据不动。确定吗？', 'This deletes local drafts, prompts, favorites and recents. Sign-in and host credentials are kept. Continue?');
  map.set('会话 Markdown 已复制', 'Session Markdown copied');
  map.set('会话栏宽度', 'Session column width');
  map.set('会话详情', 'Session details');
  map.set('停止重连', 'Stop reconnecting');
  map.set('先填一个主机上的绝对路径', 'Enter an absolute path on the host first');
  map.set('全屏编辑', 'Full-screen editor');
  map.set('公钥指纹', 'Key fingerprint');
  map.set('关 · 传完整历史', 'Off · send full history');
  map.set('关 · 原文显示', 'Off · show plain text');
  map.set('写作辅助', 'Writing help');
  map.set('分享内容已复制', 'Share text copied');
  map.set('分栏时自动收紧，单列保持宽松', 'Tighter in split view, roomier in a single column');
  map.set('列表密度', 'List density');
  map.set('加载中…', 'Loading…');
  map.set('加载更早的消息', 'Load earlier messages');
  map.set('在相机界面切到附近设备', 'Switch to the nearby device inside the camera');
  map.set('主机没能渲染这个文档：', 'The host could not render this document: ');
  map.set('用主机地址', 'Use host address');
  map.set('主机没有提供局域网地址（', 'The host did not provide a LAN address (');
  map.set('），请手动填写', '), please fill it in manually');
  map.set('正在切换到 ', 'Switching to ');
  map.set('切换失败：', 'Switch failed: ');
  map.set('图片加载中…', 'Loading image…');
  map.set(' 个文件 · 解压后 ', ' files · X MB unpacked ');
  map.set('这个压缩包已加密，只能看到大小，无法列出内容', 'This archive is encrypted; only its size is known, contents cannot be listed');
  map.set('读取压缩包…', 'Reading archive…');
  map.set('加密', 'encrypted');
  map.set('压缩 ', 'packed ');
  map.set(' / 原大小 ', ' / original ');
  map.set('过滤文件名…', 'Filter names…');
  map.set('运行中…', 'Running…');
  map.set('Bot 在等一个密钥', 'The Bot is waiting for a secret');
  map.set('在这里填入（不会进聊天记录）', 'Enter it here (never added to the chat)');
  map.set('用已有密钥', 'Use saved key');
  map.set('取消请求', 'Cancel request');
  map.set('旁问', 'Aside');
  map.set('旁问（不进入对话历史）', 'Aside (not added to the chat history)');
  map.set('旁问一句…', 'Ask an aside…');
  map.set('提问', 'Ask');
  map.set('DS-Bot 设置', 'DS-Bot settings');
  map.set('模型供应商', 'Model providers');
  map.set('连接器', 'Connectors');
  map.set('IM 接入', 'IM connections');
  map.set('密钥（只列名字）', 'Secrets (names only)');
  map.set('记忆', 'Memory');
  map.set('读取', 'Load');
  map.set('收件箱', 'Inbox');
  map.set('队伍', 'Team');
  map.set('暂时没有新的提醒', 'No new notices');
  map.set('需要批准', 'Approval needed');
  map.set('允许一次', 'Allow once');
  map.set('拒绝', 'Reject');
  map.set('主机在等你回答', 'The host is waiting for your answer');
  map.set('卡片', 'Card');
  map.set('图', 'Image');
  map.set('文件', 'File');
  map.set('上传', 'Upload');
  map.set('打不开工作区：', 'Could not open the workspace: ');
  map.set('这个目录超过 500 项，只显示前 500 个', 'This folder has more than 500 items; only the first 500 are shown');
  map.set('图片预览', 'Image');
  map.set('读取超时：主机 3 秒没有返回数据', 'Read timed out: the host sent nothing for 3 seconds');
  map.set('重试', 'Retry');
  map.set('这个类型暂不支持预览，请到电脑上打开', 'This file type cannot be previewed here; open it on the computer');
  map.set('图片预览失败：', 'Could not preview the image: ');
  map.set('正在发送上一条，稍等一下', 'Still sending the previous message, one moment');
  map.set('共 ', 'Could not add ');
  map.set(' 个文件未能加入：', ' file(s): ');
  map.set(' 个超过 ', ' over the ');
  map.set(' MB 上限', ' MB limit');
  map.set(' 个读不出来', ' unreadable');
  map.set('打开会话失败：', 'Could not open the conversation: ');
  map.set('打不开相册：', 'Could not open the gallery: ');
  map.set('主机通道还不允许传文件（缺 stage-file 放行），需要主机侧启用',
    'The host channel does not allow file uploads yet (stage-file is not allowed); the host must enable it');
  map.set('主机关闭了文件上传能力', 'File uploads are disabled on the host');
  map.set('文件超过主机上限（16MB）', 'The file exceeds the host limit (16 MB)');
  map.set('已发送文件：', 'File sent: ');
  map.set('文件发送失败：', 'Could not send the file: ');
  map.set('已从其它设备取到图片并发出', 'Photo received from the other device and sent');
  map.set('已停止本轮；已转到后台的命令仍在主机上跑',
    'Stopped this turn. Commands already moved to the background keep running on the host');
  map.set('这张卡片需要在电脑上打开（客户端只支持按钮/选项卡）',
    'Open this card on the computer (the client renders buttons and choice cards only)');
  map.set('运行中', 'Running');
  map.set(' 个任务', ' tasks');
  map.set('加载更早', 'Load earlier');
  map.set('发送失败：', 'Send failed: ');
  map.set('未命名', 'Untitled');
  map.set('主机上没有机器人或群组（要先在主机装 ds-bot 并建 Bot）', 'No bots or group chats on the host (install ds-bot and create a Bot first)');
  map.set('这一轮在跑，可以先说下一句…', 'A round is running — you can queue the next message…');
  map.set('对 ', 'Say something to ');
  map.set(' 说点什么', ' …');
  map.set('上一页', 'Previous');
  map.set('下一页', 'Next');
  map.set('图片加入待发送', 'Add image to draft');
  map.set('图片已加入待发送', 'Image added to the draft');
  map.set('这张图读不出来', 'This image cannot be read');
  map.set('长按图片键 · 从其他设备取图', 'Long-press the image key to grab a photo from another device');
  map.set('从其他设备获取', 'Get from another device');
  map.set('拍照 / 扫描 / 相册', 'Photo / scan / gallery');
  map.set('已在其它设备上开始，请在那台设备拍照/选图…', 'Started on the other device — take a photo or pick an image there…');
  map.set('正在回传…', 'Transferring…');
  map.set('接收中…（数据还不完整）', 'Receiving… (data incomplete)');
  map.set('已从其它设备取到图片', 'Image received from the other device');
  map.set('取图失败', 'Could not get the image');
  map.set('取图失败（', 'Could not get the image (');
  map.set('用附近设备拍照', 'Shoot with a nearby device');
  map.set('系统相机', 'System camera');
  map.set('本机摄像头 · 也可用附近设备', 'Built-in camera · or a nearby device');
  map.set('添加图片', 'Add an image');
  map.set('从相册选', 'Choose from gallery');
  map.set('拍照', 'Take a photo');
  map.set('Web 控制台', 'Web console');
  map.set('打开宿主机网页版', 'Open the host web UI');
  map.set('填宿主机的局域网地址，App 里直接开网页版 DSH', 'Fill in the host LAN address to open the web DSH inside the app');
  map.set('宿主机要能被手机访问：用 dsh web --host 你的局域网IP 启动，并在防火墙放行端口', 'The host must accept LAN connections: start it with dsh web --host <your LAN IP> and allow the port through the firewall');
  map.set('打不开：', 'Cannot open: ');
  map.set('打开', 'Open');
  map.set('浏览器打开', 'Open in browser');
  map.set('拍照失败：', 'Camera failed: ');
  map.set('没有可用的浏览器', 'No browser available');
  map.set('流转到其他设备', 'Continue on another device');
  map.set('在系统任务中心点本应用', 'Use the task center on this device');
  map.set('先连上主机', 'Connect to a host first');
  map.set('长按系统任务中心里的本应用 → 流转；两台设备需登录同一华为账号', 'In the system task center, long-press this app and choose Continue; both devices must use the same Huawei ID');
  map.set('发送消息…（Enter 发送 · Shift+Enter 换行）', 'Send a message… (Enter to send · Shift+Enter for newline)');
  map.set('在这里写长消息（Enter 发送 · Shift+Enter 换行）', 'Write a long message here (Enter to send · Shift+Enter for newline)');
  map.set('取消归档', 'Unarchive');
  map.set('取消收藏', 'Remove favorite');
  map.set('取消置顶', 'Unpin');
  map.set('只留标题和时间，隐藏轮数与目录', 'Titles and times only; hide turns and cwd');
  map.set('右侧详情栏', 'Right details pane');
  map.set('在电脑上安装 DSH 并用同一账号登录，主机就会出现在这里', 'Install DSH on a computer and sign in with the same account; the host appears here');
  map.set('在这里写长消息，换行不会丢（Ctrl+Enter 发送）', 'Write long messages here; newlines are preserved (Ctrl+Enter to send)');
  map.set('填入当前浏览目录', 'Use the directory being browsed');
  map.set('填入示例：每天 9 点跑一次巡检，结果发到这个会话', 'Insert example: run a check daily at 9 and post results to this session');
  map.set('复制为 Markdown', 'Copy as Markdown');
  map.set('复制代码块', 'Copy code block');
  map.set('复制全部', 'Copy all');
  map.set('复制标题', 'Copy title');
  map.set('完成通知', 'Completion notifications');
  map.set('定时任务', 'Scheduled tasks');
  map.set('客户端版本', 'Client version');
  map.set('导出失败', 'Export failed');
  map.set('展开全文', 'Show full text');
  map.set('工作区', 'Workspace');
  map.set('已停用', 'Disabled');
  map.set('已关闭：下次打开会话生效', 'Disabled — applies next time you open a session');
  map.set('已填入输入框，发送即可让 agent 创建', 'Inserted into the composer; send it and the agent creates it');
  map.set('已复制主机信息', 'Host info copied');
  map.set('已复制代码', 'Code copied');
  map.set('已复制标题', 'Title copied');
  map.set('已复制该条命令', 'Command copied');
  map.set('已复制该行', 'Line copied');
  map.set('已开启：下次打开会话生效', 'Enabled — applies next time you open a session');
  map.set('已引用到输入框', 'Quoted into the composer');
  map.set('已归档', 'Archived');
  map.set('已归档 ', 'Archived ');
  map.set('已恢复默认宽度', 'Default width restored');
  map.set('已清空本地数据', 'Local data cleared');
  map.set('已粘贴图片', 'Image pasted');
  map.set('已遮挡敏感内容 · 点此看原文', 'Sensitive text masked · tap to reveal');
  map.set('开 · 历史工具输出转摘要', 'On · history tool output summarized');
  map.set('开 · 干活/等确认/完成 四态', 'On · four states: working / waiting / done / idle');
  map.set('开 · 点气泡看原文', 'On · tap a bubble to reveal');
  map.set('引用到输入框', 'Quote into composer');
  map.set('归档会话', 'Archive session');
  map.set('快捷入口', 'Shortcuts');
  map.set('执行轨迹', 'Execution trace');
  map.set('挑一条常用提示词填进输入框', 'Pick a saved prompt to fill the composer');
  map.set('换一套氛围色（背景/面板/表面），强调色保持不变', 'Pick a mood palette (background / panel / surface); the accent color stays');
  map.set('提示词', 'Prompts');
  map.set('提示词库', 'Prompt library');
  map.set('提示词库可一键填入常用说法；长文用全屏编辑', 'The library fills common phrases in one tap; use full-screen editing for long text');
  map.set('插话发送…', 'Steer…');
  map.set('搜索本会话', 'Search this session');
  map.set('收起巡检原文', 'Hide raw heartbeat text');
  map.set('收起归档', 'Hide archived');
  map.set('敏感内容打码', 'Mask sensitive text');
  map.set('整屏写长文，换行不会丢', 'Write on the full screen; newlines are preserved');
  map.set('文字大小', 'Text size');
  map.set('新增一条提示词…', 'Add a prompt…');
  map.set('新建工作区', 'New workspace');
  map.set('新建要在会话里说一句，由主机上的 agent 用 schedule_create 工具创建（协议不开放客户端直接创建）。', 'To create one, ask inside the session: the host agent uses the schedule_create tool (the protocol does not allow client-side creation).');
  map.set('显示名称（可留空）', 'Display name (optional)');
  map.set('更换模型', 'Change model');
  map.set('最后在线', 'Last seen');
  map.set('最近事件', 'Recent events');
  map.set('最近事件：', 'Recent events:');
  map.set('未连接', 'Not connected');
  map.set('本次会话还没有工具调用', 'No tool calls in this session yet');
  map.set('本轮结束后再发，不打断', 'Send after this turn; no interruption');
  map.set('查看巡检原文', 'Show raw heartbeat text');
  map.set('查看详情', 'View details');
  map.set('正在切换服务器…', 'Switching server…');
  map.set('正在生成：插话会立刻打断当前这一轮', 'Generating: steering interrupts the current turn immediately');
  map.set('正在重连，连上后再发', 'Reconnecting — send once connected');
  map.set('每天 9 点跑一次巡检，结果发到这个会话', 'Run a check daily at 9 and post results to this session');
  map.set('没有匹配的会话', 'No matching sessions');
  map.set('没有匹配的消息', 'No matching messages');
  map.set('测延迟', 'Measure latency');
  map.set('测量中…', 'Measuring…');
  map.set('清空本地数据', 'Clear local data');
  map.set('清除公钥固定', 'Clear pinned key');
  map.set('点右上角「新建」开一个', 'Tap New in the top right to start one');
  map.set('用账号密码登录', 'Sign in with email and password');
  map.set('留空则用目录名', 'Leave empty to use the directory name');
  map.set('空闲时两种方式没有区别', 'When idle both modes behave the same');
  map.set('立刻发出去，打断当前这一轮', 'Send now and interrupt the current turn');
  map.set('立即重试', 'Retry now');
  map.set('等你确认', 'Waiting for your confirmation');
  map.set('精简历史', 'Compact history');
  map.set('系统通知权限未开启', 'System notification permission is off');
  map.set('编辑消息', 'Edit message');
  map.set('网络已断开，恢复后自动重连', 'Network lost — reconnecting automatically once it returns');
  map.set('自动（分栏时紧凑）', 'Auto (compact in split view)');
  map.set('草稿/提示词/收藏', 'Drafts / prompts / favorites');
  map.set('行高小一点，同屏多两行', 'Tighter lines; two more per screen');
  map.set('设备 ID', 'Device ID');
  map.set('诊断信息已复制', 'Diagnostics copied');
  map.set('读取中…', 'Reading…');
  map.set('超紧凑', 'Ultra compact');
  map.set('输入 / 查看主机命令，点星号打开提示词库', 'Type / for host commands, tap ✦ for the prompt library');
  map.set('输入关键词…', 'Type keywords…');
  map.set('运行中', 'Running');
  map.set('还没有', 'Nothing yet');
  map.set('还没有会话', 'No sessions yet');
  map.set('还没有可用的主机', 'No hosts available yet');
  map.set('还没有定时任务', 'No scheduled tasks yet');
  map.set('还没有提示词，下面加一条', 'No prompts yet — add one below');
  map.set('还没有记录', 'No records yet');
  map.set('这台主机没有开启定时任务', 'This host has no scheduled tasks enabled');
  map.set('这张会话还没有内容', 'This session has no content yet');
  map.set('这轮做完了', 'Turn finished');
  map.set('连接中断，正在重连…', 'Connection lost — reconnecting…');
  map.set('连接诊断', 'Connection diagnostics');
  map.set('连接详情', 'Connection details');
  map.set('链路日志（已落盘，重启 App 也保留）', 'Link log (persisted; survives app restart)');
  map.set('鲸娘在干活', 'Mochi is working');
  map.set('鲸娘在待命（设置里可关掉）', 'Mochi is idle (can be turned off in settings)');

  return map;
}

const EN: Map<string, string> = buildEnglish();
