/**
 * 把主机文件字节保存到本机 Downloads。
 *
 * 用 `DocumentPickerMode.DOWNLOAD`（系统「下载」模式）：不弹文件管理选位置，直接落进
 * 系统下载目录（我的手机 / Download / <包名> 下）。
 * 注意 DOWNLOAD 模式 `save()` 返回的是**目录 URI**（不是文件），要自己拼文件名再创建；
 * DEFAULT 模式才返回已创建好的文件 URI。
 * 系统不支持下载模式时退回默认保存面板（由用户选位置）。
 */
import { picker, fileIo, fileUri } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { logWarn } from '../util/Log';
import { LinkLog } from './LinkLog';

/**
 * 保存字节。返回保存位置（文件路径或 URI）；用户取消返回空串。
 * 文件名由调用方给（带扩展名）。
 */
export async function saveBufferToDocument(name: string, bytes: ArrayBuffer,
  context?: common.UIAbilityContext): Promise<string> {
  const safeName: string = name.length > 0 ? name : 'download.bin';
  // 1) 优先系统「下载」模式：直接落到系统下载目录，不弹选择界面
  try {
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
    const documentPicker: picker.DocumentViewPicker = context !== undefined
      ? new picker.DocumentViewPicker(context) : new picker.DocumentViewPicker();
    const uris: string[] = await documentPicker.save(options);
    LinkLog.write('download', 'DOWNLOAD save ok uris=' + (uris !== undefined ? JSON.stringify(uris) : 'undefined'));
    if (uris === undefined || uris.length === 0 || uris[0].length === 0) {
      // 用户取消：别再弹一次默认面板
      return '';
    }
    {
      const dir: string = uris[0].endsWith('/') ? uris[0] : uris[0] + '/';
      let target: string = dir + safeName;
      try {
        target = new fileUri.FileUri(dir + encodeURIComponent(safeName)).path;
      } catch (error) {
        // URI 解析失败就按原样拼（多数文件名没有空格/特殊字符）
      }
      LinkLog.write('download', 'target=' + target);
      const file = fileIo.openSync(target,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        writeAllSync(file.fd, bytes, target);
      } finally {
        fileIo.closeSync(file);
      }
      return target;
    }
  } catch (error) {
    LinkLog.write('download', 'DOWNLOAD mode failed: ' + (error instanceof Error ? error.message : String(error))
      + ' code=' + (error as Record<string, Object>)['code']);
    logWarn('download-mode save failed, fallback to picker');
  }
  // 2) 退回默认保存面板：用户自己选位置
  const options2: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  options2.newFileNames = [safeName];
  const picker2: picker.DocumentViewPicker = context !== undefined
    ? new picker.DocumentViewPicker(context) : new picker.DocumentViewPicker();
  const uris2: string[] = await picker2.save(options2);
  if (uris2 === undefined || uris2.length === 0 || uris2[0].length === 0) {
    return '';
  }
  const uri: string = uris2[0];
  const file = fileIo.openSync(uri, fileIo.OpenMode.READ_WRITE);
  try {
    writeAllSync(file.fd, bytes, uri);
  } finally {
    fileIo.closeSync(file);
  }
  return uri;
}

/** writeSync 可能只写一部分（大文件/被中断）：循环写到全量，写不进去就抛错，别静默截断。 */
function writeAllSync(fd: number, bytes: ArrayBuffer, target: string): void {
  const total: number = bytes.byteLength;
  let done: number = 0;
  while (done < total) {
    const chunk: ArrayBuffer = bytes.slice(done);
    const written: number = fileIo.writeSync(fd, chunk);
    if (written <= 0) {
      throw new Error('写入 ' + target + ' 失败：只写了 ' + done + ' / ' + total + ' 字节');
    }
    done += written;
  }
  LinkLog.write('download', 'saved ' + done + ' / ' + total + ' bytes -> ' + target);
}
