// 新版本特性写入命令：把三语「新版本特性」文案写入 AGC 当前草稿版本并回读校验。
//   npm run release-notes -- <文案 JSON 路径> --dry-run  仅做本地校验并打印写入计划，不发起网络请求
//   npm run release-notes -- <文案 JSON 路径>            写入全部 AGC 语言并回读校验（不提交审核）
//
// 文案 JSON 格式：键为本地语言代码（与 config.json 的 upload.languages[].source 对应，当前为
// zh_Hans / zh_Hant / en），值为对应语言的纯文本新版本特性文案；同一本地语言对应的多个
// AGC 语言写入相同内容。
// 认证（二选一，推荐服务账号）与环境变量同 upload.ts：
//   缺省读取 config.json 的 upload.serviceAccountFile（默认 ~/.config/handysend/agc-service-account.json）
//   AGC_SERVICE_ACCOUNT_FILE                      覆盖服务账号凭证 JSON 路径
//   AGC_API_CLIENT_ID + AGC_API_CLIENT_SECRET     API 客户端凭证（显式设置时优先于缺省文件）
//   AGC_APP_ID / AGC_API_DOMAIN                   指定应用 ID / 覆盖接口域名
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { DEFAULT_DOMAIN, envValue, fetchJson, isRecord, resolveAppId, resolveAuth } from './agc.js';
import type { AuthInfo } from './agc.js';
import { loadConfig } from './config.js';
import type { Config } from './config.js';

/** 工具根目录：src/ 的上一级，config.json 应相对它解析 */
const toolRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');

/** AGC 新版本特性文案长度上限（字符） */
const MAX_NEW_FEATURES_CHARS = 1000;

/** 回读校验的尝试次数与间隔（毫秒） */
const VERIFY_ATTEMPTS = 3;
const VERIFY_INTERVAL_MS = 1000;

/** 单个 AGC 语言的目标文案 */
interface TargetEntry {
  /** 目标 AGC 语言代码 */
  lang: string;
  /** 文案来源的本地语言代码 */
  source: string;
  /** 纯文本新版本特性文案 */
  text: string;
}

/** 读取文案 JSON：键为本地语言代码，值为非空字符串 */
function loadReleaseNotes(file: string): Record<string, string> {
  let raw: string;
  try {
    raw = readFileSync(file, 'utf8');
  } catch {
    throw new Error(`无法读取文案文件：${file}`);
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new Error(`文案文件不是合法 JSON：${file}`);
  }
  if (!isRecord(parsed)) {
    throw new Error(`文案文件顶层应为 JSON 对象：${file}`);
  }
  const notes: Record<string, string> = {};
  for (const [key, value] of Object.entries(parsed)) {
    if (typeof value !== 'string' || value.trim() === '') {
      throw new Error(`文案字段 ${key} 应为非空字符串`);
    }
    notes[key] = value;
  }
  return notes;
}

/** 按 upload.languages 映射本地语言到 AGC 语言，并校验缺失/多余语言与长度上限 */
function buildEntries(config: Config, notes: Record<string, string>): TargetEntry[] {
  const sources = new Set(config.upload.languages.map((language) => language.source));
  for (const source of sources) {
    if (!Object.hasOwn(notes, source)) {
      throw new Error(`文案缺少语言：${source}`);
    }
  }
  for (const key of Object.keys(notes)) {
    if (!sources.has(key)) {
      throw new Error(`文案包含未知语言：${key}（可用语言：${[...sources].join('、')}）`);
    }
  }

  const entries: TargetEntry[] = [];
  for (const language of config.upload.languages) {
    const text = notes[language.source];
    if (text.length > MAX_NEW_FEATURES_CHARS) {
      throw new Error(
        `文案超出 AGC 长度上限：${language.source}（${text.length} 字符，上限 ${MAX_NEW_FEATURES_CHARS}）`,
      );
    }
    entries.push({ lang: language.lang, source: language.source, text });
  }
  return entries;
}

/** 打印 dry-run 写入计划 */
function printPlan(config: Config, entries: TargetEntry[], domain: string): void {
  console.log(`新版本特性写入计划（dry-run）：${config.upload.packageName} → ${domain}`);
  console.log(`共 ${entries.length} 个 AGC 语言：`);
  for (const entry of entries) {
    console.log(`  [${entry.lang}] 来源 ${entry.source}（${entry.text.length} 字符）`);
  }
  console.log('dry-run 完成：本地校验通过，未发起网络请求');
}

/** 查询应用语言信息；传入 lang 时仅查该语言 */
async function fetchLanguages(
  domain: string,
  auth: AuthInfo,
  appId: string,
  action: string,
  lang?: string,
): Promise<Record<string, unknown>[]> {
  const query = new URLSearchParams({ appId });
  if (lang !== undefined) {
    query.set('lang', lang);
  }
  const data = await fetchJson(
    `${domain}/api/publish/v3/app-info?${query.toString()}`,
    { method: 'GET', headers: auth.headers },
    action,
  );
  const languages = data.languages;
  if (!Array.isArray(languages)) {
    return [];
  }
  return languages.filter((item): item is Record<string, unknown> => isRecord(item));
}

