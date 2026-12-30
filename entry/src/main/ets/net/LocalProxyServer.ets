import { http, socket, connection } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { buffer, url } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Logger } from '../common/Logger';

/**
 * PandaTv 移动端（Android / iOS）的本地代理契约。
 * 页面以 http://127.0.0.1:<port>/ 加载，所有上游请求都走同源的 /__panda/* 端点。
 * 这里用 ArkTS 的 TCPSocketServer 实现一个最小的 HTTP/1.1 服务。
 * 让 PandaTv 的 dist-mobile 前端不做任何修改即可运行。
 */

const DEFAULT_UA: string =
  'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

/** 带 Range 的响应在状态码未知时最多缓冲该大小，避免内存失控。 */
const MEDIA_BUFFER_LIMIT: number = 8 * 1024 * 1024;

/** 单次请求头最大字节数。 */
const MAX_HEADER_BYTES: number = 64 * 1024;
/** 单次请求体最大字节数。 */
const MAX_BODY_BYTES: number = 8 * 1024 * 1024;

/** 只保留最近 32 个已注册播放列表。 */
const MAX_PLAYLISTS: number = 32;

/** PandaTv 自定义线路的 publicOnly 响应体上限。 */
const MAX_PUBLIC_BYTES: number = 2 * 1024 * 1024;

/** publicOnly 请求允许透传的请求头（与 Android 壳一致）。 */
const PUBLIC_HEADERS: Array<string> = ['accept', 'referer', 'user-agent'];

/** 需要手动跟随的重定向状态码。 */
const REDIRECT_STATUSES: Array<number> = [301, 302, 303, 307, 308];

/** 代理请求默认 / 最大超时（毫秒）。 */
const DEFAULT_TIMEOUT_MS: number = 8500;
const MAX_TIMEOUT_MS: number = 45000;

/** .local / 内网后缀。 */
const LOCAL_SUFFIX: RegExp = new RegExp('(?:^|\\.)(localhost|local|internal|home|lan|test|invalid|onion)$');

const KEY_REGEX: RegExp = new RegExp('^[A-Za-z0-9._-]{1,64}$');

/** 请求头或请求体超过上限时抛出，调用方应回 413 并断开，而不是截断数据。 */
class RequestTooLargeError extends Error {
}

/** 受信任的私有源 origin 存储文件（如局域网 / Tailscale 上的 OmniBox）。 */
const TRUST_FILE: string = 'trusted-origins.json';

export type StaticAssetProvider = (path: string) => Promise<ArrayBuffer | null>;

export type NativeActionHandler = (name: string, payloadJson: string) => Promise<string> | string;

/** 文件导入结果。 */
export interface ImportSummary {
  routeName: string;
  imported: number;
  skipped: number;
}

interface HttpRequestData {
  method: string;
  path: string;
  query: Map<string, string>;
  headers: Map<string, string>;
  body: ArrayBuffer;
}

interface UpstreamResult {
  status: number;
  headers: Map<string, string>;
  body: ArrayBuffer;
  tooLarge?: boolean;
}

/**
 * 公网校验的 DNS 结论缓存。
 * HLS 一个分片一个请求、播放器还会并发探测，逐个 host 重复 getAddressesByName 会
 * 在设备上产生几十到上百毫秒的阻塞；按 host 缓存一小段时间与 Android 侧连接池的行为接近。
 */
interface DnsVerdict {
  isPublic: boolean;
  expiresAt: number;
}

/** 公网校验结论缓存时长：命中期间不再解析域名。 */
const DNS_VERDICT_TTL_MS: number = 5 * 60 * 1000;
/** 非公网结论短缓存，避免失败探测被反复解析。 */
const DNS_VERDICT_NEGATIVE_TTL_MS: number = 30 * 1000;
/** 超过该耗时的代理请求写一条 info 日志，便于排查「打开慢」。 */
const SLOW_PROXY_LOG_MS: number = 300;

function utf8Encode(text: string): ArrayBuffer {
  return buffer.from(text, 'utf-8').buffer as ArrayBuffer;
}

function utf8Decode(data: ArrayBuffer): string {
  return buffer.from(data).toString('utf-8');
}

function concatBytes(a: ArrayBuffer, b: ArrayBuffer): ArrayBuffer {
  if (a.byteLength === 0) {
    return b;
  }
  if (b.byteLength === 0) {
    return a;
  }
  const out: Uint8Array = new Uint8Array(a.byteLength + b.byteLength);
  out.set(new Uint8Array(a), 0);
  out.set(new Uint8Array(b), a.byteLength);
  return out.buffer as ArrayBuffer;
}

function decodeBase64Url(input: string): string {
  if (input.length === 0) {
    return '';
  }
  const out: Array<number> = [];
  let acc: number = 0;
  let bits: number = 0;
  for (let i = 0; i < input.length; i++) {
    const ch: string = input.charAt(i);
    let value: number = -1;
    if (ch >= 'A' && ch <= 'Z') {
      value = ch.charCodeAt(0) - 65;
    } else if (ch >= 'a' && ch <= 'z') {
      value = ch.charCodeAt(0) - 97 + 26;
    } else if (ch >= '0' && ch <= '9') {
      value = ch.charCodeAt(0) - 48 + 52;
    } else if (ch === '-' || ch === '+') {
      value = 62;
    } else if (ch === '_' || ch === '/') {
      value = 63;
    } else if (ch === '=') {
      break;
    } else {
      continue;
    }
    acc = (acc << 6) | value;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out.push((acc >> bits) & 0xFF);
    }
  }
  const bytes: Uint8Array = new Uint8Array(out.length);
  for (let i = 0; i < out.length; i++) {
    bytes[i] = out[i];
  }
  return buffer.from(bytes.buffer as ArrayBuffer).toString('utf-8');
}

function urlDecode(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch (e) {
    return value;
  }
}

function isHttpUrl(value: string): boolean {
  const lower: string = value.toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

/**
 * 把用户输入的地址归一化为 origin（scheme://host[:port]）。
 * 允许 "192.168.1.2:7023" 这种省略协议的写法，默认补 http://。
 */
function originOf(raw: string): string {
  let text: string = raw.trim();
  if (text.length === 0) {
    return '';
  }
  if (!isHttpUrl(text)) {
    text = `http://${text}`;
  }
  try {
    const parsed: url.URL = new url.URL(text);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return '';
    }
    if (parsed.hostname.length === 0) {
      return '';
    }
    return `${parsed.protocol}//${parsed.host}`.toLowerCase();
  } catch (e) {
    return '';
  }
}

function isRedirectStatus(status: number): boolean {
  return REDIRECT_STATUSES.indexOf(status) >= 0;
}

function looksLikeMpegUrl(contentType: string): boolean {
  return contentType.toLowerCase().indexOf('mpegurl') >= 0;
}

function parseIpv4(value: string): Array<number> | null {
  const parts: Array<string> = value.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const out: Array<number> = [];
  for (let i = 0; i < parts.length; i++) {
    if (parts[i].length === 0 || parts[i].length > 3) {
      return null;
    }
    for (let j = 0; j < parts[i].length; j++) {
      const code: number = parts[i].charCodeAt(j);
      if (code < 48 || code > 57) {
        return null;
      }
    }
    const n: number = Number.parseInt(parts[i], 10);
    if (Number.isNaN(n) || n < 0 || n > 255) {
      return null;
    }
    out.push(n);
  }
  return out;
}

function isPublicIpv4(parts: Array<number>): boolean {
  const a: number = parts[0];
  const b: number = parts[1];
  if (a < 1 || a > 223 || a === 10 || a === 127) {
    return false;
  }
  if (a === 100 && b >= 64 && b <= 127) {
    return false;
  }
  if (a === 169 && b === 254) {
    return false;
  }
  if (a === 172 && b >= 16 && b <= 31) {
    return false;
  }
  if (a === 192 && b === 168) {
    return false;
  }
  if (a === 198 && (b === 18 || b === 19)) {
    return false;
  }
  if (a === 0 || a === 255) {
    return false;
  }
  return true;
}

function parseIpv6(raw: string): Array<number> | null {
  let value: string = raw;
  const zone: number = value.indexOf('%');
  if (zone >= 0) {
    value = value.substring(0, zone);
  }
  if (value.length === 0 || value.indexOf(':') < 0) {
    return null;
  }
  const marker: number = value.indexOf('::');
  if (marker >= 0 && value.indexOf('::', marker + 1) >= 0) {
    return null;
  }
  const head: string = marker >= 0 ? value.substring(0, marker) : value;
  const tail: string = marker >= 0 ? value.substring(marker + 2) : '';
  const headParts: Array<string> = head.length > 0 ? head.split(':') : new Array<string>();
  const tailParts: Array<string> = tail.length > 0 ? tail.split(':') : new Array<string>();
  const groups: Array<number> = new Array<number>();
  const pushToken = (token: string, out: Array<number>): boolean => {
    if (token.length === 0) {
      return false;
    }
    if (token.indexOf('.') >= 0) {
      const v4: Array<number> | null = parseIpv4(token);
      if (v4 === null) {
        return false;
      }
      out.push((v4[0] << 8) | v4[1]);
      out.push((v4[2] << 8) | v4[3]);
      return true;
    }
    if (token.length > 4) {
      return false;
    }
    for (let i = 0; i < token.length; i++) {
      const ch: string = token.charAt(i).toLowerCase();
      if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) {
        return false;
      }
    }
    out.push(Number.parseInt(token, 16));
    return true;
  };
  for (let i = 0; i < headParts.length; i++) {
    if (!pushToken(headParts[i], groups)) {
      return null;
    }
  }
  const right: Array<number> = new Array<number>();
  for (let i = 0; i < tailParts.length; i++) {
    if (!pushToken(tailParts[i], right)) {
      return null;
    }
  }
  if (marker >= 0) {
    const zeros: number = 8 - groups.length - right.length;
    if (zeros < 1) {
      return null;
    }
    for (let i = 0; i < zeros; i++) {
      groups.push(0);
    }
  } else if (groups.length + right.length !== 8) {
    return null;
  }
  for (let i = 0; i < right.length; i++) {
    groups.push(right[i]);
  }
  return groups.length === 8 ? groups : null;
}

