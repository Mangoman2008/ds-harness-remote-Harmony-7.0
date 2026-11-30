# DS-Bot 鸿蒙客户端开发笔记（踩坑与正确做法）

这份笔记记录 DS-Bot 面板（`pages/Index.ets` 里的 `BotsOverlay` 一整套）在真机上踩过的坑。
每条按 **现象 → 根因 → 正确做法** 写，方便下次改动时少走一遍弯路。

适用环境（写这份笔记时）：

- 客户端：0.17.304-lan / 1000426（PC 2in1 + 手机 PLU-AL10）
- 主机侧 ds-bot：0.4.2；远端通道 ds-harness-remote：0.6.8
- 真机调试：`hdc` + `uitest screenCap` / `dumpLayout`

---

## 1. 运行时状态不是 @State，界面不重绘

**现象**
- 点 DS-Bot 目录里的行完全没反应，界面停在目录页；
- 文件预览永远停在「读取中… 0%」，哪怕文件只有几百 KB。

**根因**
`AppRuntime` 是普通 class（没有 `@Observed`/`@Track`）。`@Builder` 里直接读 `this.runtime.xxx`
时 ArkUI **不会**把它登记成依赖：运行时数据变了，只有那些读了 `@State` 的节点才会重绘，
浮层结构（`if (this.runtime.botTargetId.length > 0)`）永远不会重新求值。

**正确做法**
- 给浮层用到的每个运行时字段加 `@State` 镜像，在 `syncFromRuntime()` 里统一同步：
  - DS-Bot：`syncBotState()`（`botTargetIdUi`、`botRowsUi`、`botApprovalsUi`…）
  - 文件预览：`syncFilePreview()`（`filePreviewTextUi`、`fileReadProgressUi`…）
- 浮层里**只读镜像**，写操作仍然调运行时方法；
- 只改真正变化的值（数组用引用比较），避免每 2 秒轮询都把列表重建、把滚动位置和输入焦点抖掉。

代码位置：`pages/Index.ets` 的 `syncBotState()` / `syncFilePreview()`。

---

## 2. 提问卡与交互卡片的主机契约

**现象**
- 点提问卡选项，界面顶部红字 `Nothing to send`，主机 `state.questions` 一直不清；
- 点交互卡片的按钮完全没反应。

**根因**
- `answer-question` 的 `answer` 必须是对象：`{ selected: ['选项 label'] }`（或 `{ custom: '文本' }`）。
  传裸字符串时主机 `questionReply()` 判成空回答，抛 `Nothing to send`。
- `view-reply` 的 `action` 必须是 deep-view 交互**节点 id**，`values` 按控件类型给
  （`options → { selected: [...] }`，`confirm → { confirmed: bool }`）。
- 卡片标题在 `state.views[sessionId].title`，不在规范化 view 树里。

**正确做法**
- 解析时用 `collectViewActions()` 在 view 树里摊平交互节点，保留节点 `id` 与按钮文字；
- 回填时 `action = 节点 id`、`values = { selected: [label] }`；
- 标题取 `entry.title`，view 树里没有就回落到第一段文字。

代码位置：`net/BotApi.ets`（`collectViewActions`、`parseBotTeam`）、`services/AppRuntime.ets`（`answerBotQuestion`、`replyBotView`）。

---

## 3. `stop-chat` 的参数是 `botId`，不是 `sessionId`

**现象**
「停止」按钮一直不出现（见第 4 条）；即使出现，点了也停不下来，那一轮照跑。

**根因**
客户端发的是 `{ sessionId }`，主机 `channel.js` 读的是 `body.botId`，取到空串等于什么都没停。
这个 bug 让「停止」从上线起就没生效过。

**正确做法**
`api.stopChat(this.botTargetId)`，载荷 `{ botId }`。

---

## 4. 私聊 `chat` 不返回 `running`

**现象**
私聊里「运行中」胶囊和「停止」按钮永远出不来；群聊正常。

