// 应用市场预览图上传命令：把 output/ 下三端 × 全部语言的预览图上传到 AGC 并写入应用信息。
//   npm run upload -- --dry-run   仅做本地校验并打印上传计划，不发起网络请求
//   npm run upload                上传全部预览图并写入 AGC 应用信息（不自动提交审核）
//
// 认证（二选一，推荐服务账号）：
//   缺省读取 config.json 的 upload.serviceAccountFile（默认 ~/.config/handysend/agc-service-account.json）
//   AGC_SERVICE_ACCOUNT_FILE                      覆盖服务账号凭证 JSON 路径（key_id / private_key / sub_account）
//   AGC_API_CLIENT_ID + AGC_API_CLIENT_SECRET     API 客户端凭证（显式设置时优先于缺省文件）
// 可选环境变量：
//   AGC_APP_ID       直接指定应用 ID（缺省按 config.json 的 packageName 查询）
//   AGC_API_DOMAIN   覆盖接口域名（默认中国站点 https://connect-api.cloud.huawei.com）
import { createHash, constants as cryptoConstants, sign } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadConfig, outputPathFor, platformNames } from './config.js';
import type { Config, PlatformName, Size } from './config.js';

/** 工具根目录：src/ 的上一级，config.json、output/ 均相对它解析 */
const toolRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');

/** 端名称对应的中文标签，用于输出摘要 */
const PLATFORM_LABELS: Record<PlatformName, string> = {
  phone: '手机',
  tablet: '平板',
  pc: '2in1',
};

/** 默认接口域名（中国站点） */
const DEFAULT_DOMAIN = 'https://connect-api.cloud.huawei.com';

/** 服务账号 JWT 的固定 audience */
const DEFAULT_TOKEN_AUD = 'https://oauth-login.cloud.huawei.com/oauth2/v3/token';

/** AGC 应用介绍截图的单张大小上限（5MB）与张数范围（3–10 张） */
const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
const MIN_SHOTS = 3;
const MAX_SHOTS = 10;

/** PNG 文件签名 */
const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

/** 单张待上传预览图 */
interface UploadEntry {
  /** 目标 AGC 语言代码 */
  lang: string;
  /** 产物来源的本地语言代码 */
  source: string;
  platform: PlatformName;
  feature: string;
  file: string;
  bytes: number;
}

/** 该端实际上传的预览图序列：按 config.shots 顺序去掉该端的排除项 */
function shotsFor(config: Config, platform: PlatformName): string[] {
  const exclude = config.upload.platforms[platform].excludeShots ?? [];
  return config.shots.filter((feature) => !exclude.includes(feature));
}

/** 认证结果：后续请求统一附带的请求头与展示用名称 */
interface AuthInfo {
  headers: Record<string, string>;
  label: string;
}

/** 判断值是否为普通对象（非 null、非数组） */
function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/** 读取非空环境变量，未设置或空白时返回 undefined */
function envValue(name: string): string | undefined {
  const value = process.env[name];
  return value !== undefined && value.trim() !== '' ? value.trim() : undefined;
}

/** 读取 JSON 对象中的非空字符串字段，缺失时报错 */
function requireString(record: Record<string, unknown>, key: string, context: string): string {
  const value = record[key];
  if (typeof value !== 'string' || value === '') {
    throw new Error(`${context}缺少有效字段：${key}`);
  }
  return value;
}

/** 解析 PNG 宽高（IHDR 数据块固定位于文件头），非有效 PNG 时抛错 */
function readPngSize(buf: Buffer): Size {
  if (
    buf.length < 24 ||
    !buf.subarray(0, 8).equals(PNG_SIGNATURE) ||
    buf.subarray(12, 16).toString('ascii') !== 'IHDR'
  ) {
    throw new Error('不是有效的 PNG 文件');
  }
  return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
}

/**
 * 校验全部输出文件并生成上传清单。
 * 上传前一次性检查张数、文件存在性、PNG 尺寸与单张大小，任一失败即报错退出。
 */