function isPublicIpv6(groups: Array<number>): boolean {
  // :: 与 ::1
  let allZero: boolean = true;
  for (let i = 0; i < 7; i++) {
    if (groups[i] !== 0) {
      allZero = false;
      break;
    }
  }
  if (allZero && (groups[7] === 0 || groups[7] === 1)) {
    return false;
  }
  // IPv4-compatible / IPv4-mapped：按内嵌 IPv4 判断。
  let firstFiveZero: boolean = true;
  for (let i = 0; i < 5; i++) {
    if (groups[i] !== 0) {
      firstFiveZero = false;
      break;
    }
  }
  if (firstFiveZero && (groups[5] === 0 || groups[5] === 0xFFFF)) {
    return isPublicIpv4([
      (groups[6] >> 8) & 0xFF, groups[6] & 0xFF, (groups[7] >> 8) & 0xFF, groups[7] & 0xFF
    ]);
  }
  // NAT64 64:ff9b::/96
  if (groups[0] === 0x64 && groups[1] === 0xFF9B &&
    groups[2] === 0 && groups[3] === 0 && groups[4] === 0 && groups[5] === 0) {
    return isPublicIpv4([
      (groups[6] >> 8) & 0xFF, groups[6] & 0xFF, (groups[7] >> 8) & 0xFF, groups[7] & 0xFF
    ]);
  }
  // 6to4 2002::/16
  if (groups[0] === 0x2002) {
    return isPublicIpv4([
      (groups[1] >> 8) & 0xFF, groups[1] & 0xFF, (groups[2] >> 8) & 0xFF, groups[2] & 0xFF
    ]);
  }
  // 与 Android 壳一致：只接受 2000::/3 全局单播，排除文档与 Teredo 段。
  if (groups[0] < 0x2000 || groups[0] > 0x3FFF) {
    return false;
  }
  if (groups[0] === 0x2001 && (groups[1] === 0x0DB8 || groups[1] === 0)) {
    return false;
  }
  return true;
}

function isPublicIpAddress(raw: string): boolean {
  let address: string = raw.trim().toLowerCase();
  if (address.startsWith('[') && address.endsWith(']')) {
    address = address.substring(1, address.length - 1);
  }
  if (address.length === 0) {
    return false;
  }
  if (address.indexOf(':') < 0) {
    const v4: Array<number> | null = parseIpv4(address);
    return v4 !== null ? isPublicIpv4(v4) : false;
  }
  const v6: Array<number> | null = parseIpv6(address);
  return v6 !== null ? isPublicIpv6(v6) : false;
}

function resolveUrl(location: string, base: string): string {
  try {
    return new url.URL(location, base).toString();
  } catch (e) {
    return '';
  }
}

function mimeType(ext: string): string {
  switch (ext) {
    case 'html':
      return 'text/html; charset=utf-8';
    case 'js':
    case 'mjs':
      return 'application/javascript; charset=utf-8';
    case 'css':
      return 'text/css; charset=utf-8';
    case 'json':
      return 'application/json; charset=utf-8';
    case 'svg':
      return 'image/svg+xml';
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'webp':
      return 'image/webp';
    case 'woff2':
      return 'font/woff2';
    case 'woff':
      return 'font/woff';
    case 'ttf':
      return 'font/ttf';
    case 'tsv':
      return 'text/tab-separated-values; charset=utf-8';
    case 'm3u8':
      return 'application/vnd.apple.mpegurl; charset=utf-8';
    default:
      return 'application/octet-stream';
  }
}

function reasonPhrase(status: number): string {
  switch (status) {
    case 200:
      return 'OK';
    case 204:
      return 'No Content';
    case 206:
      return 'Partial Content';
    case 400:
      return 'Bad Request';
    case 401:
      return 'Unauthorized';
    case 403:
      return 'Forbidden';
    case 404:
      return 'Not Found';
    case 405:
      return 'Method Not Allowed';
    case 413:
      return 'Payload Too Large';
    case 500:
      return 'Internal Server Error';
    case 501:
      return 'Not Implemented';
    case 502:
      return 'Bad Gateway';
    default:
      return 'OK';
  }
}

function headerOf(headers: Map<string, string>, name: string, fallback: string): string {
  const value: string | undefined = headers.get(name);
  return value !== undefined && value.length > 0 ? value : fallback;
}

export class LocalProxyServer {
  private static instance: LocalProxyServer | null = null;

  private staticProvider: StaticAssetProvider | null = null;
  private storageDir: string = '';
  private server: socket.TCPSocketServer | null = null;
  private portValue: number = 0;
  private token: string = '';
  private version: string = '1.0.0';
  private playlists: Map<string, string> = new Map<string, string>();
  private nativeHandler: NativeActionHandler | null = null;
  private trustedOrigins: Set<string> = new Set<string>();
  private dnsVerdicts: Map<string, DnsVerdict> = new Map<string, DnsVerdict>();

  static get(): LocalProxyServer {
    if (LocalProxyServer.instance === null) {
      LocalProxyServer.instance = new LocalProxyServer();
    }
    return LocalProxyServer.instance;
  }

  setNativeActionHandler(handler: NativeActionHandler): void {
    this.nativeHandler = handler;
  }

  get port(): number {
    return this.portValue;
  }

  get origin(): string {
    return `http://127.0.0.1:${this.portValue}`;
  }

  get sessionToken(): string {
    return this.token;
  }

  async start(staticProvider: StaticAssetProvider, storageDir: string, version: string): Promise<number> {
    if (this.portValue > 0) {
      return this.portValue;
    }
    this.staticProvider = staticProvider;
    this.storageDir = storageDir;
    this.version = version;
    this.token = this.generateSecret();
    this.ensureStorageDir();
    this.loadTrustedOrigins();

    const server: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
    server.on('connect', (connection: socket.TCPSocketConnection): void => {
      this.handleConnection(connection);
    });
    server.on('error', (err: BusinessError): void => {
      Logger.error(`tcp server error: ${err.code} ${err.message}`);
    });

    const address: socket.NetAddress = {
      address: '127.0.0.1',
      port: 0,
      family: 1
    };
    await server.listen(address);
    const local: socket.NetAddress = await server.getLocalAddress();
    this.server = server;
    this.portValue = local.port !== undefined ? local.port : 0;
    Logger.info(`local proxy listening on ${this.origin}`);
    return this.portValue;
  }

  async stop(): Promise<void> {
    if (this.server !== null) {
      try {
        await this.server.close();
      } catch (e) {
        Logger.warn(`tcp close failed: ${(e as BusinessError).message}`);
      }
    }
    this.server = null;
    this.portValue = 0;
  }

  private generateSecret(): string {
    try {
      const random: cryptoFramework.Random = cryptoFramework.createRandom();
      const blob: cryptoFramework.DataBlob = random.generateRandomSync(24);
      const digits: string = '0123456789abcdef';
      let out: string = '';
      for (let i = 0; i < blob.data.length; i++) {
        const byte: number = blob.data[i];
        out += digits.charAt((byte >> 4) & 0x0F);
        out += digits.charAt(byte & 0x0F);
      }
      if (out.length > 0) {
        return out;
      }
    } catch (e) {
      Logger.warn(`secure random failed: ${(e as BusinessError).message}`);
    }
    const chars: string = '0123456789abcdef';
    let secret: string = '';
    for (let i = 0; i < 48; i++) {
      secret += chars.charAt(Math.floor(Math.random() * 16));
    }
    return secret;
  }

  /** 当前受信任的私有源 origin 列表（供原生设置页展示）。 */
  getTrustedOrigins(): Array<string> {
    const out: Array<string> = [];
    this.trustedOrigins.forEach((value: string): void => {
      out.push(value);
    });
    return out;
  }

  /** 添加一个受信任 origin，返回归一化后的 origin；非法地址返回空串。 */
  addTrustedOrigin(raw: string): string {
    const origin: string = originOf(raw);
    if (origin.length === 0) {
      return '';
    }
    if (!this.trustedOrigins.has(origin)) {
      this.trustedOrigins.add(origin);
      const error: string = this.saveTrustedOrigins();
      if (error.length > 0) {
        this.trustedOrigins.delete(origin);
        throw new Error(error);
      }
    }
    return origin;
  }

