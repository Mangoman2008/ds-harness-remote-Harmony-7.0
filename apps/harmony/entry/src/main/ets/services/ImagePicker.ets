/**
 * 从系统图片选择器取图，压到适合走远端通道的大小，再转成 prompt 里的 image part。
 *
 * 远端协议（dsh `SessionPromptRequest.content`）接受
 * `{ type: 'image', mediaType, data }`，其中 `data` 是标准 base64 的原始图片字节。
 * 手机照片动辄 4–8 MB，直接发会在 Noise 分片里拖很久，所以这里统一缩到长边 1600、
 * JPEG q80 —— 一般 200–600 KB，base64 后仍在 4 MiB 的单条上限内（协议给的分片是 48 KiB/片）。
 */

import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { cameraPicker, camera } from '@kit.CameraKit';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { logInfo, logWarn } from '../util/Log';

/** 一条待发送的图片。base64 是标准字母表（协议要求 canonical base64）。 */
export class PickedImage {
  mediaType: string = 'image/jpeg';
  base64: string = '';
  name: string = '';
  /** 预览用像素图（发送后仍可复用于本地回显）。 */
  preview: image.PixelMap | undefined = undefined;
  bytes: number = 0;
}

const MAX_EDGE: number = 1600;
const JPEG_QUALITY: number = 80;

/**
 * 打开系统图片选择器；用户取消返回空数组。
 * context 尽量传：鸿蒙新版本要求 PhotoViewPicker 带 UIAbility 上下文（安全访问图库），
 * 不带的时候在手机上 select() 会直接抛、界面看起来像「点相册没反应」。
 */
export async function pickImages(maxCount: number,
  context?: common.Context): Promise<PickedImage[]> {
  const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
  options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
  options.maxSelectNumber = maxCount > 0 ? maxCount : 1;
  // 这个 SDK 的 PhotoViewPicker 只接受无参构造（带 context 的版本在更新的 API 里才有）
  const picker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
  const result: photoAccessHelper.PhotoSelectResult = await picker.select(options);
  const uris: string[] = result.photoUris !== undefined ? result.photoUris : [];
  const out: PickedImage[] = [];
  for (const uri of uris) {
    try {
      const picked: PickedImage = await loadAndCompress(uri);
      out.push(picked);
    } catch (error) {
      logWarn('image: 读取失败');
    }
  }
  return out;
}

/** 从一段 base64 还原成待发送图片（会话里已有的图直接复用，不用再选一次）。 */
export async function pickedImageFromBase64(base64: string, dir: string): Promise<PickedImage | undefined> {
  try {
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(base64);
    const path: string = dir + '/reuse-' + Date.now() + '-' + Math.round(Math.random() * 1000) + '.img';
    const file = fs.openSync(path,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes.buffer as ArrayBuffer);
    } finally {
      fs.closeSync(file);
    }
    const picked: PickedImage = await loadAndCompress(path);
    try {
      fs.unlinkSync(path);
    } catch (error) {
      // 删不掉也无妨
    }
    return picked;
  } catch (error) {
    logWarn('reuse image failed');
    return undefined;
  }
}

/** 从沙箱文件读一张图（跨设备回传的字节先落盘，再走同一套压缩）。 */
export async function pickedImageFromFile(path: string): Promise<PickedImage> {
  return await loadAndCompress(path);
}

/**
 * 用系统相机拍一张（鸿蒙特性：走的是系统相机，2in1/无摄像头设备上由系统决定
 * 是否调用附近手机的摄像头，也就是「跨设备拍照」）。
 * 拍完存进应用沙箱（不往系统相册里塞），再走同一套压缩流程。
 * 用户取消返回 undefined。
 */
export async function captureImage(context: common.Context): Promise<PickedImage | undefined> {
  // PickerProfile 是系统侧的对象：属性在运行期是只读的，`new` 完再赋值会报
  // 「Cannot assign to read only property」，必须在字面量里一次性给出。
  const profile: cameraPicker.PickerProfile = {
    cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK,
    saveUri: context.filesDir + '/capture-' + Date.now() + '.jpg'
  };
  const result: cameraPicker.PickerResult =
    await cameraPicker.pick(context, [cameraPicker.PickerMediaType.PHOTO], profile);
  if (result.resultCode !== 0 || result.resultUri === undefined || result.resultUri.length === 0) {
    return undefined;
  }
  try {
    return await loadAndCompress(result.resultUri);
  } finally {
    try {
      fs.unlinkSync(result.resultUri);
    } catch (error) {
      // 删不掉就算了，沙箱里多一张临时图不影响使用
    }
  }
}

