import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { DeviceIdentity, TokenPair } from '../model/Types';
import { randomBytes, uuidV7, randomId, toBase64Url, bytesToHex } from '../crypto/Bytes';
import { sha256 } from '../crypto/Sha256';
import { x25519Public } from '../crypto/X25519';
import { jsonStr, jsonNum, asArray, asRecord } from '../protocol/Types';
import { logWarn, logError } from '../util/Log';

const KEY_CONFIG = 'dshremote.server.v1';
const KEY_IDENTITY = 'dshremote.identity.v1';
const KEY_CREDENTIALS = 'dshremote.credentials.v1';
const KEY_DEVICE_ALIASES = 'dshremote.deviceAliases.v1';
const KEY_THEME_MODE = 'dshremote.themeMode.v1';
const KEY_LANGUAGE_MODE = 'dshremote.languageMode.v1';
const KEY_TEXT_SCALE = 'dshremote.textScale.v1';
const KEY_HOST_PINS = 'dshremote.hostPins.v1';
/** 会话输入草稿：{ sessionId: 文本 }，切会话/重开 App 都能接着写。 */
const KEY_DRAFTS = 'dshremote.drafts.v1';
/** 本地提示词库（纯本地，不上报任何东西）。 */
const KEY_PROMPTS = 'dshremote.prompts.v1';
/** 会话收藏与最近访问：{ favorites: string[], recents: string[] }。 */
const KEY_SESSION_META = 'dshremote.sessionMeta.v1';
/** 上次连着的主机：下次启动自动连它（聊天客户端该有的行为）。 */
const KEY_LAST_HOST = 'dshremote.lastHost.v1';
/** 上次成功拉到的主机信息（deviceId/公钥/版本），重连时省掉一次设备查询往返。 */
const KEY_HOST_INFO = 'dshremote.hostInfo.v1';
/** 上次成功拉到的会话列表（只存侧栏要用的字段），启动/重连时先把列表画出来。 */
const KEY_SESSION_SNAPSHOT = 'dshremote.sessionSnapshot.v1';
/** 上次成功拉到的工作区列表（只存侧栏分组要用的字段），启动/重连时先把分组画对。 */
const KEY_WORKSPACE_SNAPSHOT = 'dshremote.workspaceSnapshot.v1';
/** 精简历史：主机把历史里的工具参数/输出转摘要，省流量。 */
const KEY_COMPACT_HISTORY = 'dshremote.compactHistory.v1';
/** 主题着色（0 默认/1 深海/2 森林/3 暖沙/4 玫紫/5 靛蓝/6 石墨/7 青瓷/8 琥珀/9 樱粉）。 */
const KEY_THEME_TINT = 'dshremote.themeTint.v1';
/** 设备列表「隐藏离线」开关（对齐上游 0.6.9）。 */
const KEY_HIDE_OFFLINE = 'dshremote.hideOffline.v1';
/** 思考时的字符雨动效（关掉就显示静态思考文本）。 */
const KEY_THINK_ANIM = 'dshremote.thinkAnim.v1';
/** 聊天排版：字号档位 0 小 / 1 标准 / 2 大。 */
const KEY_CHAT_FONT = 'dshremote.chatFont.v1';
/** 聊天排版：行距档位 0 紧凑 / 1 标准 / 2 宽松。 */
const KEY_CHAT_LEADING = 'dshremote.chatLeading.v1';
/** 桌宠（鲸娘）：干活/等你确认/完成 四态小挂件。 */
const KEY_PET = 'dshremote.pet.v1';
const KEY_HOME_MASCOT: string = 'ui.homeMascot';
const KEY_HOME_MASCOT_IMG: string = 'ui.homeMascotImg.v1';
/** 已发送文本里的 Key/Token 默认打码。 */
const KEY_SECRET_MASK = 'dshremote.secretMask.v1';
/** 连接方式：0 自动 / 1 TURN 优先 / 2 仅服务器中继（与 Android 三档一致）。 */
const KEY_TRANSPORT_PREFERENCE = 'dshremote.transportPreference.v1';
/** 会话壁纸（压缩后的 JPEG base64；不是秘密，只存本地）。 */
const KEY_WALLPAPER = 'dshremote.wallpaper.v1';
const KEY_WALLPAPER_DIM = 'dshremote.wallpaperDim.v1';
/** 应用内 Web 控制台地址（宿主机 dsh web 的局域网地址）。 */
const KEY_WEB_CONSOLE = 'dshremote.webConsole.v1';
/** 上次成功连接时的组合指纹（客户端+Host+开关），排查「昨天还好」用。 */
const KEY_LAST_COMBO = 'dshremote.lastCombo.v1';
/** 多服务器/多账号：一份「已登录过的服务器」快照列表（含 token），存在 asset store 里。 */
const ASSET_ALIAS_PROFILES = 'dshremote.profiles';

// Secrets never live in the plaintext KV. They go to the system Asset Store, which is
// guarded by the device lock credential and (with SyncType.NEVER) never leaves this device.
const ASSET_ALIAS_CREDENTIALS = 'dshremote.credentials.v1';
const ASSET_ALIAS_HOST_PINS = 'dshremote.hostPins.v1';

/** Per-identity alias: the private key is bound to one device identity. */
function identitySecretAlias(deviceId: string): string {
  return 'dshremote.identity.' + deviceId;
}

function encodeUtf8(text: string): Uint8Array {
  const encoder: util.TextEncoder = new util.TextEncoder();
  return encoder.encodeInto(text);
}

function decodeUtf8(bytes: Uint8Array): string {
  const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  return decoder.decodeToString(bytes);
}

/**
 * 网关缓存的 preferences 键。
 *
 * scope 里带着服务器地址、账号和服务端 deviceId，不适合直接当键（键会原样落盘），
 * 所以只留 SHA-256 摘要。摘要截到 128 位：preferences 的键有 80 字节上限
 * （`dshremote.hostGateway.v1.` 25 字节 + 32 个十六进制字符 = 57 字节，留足余量），
 * 而缓存条目只有「用户自己的主机」这个量级，128 位撞不上。
 */
