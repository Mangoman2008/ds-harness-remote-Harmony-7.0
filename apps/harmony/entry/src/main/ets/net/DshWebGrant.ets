import { url } from '@kit.ArkTS';
import { asRecord } from '../protocol/Types';

/**
 * DSH Web 的局域网直连授权（主机下发）。
 *
 * 主机在 `dsh.web.lan.direct.open` 里给我们三样东西：
 *   url          形如 http://192.168.x.x:8xxx/ 的局域网地址
 *   browserGrant 43 位 base64url token，POST 到 /__remote/session 换 cookie
 *   expiresAt    过期时间（毫秒）
 * 客户端只做严格校验，不做任何猜测：形状不对就当作拿不到授权，退回手动地址。
 */
const CLOCK_SKEW_MS: number = 60000;

export class DshWebGrant {
  readonly webUrl: string;
  readonly origin: string;
  readonly browserGrant: string;

  constructor(webUrl: string, origin: string, browserGrant: string) {
    this.webUrl = webUrl;
    this.origin = origin;
    this.browserGrant = browserGrant;
  }
}

/** 局域网会话 id 只接受 UUID 形状（含两个保留值）。 */
export function isDshWebLanSessionId(value: string): boolean {
  return /^(?:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)$/i
    .test(value);
}

/**
 * 解析 `dsh.web.lan.direct.open` 的返回。
 * 只接受 http://<内网 IPv4>:<非 80 端口>/ 这一种形状，其它一律拒绝。
 */
export function parseDshWebLanGrant(value: Object, now: number): DshWebGrant {
  const record: Record<string, Object> | undefined = asRecord(value);
  const raw: Object | undefined = record !== undefined ? record['url'] : undefined;
  const token: Object | undefined = record !== undefined ? record['browserGrant'] : undefined;
  const expiry: Object | undefined = record !== undefined ? record['expiresAt'] : undefined;
  const id: Object | undefined = record !== undefined ? record['sessionId'] : undefined;
  if (record === undefined || Object.keys(record).length !== 4 || typeof raw !== 'string'
    || typeof id !== 'string' || !isDshWebLanSessionId(id)
    || typeof token !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(token)
    || typeof expiry !== 'number' || !Number.isInteger(expiry) || expiry <= now) {
    throw new Error('INVALID_DSH_WEB_LAN_GRANT');
  }
  const text: string = raw as string;
  const match: RegExpExecArray | null =
    /^http:\/\/((?:127\.0\.0\.1|(?:10\.|192\.168\.|172\.(?:1[6-9]|2[0-9]|3[01])\.)[0-9.]+)):([1-9][0-9]{0,4})\/$/
      .exec(text);
  if (match === null || Number(match[2]) === 80 || Number(match[2]) > 65535) {
    throw new Error('INVALID_DSH_WEB_LAN_GRANT');
  }
  const parts: string[] = match[1].split('.');
  const wellFormed: boolean = parts.length === 4 && parts.every((part: string) =>
    /^[0-9]{1,3}$/.test(part) && Number(part) <= 255 && String(Number(part)) === part);
  if (!wellFormed) {
    throw new Error('INVALID_DSH_WEB_LAN_GRANT');
  }
  return new DshWebGrant(text, text.slice(0, -1), token as string);
}

/** 目标地址是否仍在这个授权的 origin 内（防止被跳去钓鱼站点）。 */
export function isDshWebOrigin(target: string, origin: string): boolean {
  try {
    return url.URL.parseURL(target).origin === origin;
  } catch (error) {
    return false;
  }
}