/** 读本地 URI → 解码 → 等比缩到 MAX_EDGE → JPEG → base64。 */
async function loadAndCompress(uri: string): Promise<PickedImage> {
  const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
  let buffer: ArrayBuffer;
  try {
    const stat = fs.statSync(file.fd);
    const bytes = new Uint8Array(stat.size);
    fs.readSync(file.fd, bytes.buffer);
    buffer = bytes.buffer as ArrayBuffer;
  } finally {
    fs.closeSync(file);
  }
  const source: image.ImageSource = image.createImageSource(buffer);
  const info: image.ImageInfo = await source.getImageInfo();
  const width: number = info.size.width;
  const height: number = info.size.height;
  const longest: number = Math.max(width, height);
  const scale: number = longest > MAX_EDGE ? MAX_EDGE / longest : 1;
  const decodeOptions: image.DecodingOptions = {
    editable: false,
    desiredSize: {
      width: Math.max(1, Math.round(width * scale)),
      height: Math.max(1, Math.round(height * scale))
    }
  };
  const pixel: image.PixelMap = await source.createPixelMap(decodeOptions);
  const packer: image.ImagePacker = image.createImagePacker();
  const packOptions: image.PackingOption = { format: 'image/jpeg', quality: JPEG_QUALITY };
  const encoded: ArrayBuffer = await packer.packing(pixel, packOptions);
  const data: Uint8Array = new Uint8Array(encoded);
  const base64: string = new util.Base64Helper().encodeToStringSync(data);
  const picked: PickedImage = new PickedImage();
  picked.mediaType = 'image/jpeg';
  picked.base64 = base64;
  picked.preview = pixel;
  picked.bytes = data.byteLength;
  picked.name = lastNameOf(uri);
  logInfo('image: ' + width + 'x' + height + ' -> ' + Math.round(width * scale) + 'x'
    + Math.round(height * scale) + ' ' + Math.round(data.byteLength / 1024) + 'KB');
  return picked;
}


/** 把一个现成的 PixelMap 压成 PickedImage（相册选择与剪贴板粘贴共用）。 */
export async function compressPixelMap(pixel: image.PixelMap): Promise<PickedImage> {
  const info: image.ImageInfo = await pixel.getImageInfo();
  const width: number = info.size.width;
  const height: number = info.size.height;
  const longest: number = Math.max(width, height);
  const scale: number = longest > MAX_EDGE ? MAX_EDGE / longest : 1;
  // PixelMap.scale 是原地缩放、返回 void
  if (scale < 1) {
    await pixel.scale(Math.max(1, Math.round(width * scale)) / width,
      Math.max(1, Math.round(height * scale)) / height);
  }
  const scaled: image.PixelMap = pixel;
  const packer: image.ImagePacker = image.createImagePacker();
  const packOptions: image.PackingOption = { format: 'image/jpeg', quality: JPEG_QUALITY };
  const encoded: ArrayBuffer = await packer.packing(scaled, packOptions);
  const data: Uint8Array = new Uint8Array(encoded);
  const picked: PickedImage = new PickedImage();
  picked.mediaType = 'image/jpeg';
  picked.base64 = new util.Base64Helper().encodeToStringSync(data);
  picked.preview = scaled;
  picked.bytes = data.byteLength;
  picked.name = 'pasted.jpg';
  return picked;
}

function lastNameOf(uri: string): string {
  const cut: number = uri.lastIndexOf('/');
  const name: string = cut >= 0 ? uri.substring(cut + 1) : uri;
  return name.length > 0 ? name : 'image.jpg';
}

/** 未压缩的原图直接按 MIME 判断，给以后「原图发送」留口子。 */
export function mediaTypeOf(name: string): string {
  const lower: string = name.toLowerCase();
  if (lower.endsWith('.png')) {
    return 'image/png';
  }
  if (lower.endsWith('.webp')) {
    return 'image/webp';
  }
  if (lower.endsWith('.gif')) {
    return 'image/gif';
  }
  return 'image/jpeg';
}