function buildEntries(config: Config): UploadEntry[] {
  const shotCount = config.shots.length;
  if (shotCount < MIN_SHOTS || shotCount > MAX_SHOTS) {
    throw new Error(`预览图张数不符合 AGC 要求：当前 ${shotCount} 张，应为 ${MIN_SHOTS}–${MAX_SHOTS} 张`);
  }
  for (const platform of platformNames()) {
    const count = shotsFor(config, platform).length;
    if (count < MIN_SHOTS || count > MAX_SHOTS) {
      throw new Error(
        `预览图张数不符合 AGC 要求：${platform} 端实际上传 ${count} 张，应为 ${MIN_SHOTS}–${MAX_SHOTS} 张`,
      );
    }
  }

  const entries: UploadEntry[] = [];
  for (const language of config.upload.languages) {
    for (const platform of platformNames()) {
      const expected = config.platforms[platform].outputSize;
      for (const feature of shotsFor(config, platform)) {
        const file = resolve(toolRoot, outputPathFor(platform, language.source, feature));
        let buf: Buffer;
        try {
          buf = readFileSync(file);
        } catch {
          throw new Error(`缺少输出文件：${file}（请先运行 npm run generate 生成全部语言）`);
        }
        if (buf.length > MAX_IMAGE_BYTES) {
          throw new Error(`输出文件超过 5MB 上限：${file}（${buf.length} 字节）`);
        }
        let actual: Size;
        try {
          actual = readPngSize(buf);
        } catch (err) {
          const message = err instanceof Error ? err.message : String(err);
          throw new Error(`输出文件校验失败：${file}（${message}）`);
        }
        if (actual.width !== expected.width || actual.height !== expected.height) {
          throw new Error(
            `输出尺寸不符：${file} 为 ${actual.width}×${actual.height}，期望 ${expected.width}×${expected.height}`,
          );
        }
        entries.push({
          lang: language.lang,
          source: language.source,
          platform,
          feature,
          file,
          bytes: buf.length,
        });
      }
    }
  }
  return entries;
}

/** 组合错误详情：兼容 AGC 的 ret、OAuth 的 error 等错误响应结构 */
function describeApiError(data: Record<string, unknown>): string {
  const parts: string[] = [];
  if (typeof data.error === 'number') {
    parts.push(`error=${data.error}`);
  }
  if (typeof data.error_description === 'string' && data.error_description !== '') {
    parts.push(data.error_description);
  }
  if (typeof data.msg === 'string' && data.msg !== '') {
    parts.push(data.msg);
  }
  if (typeof data.code === 'number') {
    parts.push(`code=${data.code}`);
  }
  return parts.join(' ');
}

/** 发起 JSON 请求并统一处理网络错误、HTTP 错误与 AGC 的 ret.code */
async function fetchJson(
  url: string,
  init: RequestInit,
  action: string,
): Promise<Record<string, unknown>> {
  let res: Response;
  try {
    res = await fetch(url, init);
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    throw new Error(`${action}网络请求失败：${message}`);
  }
  const text = await res.text();
  let data: unknown;
  try {
    data = text === '' ? {} : JSON.parse(text);
  } catch {
    throw new Error(`${action}失败：HTTP ${res.status}，响应不是 JSON（${text.slice(0, 200)}）`);
  }
  if (!res.ok) {
    const detail = isRecord(data) ? describeApiError(data) : text.slice(0, 200);
    const hint = res.status === 403
      ? '（请检查凭证的角色权限，服务账号需为开发者级凭证且角色含账号持有者、管理员、APP管理员或运营）'
      : '';
    throw new Error(
      `${action}失败：HTTP ${res.status}${detail === '' ? '' : `（${detail}）`}${hint}`,
    );
  }
  if (!isRecord(data)) {
    throw new Error(`${action}失败：响应格式异常`);
  }
  const ret = data.ret;
  if (isRecord(ret) && typeof ret.code === 'number' && ret.code !== 0) {
    const msg = typeof ret.msg === 'string' ? ret.msg : '未知错误';
    throw new Error(`${action}失败：${msg}（code=${ret.code}）`);
  }
  return data;
}

