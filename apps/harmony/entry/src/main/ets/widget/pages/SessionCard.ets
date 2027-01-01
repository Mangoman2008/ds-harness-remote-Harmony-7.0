/**
 * 服务卡片界面：最近会话名 + 待确认 / 生成中 / 连接状态。
 * 数据通过 formBindingData 注入 LocalStorage，用 @LocalStorageProp 读取。
 *
 * 小尺寸（2×2）下第一版文字被挤出右边界，这里收紧字号/间距并把「刷新/新建」并到状态行；
 * 整张卡片可点（根 Column），带自己 onClick 的入口用 card-* id 标记，根点击会跳过它们。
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

  private statusText(): string {
    if (this.pending > 0) {
      return '待确认 ' + this.pending;
    }
    return this.generating > 0 ? '生成中' : '空闲';
  }

  private statusAction(): string {
    return this.pending > 0 ? 'pending' : 'open';
  }

  build() {
    Column({ space: 4 }) {
      Row({ space: 4 }) {
        Text('DSH 远程')
          .id('card-open')
          .fontSize(11)
          .fontWeight(FontWeight.Bold)
          .fontColor('#22D3EE')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .onClick(() => {
            this.openCard('open');
          })
        Text(this.connected > 0 ? '在线' : '离线')
          .fontSize(10)
          .fontColor(this.connected > 0 ? '#34D399' : '#94A3B8')
      }
      .width('100%')
      Text(this.title)
        .id('card-open')
        .fontSize(12)
        .fontColor('#F2F4FA')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .onClick(() => {
          this.openCard('open');
        })
      Row({ space: 4 }) {
        Text(this.statusText())
          .id('card-status')
          .fontSize(10)
          .fontColor(this.pending > 0 ? '#F5B93F' : (this.generating > 0 ? '#22D3EE' : '#94A3B8'))
          .maxLines(1)
          .layoutWeight(1)
          .onClick(() => {
            this.openCard(this.statusAction());
          })
        Text('刷新')
          .id('card-refresh')
          .fontSize(10)
          .fontColor('#7DD3FC')
          .padding({ left: 4, right: 4, top: 2, bottom: 2 })
          .onClick(() => {
            this.refreshCard();
          })
        Text('新建')
          .id('card-new')
          .fontSize(10)
          .fontColor('#22D3EE')
          .padding({ left: 4, right: 4, top: 2, bottom: 2 })
          .backgroundColor('rgba(34,211,238,0.12)')
          .borderRadius(6)
          .onClick(() => {
            this.openCard('new');
          })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(10)
    .backgroundColor('#0B1220')
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
    .onClick((event: ClickEvent) => {
      // 整张卡片可点：打开主程序。带自己 onClick 的功能入口已用 card-* id 标记，这里跳过，
      // 避免和它们抢动作（有的 ArkUI 版本 onClick 会冒泡到父组件）。
      const id: string = event.target.id !== undefined ? event.target.id : '';
      if (id === 'card-refresh' || id === 'card-new' || id === 'card-pending'
        || id === 'card-open' || id === 'card-status') {
        return;
      }
      this.openCard('open');
    })
  }
}