  /** 移除一个受信任 origin。 */
  removeTrustedOrigin(raw: string): void {
    const origin: string = originOf(raw);
    if (origin.length > 0 && this.trustedOrigins.delete(origin)) {
      this.saveTrustedOrigins();
    }
  }

  /** 信任存储状态，设置面板里展示，便于排查写入失败。 */
  trustStoreInfo(): string {
    const path: string = this.trustFilePath();
    try {
      if (!fs.accessSync(path)) {
        return `未写入 ${path}`;
      }
      const text: string = fs.readTextSync(path);
      return `${text.length} 字节 ${path}`;
    } catch (e) {
      return `读取失败 ${path}: ${(e as BusinessError).message}`;
    }
  }

  /** 该地址是否属于用户显式信任的私有源主机。 */
  private isTrustedOrigin(raw: string): boolean {
    const origin: string = originOf(raw);
    return origin.length > 0 && this.trustedOrigins.has(origin);
  }

  /** HarmonyOS 的 mkdirSync(recursive) 在目录已存在时会抛 EEXIST，这里先判断。 */
  private ensureStorageDir(): void {
    try {
      if (this.storageDir.length > 0 && !fs.accessSync(this.storageDir)) {
        fs.mkdirSync(this.storageDir, true);
      }
    } catch (e) {
      Logger.warn(`storage dir failed: ${(e as BusinessError).message}`);
    }
  }

  private trustFilePath(): string {
    return `${this.storageDir}/${TRUST_FILE}`;
  }

  private loadTrustedOrigins(): void {
    try {
      const path: string = this.trustFilePath();
      if (!fs.accessSync(path)) {
        return;
      }
      const parsed: Record<string, Object> = JSON.parse(fs.readTextSync(path)) as Record<string, Object>;
      const list: Object | undefined = parsed['origins'];
      if (list === undefined || list === null || !Array.isArray(list)) {
        return;
      }
      const items: Array<Object> = list as Array<Object>;
      for (let i = 0; i < items.length; i++) {
        const value: string = items[i] as string;
        if (typeof value === 'string' && value.length > 0) {
          const origin: string = originOf(value);
          if (origin.length > 0) {
            this.trustedOrigins.add(origin);
          }
        }
      }
    } catch (e) {
      Logger.warn(`load trusted origins failed: ${(e as BusinessError).message}`);
    }
  }

  private saveTrustedOrigins(): string {
    const target: string = this.trustFilePath();
    let suffix: string = '';
    try {
      suffix = this.generateSecret().substring(0, 8);
    } catch (e) {
      suffix = `${Date.now()}`;
    }
    const tmp: string = `${target}.${suffix}.tmp`;
    try {
      this.ensureStorageDir();
      const record: Record<string, Object> = {};
      record['origins'] = this.getTrustedOrigins();
      const text: string = JSON.stringify(record);
      let file: fs.File | null = null;
      let written: number = 0;
      try {
        file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        written = fs.writeSync(file.fd, utf8Encode(text));
        fs.fsyncSync(file.fd);
      } finally {
        if (file !== null) {
          fs.closeSync(file);
        }
      }
      if (written <= 0) {
        return '写入 0 字节';
      }
      // HarmonyOS 的 renameSync 不会覆盖已存在的目标文件，需要先删除。
      if (fs.accessSync(target)) {
        fs.unlinkSync(target);
      }
      fs.renameSync(tmp, target);
      return '';
    } catch (e) {
      Logger.warn(`save trusted origins failed: ${(e as BusinessError).message}`);
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (cleanupError) {
        // ignore
      }
      return `保存失败: ${(e as BusinessError).message}`;
    }
  }

  /**
   * 从 JSON 文本导入片源，写入 PandaTv 的 custom-routes.json（version 3）。
   * 支持三种输入：{sources:[...]}、{sites:[...]}、单个 {name,api}。
   * type 2 归一化为 1，type 3（JS/JAR 爬虫）跳过。
   */
  importSourcesFromText(text: string, routeName: string): ImportSummary {
    let root: Record<string, Object>;
    try {
      root = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      throw new Error('JSON 解析失败');
    }
    const entries: Array<Object> = this.sourceEntries(root);
    if (entries.length === 0) {
      throw new Error('文件里没有找到 sources / sites');
    }
    const sources: Array<Object> = new Array<Object>();
    let skipped: number = 0;
    for (let i = 0; i < entries.length && sources.length < 32; i++) {
      const raw: Record<string, Object> = entries[i] as Record<string, Object>;
      const source: Record<string, Object> | null = this.buildRouteSource(raw, sources.length);
      if (source === null) {
        skipped++;
        continue;
      }
      sources.push(source);
    }
    if (sources.length === 0) {
      throw new Error('没有可导入的 HTTP 片源（type 3 爬虫会被跳过）');
    }
    const name: string = this.safeRouteName(routeName);
    const doc: Record<string, Object> = this.readCustomRoutesDoc();
    const routes: Array<Object> = doc['routes'] as Array<Object>;
    let replaced: boolean = false;
    for (let i = 0; i < routes.length; i++) {
      const route: Record<string, Object> = routes[i] as Record<string, Object>;
      if (this.stringField(route, 'name', '') === name) {
        route['sources'] = sources;
        route['childSources'] = new Array<Object>();
        route['enabled'] = true;
        routes[i] = route;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      if (routes.length >= 20) {
        throw new Error('线路数量已达上限 20，请先删除一个再导入');
      }
      const route: Record<string, Object> = {};
      route['id'] = this.hash24(`import:${name}`);
      route['name'] = name;
      route['enabled'] = true;
      route['children'] = new Array<Object>();
      route['sources'] = sources;
      route['childSources'] = new Array<Object>();
      routes.push(route);
    }
    doc['version'] = 3;
    if (doc['builtInEnabled'] === undefined) {
      doc['builtInEnabled'] = true;
    }
    doc['routes'] = routes;
    this.writeCustomRoutesDoc(doc);
    const summary: ImportSummary = {
      routeName: name,
      imported: sources.length,
      skipped: skipped
    };
    return summary;
  }

  /** 从文档选择器返回的 URI 读取并导入。 */
  async importSourcesFromUri(uri: string): Promise<ImportSummary> {
    const text: string = this.readTextFromUri(uri);
    return this.importSourcesFromText(text, this.routeNameFromUri(uri));
  }

  /** 直接拉取订阅文本（不走 publicOnly，供原生导入使用）。 */
  async fetchText(target: string, timeoutMs: number = 15000): Promise<string> {
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('User-Agent', DEFAULT_UA);
    headers.set('Accept', 'application/json, text/plain, */*');
    const result: UpstreamResult | null =
      await this.requestBuffered(target, 'GET', headers, null, timeoutMs, 5, 8 * 1024 * 1024);
    if (result === null) {
      throw new Error('订阅请求失败（网络错误）');
    }
    if (result.status < 200 || result.status >= 300) {
      throw new Error(`订阅请求失败（HTTP ${result.status}）`);
    }
    return utf8Decode(result.body);
  }

  /**
   * 导入订阅地址：拉取 JSON -> 写入线路 -> 自动信任订阅主机和每个源的主机。
   * 这样 OmniBox 这类内网 / Tailscale 地址不需要再单独配置信任。
   */
  async importSubscription(rawUrl: string): Promise<ImportSummary> {
    const target: string = rawUrl.trim();
    if (!isHttpUrl(target)) {
      throw new Error('请输入有效的 HTTP / HTTPS 订阅地址');
    }
    const text: string = await this.fetchText(target);
    const summary: ImportSummary = this.importSourcesFromText(text, this.subscriptionName(target));
    this.trustOriginsOfSubscription(target, text);
    return summary;
  }

  private subscriptionName(target: string): string {
    try {
      const parsed: url.URL = new url.URL(target);
      const host: string = parsed.hostname.length > 0 ? parsed.hostname : 'subscription';
      return `${host} 订阅`;
    } catch (e) {
      return '订阅';
    }
  }

  /** 信任订阅地址本身与里面每个源 api 的 origin（最多 32 个）。 */
  private trustOriginsOfSubscription(target: string, text: string): void {
    this.tryTrustOrigin(target);
    let root: Record<string, Object>;
    try {
      root = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      return;
    }
    const entries: Array<Object> = this.sourceEntries(root);
    for (let i = 0; i < entries.length && i < 32; i++) {
      const raw: Record<string, Object> = entries[i] as Record<string, Object>;
      this.tryTrustOrigin(this.stringField(raw, 'api', ''));
    }
  }

  private tryTrustOrigin(raw: string): void {
    if (raw.length === 0) {
      return;
    }
    const origin: string = originOf(raw);
    if (origin.length === 0 || this.trustedOrigins.has(origin)) {
      return;
    }
    this.trustedOrigins.add(origin);
    this.saveTrustedOrigins();
  }

  private sourceEntries(root: Record<string, Object>): Array<Object> {
    const sources: Object | undefined = root['sources'];
    if (sources !== undefined && sources !== null && Array.isArray(sources)) {
      return sources as Array<Object>;
    }
    const sites: Object | undefined = root['sites'];
    if (sites !== undefined && sites !== null && Array.isArray(sites)) {
      return sites as Array<Object>;
    }
    const api: Object | undefined = root['api'];
    if (api !== undefined && api !== null) {
      const single: Array<Object> = new Array<Object>();
      single.push(root);
      return single;
    }
    return new Array<Object>();
  }

  private buildRouteSource(raw: Record<string, Object>, index: number): Record<string, Object> | null {
    const api: string = this.stringField(raw, 'api', '').trim();
    if (api.length === 0 || !isHttpUrl(api)) {
      return null;
    }
    let type: number = 1;
    const rawType: Object | undefined = raw['type'];
    if (rawType !== undefined && rawType !== null) {
      const parsed: number = Number(rawType);
      if (!Number.isNaN(parsed)) {
        type = parsed;
      }
    }
    if (type === 2) {
      type = 1;
    }
    if (type !== 0 && type !== 1 && type !== 4) {
      return null;
    }
    let name: string = this.stringField(raw, 'name', '').trim();
    if (name.length === 0) {
      name = this.stringField(raw, 'key', '').trim();
    }
    if (name.length === 0) {
      name = this.hostOf(api);
    }
    if (name.length > 48) {
      name = name.substring(0, 48);
    }
    const source: Record<string, Object> = {};
    source['key'] = `import-${index}`;
    source['name'] = name;
    source['api'] = api;
    source['enabled'] = true;
    source['priority'] = 32 - index;
    source['adPaths'] = new Array<Object>();
    source['fingerprints'] = new Array<Object>();
    const custom: Record<string, Object> = {};
    custom['type'] = type;
    custom['headers'] = this.extractHeaders(raw);
    source['custom'] = custom;
    return source;
  }

  private extractHeaders(raw: Record<string, Object>): Record<string, Object> {
    const result: Record<string, Object> = {};
    let value: Object | undefined = raw['header'];
    if (value === undefined || value === null) {
      value = raw['headers'];
    }
    if (value === undefined || value === null) {
      return result;
    }
    const record: Record<string, Object> = value as Record<string, Object>;
    const keys: Array<string> = Object.keys(record);
    for (let i = 0; i < keys.length; i++) {
      const item: Object = record[keys[i]];
      if (typeof item === 'string' && (item as string).length > 0) {
        result[keys[i].toLowerCase()] = item as string;
      }
    }
    return result;
  }

  private hostOf(api: string): string {
    try {
      return new url.URL(api).hostname;
    } catch (e) {
      return 'source';
    }
  }

  private hash24(text: string): string {
    let h1: number = 5381;
    let h2: number = 52711;
    for (let i = 0; i < text.length; i++) {
      const c: number = text.charCodeAt(i);
      h1 = (((h1 << 5) + h1) ^ c) >>> 0;
      h2 = (((h2 << 5) - h2) + c) >>> 0;
    }
    return (this.hex8(h1) + this.hex8(h2) + this.hex8((h1 ^ h2) >>> 0)).substring(0, 24);
  }

  private hex8(value: number): string {
    return `00000000${(value >>> 0).toString(16)}`.slice(-8);
  }

  private readCustomRoutesDoc(): Record<string, Object> {
    const path: string = `${this.storageDir}/custom-routes.json`;
    try {
      if (!fs.accessSync(path)) {
        return this.emptyRoutesDoc();
      }
      const text: string = fs.readTextSync(path);
      if (text.trim().length === 0) {
        return this.emptyRoutesDoc();
      }
      const parsed: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      if (parsed['version'] !== 3 || !Array.isArray(parsed['routes'])) {
        throw new Error('现有线路不是 version 3，请先在 App 里打开一次线路管理');
      }
      return parsed;
    } catch (e) {
      throw new Error(`读取现有线路失败: ${(e as BusinessError).message}`);
    }
  }

  private emptyRoutesDoc(): Record<string, Object> {
    const doc: Record<string, Object> = {};
    doc['version'] = 3;
    doc['builtInEnabled'] = true;
    doc['routes'] = new Array<Object>();
    return doc;
  }

  private writeCustomRoutesDoc(doc: Record<string, Object>): void {
    const target: string = `${this.storageDir}/custom-routes.json`;
    const tmp: string = `${target}.${this.generateSecret().substring(0, 8)}.tmp`;
    try {
      this.ensureStorageDir();
      const text: string = JSON.stringify(doc);
      let file: fs.File | null = null;
      try {
        file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.writeSync(file.fd, text);
        fs.fsyncSync(file.fd);
      } finally {
        if (file !== null) {
          fs.closeSync(file);
        }
      }
      // HarmonyOS 的 renameSync 不会覆盖已存在的目标文件，需要先删除。
      if (fs.accessSync(target)) {
        fs.unlinkSync(target);
      }
      fs.renameSync(tmp, target);
    } catch (e) {
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (cleanupError) {
        // ignore
      }
      throw new Error(`写入线路失败: ${(e as BusinessError).message}`);
    }
  }

  private readTextFromUri(uri: string): string {
    const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat: fs.Stat = fs.statSync(file.fd);
      if (stat.size <= 0 || stat.size > 4 * 1024 * 1024) {
        throw new Error('文件为空或超过 4 MB');
      }
      const data: ArrayBuffer = new ArrayBuffer(stat.size);
      const read: number = fs.readSync(file.fd, data);
      return buffer.from(data.slice(0, read)).toString('utf-8');
    } finally {
      fs.closeSync(file);
    }
  }