/** 写入前检查目标语言是否存在，避免因缺少语言信息中途失败 */
async function ensureTargetsExist(
  domain: string,
  auth: AuthInfo,
  appId: string,
  entries: TargetEntry[],
): Promise<void> {
  const languages = await fetchLanguages(domain, auth, appId, '查询应用语言信息');
  const existing = new Set<string>();
  for (const language of languages) {
    if (typeof language.lang === 'string') {
      existing.add(language.lang);
    }
  }
  const missing = entries.filter((entry) => !existing.has(entry.lang)).map((entry) => entry.lang);
  if (missing.length > 0) {
    throw new Error(`AGC 应用缺少目标语言：${missing.join('、')}（请先在开发者中心创建对应语言信息）`);
  }
}

/**
 * 写入单个语言的新版本特性。
 * 新版本特性必须走 app-language-info 的扁平 body；走 app-info 写 newFeatures 会返回成功但不持久化。
 */
async function updateLanguageInfo(
  domain: string,
  auth: AuthInfo,
  appId: string,
  entry: TargetEntry,
): Promise<void> {
  const query = new URLSearchParams({ appId });
  await fetchJson(
    `${domain}/api/publish/v3/app-language-info?${query.toString()}`,
    {
      method: 'PUT',
      headers: { ...auth.headers, 'Content-Type': 'application/json' },
      body: JSON.stringify({ lang: entry.lang, newFeatures: entry.text }),
    },
    `写入新版本特性（${entry.lang}）`,
  );
}

/**
 * 回读校验单个语言的新版本特性与写入内容逐字一致。
 * 必须以服务端回读为准，不能只看接口返回 code=0。
 */
async function verifyLanguage(
  domain: string,
  auth: AuthInfo,
  appId: string,
  entry: TargetEntry,
): Promise<void> {
  let lastActual: string | undefined;
  for (let attempt = 1; attempt <= VERIFY_ATTEMPTS; attempt += 1) {
    const languages = await fetchLanguages(domain, auth, appId, `回读应用信息（${entry.lang}）`, entry.lang);
    const target = languages.find((language) => language.lang === entry.lang);
    const actual = target !== undefined && typeof target.newFeatures === 'string' ? target.newFeatures : undefined;
    if (actual === entry.text) {
      return;
    }
    lastActual = actual;
    if (attempt < VERIFY_ATTEMPTS) {
      await delay(VERIFY_INTERVAL_MS);
    }
  }
  throw new Error(
    `回读校验失败（${entry.lang}）：服务端 newFeatures 与写入内容不一致` +
      `（期望 ${entry.text.length} 字符，实际 ${lastActual?.length ?? 0} 字符）`,
  );
}

async function main(): Promise<void> {
  const argv = process.argv.slice(2);
  const dryRun = argv.includes('--dry-run');
  const positional = argv.filter((arg) => arg !== '--dry-run');
  const unknownArgs = positional.filter((arg) => arg.startsWith('--'));
  if (unknownArgs.length > 0) {
    throw new Error(`未知参数：${unknownArgs.join(' ')}（仅支持 --dry-run）`);
  }
  if (positional.length !== 1) {
    throw new Error('用法：npm run release-notes -- <文案 JSON 路径> [--dry-run]');
  }

  const file = resolve(positional[0]);
  const config = loadConfig(resolve(toolRoot, 'config.json'));
  const domain = (envValue('AGC_API_DOMAIN') ?? DEFAULT_DOMAIN).replace(/\/+$/, '');
  const notes = loadReleaseNotes(file);
  const entries = buildEntries(config, notes);

  if (dryRun) {
    printPlan(config, entries, domain);
    return;
  }

  console.log(`准备写入新版本特性（${entries.length} 个 AGC 语言）→ ${config.upload.packageName}（${domain}）`);
  const auth = await resolveAuth(domain, config);
  console.log(`认证方式：${auth.label}`);
  const appId = await resolveAppId(domain, auth, config.upload.packageName);
  console.log(`应用 ID：${appId}`);
  await ensureTargetsExist(domain, auth, appId, entries);
  console.log(`目标语言检查通过：${entries.map((entry) => entry.lang).join('、')}`);

  const completed: string[] = [];
  for (const entry of entries) {
    try {
      await updateLanguageInfo(domain, auth, appId, entry);
      await verifyLanguage(domain, auth, appId, entry);
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      const suffix = completed.length > 0 ? `（已完成写入并校验：${completed.join('、')}）` : '';
      throw new Error(`${message}${suffix}`);
    }
    completed.push(entry.lang);
    console.log(`  ${entry.lang} 已写入并回读校验通过（源 ${entry.source}，${entry.text.length} 字符）`);
  }

  console.log(`写入完成：已更新 ${entries.length} 个 AGC 语言的新版本特性（${completed.join('、')}）`);
  console.log('提示：仅写入应用信息（当前草稿版本的「新版本特性」），未自动提交审核；请在 HarmonyOS 开发者中心确认后提交审核。');
}

main().catch((err: unknown) => {
  const message = err instanceof Error ? err.message : String(err);
  console.error(`错误：${message}`);
  process.exit(1);
});