function hostGatewayKey(scope: string): string {
  return 'dshremote.hostGateway.v1.' + bytesToHex(sha256(encodeUtf8(scope))).substring(0, 32);
}

/** Persisted server + account config. */
/** UUIDv7 or ULID, the only shapes the Server accepts for a device id. */
function isCanonicalDeviceId(value: string): boolean {
  if (value.length === 36) {
    for (let i = 0; i < value.length; i++) {
      const c = value.charCodeAt(i);
      const dash = i === 8 || i === 13 || i === 18 || i === 23;
      if (dash) {
        if (c !== 45) { return false; }
        continue;
      }
      const isHex = (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70);
      if (!isHex) { return false; }
    }
    return true;
  }
  if (value.length === 26) {
    for (let i = 0; i < value.length; i++) {
      const c = value.charCodeAt(i);
      const ok = (c >= 48 && c <= 57) || (c >= 65 && c <= 90);
      if (!ok) { return false; }
    }
    return true;  // ULID (uppercase Crockford alphabet is a superset check here)
  }
  return false;
}

export class StoredServerConfig {
  baseUrl: string = '';
  email: string = '';
}

/**
 * 系统安全存储（Asset Store）写不进去时抛这个：调用方必须显式提示并保留可恢复状态。
 * 绝不能悄悄把私钥 / token 降级成明文写进 preferences —— 那等于把密钥留在应用沙箱里。
 */
export class SecureStorageUnavailableError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'SecureStorageUnavailableError';
  }
}

/** Preferences-backed persistent storage for config, identity and tokens. */
export class SecureStore {
  private prefs: preferences.Preferences | undefined = undefined;
  /**
   * 大块本地素材（壁纸、首页立绘）走沙箱文件，不进 Preferences：
   * Preferences 的 string 值上限只有 8 KB，压过的 JPEG base64 一定超，
   * 而且是「同步写不抛、flush 才失败」——以前壁纸/立绘重启就没了就是这个原因。
   */
  private mediaDir: string = '';
  /** In-memory mirror of the pinned Host keys, so callers keep a synchronous read. */
  private hostPins: Record<string, string> = {};
  /** False once the system asset store refused a write; surfaced in diagnostics only. */
  private assetOk: boolean = true;

  async init(context: common.Context): Promise<void> {
    if (this.prefs === undefined) {
      const options: preferences.Options = { name: 'dshremote.store' };
      this.prefs = await preferences.getPreferences(context, options);
    }
    if (this.mediaDir.length === 0) {
      try {
        this.mediaDir = context.filesDir + '/media';
        if (!fileIo.accessSync(this.mediaDir)) {
          fileIo.mkdirSync(this.mediaDir);
        }
      } catch (error) {
        this.mediaDir = '';
        logWarn('media dir init failed');
      }
    }
    await this.migratePlaintextSecrets();
    await this.reloadHostPins();
  }

  /** Asset store reachable? Used by the settings screen to warn about a degraded device. */
  isSecretStorageHealthy(): boolean {
    return this.assetOk;
  }

  async loadConfig(): Promise<StoredServerConfig | undefined> {
    const text: string = this.getSync(KEY_CONFIG, '');
    if (text.length === 0) {
      return undefined;
    }
    try {
      const root: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      const config: StoredServerConfig = new StoredServerConfig();
      config.baseUrl = jsonStr(root, 'baseUrl', '');
      config.email = jsonStr(root, 'email', '');
      if (config.baseUrl.length === 0) {
        return undefined;
      }
      return config;
    } catch (e) {
      return undefined;
    }
  }

  async saveConfig(config: StoredServerConfig): Promise<void> {
    const body: Record<string, Object> = {
      'baseUrl': config.baseUrl,
      'email': config.email
    };
    this.putSync(KEY_CONFIG, JSON.stringify(body));
  }

  async loadIdentity(): Promise<DeviceIdentity | undefined> {
    const text: string = this.getSync(KEY_IDENTITY, '');
    if (text.length === 0) {
      return undefined;
    }
    let root: Record<string, Object>;
    try {
      root = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      return undefined;
    }
    const identity: DeviceIdentity = new DeviceIdentity();
    identity.deviceId = jsonStr(root, 'deviceId', '');
    identity.name = jsonStr(root, 'name', '');
    identity.platform = jsonStr(root, 'platform', '');
    identity.publicKey = jsonStr(root, 'publicKey', '');
    if (identity.deviceId.length === 0 || identity.publicKey.length === 0) {
      return undefined;
    }
    let privateKey: string | undefined = await this.readSecret(identitySecretAlias(identity.deviceId));
    if (privateKey === undefined || privateKey.length === 0) {
      // Legacy build stored the key inline; migrate it on the spot.
      privateKey = jsonStr(root, 'privateKey', '');
      if (privateKey.length > 0) {
        // 迁移顺序不能反：先确认安全存储里能读回同一份私钥，才允许把带明文的旧记录
        // 改写成「只有公钥」。写失败就原样保留旧记录 —— 它可能是最后一份私钥。
        if (await this.writeSecretVerified(identitySecretAlias(identity.deviceId), privateKey)) {
          this.putPublicIdentity(identity);
        } else {
          logWarn('identity migration kept legacy record: secure storage write failed');
        }
      }
    }
    if (privateKey === undefined || privateKey.length === 0) {
      return undefined;
    }
    identity.privateKey = privateKey;
    return identity;
  }

