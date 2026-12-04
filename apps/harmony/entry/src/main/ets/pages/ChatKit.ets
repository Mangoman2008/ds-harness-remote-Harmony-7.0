/**
 * 主会话与 DS-Bot 面板共用的聊天视觉规格。
 *
 * 之前两条线各写了一套：主会话是圆角 16 / padding 10-14 / 15fp，Bot 面板是 14 / 9-12 / 14fp，
 * 看起来像两个 App。这里把数字收成一份，两边都从这儿取，以后改一处两边一起变。
 */
export class ChatMetrics {
  /** 气泡内边距（主会话原本就是 10 / 14）。 */
  static readonly bubblePadTop: number = 10;
  static readonly bubblePadBottom: number = 10;
  static readonly bubblePadLeft: number = 14;
  static readonly bubblePadRight: number = 14;
  /** 助手气泡圆角；用户气泡右下角单独收一个小角。 */
  static readonly bubbleRadius: number = 16;
  static readonly bubbleTail: number = 6;
  /** 正文字号与时间戳字号。 */
  static readonly bubbleFont: number = 15;
  static readonly metaFont: number = 10;
  /** 气泡宽度：用户 80%、助手 88%，和主会话一致。 */
  static readonly userWidth: string = '80%';
  static readonly assistantWidth: string = '88%';
  static readonly assistantMaxWidth: number = 780;
  /** 输入坞：圆形按钮 44vp（>=44dp 热区）、22 圆角，和主会话工具坞同尺寸。 */
  static readonly dockButton: number = 44;
  static readonly dockRadius: number = 22;
  /** 图标按钮最小热区。 */
  static readonly touchTarget: number = 44;
}

/**
 * 一条聊天气泡（全局 @Builder，编译期内联，避免组件生命周期带来的空白问题）。
 * 用户右侧渐变底白字、助手左侧输入底色，圆角/内边距/字号/时间戳与主会话同一套数字。
 */