  private routeNameFromUri(uri: string): string {
    let name: string = uri;
    const slash: number = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
    if (slash >= 0) {
      name = name.substring(slash + 1);
    }
    const query: number = name.indexOf('?');
    if (query >= 0) {
      name = name.substring(0, query);
    }
    try {
      name = decodeURIComponent(name);
    } catch (e) {
      // keep original
    }
    if (name.toLowerCase().endsWith('.json')) {
      name = name.substring(0, name.length - 5);
    }
    return this.safeRouteName(name);
  }

  private safeRouteName(raw: string): string {
    let name: string = raw.trim();
    if (name.length === 0) {
      name = '导入的源';
    }
    if (name.length > 40) {
      name = name.substring(0, 40);
    }
    return name;
  }

  private handleConnection(connection: socket.TCPSocketConnection): void {
    let pending: ArrayBuffer = new ArrayBuffer(0);
    let dispatched: boolean = false;

    connection.on('error', (err: BusinessError): void => {
      Logger.info(`connection error: ${err.code}`);
    });

    connection.on('message', (info: socket.SocketMessageInfo): void => {
      if (dispatched) {
        return;
      }
      pending = concatBytes(pending, info.message);
      let req: HttpRequestData | null = null;
      try {
        req = this.parseRequest(pending);
      } catch (e) {
        dispatched = true;
        if (e instanceof RequestTooLargeError) {
          this.writeText(connection, 413, 'Payload Too Large').then((): void => {
            this.closeQuietly(connection);
          }).catch((): void => {
            this.closeQuietly(connection);
          });
          return;
        }
        Logger.warn(`parse request failed: ${(e as BusinessError).message}`);
        this.closeQuietly(connection);
        return;
      }
      if (req === null) {
        return;
      }
      dispatched = true;
      this.dispatch(connection, req).catch((err: BusinessError) => {
        Logger.warn(`dispatch failed: ${err.message}`);
      });
    });
  }

