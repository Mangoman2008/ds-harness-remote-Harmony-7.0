import { randomId, utf8Encode, utf8Decode } from '../crypto/Bytes';
import { ParsedFrame, parseFrame } from './Types';

export const PROTOCOL_VERSION: number = 1;
export const MAX_CONTROL_FRAME_BYTES: number = 64 * 1024;
export const MAX_RELAY_FRAME_BYTES: number = 1024 * 1024;
export const SECURE_FRAGMENT_CHUNK_BYTES: number = 48 * 1024;
export const MAX_SECURE_MESSAGE_BYTES: number = 4 * 1024 * 1024;
export const HARNESS_API_TRANSFER_CHUNK_BYTES: number = 512 * 1024;
/** 16 MiB secure message negotiation (remote.secure.16m.v1 + remote.secure.negotiate). */
export const NEGOTIATED_SECURE_MESSAGE_BYTES: number = 16 * 1024 * 1024;
export const LARGE_SECURE_MESSAGES_CAPABILITY: string = 'remote.secure.16m.v1';
/** Workspace original-file download over the chunked stream (upstream 0.7.0). */
export const WORKSPACE_DOWNLOAD_CAPABILITY: string = 'workspace.download.binary.v1';
export const WORKSPACE_DOWNLOAD_CHUNK_1M_CAPABILITY: string = 'workspace.download.chunk.1m.v1';
export const WORKSPACE_DOWNLOAD_CHUNK_2M_CAPABILITY: string = 'workspace.download.chunk.2m.v1';
export const WORKSPACE_DOWNLOAD_CHUNK_4M_CAPABILITY: string = 'workspace.download.chunk.4m.v1';
export const WORKSPACE_DOWNLOAD_WINDOW_CAPABILITY: string = 'workspace.download.window.4.v1';
export const WORKSPACE_DOWNLOAD_CHUNK_1M_BYTES: number = 1024 * 1024;
export const WORKSPACE_DOWNLOAD_CHUNK_2M_BYTES: number = 2 * 1024 * 1024;
export const WORKSPACE_DOWNLOAD_CHUNK_4M_BYTES: number = 4 * 1024 * 1024;
export const WORKSPACE_DOWNLOAD_WINDOW: number = 4;
export const HELLO_TIMEOUT_MS: number = 5000;
export const DEFAULT_HEARTBEAT_INTERVAL_MS: number = 25000;
export const HEARTBEAT_DISCONNECT_MS: number = 75000;
export const RPC_TIMEOUT_MS: number = 30000;

export function createNoisePrologue(connectionId: string, hostDeviceId: string, clientDeviceId: string): Uint8Array {
  return utf8Encode(`DSH-REMOTE\0v=1\0connection=${connectionId}\0host=${hostDeviceId}\0client=${clientDeviceId}`);
}

export function buildControlFrameJson(type: string, payload: Record<string, Object>): string {
  const frame: Record<string, Object> = {
    'v': PROTOCOL_VERSION,
    'id': randomId(),
    'type': type,
    'timestamp': Date.now(),
    'payload': payload
  };
  return JSON.stringify(frame);
}

export function buildRelayDataFrameJson(type: string, payload: Record<string, Object>): string {
  const frame: Record<string, Object> = {
    'v': PROTOCOL_VERSION,
    'id': randomId(),
    'type': type,
    'timestamp': Date.now(),
    'payload': payload
  };
  return JSON.stringify(frame);
}

export function encodeRemoteMessage(type: string, payload: Record<string, Object>, id: string): Uint8Array {
  const frame: Record<string, Object> = {
    'v': PROTOCOL_VERSION,
    'id': id,
    'type': type,
    'timestamp': Date.now(),
    'payload': payload
  };
  return utf8Encode(JSON.stringify(frame));
}

export function buildRpcRequestMessage(method: string, params: Record<string, Object>, id: string): Uint8Array {
  const payload: Record<string, Object> = {
    'method': method,
    'params': params
  };
  return encodeRemoteMessage('rpc.request', payload, id);
}

const BINARY_CHUNK_MAGIC: number[] = [0x44, 0x53, 0x48, 0x52, 0x44, 0x01, 0x00, 0x00];

function isBinaryWorkspaceChunk(data: Uint8Array): boolean {
  if (data.byteLength < 12) {
    return false;
  }
  for (let i = 0; i < 8; i++) {
    if (data[i] !== BINARY_CHUNK_MAGIC[i]) {
      return false;
    }
  }
  return true;
}

/**
 * 二进制响应（docs/protocol.md「二进制响应编码」）：8 字节魔数 + 4 字节大端 JSON 头长度 +
 * UTF-8 JSON 头（去掉 result.data 的普通 rpc.response）+ 原始字节。头里没有 data，
 * 原始字节直接补回 result.data（Uint8Array）。
 */
function decodeBinaryWorkspaceChunk(data: Uint8Array): ParsedFrame {
  const view: DataView = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const headerBytes: number = view.getUint32(8);
  const chunkStart: number = 12 + headerBytes;
  if (headerBytes < 1 || headerBytes > 4096 || chunkStart >= data.byteLength) {
    throw new Error('Invalid binary workspace chunk bounds');
  }
  const frame: ParsedFrame = parseFrame(utf8Decode(data.subarray(12, chunkStart)));
  const resultRaw: Object | undefined = frame.payload['result'];
  if (resultRaw !== undefined && typeof resultRaw === 'object' && resultRaw !== null) {
    const result: Record<string, Object> = resultRaw as Record<string, Object>;
    result['data'] = data.subarray(chunkStart);
  }
  return frame;
}

export function decodeRemoteMessage(data: Uint8Array): ParsedFrame {
  if (isBinaryWorkspaceChunk(data)) {
    return decodeBinaryWorkspaceChunk(data);
  }
  return parseFrame(utf8Decode(data));
}