@Builder
export function ChatBubbleView(kind: string, text: string, time: string, files: string[],
  fg: string, inputBg: string, text2: string, text3: string,
  accent: string, accent2: string, fontScale: number, lineHeight: number) {
  Row() {
    Column({ space: 6 }) {
      if (text.length > 0) {
        Text(text)
          .fontSize(ChatMetrics.bubbleFont * fontScale)
          .lineHeight(lineHeight)
          .fontColor(kind === 'user' ? '#FFFFFF' : fg)
          .textAlign(TextAlign.Start)
          .copyOption(CopyOptions.LocalDevice)
      }
      if (files.length > 0) {
        Column({ space: 4 }) {
          ForEach(files, (label: string, index: number) => {
            Row({ space: 6 }) {
              Text('📎')
                .fontSize(12)
              Text(label)
                .fontSize(12)
                .fontColor(kind === 'user' ? 'rgba(255,255,255,0.94)' : text2)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 8, right: 8, top: 5, bottom: 5 })
            .backgroundColor(kind === 'user' ? 'rgba(255,255,255,0.16)' : inputBg)
            .borderRadius(8)
          }, (label: string, index: number) => index + ':' + label)
        }
        .alignItems(HorizontalAlign.Start)
      }
      if (time.length > 0) {
        Text(time)
          .fontSize(ChatMetrics.metaFont)
          .fontColor(text3)
          .padding({ top: 2 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .padding({
      top: ChatMetrics.bubblePadTop, bottom: ChatMetrics.bubblePadBottom,
      left: ChatMetrics.bubblePadLeft, right: ChatMetrics.bubblePadRight
    })
    .backgroundColor(kind === 'user' ? accent2 : inputBg)
    .linearGradient(kind === 'user'
      ? { angle: 135, colors: [[accent2, 0], [accent2, 0.7], [accent, 1]] }
      : { angle: 135, colors: [[inputBg, 0], [inputBg, 1]] })
    .borderRadius(kind === 'user'
      ? { topLeft: ChatMetrics.bubbleRadius, topRight: ChatMetrics.bubbleRadius,
        bottomLeft: ChatMetrics.bubbleRadius, bottomRight: ChatMetrics.bubbleTail }
      : ChatMetrics.bubbleRadius)
    .constraintSize({ maxWidth: kind === 'user' ? '86%' : '88%' })
  }
  .width('100%')
  .justifyContent(kind === 'user' ? FlexAlign.End : FlexAlign.Start)
}

/** 输入坞左侧的一颗动作按钮（图片 / 文件 / 提示词…）。 */
export class DockAction {
  icon: Resource = $r('app.media.ic_more');
  label: string = '';
  onTap: () => void = () => {};

  constructor(icon: Resource, label: string, onTap: () => void) {
    this.icon = icon;
    this.label = label;
    this.onTap = onTap;
  }
}

/**
 * 输入坞：圆角输入框 + 圆形发送键（和主会话工具坞同一套尺寸与观感）。
 * Bot 面板只替换发送目标与附件行为，外观与主会话一致。
 */
@Component
export struct ChatDock {
  @Prop value: string = '';
  @Prop placeholder: string = '';
  /** 发送中：按钮显示 …（仍可点，用于「连点被拦」提示）。 */
  @Prop sending: boolean = false;
  @Prop inputBg: string = '';
  @Prop fg: string = '';
  @Prop placeholderColor: string = '';
  @Prop accent: string = '#22D3EE';
  @Prop dockBorder: string = '';
  onChange: (v: string) => void = () => {};
  onSend: () => void = () => {};
  /** 左侧动作按钮；为空时只有输入框（保持旧外观）。 */
  @Prop actions: DockAction[] = [];
  @Prop chip: string = '';

  build() {
    Row({ space: this.actions.length > 0 ? 8 : 10 }) {
      ForEach(this.actions, (action: DockAction) => {
        Row() {
          Image(action.icon)
            .width(20)
            .height(20)
            .fillColor(this.fg)
        }
        .width(40)
        .height(40)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .borderRadius(20)
        .backgroundColor(this.chip.length > 0 ? this.chip : this.inputBg)
        .border({ width: 1, color: this.dockBorder })
        .onClick(() => {
          action.onTap();
        })
      }, (action: DockAction) => 'dock:' + action.label)
      // 用 TextArea 自动长高（和主会话一致）：多行输入时胶囊变大，而不是把字滚走
      TextArea({ text: this.value, placeholder: this.placeholder })
        .layoutWeight(1)
        .constraintSize({ minHeight: ChatMetrics.dockButton, maxHeight: 132 })
        .fontSize(14)
        .backgroundColor(this.inputBg)
        .fontColor(this.fg)
        .placeholderColor(this.placeholderColor)
        .borderRadius(ChatMetrics.dockRadius)
        .border({ width: 1, color: this.dockBorder })
        .padding({ left: 14, right: 14 })
        .onChange((v: string) => {
          this.onChange(v);
        })
        .onSubmit(() => {
          this.onSend();
        })
      Button({ type: ButtonType.Circle }) {
        Text(this.sending ? '…' : '↑')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.sending ? this.placeholderColor : '#04121A')
      }
      .width(ChatMetrics.dockButton)
      .height(ChatMetrics.dockButton)
      .backgroundColor(this.sending ? this.inputBg : this.accent)
      .onClick(() => {
        this.onSend();
      })
    }
    .width('100%')
  }
}

/**
 * 统一的列表/弹层按钮：图标 + 可选文字，固定 48 高、圆角 14、12 内距，支持危险态与禁用态。
 * ⋯ 弹层、空状态动作都用它，避免再出现「裸文字链」和「各有各的圆角」。
 */
@Component
export struct KitButton {
  @Prop label: string = '';
  @Prop icon: Resource = $r('app.media.ic_more');
  /** normal | danger */
  @Prop tone: string = 'normal';
  @Prop enabledState: boolean = true;
  @Prop fg: string = '';
  @Prop bg: string = '';
  @Prop stroke: string = '';
  @Prop dangerFg: string = '';
  @Prop dangerBg: string = '';
  @Prop arrow: boolean = true;
  /** 只给图标单独上色（留空则跟 fg 一致）：主 Bot 的图标要蓝、标题保持常规色。 */
  @Prop iconFg: string = '';
  onTap: () => void = () => {};

  build() {
    Row({ space: 12 }) {
      Image(this.icon)
        .width(20)
        .height(20)
        .fillColor(this.tone === 'danger' ? this.dangerFg
          : (this.iconFg.length > 0 ? this.iconFg : this.fg))
      Text(this.label)
        .fontSize(14)
        .fontColor(this.tone === 'danger' ? this.dangerFg : this.fg)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.arrow) {
        Text('›')
          .fontSize(15)
          .fontColor(this.tone === 'danger' ? this.dangerFg : this.fg)
          .opacity(0.55)
      }
    }
    .width('100%')
    .height(48)
    .padding({ left: 14, right: 14 })
    .backgroundColor(this.tone === 'danger' ? this.dangerBg : this.bg)
    .borderRadius(14)
    .border({ width: 1, color: this.stroke })
    .opacity(this.enabledState ? 1 : 0.45)
    .onClick(() => {
      if (this.enabledState) {
        this.onTap();
      }
    })
  }
}

/**
 * 统一空状态：图标 + 说明 + 可选动作。Bot 目录空、收件箱空、连接失败都用它。
 */
@Component
export struct EmptyState {
  @Prop icon: Resource = $r('app.media.ic_more');
  @Prop title: string = '';
  @Prop hint: string = '';
  @Prop actionLabel: string = '';
  @Prop fg: string = '';
  @Prop text2: string = '';
  @Prop accent: string = '';
  onAction: () => void = () => {};

  build() {
    Column({ space: 10 }) {
      Image(this.icon)
        .width(40)
        .height(40)
        .fillColor(this.text2)
        .opacity(0.55)
      if (this.title.length > 0) {
        Text(this.title)
          .fontSize(14)
          .fontColor(this.text2)
          .textAlign(TextAlign.Center)
      }
      if (this.hint.length > 0) {
        Text(this.hint)
          .fontSize(12)
          .fontColor(this.text2)
          .opacity(0.8)
          .textAlign(TextAlign.Center)
          .maxLines(3)
      }
      if (this.actionLabel.length > 0) {
        Text(this.actionLabel)
          .fontSize(13)
          .fontColor(this.accent)
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .borderRadius(14)
          .border({ width: 1, color: this.accent })
          .onClick(() => {
            this.onAction();
          })
      }
    }
    .width('100%')
    .padding({ top: 44, bottom: 28 })
    .alignItems(HorizontalAlign.Center)
  }
}
