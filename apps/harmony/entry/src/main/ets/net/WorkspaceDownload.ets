/**
 * 工作区原文件分块下载（对齐上游 0.7.0 `workspace.download.binary.v1`）。
 *
 * 流程：`workspace.download.open` → `workspace.download.chunk` × N → `workspace.download.close`。
 * - 直连（LAN/P2P）在 Host 声明 2m/4m 块能力时可要 2/4 MiB 块（4 MiB 还需本连接
 *   已协商 `remote.secure.16m.v1`）；协商 `workspace.download.window.4.v1` 后可同时预取 4 块。
 * - 每个 chunk 是二进制响应（前缀魔法 + JSON 头 + 原始字节），由 Protocol.decodeRemoteMessage 还原。
 * - Host 每块都会复核路径/文件版本/范围与当前传输额度；失败不重开下载（调用方决定后续）。
 */
import {
  HARNESS_API_TRANSFER_CHUNK_BYTES, WORKSPACE_DOWNLOAD_WINDOW, WORKSPACE_DOWNLOAD_WINDOW_CAPABILITY,
  WORKSPACE_DOWNLOAD_CHUNK_1M_CAPABILITY, WORKSPACE_DOWNLOAD_CHUNK_1M_BYTES,
  WORKSPACE_DOWNLOAD_CHUNK_2M_CAPABILITY, WORKSPACE_DOWNLOAD_CHUNK_2M_BYTES,
  WORKSPACE_DOWNLOAD_CHUNK_4M_CAPABILITY, WORKSPACE_DOWNLOAD_CHUNK_4M_BYTES
} from '../protocol/Protocol';
import { asRecord, jsonNum, jsonStr } from '../protocol/Types';
import { RemoteClientCore } from './RemoteClientCore';

class ChunkFetch {
  value: Object | undefined = undefined;
  error: Error | undefined = undefined;
}

/** 选本次 open 要请求的块大小（0 = 不传，走 Host 默认 512 KiB）。 */
export function chooseDownloadChunkBytes(capabilities: string[], direct: boolean,
  largeMessagesNegotiated: boolean): number {
  let requested: number = 0;
  if (capabilities.indexOf(WORKSPACE_DOWNLOAD_CHUNK_1M_CAPABILITY) >= 0) {
    requested = WORKSPACE_DOWNLOAD_CHUNK_1M_BYTES;
  }
  if (direct && capabilities.indexOf(WORKSPACE_DOWNLOAD_CHUNK_2M_CAPABILITY) >= 0) {
    requested = WORKSPACE_DOWNLOAD_CHUNK_2M_BYTES;
  }
  if (direct && capabilities.indexOf(WORKSPACE_DOWNLOAD_CHUNK_4M_CAPABILITY) >= 0 && largeMessagesNegotiated) {
    requested = WORKSPACE_DOWNLOAD_CHUNK_4M_BYTES;
  }
  return requested;
}

/**
 * 值不值得走 workspace.download 流式路径。
 * 只有当 Host 能给出比我们 readBytes（2 MiB 串行块）更好的条件时才用：
 * 直连 + 2m 块 / 4m 块（已协商 16m）/ window 4 预取之一。老 Host（0.6.x，只有 1m 块）
 * 与中继/TURN 都继续走 readBytes（可断点续传、块也更大）。
 */
export function streamDownloadSupported(capabilities: string[], direct: boolean,
  largeMessagesNegotiated: boolean): boolean {
  if (!direct) {
    return false;
  }
  if (capabilities.indexOf(WORKSPACE_DOWNLOAD_CHUNK_2M_CAPABILITY) >= 0) {
    return true;
  }
  if (capabilities.indexOf(WORKSPACE_DOWNLOAD_CHUNK_4M_CAPABILITY) >= 0 && largeMessagesNegotiated) {
    return true;
  }
  return capabilities.indexOf(WORKSPACE_DOWNLOAD_WINDOW_CAPABILITY) >= 0;
}

function fail(detail: string): Error {
  return new Error(detail);
}

/**
 * 下载整份文件到内存。direct 传「开始时是不是 LAN/P2P」。
 * 返回的每一步大小由 Host 描述符确认；桌面/移动端一样的校验顺序。
 */