/** 用服务账号私钥生成 PS256 JWT，作为 Service Account 方式的 Bearer 令牌 */
function createServiceAccountJwt(account: Record<string, unknown>): string {
  const context = '服务账号凭证';
  const keyId = requireString(account, 'key_id', context);
  const subAccount = requireString(account, 'sub_account', context);
  const privateKey = requireString(account, 'private_key', context);
  const aud = typeof account.token_uri === 'string' && account.token_uri !== ''
    ? account.token_uri
    : DEFAULT_TOKEN_AUD;

  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(JSON.stringify({ alg: 'PS256', typ: 'JWT', kid: keyId })).toString('base64url');
  const payload = Buffer.from(
    JSON.stringify({ aud, iss: subAccount, iat: now, exp: now + 3600 }),
  ).toString('base64url');
  const signingInput = `${header}.${payload}`;
  const signature = sign('sha256', Buffer.from(signingInput), {
    key: privateKey,
    padding: cryptoConstants.RSA_PKCS1_PSS_PADDING,
    saltLength: cryptoConstants.RSA_PSS_SALTLEN_DIGEST,
  }).toString('base64url');
  return `${signingInput}.${signature}`;
}

/** 展开路径开头的 ~ 为用户主目录，其余相对路径按当前工作目录解析 */
function expandHome(file: string): string {
  if (file === '~') {
    return homedir();
  }
  if (file.startsWith('~/')) {
    return resolve(homedir(), file.slice(2));
  }
  return resolve(file);
}

/** 读取并解析服务账号凭证，生成 Bearer JWT */
function serviceAccountAuth(absPath: string): AuthInfo {
  let raw: string;
  try {
    raw = readFileSync(absPath, 'utf8');
  } catch {
    throw new Error(`无法读取服务账号凭证：${absPath}`);
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new Error(`服务账号凭证不是合法 JSON：${absPath}`);
  }
  if (!isRecord(parsed)) {
    throw new Error(`服务账号凭证格式异常：${absPath}`);
  }
  let jwt: string;
  try {
    jwt = createServiceAccountJwt(parsed);
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    throw new Error(`服务账号凭证签名失败（${absPath}）：${message}`);
  }
  return { headers: { Authorization: `Bearer ${jwt}` }, label: '服务账号凭证' };
}

/**
 * 解析认证信息。优先级：显式 AGC_SERVICE_ACCOUNT_FILE → 显式 API 客户端 →
 * config.upload.serviceAccountFile 缺省服务账号文件。
 */
async function resolveAuth(domain: string, config: Config): Promise<AuthInfo> {
  const serviceAccountFile = envValue('AGC_SERVICE_ACCOUNT_FILE');
  if (serviceAccountFile !== undefined) {
    return serviceAccountAuth(expandHome(serviceAccountFile));
  }

  const clientId = envValue('AGC_API_CLIENT_ID');
  const clientSecret = envValue('AGC_API_CLIENT_SECRET');
  if (clientId !== undefined && clientSecret !== undefined) {
    const data = await fetchJson(
      `${domain}/api/oauth2/v1/token`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          grant_type: 'client_credentials',
          client_id: clientId,
          client_secret: clientSecret,
        }),
      },
      '获取访问令牌',
    );
    const token = data.access_token;
    if (typeof token !== 'string' || token === '') {
      const detail = describeApiError(data);
      throw new Error(`获取访问令牌失败${detail === '' ? '' : `：${detail}`}`);
    }
    return {
      headers: { Authorization: `Bearer ${token}`, client_id: clientId },
      label: 'API 客户端',
    };
  }

  const defaultFile = config.upload.serviceAccountFile;
  if (defaultFile !== undefined) {
    const absPath = expandHome(defaultFile);
    if (existsSync(absPath)) {
      return serviceAccountAuth(absPath);
    }
    throw new Error(
      `未找到缺省服务账号凭证：${absPath}` +
        '（可设置 AGC_SERVICE_ACCOUNT_FILE 指定其他路径，或设置 AGC_API_CLIENT_ID 与 AGC_API_CLIENT_SECRET）',
    );
  }

  throw new Error(
    '未配置 AGC 凭证：请设置 AGC_SERVICE_ACCOUNT_FILE（推荐），或同时设置 AGC_API_CLIENT_ID 与 AGC_API_CLIENT_SECRET',
  );
}

