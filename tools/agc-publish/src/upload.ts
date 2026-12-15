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
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DEFAULT_DOMAIN, envValue, fetchJson, isRecord, requireString, resolveAppId, resolveAuth } from './agc.js';
import type { AuthInfo } from './agc.js';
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