**根因**
ds-bot 的 mobile `chat` 只回 `{ botId, items, cursor }`；只有群聊的 `room-chat` 回 `running`。
客户端 `botRunning` 因此恒为 false。

**正确做法**
用每 2 秒随 `state` 回来的 `state.work.turns`（`{ sessionId: 本轮开始时间 }`）推断：
`botRunning = 主机值 || turns 里有当前 botTargetSession`；打开/关闭会话时复位。
主机将来补了 `running` 字段就优先用主机值（两边取或）。

代码位置：`net/BotApi.ets`（`parseBotTeam` 解析 `turns`）、`services/AppRuntime.ets`（`applyBotRunning`）。

---

## 5. 「停止」只中断对话轮次，不回收后台 bash job

**现象**
点停止后回复被截断，但那条 `sleep 180` 的后台命令继续跑完并输出结果。

**根因**
宿主 DSH 的语义：turn 超时后命令被转成后台 shell job，生命周期挂在 Session 上，不随 turn 结束终止。
`stop-chat` 只中止当前 turn。

**正确做法**
不要改宿主语义，也不要在客户端假装「全停了」。停止成功后给一句明确提示：
「已停止本轮；已转到后台的命令仍在主机上跑」。ds-bot 移动端没有 jobs 列表接口，
所以客户端无法把后台任务列出来——这条属于主机侧能力缺口。

---

## 6. 文件浏览要用 `workspaceFiles/list`

**现象**
文件浏览里只列目录、看不到文件，被误判成「主机没有列文件的接口」。

**根因**
用了 `directoryPicker/list`（只回目录）。主机其实另有 `workspaceFiles/list`：
请求 `{ path }`（可带 `workspaceFileScopeId` 指定作用域），返回
`{ path, entries: [{ name, type: 'directory'|'file'|'other', size? }], truncated }`，
最多 500 项，`truncated` 为真表示被截断。

**正确做法**
- 文件浏览走 `workspaceFiles/list`（`HarnessClient.listWorkspaceFiles(path, sessionId)`）；
- 拿不到时再回落 `directoryPicker/list`；
- `truncated` 为真时在界面上给一行提示（「这个目录超过 500 项，只显示前 500 个」）；
- DS-Bot 面板里用该 Bot 的会话 id 当作用域，才是在看「这个 Bot 的工作区」。

---

## 7. `workspaceFiles/stat` 返回的字段是 `bytes`，不是 `size`

**现象**
分块读一开始就报「读不到文件大小」，或者拿 0 去算进度。

**根因**
主机 `workspaceFiles/stat` 返回 `{ absolutePath, version, bytes }`，客户端一直读 `size`，永远 0。

**正确做法**
`bytes` 优先、`size` 兜底。

---

## 8. `stage-file` 可能不在远端路由白名单里

**现象**
点「上传」选完文件，界面红字：`The plugin route call is invalid for the remote channel.`

**根因**
ds-harness-remote 用 `BOT_REMOTE_OPERATIONS` 白名单校验插件端点，0.6.8 里只有 `stage-image`，
没有 `stage-file`。客户端发文件走的是 `stage-file` → `send { files }`，直接被判 `INVALID_MESSAGE`。

**正确做法**
仓库里带了幂等补丁脚本：

```bash
node scripts/patch-remote-stage-file.mjs           # 打补丁（幂等）
node scripts/patch-remote-stage-file.mjs --check   # 只检查，未放行时退出码 1
```

它在 `~/.dsh/profiles/web/node_modules/ds-harness-remote/dist/index.js` 的
`BOT_REMOTE_OPERATIONS` 里插入一行 `"stage-file",`，只改白名单、不动逻辑。

注意两点：
- **每次升级/重装 ds-harness-remote 之后都要重跑**（新包会覆盖 `dist/index.js`）；
- 改完要**重启 `dsh web`** 才生效（脚本不动进程）；
- 首次打补丁会留 `index.js.bak-pre-stage-file` 备份，回滚直接拷回去。