/** 确定应用 ID：优先环境变量，否则按包名向 AGC 查询 */
async function resolveAppId(domain: string, auth: AuthInfo, packageName: string): Promise<string> {
  const envAppId = envValue('AGC_APP_ID');
  if (envAppId !== undefined) {
    return envAppId;
  }
  const query = new URLSearchParams({ packageName, packageTypes: '7' });
  const data = await fetchJson(
    `${domain}/api/publish/v2/appid-list?${query.toString()}`,
    { method: 'GET', headers: auth.headers },
    '查询应用 ID',
  );
  // appid-list 按 packageName 查询，响应中 key 为应用名称、value 为应用 ID
  const appIds = data.appids;
  if (Array.isArray(appIds)) {
    for (const item of appIds) {
      if (isRecord(item) && typeof item.value === 'string' && item.value !== '') {
        return item.value;
      }
    }
  }
  throw new Error(`未找到包名 ${packageName} 对应的应用 ID（请确认应用包名与凭证所属账号，或通过 AGC_APP_ID 指定）`);
}

/** 上传单张预览图：获取上传地址 → PUT 文件内容 → 返回 objectId */
async function uploadEntry(
  domain: string,
  auth: AuthInfo,
  appId: string,
  entry: UploadEntry,
): Promise<string> {
  const label = `${entry.lang}/${entry.platform}/${entry.feature}.png`;
  const buf = readFileSync(entry.file);
  const sha256 = createHash('sha256').update(buf).digest('hex');
  const query = new URLSearchParams({
    appId,
    fileName: `${entry.platform}-${entry.lang}-${entry.feature}.png`,
    contentLength: String(buf.length),
    sha256,
  });
  const data = await fetchJson(
    `${domain}/api/publish/v2/upload-url/for-obs?${query.toString()}`,
    { method: 'GET', headers: auth.headers },
    `获取上传地址（${label}）`,
  );
  const info = data.urlInfo;
  if (!isRecord(info)) {
    throw new Error(`获取上传地址失败（${label}）：响应缺少 urlInfo`);
  }
  const uploadUrl = requireString(info, 'url', `获取上传地址（${label}）的 urlInfo`);
  const objectId = requireString(info, 'objectId', `获取上传地址（${label}）的 urlInfo`);
  const method = typeof info.method === 'string' && info.method !== '' ? info.method : 'PUT';

  // 按接口返回的鉴权请求头上传；Host 由 fetch 按上传地址自动生成，Content-Length 由 fetch 计算
  const headers: Record<string, string> = {};
  if (isRecord(info.headers)) {
    for (const [key, value] of Object.entries(info.headers)) {
      const lower = key.toLowerCase();
      if (typeof value === 'string' && lower !== 'host' && lower !== 'content-length') {
        headers[key] = value;
      }
    }
  }

  let res: Response;
  try {
    res = await fetch(uploadUrl, { method, headers, body: new Uint8Array(buf) });
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    throw new Error(`上传文件失败（${label}）：${message}`);
  }
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`上传文件失败（${label}）：HTTP ${res.status}（${text.slice(0, 200)}）`);
  }
  return objectId;
}

