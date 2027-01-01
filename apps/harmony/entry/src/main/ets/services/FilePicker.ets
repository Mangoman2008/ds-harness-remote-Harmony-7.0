/**
 * 从系统文件选择器取任意文件，读成 base64 交给 `fileUploads/upload`。
 *
 * 远端协议只接受「先上传拿到 receiptId，再在 prompt 里放 `{type:'file', receiptId}`」，
 * 所以这里不做压缩、不改内容：字节原样送上去，主机负责暂存与会话内引用。
 * 单条消息上限 4 MiB（Noise 分片 48 KiB/片），base64 会膨胀约 1/3，
 * 因此原始文件控制在 2.6 MB 以内，超了直接挡下来并说明原因。
 */

import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { logWarn } from '../util/Log';

/** 一条待发送的文件。base64 是标准字母表（协议要求 canonical base64）。 */
export class PickedFile {
  name: string = '';
  base64: string = '';
  bytes: number = 0;
}

/**
 * 原始字节上限：2.6 MB（2,600,000 字节）。
 * 远端单条消息上限 4 MiB（Noise 分片 48 KiB/片），base64 膨胀 4/3：
 * 2,600,000 → base64 约 3.47 MB，离 4 MiB 还有约 20% 余量。
 * 主机 stage-file 本身允许 16MB，是通道限制先卡住。
 * 注意：这个值**没有真机实测过边界**（3.0MB 实测也还没做），先取保守值；
 * 真要调高，先用 ~2.85MB 的文件真发一次再改，并且界面文案是从这个常量现算的，不用手改。
 */
export const MAX_FILE_BYTES: number = 2600000;

/** 跳过原因：超过客户端单文件上限。 */
export const SKIP_TOO_LARGE: string = 'tooLarge';
/** 跳过原因：读不出来（权限/损坏/空文件）。 */
export const SKIP_UNREADABLE: string = 'unreadable';

/** 被跳过的一个文件（超限/读不出来），带原因和实际大小，调用方据此给用户一个准话。 */
export class SkippedFile {
  name: string = '';
  bytes: number = 0;
  /** SKIP_TOO_LARGE / SKIP_UNREADABLE */
  reason: string = '';
}

/** 一次选择的结果：真正取到的文件 + 被跳过的文件。 */
export class FilePickOutcome {
  files: PickedFile[] = [];
  skipped: SkippedFile[] = [];
}

/** 打开系统文件选择器；用户取消返回空结果。超限/读不出来的文件记在 skipped 里。 */
export async function pickFiles(maxCount: number): Promise<FilePickOutcome> {
  const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
  options.maxSelectNumber = maxCount > 0 ? maxCount : 1;
  options.fileSuffixFilters = [];
  const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
  const uris: string[] = await documentPicker.select(options);
  const outcome: FilePickOutcome = new FilePickOutcome();
  for (const uri of uris) {
    const result: PickReadResult = readPickedFile(uri);
    if (result.picked !== undefined) {
      outcome.files.push(result.picked);
      continue;
    }
    // 没拿到就一定要记下来：原因和实际大小都在 PickReadResult 里（不再为了取大小二次 open）
    const skipped: SkippedFile = new SkippedFile();
    skipped.name = result.name;
    skipped.bytes = result.bytes;
    skipped.reason = result.reason.length > 0 ? result.reason : SKIP_UNREADABLE;
    outcome.skipped.push(skipped);
  }
  return outcome;
}

/**
 * 从外部给的 URI（系统分享 / 拖拽的临时授权 URI）读一条文件进待发送区；
 * 超限/读不到返回 undefined（同 picker 的跳过规则）。
 */
export function pickedFileFromUri(uri: string): PickedFile | undefined {
  const result: PickReadResult = readPickedFile(uri);
  return result.picked;
}

/** `readPickedFile` 的结果：要么拿到文件，要么是带原因和大小、可以直接拿来提示用户的 skip。 */
class PickReadResult {
  picked: PickedFile | undefined = undefined;
  name: string = '';
  bytes: number = 0;
  reason: string = '';
}

/** 按 URI 读字节并转 base64；超限或读不到都会带上原因返回（调用方负责提示）。 */
function readPickedFile(uri: string): PickReadResult {
  const out: PickReadResult = new PickReadResult();
  out.name = displayName(uri);
  let file: fs.File | undefined = undefined;
  try {
    file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    const stat: fs.Stat = fs.statSync(file.fd);
    out.bytes = stat.size;
    if (stat.size > MAX_FILE_BYTES) {
      out.reason = SKIP_TOO_LARGE;
      logWarn('file picker: 文件过大，已跳过');
      return out;
    }
    const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
    const read: number = fs.readSync(file.fd, buffer);
    if (read <= 0) {
      out.reason = SKIP_UNREADABLE;
      return out;
    }
    const bytes: Uint8Array = new Uint8Array(buffer, 0, read);
    const helper: util.Base64Helper = new util.Base64Helper();
    const picked: PickedFile = new PickedFile();
    picked.name = out.name;
    picked.bytes = read;
    picked.base64 = helper.encodeToStringSync(bytes);
    out.picked = picked;
    out.bytes = read;
    return out;
  } catch (error) {
    out.reason = SKIP_UNREADABLE;
    logWarn('file picker: 读取失败');
    return out;
  } finally {
    if (file !== undefined) {
      try {
        fs.closeSync(file);
      } catch (error) {
        // 关不上就算了，不要因为清理失败打断发送
      }
    }
  }
}

/** URI 最后一段当显示名，去掉 query。 */
function displayName(uri: string): string {
  const plain: string = uri.split('?')[0];
  const parts: string[] = plain.split('/');
  const last: string = parts.length > 0 ? parts[parts.length - 1] : '';
  return last.length > 0 ? decodeURIComponent(last) : 'file';
}

/**
 * 把一段字节存到用户选的位置（下载/保存用）。
 * 走系统「保存」选择器，不申请额外存储权限；返回保存后的 URI（取消返回空串）。
 */
export async function saveBytesToUserPick(bytes: Uint8Array, fileName: string): Promise<string> {
  const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  options.newFileNames = [fileName];
  const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
  const uris: string[] = await documentPicker.save(options);
  if (uris.length === 0) {
    return '';
  }
  const file: fs.File = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, bytes.buffer as ArrayBuffer);
  } finally {
    fs.closeSync(file);
  }
  return uris[0];
}