---

## 9. 预览策略：按扩展名分流 + 文本上限

**现象**
打开 7.9 MB 的文本要等 44 秒；压缩包等二进制也去读一遍数据再报错。

**根因**
以前所有文件都走「整份读 → 解码 → 尝试显示」，没有类型判断也没有上限。

**正确做法**
按扩展名分四类（`AppRuntime.isTextPath` / `isImagePath` / `isOfficePath`）：
- **文本类**（txt/log/md/json/yaml/ini/csv/sh/py/js/ts/ets/java/c/cpp/rs/go/sql/html/css/xml/toml + 无扩展名）：
  走分块读；超过 `PREVIEW_MAX_TEXT_BYTES = 512 KiB` 只读前 512 KiB，末尾追加
  「仅显示前 512 KB，完整文件请在电脑上查看」；
- **图片类**（png/jpg/jpeg/webp/gif/bmp）：读字节拼 data URL，走图片预览；
- **PDF**：走 PDF 阅读器；**Office**（doc/docx/xls/xlsx/ppt/pptx）先探测主机 officeKit 能否转 PDF；
- **其它**：不触发任何读取，直接提示「这个类型暂不支持预览，请到电脑上打开」并显示文件名与大小。

分块参数：`PREVIEW_CHUNK_BYTES = 256 KiB`。远端协议上限参考：
单条安全消息 4 MiB、请求体超过 2 MiB 走转取（`callTransferred`，512 KiB/块）、分片 48 KiB。

---

## 10. PDFKit 生命周期：每次加载前必须 release

**现象**
`PDF 打开失败：The loaded document has not been freed.`——任何 PDF 都打不开，包括 Office 转出来的
和 598 字节的最小 PDF。

**根因**
PDFKit 规定「后续调用 `loadDocument` 前必须先 `releaseDocument`」。客户端复用同一个
`pdfViewManager.PdfController` 直接 `loadDocumentFromMemory`，第二次起全部失败。

**正确做法**
- 加载前 `releaseDocument()`（从未加载过时它会抛，吞掉即可）；
- 关闭预览（背景点击 / 关闭按钮 / 超时层）也释放；
- 失败文案区分「渲染器仍占用（消息含 freed）」和「文件/渲染失败」，别靠 try/catch 吞掉。

代码位置：`pages/Index.ets` 的 `resetPdfDocument()` / `loadPdfIntoViewer()` / `closeFilePreview()`。

---

## 11. 主机只把 `type:'image'` 映射成附件

**现象**
发文件成功（toast 有提示、主机也收到了），但会话里没有任何消息行——只有空气泡或什么都没有。

**根因**
主机 `parts.js` 生成行时只把 `type:'image'` 块映射成 `imageRefs`；`type:'file'` 块不映射，
于是纯文件消息的行是 `{ kind: 'user', text: '' }`，客户端画不出东西。

**正确做法**
客户端在发文件时，如果正文为空，自动带一行「📎 文件名（大小）」；同时让 `BotRowView` 跳过
「没正文 / 没图 / 没附件名」的空行，避免空气泡。文件本体仍走 `stage-file` + `send { files }`。

---

## 12. 真机自动化注意事项

- **可点区域比文字坐标偏下 60–130px**：文件列表里 `sample-preview-test.pdf` 的文字在 y≈2071 时，
  要点 ~2230 才命中；2330 会落到下一个文件上。坐标必须按**当次截图**重新量。
- **`dumpLayout` 可能回上一帧的树**：写这份笔记期间实测把「目录页」的树当成了当前界面。
  判断界面状态用 `uitest screenCap`，辅以客户端自己的 `link.log`。
- **点击前确认前台**：每次点击前用
  `hidumper -s WindowManagerService -a -a | grep "Focus window"` 查到窗口 id，再在窗口表里确认
  名字是 `dshremote0`。曾因为手机前台被切到通讯录/微信，注入的点击落到了系统拨号盘，
  **误拨了一次电话**。
