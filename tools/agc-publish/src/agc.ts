// AGC（应用市场）Connect API 公共能力：认证、应用 ID 查询与请求封装。
// 供 upload.ts（预览图上传）与 release-notes.ts（新版本特性写入）共用。
import { constants as cryptoConstants, sign } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { resolve } from 'node:path';
import type { Config } from './config.js';

/** 默认接口域名（中国站点） */
export const DEFAULT_DOMAIN = 'https://connect-api.cloud.huawei.com';

/** 服务账号 JWT 的固定 audience */
const DEFAULT_TOKEN_AUD = 'https://oauth-login.cloud.huawei.com/oauth2/v3/token';

/** 认证结果：后续请求统一附带的请求头与展示用名称 */
export interface AuthInfo {
  headers: Record<string, string>;
  label: string;
}

/** 判断值是否为普通对象（非 null、非数组） */
export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/** 读取非空环境变量，未设置或空白时返回 undefined */
export function envValue(name: string): string | undefined {
  const value = process.env[name];
  return value !== undefined && value.trim() !== '' ? value.trim() : undefined;
}

/** 读取 JSON 对象中的非空字符串字段，缺失时报错 */
export function requireString(record: Record<string, unknown>, key: string, context: string): string {
  const value = record[key];
  if (typeof value !== 'string' || value === '') {
    throw new Error(`${context}缺少有效字段：${key}`);
  }
  return value;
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
export async function fetchJson(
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
export async function resolveAuth(domain: string, config: Config): Promise<AuthInfo> {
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
export async function resolveAppId(domain: string, auth: AuthInfo, packageName: string): Promise<string> {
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
