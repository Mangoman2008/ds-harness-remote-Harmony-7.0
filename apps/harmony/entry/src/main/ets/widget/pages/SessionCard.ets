/**
 * 服务卡片界面：最近会话名 + 待确认 / 生成中 / 连接状态。
 * 数据通过 formBindingData 注入 LocalStorage，用 @LocalStorageProp 读取。
 */
let storage: LocalStorage = new LocalStorage();

@Entry(storage)
@Component
struct SessionCard {
  @LocalStorageProp('title') title: string = 'DSH 远程';
  @LocalStorageProp('pending') pending: number = 0;
  @LocalStorageProp('generating') generating: number = 0;
  @LocalStorageProp('connected') connected: number = 0;

  build() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text('DSH 远程')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor('#22D3EE')
        Blank()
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
      Row({ space: 10 }) {
        Text(this.pending > 0 ? '待确认 ' + this.pending : '无待确认')
          .fontSize(12)
          .fontColor(this.pending > 0 ? '#F5B93F' : '#94A3B8')
        Text(this.generating > 0 ? '生成中' : '空闲')
          .fontSize(12)
          .fontColor(this.generating > 0 ? '#22D3EE' : '#94A3B8')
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