- 手机屏幕会熄屏；`snapshot_display` 可能回放旧帧，纯黑截图（md5 固定）才说明屏幕真的关着。

---

## 13. 客户端的两个隐形上限

- **单文件 2.6 MB**：`services/FilePicker.ets` 的 `MAX_FILE_BYTES = 2_600_000`。
  远端单条消息上限 4 MiB，base64 膨胀 4/3 → 2,600,000 字节的 base64 约 3.47 MB，**余量约 20%**；
  主机 `stage-file` 自己允许 16MB，先卡住的是这条通道。
  超限的文件由 `readPickedFile()` 带上原因（`tooLarge` / `unreadable`）和实际大小记进
  `FilePickOutcome.skipped`，界面提示「共 N 个文件未能加入：a（5.0 MB）· b（1.0 MB）（1 个超过 2.6 MB 上限）」。
  **界面上的 MB 数是拿常量现算的**（`MAX_FILE_BYTES / 1_000_000`，按 10^6 算，
  这样写 2.6MB 就显示 2.6MB，不会变成 2.5MB），改常量不会再出现文案对不上。
  **这个边界值没有真机实测过**：3.0MB 也从未实测，先取保守的 2.6MB。
  要调高先拿 ~2.85MB 的文件真发一次，成功再改常量。
- **轮询 2 秒**：会话页在线时 2 秒一次；退到后台降到 8 秒；`phase` 离开会话页或断网
  直接停（`ensureBotPolling()` 在每次 `notify()` 时收敛）。

## 14. 连接保活：别信「事件来了就说明还连着」

线上反馈最多的一条是「用着用着点不动，杀掉 App 重开才好」。根因是**假连接**：
链路半开时 WebSocket 不报 close，界面照常显示「已连接」，任何依赖 close/foreground 事件
的逻辑都不会触发。补的三处（都在 `services/AppRuntime.ets`）：

- **回前台无条件探针**（`probeLinkOnForeground`）：只要有 `core` 就发一次
  `harness.transport.describe`（6 秒超时；静默已超 45 秒的旧链路给 3 秒）。
  失败 → `rebuildAfterProbeDeath`：会话页走正常判死（保住待恢复会话），
  设备页直接 `forceReconnectNow` 推倒重连。**不再只在 `phase===CHAT` 时体检**。
- **设备列表页也探测**：`onProbeTick` 以前 `phase !== PHASE_CHAT` 直接 return，
  但从会话页退回列表时连接是保持的，那边根本没有下行流量，半开就是死。
  现在 `phase===devices` 也探，间隔放宽到 60 秒（`DEVICE_PROBE_IDLE_MS`）。
- **重连永不放弃**：退避从 6 档 `[1,2,4,8,15,30]s` 扩成
  `[1,2,4,8,15,30,60,120,240,300]s`，快速档用完后进「长退避模式」
  （`longRetryMode`，30s/60s/120s/240s，封顶 5 分钟），**只有授权类错误才停**
  （`verdict.stopAutoReconnect`：4001/4003）。用户把手机揣兜里一小时再拿出来也能自己连上。
- **诊断面板三项**（`diagnosticsLines()` 的「体检」行）：距离上次收到下行帧多少秒、
  本轮重连第几次（含是否长退避、累计次数）、下次重试倒计时（`nextRetryText()`）。
  这三个数字放一起，一眼就能判断「是假连接还是主机慢」。

## 附：已知的主机侧缺口（客户端已就绪，等主机补）

1. `stage-file` 不在 ds-harness-remote 白名单（见第 8 条，有补丁脚本）；
2. 私聊 `chat` 不返回 `running`（见第 4 条，客户端已用 `state.work.turns` 绕行）；
3. 主机不再单独暴露后台 job 列表（见第 5 条），客户端只能提示「后台命令仍在跑」；
4. `chat` 行不映射 `type:'file'` 附件（见第 11 条，客户端自己补了文件名行）。
