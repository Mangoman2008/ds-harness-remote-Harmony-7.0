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
  fg: string, inputBg: string, text2: string, text3: string) {
  Row() {
    Column({ space: 6 }) {
      if (text.length > 0) {
        Text(text)
          .fontSize(ChatMetrics.bubbleFont)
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
    .backgroundColor(kind === 'user' ? '#3D5CF6' : inputBg)
    .linearGradient(kind === 'user'
      ? { angle: 135, colors: [['#3D5CF6', 0], ['#2E7CF0', 0.6], ['#22D3EE', 1]] }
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

  build() {
    Row({ space: 10 }) {
      TextInput({ text: this.value, placeholder: this.placeholder })
        .layoutWeight(1)
        .height(ChatMetrics.dockButton)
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