export async function fetchWorkspaceFile(rpc: RemoteClientCore, sessionId: string, path: string,
  capabilities: string[], largeMessagesNegotiated: boolean, direct: boolean, maxBytes: number,
  onProgress?: (done: number, total: number) => void): Promise<Uint8Array> {
  const requestedBytes: number = chooseDownloadChunkBytes(capabilities, direct, largeMessagesNegotiated);
  const windowed: boolean = direct && capabilities.indexOf(WORKSPACE_DOWNLOAD_WINDOW_CAPABILITY) >= 0;
  const openParams: Record<string, Object> = {
    'sessionId': sessionId,
    'path': path
  };
  if (windowed) {
    openParams['window'] = WORKSPACE_DOWNLOAD_WINDOW;
  }
  if (requestedBytes > 0) {
    openParams['chunkBytes'] = requestedBytes;
  }
  const opened: Record<string, Object> | undefined =
    asRecord(await rpc.rpc('workspace.download.open', openParams, 30000));
  if (opened === undefined) {
    throw fail('Invalid workspace download response.');
  }
  const transferId: string = jsonStr(opened, 'transferId', '');
  if (transferId.length === 0) {
    throw fail('Invalid workspace download response.');
  }
  try {
    const totalBytes: number = jsonNum(opened, 'totalBytes', -1);
    const declaredChunk: number = jsonNum(opened, 'chunkBytes', 0);
    const declaredWindow: number = jsonNum(opened, 'window', 0);
    // Host 可回它自己的默认块（我们没请求 chunkBytes 时 = 512 KiB），也可能把我们请求的块调到自己的上限；
    // 只要是一个合理正块就按它来，别因为「不等于请求值」把整次下载判死。
    const chunkOk: boolean = declaredChunk > 0 && declaredChunk <= WORKSPACE_DOWNLOAD_CHUNK_4M_BYTES;
    const windowOk: boolean = !windowed || declaredWindow === WORKSPACE_DOWNLOAD_WINDOW || declaredWindow === 0;
    if (totalBytes < 0 || !chunkOk || !windowOk) {
      throw fail('Invalid workspace download response.');
    }
    if (totalBytes > maxBytes) {
      throw fail('文件 ' + Math.round(totalBytes / 1024 / 1024) + ' MB，超过本机下载上限 '
        + Math.round(maxBytes / 1024 / 1024) + ' MB');
    }
    const step: number = declaredChunk > 0 ? declaredChunk : HARNESS_API_TRANSFER_CHUNK_BYTES;
    const out: Uint8Array = new Uint8Array(totalBytes);
    if (totalBytes === 0) {
      return out;
    }
    const fetchChunk = (index: number): Promise<ChunkFetch> => {
      return rpc.rpc('workspace.download.chunk', { 'transferId': transferId, 'index': index }, 120000)
        .then((value: Object): ChunkFetch => {
          const result: ChunkFetch = new ChunkFetch();
          result.value = value;
          return result;
        }, (error: Error): ChunkFetch => {
          const result: ChunkFetch = new ChunkFetch();
          result.error = error;
          return result;
        });
    };
    const pending: Promise<ChunkFetch>[] = [];
    let next: number = 0;
    let offset: number = 0;
    let index: number = 0;
    while (offset < totalBytes) {
      // 预取只对直连生效；非直连保持单块串行（上游同语义）。
      const capacity: number = windowed ? WORKSPACE_DOWNLOAD_WINDOW : 1;
      while (pending.length < capacity && next * step < totalBytes) {
        pending.push(fetchChunk(next));
        next += 1;
      }
      const head: Promise<ChunkFetch> | undefined = pending.shift();
      if (head === undefined) {
        throw fail('Invalid workspace download chunk.');
      }
      const result: ChunkFetch = await head;
      if (result.error !== undefined) {
        throw result.error;
      }
      const value: Record<string, Object> | undefined =
        result.value !== undefined ? asRecord(result.value) : undefined;
      if (value === undefined) {
        throw fail('Invalid workspace download chunk.');
      }
      const kind: string = jsonStr(value, 'kind', '');
      const chunkTransfer: string = jsonStr(value, 'transferId', '');
      const chunkIndex: number = jsonNum(value, 'index', -1);
      const dataRaw: Object | undefined = value['data'];
      const data: Uint8Array | undefined = dataRaw instanceof Uint8Array ? dataRaw : undefined;
      const expected: number = Math.min(step, totalBytes - offset);
      if (kind !== 'workspace.binary.chunk' || chunkTransfer !== transferId || chunkIndex !== index
        || data === undefined || data.byteLength !== expected) {
        throw fail('Invalid workspace download chunk.');
      }
      out.set(data, offset);
      offset += data.byteLength;
      index += 1;
      if (onProgress !== undefined) {
        onProgress(offset, totalBytes);
      }
    }
    return out;
  } finally {
    // 完成/失败都要释放句柄；关闭失败不影响已拿到的字节。
    rpc.rpc('workspace.download.close', { 'transferId': transferId }, 5000).then(() => {
      return;
    }, () => {
      return;
    });
  }
}