  async saveIdentity(identity: DeviceIdentity): Promise<void> {
    const stored: boolean = await this.writeSecretVerified(identitySecretAlias(identity.deviceId),
      identity.privateKey);
    if (!stored) {
      // 不再提供「明文兜底」：私钥落进 preferences 等于绕开系统安全存储。
      // 明确报错并保持旧记录不动，让调用方提示用户（通常是设备锁着）。
      throw new SecureStorageUnavailableError(
        '设备私钥无法写入系统安全存储，已中止保存（未写入明文）。请解锁设备后重试。');
    }
    this.putPublicIdentity(identity);
  }

  /** Public half of the identity: identifiers and the X25519 public key are not secrets. */
  private putPublicIdentity(identity: DeviceIdentity): void {
    const body: Record<string, Object> = {
      'deviceId': identity.deviceId,
      'name': identity.name,
      'platform': identity.platform,
      'publicKey': identity.publicKey
    };
    this.putSync(KEY_IDENTITY, JSON.stringify(body));
  }

  async loadCredentials(): Promise<TokenPair | undefined> {
    let text: string | undefined = await this.readSecret(ASSET_ALIAS_CREDENTIALS);
    if (text === undefined || text.length === 0) {
      // Legacy plaintext value (or asset store unavailable): read and migrate.
      const legacy: string = this.getSync(KEY_CREDENTIALS, '');
      if (legacy.length === 0) {
        return undefined;
      }
      if (await this.writeSecret(ASSET_ALIAS_CREDENTIALS, legacy)) {
        this.deleteSyncKey(KEY_CREDENTIALS);
      }
      text = legacy;
    }
    try {
      const root: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      const pair: TokenPair = new TokenPair();
      pair.accessToken = jsonStr(root, 'accessToken', '');
      pair.accessTokenExpiresAt = jsonNum(root, 'accessTokenExpiresAt', 0);
      pair.refreshToken = jsonStr(root, 'refreshToken', '');
      pair.refreshTokenExpiresAt = jsonNum(root, 'refreshTokenExpiresAt', 0);
      if (pair.accessToken.length === 0 || pair.refreshToken.length === 0) {
        return undefined;
      }
      return pair;
    } catch (e) {
      return undefined;
    }
  }

  async saveCredentials(pair: TokenPair): Promise<void> {
    const body: Record<string, Object> = {
      'accessToken': pair.accessToken,
      'accessTokenExpiresAt': pair.accessTokenExpiresAt,
      'refreshToken': pair.refreshToken,
      'refreshTokenExpiresAt': pair.refreshTokenExpiresAt
    };
    // Await the flush: a rotated refresh token must reach disk before we continue, or a
    // crash right after the Server spent the old one would strand this device offline.
    const json: string = JSON.stringify(body);
    if (!await this.writeSecretVerified(ASSET_ALIAS_CREDENTIALS, json)) {
      // 同上：token 也不许落明文。旧凭据留在原处，调用方可重试。
      throw new SecureStorageUnavailableError(
        '登录凭据无法写入系统安全存储，已中止保存（未写入明文）。请解锁设备后重试。');
    }
    this.deleteSyncKey(KEY_CREDENTIALS);
  }

  async clearCredentials(): Promise<void> {
    await this.deleteSecret(ASSET_ALIAS_CREDENTIALS);
    this.deleteSyncKey(KEY_CREDENTIALS);
  }

  /** Load the persisted device identity or create + persist a fresh one. */
  async loadOrCreateIdentity(): Promise<DeviceIdentity> {
    const stored: DeviceIdentity | undefined = await this.loadIdentity();
    if (stored !== undefined && isCanonicalDeviceId(stored.deviceId)) {
      return stored;
    }
    // 安全存储读不出来 ≠ 没有身份。若本地仍留有身份记录却拿不到私钥，
    // 直接生成新身份会把设备变成「新设备」：服务器侧凭据、Host 固定记录全部失效。
    // 这种情况宁可报错让用户重试，也不静默轮换身份。
    if (stored === undefined && this.getSync(KEY_IDENTITY, '').length > 0) {
      const code: number = this.assetErrorCode();
      // 24000002/24000001 = 安全存储里确实没有这条记录（例如换签名证书后系统不再允许
      // 旧条目、或数据被系统清理）；24000003 = 设备未解锁，属于可重试
      const lost: boolean = code === 24000002 || code === 24000001;
      const reason: string = code === 24000003
        ? '（错误码 24000003：设备未解锁）'
        : (code === 0 ? '' : '（错误码 ' + code + (lost ? '：安全存储条目已丢失' : '') + '）');
      const tail: string = lost
        ? '。私钥已不在安全存储里，无法恢复原身份；如需继续使用，请点「重置设备身份」后重新登录。'
        : '。为避免设备身份被轮换，已中止；请解锁设备后重试。';
      throw new Error('设备身份读取失败（系统安全存储不可用）' + reason + tail);
    }
    if (stored !== undefined) {
      // Older builds generated 32 raw hex characters, which the Server rejects: a device id
      // must be a UUIDv7 or a ULID. Such an identity can never register, so start clean.
      await this.clearCredentials();
    }
    const identity: DeviceIdentity = new DeviceIdentity();
    const privateKeyBytes: Uint8Array = randomBytes(32);
    const publicKeyBytes: Uint8Array = x25519Public(privateKeyBytes);
    identity.deviceId = uuidV7();
    identity.name = 'HarmonyOS · DSH Remote';
    identity.platform = 'harmonyos';
    identity.privateKey = toBase64Url(privateKeyBytes);
    identity.publicKey = toBase64Url(publicKeyBytes);
    await this.saveIdentity(identity);
    return identity;
  }

