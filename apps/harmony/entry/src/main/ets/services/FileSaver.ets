/**
 * 把主机文件字节保存到本机（系统文件保存面板，由用户选位置）。
 *
 * 用在文件卡片的「下载」：读回的是主机原文件的字节，不经过文本/图片解码，
 * 二进制（hap/apk/zip/Office…）也能原样落盘。
 */
import { picker } from '@kit.CoreFileKit';
import { fileIo } from '@kit.CoreFileKit';

/**
 * 打开系统保存面板并写入字节。返回保存后的 URI；用户取消返回空串。
 * 文件名由调用方给（带扩展名），面板里用户还能改位置/名字。
 */
export async function saveBufferToDocument(name: string, bytes: ArrayBuffer): Promise<string> {
  const safeName: string = name.length > 0 ? name : 'download.bin';
  const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  options.newFileNames = [safeName];
  const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
  const uris: string[] = await documentPicker.save(options);
  if (uris === undefined || uris.length === 0 || uris[0].length === 0) {
    return '';
  }
  const uri: string = uris[0];
  const file = fileIo.openSync(uri, fileIo.OpenMode.READ_WRITE);
  try {
    fileIo.writeSync(file.fd, bytes);
  } finally {
    fileIo.closeSync(file);
  }
  return uri;
}