/** 写入应用文件信息：screenShotList 覆盖全部 AGC 语言 × 三端 × 该端预览图 */
async function updateScreenShots(
  domain: string,
  auth: AuthInfo,
  appId: string,
  body: Record<string, unknown>,
  shotCount: number,
): Promise<void> {
  const query = new URLSearchParams({ appId });
  await fetchJson(
    `${domain}/api/publish/v3/app-file-info?${query.toString()}`,
    {
      method: 'PUT',
      headers: { ...auth.headers, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    },
    '写入应用文件信息',
  );
  console.log(`应用信息写入完成：screenShotList 已包含 ${shotCount} 张预览图`);
}

/** 打印 dry-run 上传计划 */
function printPlan(config: Config, entries: UploadEntry[], domain: string): void {
  console.log(`上传计划（dry-run）：${config.upload.packageName} → ${domain}`);
  console.log(
    `共 ${entries.length} 张：${config.upload.languages.length} 种 AGC 语言 × ${platformNames().length} 端` +
      `（预览图顺序：${config.shots.join(' → ')}）`,
  );
  for (const language of config.upload.languages) {
    for (const platform of platformNames()) {
      const group = entries.filter((item) => item.lang === language.lang && item.platform === platform);
      const totalBytes = group.reduce((sum, item) => sum + item.bytes, 0);
      const uploadPlatform = config.upload.platforms[platform];
      const exclude = uploadPlatform.excludeShots ?? [];
      const excludeText = exclude.length > 0 ? `，排除 ${exclude.join('/')}` : '';
      console.log(
        `  [${language.lang} ${PLATFORM_LABELS[platform]}] ${group.length} 张，共 ${(totalBytes / 1024).toFixed(0)} KB` +
          `（源语言 ${language.source}，deviceType=${uploadPlatform.deviceType}，` +
          `showType=${uploadPlatform.showType}${excludeText}）`,
      );
    }
  }
  console.log('dry-run 完成：本地校验通过，未发起网络请求');
}

async function main(): Promise<void> {
  const argv = process.argv.slice(2);
  const dryRun = argv.includes('--dry-run');
  const unknownArgs = argv.filter((arg) => arg !== '--dry-run');
  if (unknownArgs.length > 0) {
    throw new Error(`未知参数：${unknownArgs.join(' ')}（仅支持 --dry-run）`);
  }

  const config = loadConfig(resolve(toolRoot, 'config.json'));
  const domain = (envValue('AGC_API_DOMAIN') ?? DEFAULT_DOMAIN).replace(/\/+$/, '');
  const entries = buildEntries(config);

  if (dryRun) {
    printPlan(config, entries, domain);
    return;
  }

  console.log(`准备上传 ${entries.length} 张预览图 → ${config.upload.packageName}（${domain}）`);
  const auth = await resolveAuth(domain, config);
  console.log(`认证方式：${auth.label}`);
  const appId = await resolveAppId(domain, auth, config.upload.packageName);
  console.log(`应用 ID：${appId}`);

  const uploaded: Record<string, Partial<Record<PlatformName, string[]>>> = {};
  for (const language of config.upload.languages) {
    const perLanguage: Partial<Record<PlatformName, string[]>> = {};
    uploaded[language.lang] = perLanguage;
    for (const platform of platformNames()) {
      const group = entries.filter((item) => item.lang === language.lang && item.platform === platform);
      const objectIds: string[] = [];
      for (const entry of group) {
        const objectId = await uploadEntry(domain, auth, appId, entry);
        objectIds.push(objectId);
        console.log(
          `  已上传 ${entry.lang}/${entry.platform}/${entry.feature}.png` +
            `（源 ${entry.source}，${entry.bytes} 字节）`,
        );
      }
      perLanguage[platform] = objectIds;
    }
  }

  const screenShotList = config.upload.languages.map((language) => ({
    lang: language.lang,
    fileInfoList: platformNames().map((platform) => {
      const uploadPlatform = config.upload.platforms[platform];
      return {
        deviceType: uploadPlatform.deviceType,
        objectIdList: uploaded[language.lang][platform] ?? [],
        showType: uploadPlatform.showType,
      };
    }),
  }));

  await updateScreenShots(domain, auth, appId, { screenShotList }, entries.length);
  console.log('提示：仅写入应用信息，未自动提交审核；请在 HarmonyOS 开发者中心确认后提交审核。');
}

main().catch((err: unknown) => {
  const message = err instanceof Error ? err.message : String(err);
  console.error(`错误：${message}`);
  process.exit(1);
});
