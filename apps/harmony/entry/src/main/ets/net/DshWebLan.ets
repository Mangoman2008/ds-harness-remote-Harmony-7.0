import { asRecord } from '../protocol/Types';
import { DshWebGrant, isDshWebLanSessionId, parseDshWebLanGrant } from './DshWebGrant';
import { RemoteClientCore } from './RemoteClientCore';

/**
 * 从主机要一份「局域网直连 DSH Web」的临时授权。
 *
 * 为什么不在客户端自己拼地址：主机的 Web 只监听它自己的某个网卡端口，
 * 端口是随机的，还要带一次性的 browserGrant，只有 Host 知道。
 * 走 `dsh.web.lan.direct.open` 拿现成的，用完 `close` 释放会话。
 */
export class DshWebLan {
  private readonly core: RemoteClientCore;
  private readonly isLan: () => boolean;
  private sessionId: string = '';

  constructor(core: RemoteClientCore, isLan: () => boolean) {
    this.core = core;
    this.isLan = isLan;
  }

  async open(): Promise<DshWebGrant> {
    if (!this.isLan()) {
      throw new Error('LAN unavailable');
    }
    const value: Record<string, Object> | undefined =
      asRecord(await this.core.rpc('dsh.web.lan.direct.open', {}, 15000));
    const id: Object | undefined = value !== undefined ? value['sessionId'] : undefined;
    if (value === undefined || typeof id !== 'string' || !isDshWebLanSessionId(id as string)) {
      throw new Error('INVALID_DSH_WEB_LAN_GRANT');
    }
    this.sessionId = id as string;
    try {
      if (!this.isLan()) {
        throw new Error('LAN unavailable');
      }
      return parseDshWebLanGrant(value, Date.now());
    } catch (error) {
      await this.close();
      throw new Error('INVALID_DSH_WEB_LAN_GRANT');
    }
  }

  async close(): Promise<void> {
    const id: string = this.sessionId;
    this.sessionId = '';
    if (id.length > 0) {
      const args: Record<string, Object> = { 'sessionId': id };
      await this.core.rpc('dsh.web.lan.direct.close', args, 4000).catch(() => undefined);
    }
  }
}
