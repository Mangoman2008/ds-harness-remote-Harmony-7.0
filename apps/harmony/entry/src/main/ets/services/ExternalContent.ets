/**
 * 外部内容解析：系统「分享到 DSH Remote」和窗口拖拽（UDMF）共用。
 *
 * - 文本：接进输入框（当普通消息发，不自动发）
 * - 图片：压成待发送图片（同相册/相机路径）
 * - 其他文件：按文件选择器同一规则读进待发送区（≤ 2.6 MB）
 *
 * 分享内容里的 URI 是临时授权，尽快读成 base64 放进内存（后续走既有上传流程）。
 */
import { unifiedDataChannel } from '@kit.ArkData';
import { systemShare } from '@kit.ShareKit';
import { ExternalInput } from './AppRuntime';
import { PickedImage, pickedImageFromFile } from './ImagePicker';
import { PickedFile, pickedFileFromUri } from './FilePicker';
import { logWarn } from '../util/Log';

async function addUri(input: ExternalInput, uri: string, imageHint: boolean): Promise<void> {
  if (imageHint) {
    try {
      const picked: PickedImage = await pickedImageFromFile(uri);
      input.images.push(picked);
      return;
    } catch (error) {
      // 不是能解码的图就按普通文件试试
      logWarn('external image decode failed');
    }
  }
  const file: PickedFile | undefined = pickedFileFromUri(uri);
  if (file !== undefined) {
    input.files.push(file);
  }
}

/** 解析拖拽给的 UDMF 数据。 */
export async function inputFromUnifiedData(data: unifiedDataChannel.UnifiedData | undefined): Promise<ExternalInput> {
  const input: ExternalInput = new ExternalInput();
  if (data === undefined) {
    return input;
  }
  let records: unifiedDataChannel.UnifiedRecord[] = [];
  try {
    records = data.getRecords();
  } catch (error) {
    return input;
  }
  if (records === undefined || records.length === 0) {
    return input;
  }
  for (const record of records) {
    if (record instanceof unifiedDataChannel.PlainText) {
      const text: string = (record as unifiedDataChannel.PlainText).textContent;
      if (text.length > 0) {
        input.text = input.text.length > 0 ? input.text + '\n' + text : text;
      }
      continue;
    }
    if (record instanceof unifiedDataChannel.File) {
      const uri: string = (record as unifiedDataChannel.File).uri;
      if (uri.length === 0) {
        continue;
      }
      const type: string = record.getType();
      const imageHint: boolean = record instanceof unifiedDataChannel.Image || type.indexOf('image') >= 0;
      await addUri(input, uri, imageHint);
    }
  }
  return input;
}

/** 解析系统分享（Share Kit）给的数据。 */
export async function inputFromSharedData(data: systemShare.SharedData | undefined): Promise<ExternalInput> {
  const input: ExternalInput = new ExternalInput();
  if (data === undefined) {
    return input;
  }
  let records: systemShare.SharedRecord[] = [];
  try {
    records = data.getRecords();
  } catch (error) {
    return input;
  }
  if (records === undefined || records.length === 0) {
    return input;
  }
  for (const record of records) {
    const uri: string = record.uri !== undefined ? record.uri : '';
    if (uri.length > 0) {
      const type: string = record.utd !== undefined ? record.utd : '';
      await addUri(input, uri, type.indexOf('image') >= 0);
      continue;
    }
    const content: string = record.content !== undefined ? record.content : '';
    if (content.length > 0) {
      input.text = input.text.length > 0 ? input.text + '\n' + content : content;
    }
  }
  return input;
}
