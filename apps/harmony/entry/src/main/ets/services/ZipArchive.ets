import { util } from '@kit.ArkTS';

/**
 * 只读的 ZIP 目录解析：不解压，只按中央目录列出条目。
 *
 * 为什么自己解：鸿蒙侧没有现成的 zip 条目读取 API，而我们只需要「文件名 + 大小 + 是否加密」，
 * 中央目录（EOCD → 0x02014b50 条目）就够，不用碰 deflate 数据，也不会因为压缩方法不认识而失败。
 */

export class ZipEntry {
  name: string = '';
  isDirectory: boolean = false;
  /** 解压后大小（字节）。 */
  size: number = 0;
  /** 压缩后大小（字节）。 */
  packedSize: number = 0;
  /** general purpose bit 0：条目级加密。 */
  encrypted: boolean = false;
}

export class ZipListing {
  entries: ZipEntry[] = [];
  /** 中央目录读到了（哪怕条目为 0）。 */
  ok: boolean = false;
  /** 整包加密：拿不到中央目录。 */
  encrypted: boolean = false;
  error: string = '';
}

/** 小端读 16 位。 */
function u16(bytes: Uint8Array, at: number): number {
  return bytes[at] | (bytes[at + 1] << 8);
}

/** 小端读 32 位（用乘法避免 << 24 变负）。 */
function u32(bytes: Uint8Array, at: number): number {
  return (bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16)) + bytes[at + 3] * 0x1000000;
}

/** 按 UTF-8 解文件名；非 UTF-8 标记的包多半是 CP437，这里按 UTF-8 宽松解，坏字节替换掉。 */
function nameOf(bytes: Uint8Array, at: number, length: number): string {
  const slice: Uint8Array = bytes.slice(at, at + length);
  try {
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(slice);
  } catch (error) {
    let out: string = '';
    for (let i = 0; i < slice.length; i++) {
      out += String.fromCharCode(slice[i] < 0x80 ? slice[i] : 0x3f);
    }
    return out;
  }
}

/**
 * 解析 ZIP 中央目录。
 * 找不到 EOCD 时：如果能扫到 0x02014b50 但 EOCD 被加密/损坏，按「已加密」报，
 * 让界面显示「只能看大小」而不是弹一个异常。
 */
export function listZip(bytes: Uint8Array): ZipListing {
  const listing: ZipListing = new ZipListing();
  const total: number = bytes.length;
  if (total < 22) {
    listing.error = '文件太小，不像一个 ZIP';
    return listing;
  }
  // EOCD 在文件末尾，后面最多跟 65535 字节注释
  const scanFrom: number = Math.max(0, total - 22 - 65535);
  let eocd: number = -1;
  for (let i = total - 22; i >= scanFrom; i--) {
    if (bytes[i] === 0x50 && bytes[i + 1] === 0x4b && bytes[i + 2] === 0x05 && bytes[i + 3] === 0x06) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) {
    // 没有 EOCD：整包加密或不是 ZIP
    listing.encrypted = true;
    listing.error = '找不到中央目录';
    return listing;
  }
  const count: number = u16(bytes, eocd + 10);
  const cdOffset: number = u32(bytes, eocd + 16);
  if (cdOffset <= 0 || cdOffset >= total) {
    listing.error = '中央目录偏移不合法';
    return listing;
  }
  let cursor: number = cdOffset;
  for (let index = 0; index < count; index++) {
    if (cursor + 46 > total) {
      break;
    }
    if (!(bytes[cursor] === 0x50 && bytes[cursor + 1] === 0x4b
      && bytes[cursor + 2] === 0x01 && bytes[cursor + 3] === 0x02)) {
      break;
    }
    const flags: number = u16(bytes, cursor + 8);
    const packed: number = u32(bytes, cursor + 20);
    const size: number = u32(bytes, cursor + 24);
    const nameLength: number = u16(bytes, cursor + 28);
    const extraLength: number = u16(bytes, cursor + 30);
    const commentLength: number = u16(bytes, cursor + 32);
    const entry: ZipEntry = new ZipEntry();
    entry.name = nameOf(bytes, cursor + 46, nameLength);
    entry.isDirectory = entry.name.endsWith('/');
    entry.size = size;
    entry.packedSize = packed;
    entry.encrypted = (flags & 0x1) !== 0;
    if (entry.name.length > 0) {
      listing.entries.push(entry);
    }
    cursor += 46 + nameLength + extraLength + commentLength;
  }
  listing.ok = listing.entries.length > 0;
  if (!listing.ok) {
    listing.error = '中央目录里没有可读条目';
  }
  return listing;
}

/** 人类可读的大小。 */
export function zipSizeText(bytes: number): string {
  if (bytes < 1024) {
    return bytes + ' B';
  }
  if (bytes < 1024 * 1024) {
    return (Math.round(bytes / 102.4) / 10) + ' KB';
  }
  return (Math.round(bytes / 104857.6) / 10) + ' MB';
}