  private parseRequest(data: ArrayBuffer): HttpRequestData | null {
    const bytes: Uint8Array = new Uint8Array(data);
    let headerEnd: number = -1;
    for (let i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] === 13 && bytes[i + 1] === 10 && bytes[i + 2] === 13 && bytes[i + 3] === 10) {
        headerEnd = i;
        break;
      }
    }
    if (headerEnd < 0) {
      if (data.byteLength > MAX_HEADER_BYTES) {
        throw new RequestTooLargeError();
      }
      return null;
    }

    const headBytes: Uint8Array = bytes.slice(0, headerEnd);
    const headText: string = utf8Decode(headBytes.buffer as ArrayBuffer);
    const lines: Array<string> = headText.split('\r\n');
    if (lines.length === 0) {
      return null;
    }
    const first: Array<string> = lines[0].split(' ');
    if (first.length < 2) {
      return null;
    }
    const method: string = first[0].toUpperCase();
    const target: string = first[1];

    const headers: Map<string, string> = new Map<string, string>();
    for (let i = 1; i < lines.length; i++) {
      const line: string = lines[i];
      const colon: number = line.indexOf(':');
      if (colon <= 0) {
        continue;
      }
      headers.set(line.substring(0, colon).trim().toLowerCase(), line.substring(colon + 1).trim());
    }

    let contentLength: number = 0;
    const clText: string | undefined = headers.get('content-length');
    if (clText !== undefined) {
      const parsed: number = Number.parseInt(clText, 10);
      if (!Number.isNaN(parsed) && parsed > MAX_BODY_BYTES) {
        // 不做 Math.min 截断：截断后的请求体会被当作完整请求处理，导致存储写入损坏的 JSON。
        throw new RequestTooLargeError();
      }
      if (!Number.isNaN(parsed) && parsed > 0) {
        contentLength = parsed;
      }
    }

    const bodyStart: number = headerEnd + 4;
    if (bytes.length - bodyStart < contentLength) {
      return null;
    }
    let body: ArrayBuffer = new ArrayBuffer(0);
    if (contentLength > 0) {
      body = bytes.slice(bodyStart, bodyStart + contentLength).buffer as ArrayBuffer;
    }

    const queryIndex: number = target.indexOf('?');
    const path: string = queryIndex >= 0 ? target.substring(0, queryIndex) : target;
    const query: Map<string, string> = new Map<string, string>();
    if (queryIndex >= 0) {
      const pairs: Array<string> = target.substring(queryIndex + 1).split('&');
      for (let i = 0; i < pairs.length; i++) {
        const pair: string = pairs[i];
        if (pair.length === 0) {
          continue;
        }
        const eq: number = pair.indexOf('=');
        if (eq >= 0) {
          query.set(urlDecode(pair.substring(0, eq)), urlDecode(pair.substring(eq + 1)));
        } else {
          query.set(urlDecode(pair), '');
        }
      }
    }

    const req: HttpRequestData = {
      method: method,
      path: path,
      query: query,
      headers: headers,
      body: body
    };
    return req;
  }

  private async dispatch(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    try {
      if (req.method === 'OPTIONS') {
        await this.writeResponse(connection, 204, this.corsHeaders(), new ArrayBuffer(0));
        return;
      }
      if (req.path === '/__panda/config.json' && req.method === 'GET') {
        await this.handleConfig(connection);
        return;
      }
      if (req.path === '/__panda/fetch' && req.method === 'POST') {
        if (!this.authorized(req)) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleProxyFetch(connection, req);
        return;
      }
      if (req.path.startsWith('/__panda/img/') && req.method === 'GET') {
        if (req.path.substring('/__panda/img/'.length) !== this.token) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleImageProxy(connection, req);
        return;
      }
      if (req.path === '/__panda/playlist' && req.method === 'POST') {
        if (!this.authorized(req)) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleRegisterPlaylist(connection, req);
        return;
      }
      if (req.path.startsWith('/__panda/playlist/') && req.method === 'GET') {
        await this.handleGetPlaylist(connection, req);
        return;
      }
      if (req.path.startsWith('/__panda/seg/') && req.method === 'GET') {
        if (req.path.substring('/__panda/seg/'.length) !== this.token) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleSegmentProxy(connection, req, false);
        return;
      }
      if (req.path.startsWith('/__panda/seg/') && req.method === 'HEAD') {
        if (req.path.substring('/__panda/seg/'.length) !== this.token) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleSegmentProxy(connection, req, true);
        return;
      }
      if (req.path.startsWith('/__panda/storage/')) {
        if (!this.authorized(req)) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleStorage(connection, req);
        return;
      }
      if (req.path.startsWith('/__panda/native/') && req.method === 'POST') {
        if (!this.authorized(req)) {
          await this.writeText(connection, 401, 'Unauthorized');
          return;
        }
        await this.handleNativeAction(connection, req);
        return;
      }
      if (req.path.startsWith('/__panda/update/')) {
        await this.writeJsonText(connection, 501, '{"status":"unsupported"}');
        return;
      }
      if (req.path.startsWith('/__panda/cast/')) {
        await this.writeResponse(connection, 400, new Map<string, string>(), new ArrayBuffer(0));
        return;
      }
      if (req.method === 'GET' || req.method === 'HEAD') {
        await this.handleStatic(connection, req);
        return;
      }
      await this.writeText(connection, 404, 'Not Found');
    } catch (err) {
      const rawTarget: string | undefined = req.query.get('u');
      const detail: string = rawTarget !== undefined ? ` u=${decodeBase64Url(rawTarget)}` : '';
      Logger.warn(`request failed: ${req.method} ${req.path}${detail}: ${(err as BusinessError).message}`);
    } finally {
      this.closeQuietly(connection);
    }
  }

  private authorized(req: HttpRequestData): boolean {
    const token: string | undefined = req.headers.get('x-panda-token');
    return token === this.token;
  }

  private corsHeaders(): Map<string, string> {
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Access-Control-Allow-Origin', '*');
    headers.set('Access-Control-Allow-Methods', 'GET, POST, PUT, HEAD, OPTIONS');
    headers.set('Access-Control-Allow-Headers', 'Content-Type, X-Panda-Token, Range');
    headers.set('Access-Control-Expose-Headers', 'Content-Length, Content-Range, Accept-Ranges, X-Upstream-Status');
    return headers;
  }

  private async handleConfig(connection: socket.TCPSocketConnection): Promise<void> {
    const json: string = `{"token":"${this.token}","platform":"android","version":"${this.version}",` +
      `"arch":"arm64","origin":"${this.origin}"}`;
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/json; charset=utf-8');
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, 200, headers, utf8Encode(json));
  }

  private async handleStatic(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    let rawPath: string = urlDecode(req.path);
    if (rawPath === '/' || rawPath.length === 0) {
      rawPath = '/index.html';
    }
    if (rawPath.indexOf('..') >= 0 || rawPath.indexOf('\\') >= 0) {
      await this.writeText(connection, 403, 'Forbidden');
      return;
    }
    const clean: string = rawPath.startsWith('/') ? rawPath.substring(1) : rawPath;
    let body: ArrayBuffer | null = null;
    if (this.staticProvider !== null) {
      body = await this.staticProvider(`web/${clean}`);
    }
    if (body === null) {
      // 没有 web/ 前缀时再试一次原始路径。
      if (this.staticProvider !== null) {
        body = await this.staticProvider(clean);
      }
    }
    if (body === null) {
      await this.writeText(connection, 404, 'Not Found');
      return;
    }
    const dot: number = clean.lastIndexOf('.');
    const ext: string = dot >= 0 ? clean.substring(dot + 1).toLowerCase() : '';
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', mimeType(ext));
    // 本地资源完全不缓存：前端补丁会直接替换同名文件。
    // 注意不要靠入口 URL 上的 ?v= 破缓存：Vite chunk 里 import 主包不带查询串，
    // 加了会让主包被加载两份（两份 React，播放器 hooks 会报错）。
    headers.set('Cache-Control', 'no-store');
    if (req.method === 'HEAD') {
      await this.writeResponse(connection, 200, headers, new ArrayBuffer(0), body.byteLength);
      return;
    }
    await this.writeResponse(connection, 200, headers, body);
  }

  private async handleProxyFetch(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    let payload: Record<string, Object>;
    try {
      payload = JSON.parse(utf8Decode(req.body)) as Record<string, Object>;
    } catch (e) {
      await this.writeText(connection, 400, 'Invalid JSON');
      return;
    }

    const target: string = this.stringField(payload, 'url', '');
    if (!isHttpUrl(target)) {
      await this.writeText(connection, 400, 'Invalid URL');
      return;
    }
    const method: string = this.stringField(payload, 'method', 'GET').toUpperCase();
    const publicOnly: boolean = payload['publicOnly'] === true;
    // 用户显式信任的私有源（OmniBox / 局域网媒体服务器）不套用公网限制。
    const strict: boolean = publicOnly && !this.isTrustedOrigin(target);
    if (strict && method !== 'GET') {
      await this.writeResponse(connection, 400, new Map<string, string>(), new ArrayBuffer(0));
      return;
    }
    const timeoutMs: number = Math.min(Math.max(this.numberField(payload, 'timeoutMs', DEFAULT_TIMEOUT_MS),
      1000), MAX_TIMEOUT_MS);
    const followRedirects: boolean = payload['followRedirects'] !== false;

    const rawBody: Object | undefined = payload['body'];
    let bodyText: string | null = rawBody !== undefined && rawBody !== null ? rawBody as string : null;

    const upstreamHeaders: Map<string, string> = new Map<string, string>();
    const rawHeaders: Object | undefined = payload['headers'];
    if (rawHeaders !== undefined && rawHeaders !== null) {
      const record: Record<string, Object> = rawHeaders as Record<string, Object>;
      const keys: Array<string> = Object.keys(record);
      for (let i = 0; i < keys.length; i++) {
        if (strict && PUBLIC_HEADERS.indexOf(keys[i].toLowerCase()) < 0) {
          continue;
        }
        const value: Object = record[keys[i]];
        if (value !== undefined && value !== null) {
          upstreamHeaders.set(keys[i], value as string);
        }
      }
    }

    // publicOnly 时手动跟随重定向，以便逐跳校验目标地址并拿到最终 URL。
    let currentUrl: string = target;
    let currentMethod: string = method;
    let finalUrl: string = target;
    let result: UpstreamResult | null = null;
    const maxHops: number = followRedirects ? 5 : 0;
    for (let hop = 0; hop <= maxHops; hop++) {
      const hopStrict: boolean = publicOnly && !this.isTrustedOrigin(currentUrl);
      if (hopStrict && !(await this.isPublicRouteUrl(currentUrl))) {
        await this.writeProxyFailure(connection, 'Non-public upstream URL', currentUrl);
        return;
      }
      result = await this.requestBuffered(currentUrl, currentMethod, upstreamHeaders, bodyText, timeoutMs, 0,
        hopStrict ? MAX_PUBLIC_BYTES + 1 : -1);
      if (result === null) {
        break;
      }
      if (result.tooLarge === true) {
        await this.writeProxyFailure(connection, 'Upstream response too large', currentUrl);
        return;
      }
      finalUrl = currentUrl;
      const location: string = headerOf(result.headers, 'location', '');
      if (!followRedirects || !isRedirectStatus(result.status) || location.length === 0) {
        break;
      }
      const next: string = resolveUrl(location, currentUrl);
      if (next.length === 0 || !isHttpUrl(next)) {
        break;
      }
      currentUrl = next;
      if (result.status === 303 ||
        ((result.status === 301 || result.status === 302) && currentMethod === 'POST')) {
        currentMethod = 'GET';
        bodyText = null;
      }
    }

    if (result === null) {
      await this.writeProxyFailure(connection, 'Network request failed', finalUrl);
      return;
    }
    if (strict && result.body.byteLength > MAX_PUBLIC_BYTES) {
      await this.writeProxyFailure(connection, 'Upstream response too large', finalUrl);
      return;
    }

    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/octet-stream');
    headers.set('X-Upstream-Status', `${result.status}`);
    headers.set('X-Upstream-Url', finalUrl);
    headers.set('X-Upstream-Headers', this.headersToJson(result.headers));
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, 200, headers, result.body);
  }

  private async writeProxyFailure(connection: socket.TCPSocketConnection, message: string,
    finalUrl: string): Promise<void> {
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'text/plain; charset=utf-8');
    headers.set('X-Upstream-Status', '0');
    headers.set('X-Upstream-Url', finalUrl);
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, 200, headers, utf8Encode(message));
  }

  /** 与 Android 壳一致：拒绝内网 / 环回 / 非法域名，并解析 IP 字面量。 */
  private async isPublicRouteUrl(raw: string): Promise<boolean> {
    let parsed: url.URL;
    try {
      parsed = new url.URL(raw);
    } catch (e) {
      return false;
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return false;
    }
    if (raw.length > 4096 || parsed.username.length > 0 || parsed.password.length > 0) {
      return false;
    }
    let host: string = parsed.hostname.toLowerCase();
    if (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.length === 0 || LOCAL_SUFFIX.test(host)) {
      return false;
    }
    if (host.indexOf('.') < 0 && host.indexOf(':') < 0) {
      return false;
    }
    const literal: Array<number> | null = parseIpv4(host);
    if (literal !== null) {
      return isPublicIpv4(literal);
    }
    if (host.indexOf(':') >= 0) {
      return isPublicIpAddress(host);
    }
    // 域名交给系统解析，拒绝解析到内网地址的主机。
    return await this.cachedPublicHost(host);
  }

  /** 带 TTL 的公网域名判定，避免每个 HLS 分片都做一次 getAddressesByName。 */
  private async cachedPublicHost(host: string): Promise<boolean> {
    const now: number = Date.now();
    const cached: DnsVerdict | undefined = this.dnsVerdicts.get(host);
    if (cached !== undefined && cached.expiresAt > now) {
      return cached.isPublic;
    }
    let isPublic: boolean = false;
    try {
      const addresses: Array<connection.NetAddress> = await connection.getAddressesByName(host);
      if (addresses.length > 0) {
        isPublic = true;
        for (let i = 0; i < addresses.length; i++) {
          if (!isPublicIpAddress(addresses[i].address)) {
            isPublic = false;
            break;
          }
        }
      }
    } catch (e) {
      Logger.warn(`dns check failed: ${(e as BusinessError).message}`);
      isPublic = false;
    }
    // 缓存条目做上限保护，防止长时间运行后无限增长。
    if (this.dnsVerdicts.size > 256) {
      this.dnsVerdicts.clear();
    }
    this.dnsVerdicts.set(host, {
      isPublic: isPublic,
      expiresAt: now + (isPublic ? DNS_VERDICT_TTL_MS : DNS_VERDICT_NEGATIVE_TTL_MS)
    });
    return isPublic;
  }

  private async handleImageProxy(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    const raw: string | undefined = req.query.get('u');
    const target: string = raw !== undefined ? decodeBase64Url(raw) : '';
    if (!isHttpUrl(target)) {
      await this.writeText(connection, 400, 'Invalid image URL');
      return;
    }
    const upstreamHeaders: Map<string, string> = new Map<string, string>();
    upstreamHeaders.set('Referer', 'https://movie.douban.com/');
    upstreamHeaders.set('User-Agent', DEFAULT_UA);
    upstreamHeaders.set('Accept', 'image/webp,image/apng,image/*,*/*;q=0.8');

    const result: UpstreamResult | null = await this.requestBuffered(target, 'GET', upstreamHeaders, null, 15000);
    if (result === null) {
      const headers: Map<string, string> = this.corsHeaders();
      await this.writeResponse(connection, 502, headers, utf8Encode('Bad Gateway'));
      return;
    }
    const headers: Map<string, string> = this.corsHeaders();
    headers.set('Content-Type', headerOf(result.headers, 'content-type', 'image/jpeg'));
    headers.set('Cache-Control', 'public, max-age=86400');
    await this.writeResponse(connection, result.status, headers, result.body);
  }

  private async handleRegisterPlaylist(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    const text: string = utf8Decode(req.body);
    if (text.length === 0) {
      await this.writeText(connection, 400, 'Empty playlist');
      return;
    }
    const id: string = this.generateSecret();
    if (this.playlists.size >= MAX_PLAYLISTS) {
      const firstKey: string | undefined = this.playlists.keys().next().value;
      if (firstKey !== undefined) {
        this.playlists.delete(firstKey);
      }
    }
    this.playlists.set(id, text);
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/json; charset=utf-8');
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, 200, headers, utf8Encode(`{"id":"${id}"}`));
  }

  private async handleGetPlaylist(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    const prefix: string = '/__panda/playlist/';
    const tail: string = req.path.substring(prefix.length);
    const slash: number = tail.indexOf('/');
    if (slash <= 0 || tail.substring(0, slash) !== this.token) {
      await this.writeText(connection, 401, 'Unauthorized');
      return;
    }
    let id: string = tail.substring(slash + 1);
    if (id.endsWith('.m3u8')) {
      id = id.substring(0, id.length - 5);
    }
    const text: string | undefined = this.playlists.get(id);
    if (text === undefined) {
      await this.writeText(connection, 404, 'Not Found');
      return;
    }
    // 访问即刷新顺序，实现 LRU 淘汰。
    this.playlists.delete(id);
    this.playlists.set(id, text);
    const headers: Map<string, string> = this.corsHeaders();
    headers.set('Content-Type', 'application/vnd.apple.mpegurl; charset=utf-8');
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, 200, headers, utf8Encode(text));
  }

  private async handleSegmentProxy(connection: socket.TCPSocketConnection, req: HttpRequestData,
    headOnly: boolean): Promise<void> {
    const raw: string | undefined = req.query.get('u');
    const target: string = raw !== undefined ? decodeBase64Url(raw) : '';
    if (!isHttpUrl(target)) {
      await this.writeText(connection, 400, 'Invalid segment URL');
      return;
    }
    const publicOnly: boolean = req.query.get('public') === '1';
    // 用户显式信任的私有源不套用公网限制。
    const strict: boolean = publicOnly && !this.isTrustedOrigin(target);
    if (strict) {
      const checkStarted: number = Date.now();
      const allowed: boolean = await this.isPublicRouteUrl(target);
      const checkMs: number = Date.now() - checkStarted;
      if (checkMs > SLOW_PROXY_LOG_MS) {
        Logger.info(`[proxy] dns ${this.hostOf(target)} ${checkMs}ms`);
      }
      if (!allowed) {
        await this.writeResponse(connection, 502, this.corsHeaders(), utf8Encode('Upstream segment error'));
        return;
      }
    }
    const upstreamHeaders: Map<string, string> = new Map<string, string>();
    upstreamHeaders.set('User-Agent', DEFAULT_UA);
    const refererRaw: string | undefined = req.query.get('r');
    if (refererRaw !== undefined) {
      const referer: string = decodeBase64Url(refererRaw);
      if (referer.length > 0) {
        upstreamHeaders.set('Referer', referer);
      }
    }
    if (publicOnly) {
      const customUa: string | undefined = req.query.get('a');
      if (customUa !== undefined) {
        const ua: string = decodeBase64Url(customUa);
        if (ua.length > 0 && ua.length <= 1024) {
          upstreamHeaders.set('User-Agent', ua);
        }
      }
      const customAccept: string | undefined = req.query.get('accept');
      if (customAccept !== undefined) {
        const accept: string = decodeBase64Url(customAccept);
        if (accept.length > 0 && accept.length <= 1024) {
          upstreamHeaders.set('Accept', accept);
        }
      }
    }
    const range: string | undefined = req.headers.get('range');
    if (range !== undefined) {
      upstreamHeaders.set('Range', range);
    }
    // publicOnly 时禁止跟随重定向，避免自定义线路把代理当成内网跳板。
    const maxRedirects: number = strict ? 0 : 5;

    if (headOnly) {
      const result: UpstreamResult | null =
        await this.requestBuffered(target, 'HEAD', upstreamHeaders, null, 15000, maxRedirects);
      const headers: Map<string, string> = this.corsHeaders();
      if (result !== null) {
        if (strict && (isRedirectStatus(result.status) ||
          looksLikeMpegUrl(headerOf(result.headers, 'content-type', '')))) {
          await this.writeResponse(connection, 502, headers, new ArrayBuffer(0));
          return;
        }
        headers.set('Content-Type', headerOf(result.headers, 'content-type', 'video/mp2t'));
        headers.set('Accept-Ranges', 'bytes');
        const contentRange: string = headerOf(result.headers, 'content-range', '');
        if (contentRange.length > 0) {
          headers.set('Content-Range', contentRange);
        }
        const lengthText: string = headerOf(result.headers, 'content-length', '');
        const length: number = lengthText.length > 0 ? Number.parseInt(lengthText, 10) : 0;
        await this.writeResponse(connection, result.status, headers, new ArrayBuffer(0),
          Number.isNaN(length) || length < 0 ? 0 : length);
      } else {
        await this.writeResponse(connection, 502, headers, new ArrayBuffer(0));
      }
      return;
    }

    await this.streamUpstream(connection, target, upstreamHeaders, maxRedirects, strict);
  }

  private async handleStorage(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    const key: string = urlDecode(req.path.substring('/__panda/storage/'.length));
    if (!KEY_REGEX.test(key) || key === '.' || key.indexOf('..') >= 0) {
      await this.writeText(connection, 400, 'Invalid key');
      return;
    }
    const target: string = `${this.storageDir}/${key}.json`;
    if (req.method === 'GET') {
      try {
        let content: string;
        try {
          content = await fs.readText(target);
        } catch (err) {
          if ((err as BusinessError).code !== 13900002) {
            throw new Error((err as BusinessError).message);
          }
          // 异步读取可能碰上 PUT 删除旧文件、重命名临时文件的间隙，回到主线程后再确认。
          if (!fs.accessSync(target)) {
            await this.writeResponse(connection, 404, new Map<string, string>(), new ArrayBuffer(0));
            return;
          }
          content = await fs.readText(target);
        }
        const data: ArrayBuffer = utf8Encode(content);
        const headers: Map<string, string> = new Map<string, string>();
        headers.set('Content-Type', 'application/json; charset=utf-8');
        headers.set('Cache-Control', 'no-store');
        await this.writeResponse(connection, 200, headers, data);
      } catch (e) {
        Logger.warn(`storage read failed: ${(e as BusinessError).message}`);
        await this.writeResponse(connection, 500, new Map<string, string>(), new ArrayBuffer(0));
      }
      return;
    }
    if (req.method === 'PUT') {
      const tmp: string = `${target}.${this.generateSecret().substring(0, 8)}.tmp`;
      try {
        let file: fs.File | null = null;
        try {
          file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(file.fd, req.body);
          fs.fsyncSync(file.fd);
        } finally {
          if (file !== null) {
            fs.closeSync(file);
          }
        }
        // 先写临时文件再原子替换，崩溃时不会破坏已有记录。
        // HarmonyOS 的 renameSync 不会覆盖已存在的目标文件，需要先删除。
        if (fs.accessSync(target)) {
          fs.unlinkSync(target);
        }
        fs.renameSync(tmp, target);
        await this.writeResponse(connection, 204, new Map<string, string>(), new ArrayBuffer(0));
      } catch (e) {
        Logger.warn(`storage write failed: ${(e as BusinessError).message}`);
        try {
          if (fs.accessSync(tmp)) {
            fs.unlinkSync(tmp);
          }
        } catch (cleanupError) {
          // ignore
        }
        await this.writeText(connection, 500, 'Write failed');
      }
      return;
    }
    await this.writeText(connection, 405, 'Method Not Allowed');
  }

  private async handleNativeAction(connection: socket.TCPSocketConnection, req: HttpRequestData): Promise<void> {
    const name: string = req.path.substring('/__panda/native/'.length);
    const payload: string = utf8Decode(req.body);
    let result: string = '';
    if (this.nativeHandler !== null) {
      try {
        result = await this.nativeHandler(name, payload);
      } catch (e) {
        Logger.warn(`native action failed: ${(e as BusinessError).message}`);
        await this.writeJsonText(connection, 500, JSON.stringify({ error: (e as BusinessError).message }));
        return;
      }
    }
    if (result.length === 0) {
      await this.writeResponse(connection, 204, new Map<string, string>(), new ArrayBuffer(0));
      return;
    }
    await this.writeJsonText(connection, 200, result);
  }

  /** 通用请求：整体缓冲响应，返回真实状态码与响应头。 */
  private requestBuffered(target: string, method: string, headers: Map<string, string>, body: string | null,
    timeoutMs: number, maxRedirects: number = 5, maxBytes: number = -1): Promise<UpstreamResult | null> {
    return new Promise<UpstreamResult | null>((resolve: (value: UpstreamResult | null) => void) => {
      const client: http.HttpRequest = http.createHttp();
      const startedAt: number = Date.now();
      let chunks: ArrayBuffer = new ArrayBuffer(0);
      let upstreamHeaders: Map<string, string> = new Map<string, string>();
      let status: number = 0;
      let ended: boolean = false;
      let statusReady: boolean = false;
      let settled: boolean = false;

      const finish = (): void => {
        if (settled || !ended || !statusReady) {
          return;
        }
        settled = true;
        try {
          client.destroy();
        } catch (e) {
          // ignore
        }
        const elapsed: number = Date.now() - startedAt;
        if (elapsed > SLOW_PROXY_LOG_MS) {
          Logger.info(`[proxy] fetch ${this.hostOf(target)} ${method} status=${status} ` +
            `bytes=${chunks.byteLength} ${elapsed}ms`);
        }
        resolve({
          status: status > 0 ? status : 502,
          headers: upstreamHeaders,
          body: chunks
        });
      };

      const overflow = (): void => {
        if (settled) {
          return;
        }
        settled = true;
        try {
          client.destroy();
        } catch (e) {
          // ignore
        }
        resolve({
          status: 0,
          headers: upstreamHeaders,
          body: new ArrayBuffer(0),
          tooLarge: true
        });
      };

      client.on('headersReceive', (value: Object): void => {
        const record: Record<string, Object> = value as Record<string, Object>;
        const map: Map<string, string> = new Map<string, string>();
        const keys: Array<string> = Object.keys(record);
        for (let i = 0; i < keys.length; i++) {
          const raw: Object = record[keys[i]];
          map.set(keys[i].toLowerCase(), raw === undefined || raw === null ? '' : raw as string);
        }
        upstreamHeaders = map;
      });
      client.on('dataReceive', (chunk: ArrayBuffer): void => {
        if (settled) {
          return;
        }
        chunks = concatBytes(chunks, chunk);
        if (maxBytes >= 0 && chunks.byteLength > maxBytes) {
          overflow();
        }
      });
      client.on('dataEnd', (): void => {
        ended = true;
        finish();
        // 兜底：dataEnd 已到但 requestInStream 回调迟迟不返回状态码时，不再无限等待，
        // 否则 Promise 永不 resolve，连接与 HttpRequest 泄漏。
        setTimeout((): void => {
          if (!settled) {
            statusReady = true;
            finish();
          }
        }, 3000);
      });

      const options: http.HttpRequestOptions =
        this.buildOptions(method, headers, timeoutMs, body, maxRedirects);
      client.requestInStream(target, options, (err: BusinessError, code: number): void => {
        if (err) {
          if (!settled) {
            settled = true;
            try {
              client.destroy();
            } catch (e) {
              // ignore
            }
            Logger.info(`[proxy] fetch ${this.hostOf(target)} ${method} error=${err.code} ` +
              `${Date.now() - startedAt}ms`);
            resolve(null);
          }
          return;
        }
        status = code;
        statusReady = true;
        finish();
      });
    });
  }

  /**
   * 媒体流：响应头一到就发送真实状态码与长度（保留 206 / Content-Range），
   * 之后边收边发，不再受 8 MB 缓冲限制。
   */
  private async streamUpstream(connection: socket.TCPSocketConnection, target: string,
    headers: Map<string, string>, maxRedirects: number, publicOnly: boolean): Promise<void> {
    const client: http.HttpRequest = http.createHttp();
    const startedAt: number = Date.now();
    const targetHost: string = this.hostOf(target);
    const rangeTag: string = headers.get('Range') ?? '-';
    let firstHeaderMs: number = -1;
    let upstreamHeaders: Map<string, string> = new Map<string, string>();
    let buffered: ArrayBuffer = new ArrayBuffer(0);
    let headersSent: boolean = false;
    let headsKnown: boolean = false;
    let status: number = 0;
    let statusKnown: boolean = false;
    let ended: boolean = false;
    let finished: boolean = false;
    let settled: boolean = false;
    let resolveDone: (() => void) | null = null;
    let chain: Promise<void> = Promise.resolve();
    const done: Promise<void> = new Promise<void>((resolve: () => void) => {
      resolveDone = resolve;
    });

    const queue = (data: ArrayBuffer): Promise<void> => {
      chain = chain.then((): Promise<void> => this.sendRaw(connection, data)).catch((): void => {
        // 播放器中断后写失败属于正常情况。
      });
      return chain;
    };

    const settle = (): void => {
      if (!settled) {
        settled = true;
        if (resolveDone !== null) {
          resolveDone();
        }
      }
    };

    const responseHeaders = (): Map<string, string> => {
      const result: Map<string, string> = this.corsHeaders();
      result.set('Content-Type', headerOf(upstreamHeaders, 'content-type', 'video/mp2t'));
      result.set('Accept-Ranges', 'bytes');
      const contentRange: string = headerOf(upstreamHeaders, 'content-range', '');
      if (contentRange.length > 0) {
        result.set('Content-Range', contentRange);
      }
      result.set('Cache-Control', 'no-store');
      return result;
    };

    const fail = (): void => {
      if (finished) {
        return;
      }
      finished = true;
      headersSent = true;
      try {
        client.destroy();
      } catch (e) {
        // ignore
      }
      this.writeResponse(connection, 502, this.corsHeaders(), utf8Encode('Upstream segment error'))
        .then(settle).catch(settle);
    };

    const sendHead = (): void => {
      if (headersSent) {
        return;
      }
      headersSent = true;
      const lengthText: string = headerOf(upstreamHeaders, 'content-length', '');
      const parsed: number = lengthText.length > 0 ? Number.parseInt(lengthText, 10) : -1;
      const length: number = Number.isNaN(parsed) ? -1 : parsed;
      queue(this.buildHead(status > 0 ? status : 200, responseHeaders(), length));
      if (buffered.byteLength > 0) {
        const data: ArrayBuffer = buffered;
        buffered = new ArrayBuffer(0);
        queue(data);
      }
    };

    const startIfReady = (): void => {
      if (finished || headersSent) {
        return;
      }
      if (!statusKnown || !headsKnown) {
        return;
      }
      if (publicOnly) {
        const contentType: string = headerOf(upstreamHeaders, 'content-type', '');
        if (isRedirectStatus(status) || looksLikeMpegUrl(contentType)) {
          fail();
          return;
        }
      }
      sendHead();
    };

    const maybeSettle = (): void => {
      if (finished || settled || !ended) {
        return;
      }
      startIfReady();
      if (finished) {
        return;
      }
      // 部分设备上 dataEnd 会早于 requestInStream 的状态码回调触发，
      // 此时必须等回调拿到真实状态码（如 206）再发送响应头，否则会直接空响应。
      if (!headersSent) {
        return;
      }
      chain.then(settle).catch(settle);
    };

    client.on('headersReceive', (value: Object): void => {
      const record: Record<string, Object> = value as Record<string, Object>;
      const map: Map<string, string> = new Map<string, string>();
      const keys: Array<string> = Object.keys(record);
      for (let i = 0; i < keys.length; i++) {
        const raw: Object = record[keys[i]];
        map.set(keys[i].toLowerCase(), raw === undefined || raw === null ? '' : raw as string);
      }
      upstreamHeaders = map;
      headsKnown = true;
      if (firstHeaderMs < 0) {
        firstHeaderMs = Date.now() - startedAt;
      }
      startIfReady();
    });

    client.on('dataReceive', (chunk: ArrayBuffer): void => {
      if (finished) {
        return;
      }
      if (!headersSent) {
        if (!headsKnown) {
          headsKnown = true;
        }
        buffered = concatBytes(buffered, chunk);
        startIfReady();
        // 状态码迟迟未到时尽早开始透传：普通 GET 用 200，无副作用；
        // Range 请求则最多等 8 MB，尽量保留真实的 206。
        if (!headersSent) {
          const ranged: boolean = headers.has('Range');
          const threshold: number = ranged ? MEDIA_BUFFER_LIMIT : 256 * 1024;
          if (buffered.byteLength >= threshold) {
            sendHead();
          }
        }
        return;
      }
      queue(chunk);
    });

    client.on('dataEnd', (): void => {
      ended = true;
      // 无响应体（例如 204/304）时 headersReceive 可能不触发，这里补一次。
      headsKnown = true;
      maybeSettle();
      // 兜底：dataEnd 已到但 requestInStream 回调迟迟不返回状态码时，不再无限等待，
      // 以默认 200 发送已缓冲的数据并结束，否则连接与 HttpRequest 泄漏。
      setTimeout((): void => {
        if (!settled && !finished) {
          statusKnown = true;
          maybeSettle();
        }
      }, 3000);
    });

    const options: http.HttpRequestOptions = this.buildOptions('GET', headers, 60000, null, maxRedirects);
    client.requestInStream(target, options, (err: BusinessError, code: number): void => {
      if (err) {
        if (finished) {
          settle();
          return;
        }
        if (!headersSent) {
          Logger.info(`[proxy] seg ${targetHost} error=${err.code} range=${rangeTag} ` +
            `${Date.now() - startedAt}ms`);
          fail();
          return;
        }
        finished = true;
        ended = true;
        settle();
        return;
      }
      status = code;
      statusKnown = true;
      startIfReady();
      maybeSettle();
    });

    await done;
    await chain;
    try {
      client.destroy();
    } catch (e) {
      // ignore
    }
    const totalMs: number = Date.now() - startedAt;
    // 只在明显偏慢时记录，避免正常分片把 hilog 刷满。
    if (totalMs > SLOW_PROXY_LOG_MS || firstHeaderMs > SLOW_PROXY_LOG_MS) {
      Logger.info(`[proxy] seg ${targetHost} status=${status} range=${rangeTag} ` +
        `first=${firstHeaderMs}ms total=${totalMs}ms`);
    }
  }

  private buildOptions(method: string, headers: Map<string, string>, timeoutMs: number,
    body: string | null, maxRedirects: number = 5): http.HttpRequestOptions {
    const record: Record<string, string> = {};
    headers.forEach((value: string, key: string) => {
      if (key.toLowerCase() === 'accept-encoding') {
        return;
      }
      if (key.toLowerCase() === 'host' || key.toLowerCase() === 'connection') {
        return;
      }
      record[key] = value;
    });
    record['Accept-Encoding'] = 'identity';

    const options: http.HttpRequestOptions = {
      method: this.methodOf(method),
      header: record,
      usingCache: false,
      connectTimeout: timeoutMs,
      readTimeout: timeoutMs,
      maxRedirects: maxRedirects
    };
    if (body !== null) {
      options.extraData = body;
    }
    return options;
  }

  private methodOf(method: string): http.RequestMethod {
    switch (method.toUpperCase()) {
      case 'POST':
        return http.RequestMethod.POST;
      case 'PUT':
        return http.RequestMethod.PUT;
      case 'DELETE':
        return http.RequestMethod.DELETE;
      case 'HEAD':
        return http.RequestMethod.HEAD;
      case 'OPTIONS':
        return http.RequestMethod.OPTIONS;
      default:
        return http.RequestMethod.GET;
    }
  }

  private headersToJson(headers: Map<string, string>): string {
    const record: Record<string, string> = {};
    headers.forEach((value: string, key: string) => {
      record[key] = value;
    });
    return JSON.stringify(record);
  }

  private stringField(record: Record<string, Object>, key: string, fallback: string): string {
    const value: Object | undefined = record[key];
    if (value === undefined || value === null) {
      return fallback;
    }
    const text: string = value as string;
    return text.length > 0 ? text : fallback;
  }

  private numberField(record: Record<string, Object>, key: string, fallback: number): number {
    const value: Object | undefined = record[key];
    if (value === undefined || value === null) {
      return fallback;
    }
    const parsed: number = Number(value);
    return Number.isNaN(parsed) ? fallback : parsed;
  }

  private buildHead(status: number, headers: Map<string, string>, length: number): ArrayBuffer {
    let head: string = `HTTP/1.1 ${status} ${reasonPhrase(status)}\r\n`;
    headers.forEach((value: string, key: string) => {
      head += `${key}: ${value.replace(/[\r\n]/g, '')}\r\n`;
    });
    if (length >= 0) {
      head += `Content-Length: ${length}\r\n`;
    }
    head += 'Connection: close\r\n\r\n';
    return utf8Encode(head);
  }

  private async writeResponse(connection: socket.TCPSocketConnection, status: number, headers: Map<string, string>,
    body: ArrayBuffer, knownLength: number = -1): Promise<void> {
    const length: number = knownLength >= 0 ? knownLength : body.byteLength;
    const head: ArrayBuffer = this.buildHead(status, headers, length);
    if (body.byteLength > 0) {
      await this.sendRaw(connection, concatBytes(head, body));
    } else {
      await this.sendRaw(connection, head);
    }
  }

  private async writeText(connection: socket.TCPSocketConnection, status: number, message: string): Promise<void> {
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'text/plain; charset=utf-8');
    await this.writeResponse(connection, status, headers, utf8Encode(message));
  }

  private async writeJsonText(connection: socket.TCPSocketConnection, status: number, json: string): Promise<void> {
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/json; charset=utf-8');
    headers.set('Cache-Control', 'no-store');
    await this.writeResponse(connection, status, headers, utf8Encode(json));
  }

  private async sendRaw(connection: socket.TCPSocketConnection, data: ArrayBuffer): Promise<void> {
    const options: socket.TCPSendOptions = { data: data };
    await connection.send(options);
  }

  private closeQuietly(connection: socket.TCPSocketConnection): void {
    try {
      // 播放器/浏览器常先断开，close 报 2301100 属正常，不写日志避免刷屏。
      connection.close().catch((): void => {
      });
    } catch (e) {
      // ignore
    }
  }
}