  /**
   * 彻底重置设备身份：私钥已从安全存储丢失时的唯一出路。
   * 清掉 KV 里的身份/凭据/主机固定，下次 loadOrCreateIdentity 会生成全新身份。
   */
  async resetIdentity(): Promise<void> {
    try {
      const raw: string = this.getSync(KEY_IDENTITY, '');
      if (raw.length > 0) {
        const root: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        const deviceId: string = jsonStr(root, 'deviceId', '');
        if (deviceId.length > 0) {
          await this.deleteSecret(identitySecretAlias(deviceId));
        }
      }
    } catch (error) {
      logWarn('resetIdentity: 旧 asset 清理失败，继续');
    }
    await this.deleteSecret(ASSET_ALIAS_CREDENTIALS);
    await this.deleteSecret(ASSET_ALIAS_HOST_PINS);
    this.deleteSyncKey(KEY_IDENTITY);
    this.deleteSyncKey(KEY_CREDENTIALS);
    this.deleteSyncKey(KEY_HOST_PINS);
    this.hostPins = {};
    logWarn('device identity reset by user');
  }

  /** User-defined display names for host devices, keyed by deviceId. */
  loadDeviceAliases(): Record<string, string> {
    const result: Record<string, string> = {};
    const raw: string = this.getSync(KEY_DEVICE_ALIASES, '{}');
    if (raw.length === 0) {
      return result;
    }
    try {
      const parsed: Object = JSON.parse(raw);
      if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
        const rec: Record<string, Object> = parsed as Record<string, Object>;
        for (const key of Object.keys(rec)) {
          const value: Object | undefined = rec[key];
          if (typeof value === 'string' && value.length > 0) {
            result[key] = value;
          }
        }
      }
    } catch (error) {
      // Malformed store: start from an empty alias map.
    }
    return result;
  }

  async saveDeviceAliases(aliases: Record<string, string>): Promise<void> {
    await this.putSync(KEY_DEVICE_ALIASES, JSON.stringify(aliases));
  }

  /** 已保存的一套「服务器 + 账号 + 凭据」，用于一键切换而不必重新登录。 */
  loadProfiles(): SavedProfile[] {
    const text: string = this.getSync(KEY_HOST_PINS + '.profiles', '');
    if (text.length === 0) {
      return [];
    }
    try {
      const root: Object = JSON.parse(text) as Object;
      const list: Object[] | undefined = asArray(root);
      const out: SavedProfile[] = [];
      if (list !== undefined) {
        for (const item of list) {
          const record: Record<string, Object> | undefined = asRecord(item);
          if (record === undefined) {
            continue;
          }
          const profile: SavedProfile = new SavedProfile();
          profile.baseUrl = jsonStr(record, 'baseUrl', '');
          profile.email = jsonStr(record, 'email', '');
          profile.accessToken = jsonStr(record, 'accessToken', '');
          profile.accessTokenExpiresAt = jsonNum(record, 'accessTokenExpiresAt', 0);
          profile.refreshToken = jsonStr(record, 'refreshToken', '');
          profile.refreshTokenExpiresAt = jsonNum(record, 'refreshTokenExpiresAt', 0);
          profile.deviceId = jsonStr(record, 'deviceId', '');
          if (profile.baseUrl.length > 0 && profile.email.length > 0) {
            out.push(profile);
          }
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  async saveProfiles(profiles: SavedProfile[]): Promise<void> {
    const list: Object[] = [];
    for (const profile of profiles) {
      const body: Record<string, Object> = {
        'baseUrl': profile.baseUrl,
        'email': profile.email,
        'accessToken': profile.accessToken,
        'accessTokenExpiresAt': profile.accessTokenExpiresAt,
        'refreshToken': profile.refreshToken,
        'refreshTokenExpiresAt': profile.refreshTokenExpiresAt,
        'deviceId': profile.deviceId
      };
      list.push(body);
    }
    await this.putSync(KEY_HOST_PINS + '.profiles', JSON.stringify(list));
  }

  /** Theme preference: 0 = follow system, 1 = light, 2 = dark. */
  loadThemeMode(): number {
    const raw: string = this.getSync(KEY_THEME_MODE, '0');
    const parsed: number = Number.parseInt(raw);
    if (parsed === 1 || parsed === 2) {
      return parsed;
    }
    return 0;
  }

  async saveThemeMode(mode: number): Promise<void> {
    await this.putSync(KEY_THEME_MODE, `${mode}`);
  }

  /** Language preference: 0 = follow system, 1 = Chinese, 2 = English. */
  loadLanguageMode(): number {
    const raw: string = this.getSync(KEY_LANGUAGE_MODE, '0');
    const parsed: number = Number.parseInt(raw);
    if (parsed === 1 || parsed === 2) {
      return parsed;
    }
    return 0;
  }

  async saveLanguageMode(mode: number): Promise<void> {
    await this.putSync(KEY_LANGUAGE_MODE, `${mode}`);
  }

  /** 文字大小档位：0 小(0.9) / 1 标准(1.0) / 2 大(1.15) / 3 特大(1.3)。 */
  loadTextScale(): number {
    const raw: string = this.getSync(KEY_TEXT_SCALE, '1');
    const parsed: number = Number.parseInt(raw);
    if (parsed >= 0 && parsed <= 3) {
      return parsed;
    }
    return 1;
  }

  async saveTextScale(mode: number): Promise<void> {
    await this.putSync(KEY_TEXT_SCALE, `${mode}`);
  }

  /** 会话列表密度：0 自动（分栏才紧凑）/ 1 紧凑 / 2 超紧凑。 */
  loadLayoutDensity(): number {
    const raw: string = this.getSync('layoutDensity', '0');
    const parsed: number = Number.parseInt(raw);
    if (parsed >= 0 && parsed <= 2) {
      return parsed;
    }
    return 0;
  }

  async saveLayoutDensity(value: number): Promise<void> {
    await this.putSync('layoutDensity', `${value}`);
  }

  /** 超宽窗口是否显示右侧「会话详情」栏。 */
  loadShowInspector(): boolean {
    return this.getSync('showInspector', '1') !== '0';
  }

  async saveShowInspector(value: boolean): Promise<void> {
    await this.putSync('showInspector', value ? '1' : '0');
  }

  /** 分栏布局里会话栏的宽度（vp）；0 表示用默认比例。 */
  loadSplitWidth(): number {
    const raw: string = this.getSync('splitWidth', '0');
    const parsed: number = Number.parseInt(raw);
    if (parsed >= 200 && parsed <= 520) {
      return parsed;
    }
    return 0;
  }

  async saveSplitWidth(width: number): Promise<void> {
    await this.putSync('splitWidth', `${Math.round(width)}`);
  }

  /** Locally pinned Host identity keys (protocol §2 / §12.1), keyed by Host deviceId.
   *  A Host whose key no longer matches its pin must never be connected silently. */
  loadHostPins(): Record<string, string> {
    return this.hostPins;
  }

  async saveHostPins(pins: Record<string, string>): Promise<void> {
    this.hostPins = pins;
    const json: string = JSON.stringify(pins);
    if (await this.writeSecret(ASSET_ALIAS_HOST_PINS, json)) {
      this.deleteSyncKey(KEY_HOST_PINS);
      return;
    }
    logWarn('host pins stored in sandbox KV (asset store unavailable)');
    await this.putSync(KEY_HOST_PINS, json);
  }

  /** Forget one pinned Host key: the next connection re-runs trust-on-first-use. */
  async forgetHostPin(hostDeviceId: string): Promise<void> {
    const next: Record<string, string> = {};
    for (const key of Object.keys(this.hostPins)) {
      if (key !== hostDeviceId) {
        next[key] = this.hostPins[key];
      }
    }
    await this.saveHostPins(next);
  }

  private async reloadHostPins(): Promise<void> {
    let raw: string | undefined = await this.readSecret(ASSET_ALIAS_HOST_PINS);
    if (raw === undefined || raw.length === 0) {
      raw = this.getSync(KEY_HOST_PINS, '{}');
      if (raw.length > 2 && await this.writeSecret(ASSET_ALIAS_HOST_PINS, raw)) {
        this.deleteSyncKey(KEY_HOST_PINS);
      }
    }
    const result: Record<string, string> = {};
    try {
      const parsed: Object = JSON.parse(raw);
      if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
        const rec: Record<string, Object> = parsed as Record<string, Object>;
        for (const key of Object.keys(rec)) {
          const value: Object | undefined = rec[key];
          if (typeof value === 'string' && value.length > 0) {
            result[key] = value;
          }
        }
      }
    } catch (error) {
      // Malformed store: start from an empty pin map (trust-on-first-use again).
    }
    this.hostPins = result;
  }

  /** Move any value written by an older build out of the plaintext KV. */
  private async migratePlaintextSecrets(): Promise<void> {
    const legacyCredentials: string = this.getSync(KEY_CREDENTIALS, '');
    if (legacyCredentials.length > 0) {
      if (await this.writeSecretVerified(ASSET_ALIAS_CREDENTIALS, legacyCredentials)) {
        this.deleteSyncKey(KEY_CREDENTIALS);
      }
    }
    const legacyPins: string = this.getSync(KEY_HOST_PINS, '');
    if (legacyPins.length > 2) {
      if (await this.writeSecret(ASSET_ALIAS_HOST_PINS, legacyPins)) {
        this.deleteSyncKey(KEY_HOST_PINS);
      }
    }
    const legacyIdentity: string = this.getSync(KEY_IDENTITY, '');
    if (legacyIdentity.length > 0) {
      try {
        const root: Record<string, Object> = JSON.parse(legacyIdentity) as Record<string, Object>;
        const deviceId: string = jsonStr(root, 'deviceId', '');
        const privateKey: string = jsonStr(root, 'privateKey', '');
        if (deviceId.length > 0 && privateKey.length > 0) {
          if (await this.writeSecretVerified(identitySecretAlias(deviceId), privateKey)) {
            const identity: DeviceIdentity = new DeviceIdentity();
            identity.deviceId = deviceId;
            identity.name = jsonStr(root, 'name', '');
            identity.platform = jsonStr(root, 'platform', '');
            identity.publicKey = jsonStr(root, 'publicKey', '');
            this.putPublicIdentity(identity);
          }
        }
      } catch (error) {
        logError('identity migration skipped');
      }
    }
  }

  // ─── Asset Store Kit primitives ─────────────────────────────────────────────
  // Accessible only while the device is unlocked, and never synced off this device,
  // which is the HarmonyOS equivalent of Android's WHEN_UNLOCKED_THIS_DEVICE_ONLY.

  private async writeSecret(alias: string, secret: string): Promise<boolean> {
    // add 之前必须 delete 同别名；万一 add 失败，旧值已经被删掉了。
    // 先把旧值读出来，失败时尽力写回去，避免「写新失败 = 旧凭据也没了」。
    const previous: string | undefined = await this.readSecretQuiet(alias);
    try {
      await this.deleteSecret(alias);
      const attrs: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      attrs.set(asset.Tag.ALIAS, encodeUtf8(alias));
      attrs.set(asset.Tag.SECRET, encodeUtf8(secret));
      attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
      attrs.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
      await asset.add(attrs);
      this.assetOk = true;
      return true;
    } catch (error) {
      this.assetOk = false;
      logError('asset add failed for');
      if (previous !== undefined && previous.length > 0) {
        await this.restoreSecretQuiet(alias, previous);
      }
      return false;
    }
  }

  /**
   * 写入后回读比对，只有读回来的内容完全一致才算成功。
   * 迁移/覆盖信任记录这类「写完就要删旧数据」的场景必须用它。
   */
  private async writeSecretVerified(alias: string, secret: string): Promise<boolean> {
    if (!await this.writeSecret(alias, secret)) {
      return false;
    }
    const readBack: string | undefined = await this.readSecretQuiet(alias);
    if (readBack === secret) {
      return true;
    }
    logError('asset verify failed for ' + alias);
    return false;
  }

  /** 尽力把旧值写回去；失败只记日志，别再往上抛。 */
  private async restoreSecretQuiet(alias: string, secret: string): Promise<void> {
    try {
      const attrs: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      attrs.set(asset.Tag.ALIAS, encodeUtf8(alias));
      attrs.set(asset.Tag.SECRET, encodeUtf8(secret));
      attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
      attrs.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
      await asset.add(attrs);
    } catch (error) {
      logError('asset restore failed for');
    }
  }

  /** 只读一次，不改 assetOk / 错误码（写前预读、写完校验都用它）。 */
  private async readSecretQuiet(alias: string): Promise<string | undefined> {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, encodeUtf8(alias));
      query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const rows: Array<asset.AssetMap> = await asset.query(query);
      if (rows.length === 0) {
        return undefined;
      }
      const secret: asset.Value | undefined = rows[0].get(asset.Tag.SECRET);
      if (secret instanceof Uint8Array) {
        return decodeUtf8(secret);
      }
      return undefined;
    } catch (error) {
      return undefined;
    }
  }

  /** 最近一次 Asset Store 读取失败的错误码（0 表示没有失败），给上层区分「未解锁」和「没有数据」。 */
  private lastAssetErrorCode: number = 0;

  assetErrorCode(): number {
    return this.lastAssetErrorCode;
  }

  private async readSecret(alias: string): Promise<string | undefined> {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, encodeUtf8(alias));
      query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const rows: Array<asset.AssetMap> = await asset.query(query);
      if (rows.length === 0) {
        return undefined;
      }
      const secret: asset.Value | undefined = rows[0].get(asset.Tag.SECRET);
      if (secret instanceof Uint8Array) {
        return decodeUtf8(secret);
      }
      return undefined;
    } catch (error) {
      this.assetOk = false;
      const code: number = (error as Record<string, Object>)['code'] as number;
      if (typeof code === 'number') {
        this.lastAssetErrorCode = code;
      }
      logError('asset query failed for');
      return undefined;
    }
  }

  private async deleteSecret(alias: string): Promise<void> {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, encodeUtf8(alias));
      await asset.remove(query);
    } catch (error) {
      // 24000002 = not found, which is the desired end state anyway.
      const code: number = (error as Record<string, Object>)['code'] as number;
      if (code !== 24000002) {
        logWarn('asset remove failed for');
      }
    }
  }


  /** 会话草稿：按 sessionId 存，纯文本，不含任何凭据。 */
  loadDrafts(): Record<string, string> {
    const raw: string = this.getSync(KEY_DRAFTS, '');
    if (raw.length === 0) {
      return {};
    }
    const out: Record<string, string> = {};
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      for (const key of Object.keys(parsed)) {
        const value: Object = parsed[key];
        if (typeof value === 'string' && value.length > 0) {
          out[key] = value;
        }
      }
    } catch (error) {
      logWarn('drafts parse failed');
    }
    return out;
  }

  saveDrafts(drafts: Record<string, string>): void {
    try {
      this.putSync(KEY_DRAFTS, JSON.stringify(drafts));
    } catch (error) {
      logWarn('drafts save failed');
    }
  }

  /** 提示词库：自定义条目，按顺序保存。 */
  loadPrompts(): string[] {
    const raw: string = this.getSync(KEY_PROMPTS, '');
    if (raw.length === 0) {
      return [];
    }
    const out: string[] = [];
    try {
      const parsed: Object = JSON.parse(raw) as Object;
      if (Array.isArray(parsed)) {
        for (const item of parsed as Object[]) {
          if (typeof item === 'string' && item.trim().length > 0) {
            out.push(item);
          }
        }
      }
    } catch (error) {
      logWarn('prompts parse failed');
    }
    return out;
  }

  savePrompts(prompts: string[]): void {
    try {
      this.putSync(KEY_PROMPTS, JSON.stringify(prompts));
    } catch (error) {
      logWarn('prompts save failed');
    }
  }


  /** 会话收藏 + 最近访问（纯本地偏好，不含会话内容）。 */
  loadSessionMeta(): Record<string, string[]> {
    const raw: string = this.getSync(KEY_SESSION_META, '');
    const out: Record<string, string[]> = { 'favorites': [], 'recents': [] };
    if (raw.length === 0) {
      return out;
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      for (const key of ['favorites', 'recents']) {
        const value: Object | undefined = parsed[key];
        if (Array.isArray(value)) {
          const list: string[] = [];
          for (const item of value as Object[]) {
            if (typeof item === 'string' && item.length > 0) {
              list.push(item);
            }
          }
          out[key] = list;
        }
      }
    } catch (error) {
      logWarn('session meta parse failed');
    }
    return out;
  }

  saveSessionMeta(favorites: string[], recents: string[]): void {
    try {
      this.putSync(KEY_SESSION_META, JSON.stringify({ 'favorites': favorites, 'recents': recents }));
    } catch (error) {
      logWarn('session meta save failed');
    }
  }

  /** 上次连着的主机 deviceId（空 = 没有，别自动连）。 */
  loadLastHost(): string {
    return this.getSync(KEY_LAST_HOST, '');
  }

  saveLastHost(deviceId: string): void {
    try {
      this.putSync(KEY_LAST_HOST, deviceId);
    } catch (error) {
      logWarn('last host save failed');
    }
  }

  /**
   * 这台主机上次走通的网关地址（`https://dsh.r2049.cn` 或同环境 pro 网关）。
   *
   * scope 是「Server + 账号 + 本机设备 + 目标主机」拼出来的路由键，用它区分不同主机；
   * 键名再做一次 SHA-256，免得把邮箱/deviceId 原样写进 preferences 的键里。
   * 空串 = 没有缓存（下次建连时现查）。
   */
  loadHostGateway(scope: string): string {
    // 值格式是 `写入时间|网关地址`：网关会被运维搬迁，缓存必须有保鲜期（上游 0.6.11：5 分钟）。
    const raw: string = this.getSync(hostGatewayKey(scope), '');
    const split: number = raw.indexOf('|');
    if (split <= 0) {
      return '';
    }
    const age: number = Date.now() - Number(raw.substring(0, split));
    return age >= 0 && age < 5 * 60000 ? raw.substring(split + 1) : '';
  }

  /** 缓存网关地址；传空串等于清除。 */
  async saveHostGateway(scope: string, origin: string): Promise<void> {
    const value: string = origin === '' ? '' : Date.now().toString() + '|' + origin;
    await this.putSync(hostGatewayKey(scope), value);
  }

  /** 缓存的主机信息（重连用）；没有就是空串。 */
  loadHostInfo(deviceId: string): string {
    const raw: string = this.getSync(KEY_HOST_INFO, '');
    if (raw.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const id: Object | undefined = parsed['deviceId'];
      if (typeof id !== 'string' || id !== deviceId) {
        return '';
      }
      return raw;
    } catch (error) {
      return '';
    }
  }

  saveHostInfo(json: string): void {
    try {
      this.putSync(KEY_HOST_INFO, json);
    } catch (error) {
      logWarn('host info save failed');
    }
  }

  clearHostInfo(): void {
    try {
      this.putSync(KEY_HOST_INFO, '');
    } catch (error) {
      logWarn('host info clear failed');
    }
  }

  /** 会话列表快照（侧栏兜底/首屏秒开用）；空串表示没有。 */
  loadSessionSnapshot(hostDeviceId: string): string {
    const raw: string = this.getSync(KEY_SESSION_SNAPSHOT, '');
    if (raw.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const host: Object | undefined = parsed['host'];
      if (typeof host !== 'string' || host !== hostDeviceId) {
        return '';
      }
      return raw;
    } catch (error) {
      return '';
    }
  }

  saveSessionSnapshot(json: string): void {
    try {
      this.putSync(KEY_SESSION_SNAPSHOT, json);
    } catch (error) {
      logWarn('session snapshot save failed');
    }
  }

  /** 主机已从账号移除：只清它自己的会话快照（别的 host 的不要动）。 */
  clearSessionSnapshotFor(hostDeviceId: string): void {
    if (this.loadSessionSnapshot(hostDeviceId).length > 0) {
      this.deleteSyncKey(KEY_SESSION_SNAPSHOT);
    }
  }

  /** 工作区快照（侧栏分组首屏用）；空串表示没有。 */
  loadWorkspaceSnapshot(hostDeviceId: string): string {
    const raw: string = this.getSync(KEY_WORKSPACE_SNAPSHOT, '');
    if (raw.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const host: Object | undefined = parsed['host'];
      if (typeof host !== 'string' || host !== hostDeviceId) {
        return '';
      }
      return raw;
    } catch (error) {
      return '';
    }
  }

  saveWorkspaceSnapshot(json: string): void {
    try {
      this.putSync(KEY_WORKSPACE_SNAPSHOT, json);
    } catch (error) {
      logWarn('workspace snapshot save failed');
    }
  }

  /** 主机已从账号移除：只清它自己的工作区快照。 */
  clearWorkspaceSnapshotFor(hostDeviceId: string): void {
    if (this.loadWorkspaceSnapshot(hostDeviceId).length > 0) {
      this.deleteSyncKey(KEY_WORKSPACE_SNAPSHOT);
    }
  }

  loadPet(): boolean {
    return this.getSync(KEY_PET, '1') === '1';
  }

  loadHomeMascot(): boolean {
    return this.getSync(KEY_HOME_MASCOT, '1') === '1';
  }

  loadHomeMascotImage(): string {
    const fromFile: string = this.readMedia('homeMascot.txt');
    if (fromFile.length > 0) {
      return fromFile;
    }
    const legacy: string = this.getSync(KEY_HOME_MASCOT_IMG, '');
    if (legacy.length > 0) {
      // 老版本存在 Preferences 里（大概率已经存坏了），读到就搬进文件并清掉
      this.writeMedia('homeMascot.txt', legacy);
      this.deleteSyncKey(KEY_HOME_MASCOT_IMG);
    }
    return legacy;
  }

  saveHomeMascotImage(base64: string): void {
    this.writeMedia('homeMascot.txt', base64);
  }

  saveHomeMascot(enabled: boolean): void {
    try {
      this.putSync(KEY_HOME_MASCOT, enabled ? '1' : '0');
    } catch (error) {
      logWarn('home mascot save failed');
    }
  }

  savePet(enabled: boolean): void {
    try {
      this.putSync(KEY_PET, enabled ? '1' : '0');
    } catch (error) {
      logWarn('pet save failed');
    }
  }

  loadThinkAnim(): boolean {
    return this.getSync(KEY_THINK_ANIM, '1') === '1';
  }

  saveThinkAnim(enabled: boolean): void {
    try {
      this.putSync(KEY_THINK_ANIM, enabled ? '1' : '0');
    } catch (error) {
      logWarn('think anim save failed');
    }
  }

  loadHideOffline(): boolean {
    return this.getSync(KEY_HIDE_OFFLINE, '0') === '1';
  }

  saveHideOffline(enabled: boolean): void {
    try {
      this.putSync(KEY_HIDE_OFFLINE, enabled ? '1' : '0');
    } catch (error) {
      logWarn('hide offline save failed');
    }
  }

  /** 聊天字号档位：0 小 / 1 标准 / 2 大（默认标准）。 */
  loadChatFontStep(): number {
    const parsed: number = Number.parseInt(this.getSync(KEY_CHAT_FONT, '1'));
    return parsed >= 0 && parsed <= 2 ? parsed : 1;
  }

  saveChatFontStep(value: number): void {
    try {
      this.putSync(KEY_CHAT_FONT, '' + value);
    } catch (error) {
      logWarn('chat font save failed');
    }
  }

  /** 聊天行距档位：0 紧凑 / 1 标准 / 2 宽松（默认标准）。 */
  loadChatLeadingStep(): number {
    const parsed: number = Number.parseInt(this.getSync(KEY_CHAT_LEADING, '1'));
    return parsed >= 0 && parsed <= 2 ? parsed : 1;
  }

  saveChatLeadingStep(value: number): void {
    try {
      this.putSync(KEY_CHAT_LEADING, '' + value);
    } catch (error) {
      logWarn('chat leading save failed');
    }
  }

  loadThemeTint(): number {
    const raw: string = this.getSync(KEY_THEME_TINT, '0');
    const value: number = parseInt(raw, 10);
    return Number.isNaN(value) ? 0 : value;
  }

  saveThemeTint(tint: number): void {
    try {
      this.putSync(KEY_THEME_TINT, '' + tint);
    } catch (error) {
      logWarn('theme tint save failed');
    }
  }

  loadCompactHistory(): boolean {
    return this.getSync(KEY_COMPACT_HISTORY, '0') === '1';
  }

  saveCompactHistory(enabled: boolean): void {
    try {
      this.putSync(KEY_COMPACT_HISTORY, enabled ? '1' : '0');
    } catch (error) {
      logWarn('compact history save failed');
    }
  }

  loadSecretMask(): boolean {
    // 默认开：宁可多遮，用户点一下就能看
    return this.getSync(KEY_SECRET_MASK, '1') === '1';
  }

  /** 连接方式偏好；越界或旧数据按「自动」处理。 */
  loadTransportPreference(): number {
    const raw: string = this.getSync(KEY_TRANSPORT_PREFERENCE, '0');
    const parsed: number = Number.parseInt(raw);
    if (parsed === 1 || parsed === 2) {
      return parsed;
    }
    return 0;
  }

  saveTransportPreference(value: number): void {
    try {
      this.putSync(KEY_TRANSPORT_PREFERENCE, `${value}`);
    } catch (error) {
      logWarn('transport preference save failed');
    }
  }

  /** 壁纸压暗强度：0 淡 / 1 中 / 2 浓（默认 1）。 */
  loadWallpaperDim(): number {
    const raw: string = this.getSync(KEY_WALLPAPER_DIM, '1');
    const parsed: number = Number.parseInt(raw);
    return parsed >= 0 && parsed <= 2 ? parsed : 1;
  }

  saveWallpaperDim(level: number): void {
    try {
      this.putSync(KEY_WALLPAPER_DIM, String(level));
    } catch (error) {
      logWarn('wallpaper dim save failed');
    }
  }

  loadLastCombo(): string {
    return this.getSync(KEY_LAST_COMBO, '');
  }

  saveLastCombo(combo: string): void {
    try {
      this.putSync(KEY_LAST_COMBO, combo);
    } catch (error) {
      logWarn('combo save failed');
    }
  }

  loadWebConsoleUrl(): string {
    return this.getSync(KEY_WEB_CONSOLE, '');
  }

  saveWebConsoleUrl(url: string): void {
    try {
      this.putSync(KEY_WEB_CONSOLE, url);
    } catch (error) {
      logWarn('web console url save failed');
    }
  }

  loadWallpaper(): string {
    const fromFile: string = this.readMedia('wallpaper.txt');
    if (fromFile.length > 0) {
      return fromFile;
    }
    const legacy: string = this.getSync(KEY_WALLPAPER, '');
    if (legacy.length > 0) {
      this.writeMedia('wallpaper.txt', legacy);
      this.deleteSyncKey(KEY_WALLPAPER);
    }
    return legacy;
  }

  saveWallpaper(base64: string): void {
    this.writeMedia('wallpaper.txt', base64);
  }

  saveSecretMask(enabled: boolean): void {
    try {
      this.putSync(KEY_SECRET_MASK, enabled ? '1' : '0');
    } catch (error) {
      logWarn('secret mask save failed');
    }
  }

  /** 读沙箱里的素材文本；没有或读失败都返回空串。 */
  private readMedia(name: string): string {
    if (this.mediaDir.length === 0) {
      return '';
    }
    const path: string = this.mediaDir + '/' + name;
    try {
      if (!fileIo.accessSync(path)) {
        return '';
      }
      return fileIo.readTextSync(path);
    } catch (error) {
      logWarn('media read failed ' + name);
      return '';
    }
  }

  /** 写/删沙箱素材；空串视为删除。 */
  private writeMedia(name: string, text: string): void {
    if (this.mediaDir.length === 0) {
      return;
    }
    const path: string = this.mediaDir + '/' + name;
    try {
      if (text.length === 0) {
        if (fileIo.accessSync(path)) {
          fileIo.unlinkSync(path);
        }
        return;
      }
      const file = fileIo.openSync(path,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, text);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (error) {
      logWarn('media write failed ' + name);
    }
  }

  private deleteSyncKey(key: string): void {
    const prefs: preferences.Preferences | undefined = this.prefs;
    if (prefs === undefined) {
      return;
    }
    prefs.deleteSync(key);
    prefs.flush().catch(() => undefined);
  }

  private getSync(key: string, fallback: string): string {
    const prefs: preferences.Preferences | undefined = this.prefs;
    if (prefs === undefined) {
      return fallback;
    }
    const value: preferences.ValueType = prefs.getSync(key, fallback);
    return typeof value === 'string' ? value : fallback;
  }

  private async putSync(key: string, value: string): Promise<void> {
    const prefs: preferences.Preferences | undefined = this.prefs;
    if (prefs === undefined) {
      return;
    }
    prefs.putSync(key, value);
    await prefs.flush();
  }
}

/** 一套已保存的登录态：服务器 + 账号 + token（token 与主凭据同源，切换时直接复用）。 */
export class SavedProfile {
  baseUrl: string = '';
  email: string = '';
  accessToken: string = '';
  accessTokenExpiresAt: number = 0;
  refreshToken: string = '';
  refreshTokenExpiresAt: number = 0;
  deviceId: string = '';
}
