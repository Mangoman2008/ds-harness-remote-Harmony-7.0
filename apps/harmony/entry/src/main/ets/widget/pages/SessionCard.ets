/**
 * 服务卡片界面：最近会话名 + 待确认 / 生成中 / 连接状态。
 * 数据通过 formBindingData 注入 LocalStorage，用 @LocalStorageProp 读取。
 *
 * 交互（postCardAction）：
 * - 点标题/状态：打开 App 并回到对应会话（有待确认就先去待确认那条）
 * - 「新建」：打开 App 的选工作区弹层
 * - 「刷新」：给卡片扩展发 message，立刻重读摘要（不用等 30 分钟定时）
 */
let storage: LocalStorage = new LocalStorage();

@Entry(storage)
@Component
struct SessionCard {
  @LocalStorageProp('title') title: string = 'DSH 远程';
  @LocalStorageProp('pending') pending: number = 0;
  @LocalStorageProp('generating') generating: number = 0;
  @LocalStorageProp('connected') connected: number = 0;
  @LocalStorageProp('sessionId') sessionId: string = '';
  @LocalStorageProp('pendingSession') pendingSession: string = '';

  private openCard(action: string): void {
    const params: Record<string, Object> = {};
    if (action === 'new') {
      params['dshShortcut'] = 'new';
    } else if (action === 'pending' && this.pendingSession.length > 0) {
      params['sessionId'] = this.pendingSession;
    } else if (this.sessionId.length > 0) {
      params['sessionId'] = this.sessionId;
    }
    postCardAction(this, {
      action: 'router',
      abilityName: 'EntryAbility',
      params: params
    });
  }

  private refreshCard(): void {
    postCardAction(this, {
      action: 'message',
      params: { 'dshAction': 'refresh' }
    });
  }

  build() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text('DSH 远程')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor('#22D3EE')
          .padding({ left: 4, right: 4, top: 2, bottom: 2 })
          .onClick(() => {
            this.openCard('open');
          })
        Blank()
        Text('刷新')
          .fontSize(11)
          .fontColor('#7DD3FC')
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .onClick(() => {
            this.refreshCard();
          })
        Text(this.connected > 0 ? '已连接' : '未连接')
          .fontSize(11)
          .fontColor(this.connected > 0 ? '#34D399' : '#94A3B8')
      }
      .width('100%')
      Text(this.title)
        .fontSize(15)
        .fontColor('#F2F4FA')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .onClick(() => {
          this.openCard('open');
        })
      Row({ space: 10 }) {
        Text(this.pending > 0 ? '待确认 ' + this.pending : '无待确认')
          .fontSize(12)
          .fontColor(this.pending > 0 ? '#F5B93F' : '#94A3B8')
          .onClick(() => {
            this.openCard('pending');
          })
        Text(this.generating > 0 ? '生成中' : '空闲')
          .fontSize(12)
          .fontColor(this.generating > 0 ? '#22D3EE' : '#94A3B8')
          .onClick(() => {
            this.openCard('open');
          })
        Blank()
        Text('新建')
          .fontSize(12)
          .fontColor('#22D3EE')
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .backgroundColor('rgba(34,211,238,0.12)')
          .borderRadius(8)
          .onClick(() => {
            this.openCard('new');
          })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .backgroundColor('#0B1220')
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
  }
}
