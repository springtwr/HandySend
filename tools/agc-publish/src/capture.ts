// 目标截图自动采集命令：在演示分支的 git worktree 上按三端 × 三语言截取 raw 截图。
//   npm run capture -- --platform phone --locale zh_Hans
// 依赖：已存在 demo/virtual-devices 分支的 worktree 并完成构建（或加 --build），本机有 hdc 与对应模拟器；
//      --build 使用 hvigorw，模拟器启停与电量通过 DevEco Studio 自带的 Emulator 工具完成。
// 采集完成后用 npm run generate 生成应用市场预览图。
import { spawn, spawnSync } from 'node:child_process';
import {
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, dirname, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadConfig, platformNames } from './config.js';
import type { Config, PlatformName } from './config.js';

/** 工具根目录：src/ 的上一级，config.json、raw/ 均相对它解析 */
const toolRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');

/** 仓库根目录：tools/agc-publish 的上两级，用于查询 git worktree 列表 */
const repoRoot = resolve(toolRoot, '../..');

/** 端名称对应的中文标签，用于输出摘要 */
const PLATFORM_LABELS: Record<PlatformName, string> = {
  phone: '手机',
  tablet: '平板',
  pc: '2in1',
};

/** 演示分支中的 LocalSend 首台设备别名（跨语言不变） */
const DEMO_DEVICE_ALIAS = '张三';

/** 演示分支中的 MTA 互传设备别名（跨语言不变） */
const DEMO_MTA_DEVICE_ALIAS = 'Leo';

/** 文件管理器中演示 PDF 的文件名（手机预置，平板/2in1 由脚本推送；跨语言不变） */
const DEMO_PDF_NAME = '欢迎使用华为文件管理.pdf';

/** 演示分支构建产物路径（相对演示 worktree 根目录） */
const DEMO_HAP_PATH = 'entry/build/default/outputs/default/entry-default-signed.hap';

/** 隐藏输入文本内容：仅用于让网页传输进入「有文件」状态，不直接出现在截图画面 */
const DEMO_STAGED_TEXT = 'HandySend';

/** 启动权限界面安静窗口（ms）：覆盖应用侧启动准备超时 3s + 引导展示延迟 0.3s 并留余量 */
const STARTUP_QUIET_MS = 5000;

/** 一次权限界面处理结果：是否处理了任一界面、是否已点击「开启所需权限」 */
interface PermissionPromptOutcome {
  handled: boolean;
  guideClicked: boolean;
}

/** 系统权限弹窗中允许按钮的候选文案（覆盖三种系统语言及常见变体） */
const ALLOW_BUTTON_TEXTS = [
  '允许',
  '允許',
  'Allow',
  '仅在使用期间允许',
  '僅使用期間允許',
  'While using the app',
  'Allow only while using the app',
];

/** 系统语言代码在系统参数中的期望前缀（persist.global.language） */
const SYSTEM_LOCALE_PREFIX: Record<string, string> = {
  zh_Hans: 'zh-Hans',
  zh_Hant: 'zh-Hant',
  en: 'en',
};

/** 某个应用语言下的界面固定文案映射（随应用/系统翻译改动时同步维护） */
interface LocaleTexts {
  mtaTab: string;
  deleteTask: string;
  tabSend: string;
  tabTasks: string;
  tabSettings: string;
  confirm: string;
  myPhone: string;
  filesBrowse: string;
  filesDocuments: string;
  share: string;
  shareAppLabel: string;
}

/** 各语言界面文案：键为 config.json 中 locales 声明的语言代码 */
const LOCALE_TEXTS: Record<string, LocaleTexts> = {
  zh_Hans: {
    mtaTab: '互传',
    deleteTask: '删除',
    tabSend: '发送',
    tabTasks: '任务',
    tabSettings: '设置',
    confirm: '确定',
    myPhone: '我的手机',
    filesBrowse: '浏览',
    filesDocuments: '文档',
    share: '分享',
    shareAppLabel: '便捷快传',
  },
  zh_Hant: {
    mtaTab: '互傳',
    deleteTask: '刪除',
    tabSend: '傳送',
    tabTasks: '任務',
    tabSettings: '設定',
    confirm: '確定',
    myPhone: '我的手機',
    filesBrowse: '瀏覽',
    filesDocuments: '文件',
    share: '分享',
    shareAppLabel: '便捷快傳',
  },
  en: {
    mtaTab: 'MTA',
    deleteTask: 'Delete',
    tabSend: 'Send',
    tabTasks: 'Tasks',
    tabSettings: 'Settings',
    confirm: 'OK',
    myPhone: 'My phone',
    filesBrowse: 'Browse',
    filesDocuments: 'Documents',
    share: 'Share',
    shareAppLabel: 'HandySend',
  },
};

/** 界面语言未知时用于识别页签标签的全部候选语言 */
const ALL_LOCALES = Object.keys(LOCALE_TEXTS);

/** 布局/查找返回的节点结构（uitest dumpLayout 输出） */
interface LayoutNode {
  id?: string;
  type?: string;
  text?: string;
  bounds?: number[];
  clickable?: boolean;
  checked?: boolean;
  children?: LayoutNode[];
}

/** 命令执行结果 */
interface CmdResult {
  status: number | null;
  stdout: string;
  stderr: string;
  error?: Error;
}

/** 命令执行选项 */
interface RunOptions {
  cwd?: string;
  timeoutMs?: number;
  env?: NodeJS.ProcessEnv;
}

/** 命令行参数（解析为强类型） */
interface CliOptions {
  platforms: PlatformName[];
  locales: string[];
  features: string[];
  rawDir: string;
  demoDir: string | undefined;
  build: boolean;
  startEmulators: boolean;
  keepEmulators: boolean;
}

/** 单次采集上下文 */
interface CaptureContext {
  config: Config;
  demoDir: string;
  rawDir: string;
  platform: PlatformName;
  deviceName: string;
  serial: string;
  driver: Driver;
  screen: { width: number; height: number };
  mtaWarningsHandled: boolean;
  permissionsHandled: boolean;
  systemPrepared: boolean;
}

/** 判断值是否为普通对象 */
function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/** 同步等待（脚本为串行流程，使用 Atomics.wait 避免异步编排） */
function sleep(ms: number): void {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

/** 最近一次计时采样时间（CAPTURE_TIMING=1 时输出各阶段耗时） */
let lastTimingTick = Date.now();

/** 输出上一阶段耗时，便于定位慢步骤（默认不输出） */
function mark(label: string): void {
  const now = Date.now();
  if (process.env.CAPTURE_TIMING === '1') {
    console.log(`  [耗时] ${label} ${now - lastTimingTick} ms`);
  }
  lastTimingTick = now;
}

/** 执行外部命令并捕获输出 */
function runCmd(file: string, args: string[], options: RunOptions = {}): CmdResult {
  const res = spawnSync(file, args, {
    cwd: options.cwd,
    env: options.env,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 60000,
    maxBuffer: 32 * 1024 * 1024,
  });
  return {
    status: res.status,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    error: res.error,
  };
}

/** 执行外部命令，失败时抛出带命令与末尾输出的错误 */
function runChecked(file: string, args: string[], label: string, options: RunOptions = {}): string {
  const res = runCmd(file, args, options);
  if (res.error !== undefined || res.status !== 0) {
    const detail = `${res.stderr}\n${res.stdout}\n${res.error?.message ?? ''}`
      .trim()
      .split('\n')
      .slice(-10)
      .join('\n');
    throw new Error(`${label}失败（退出码 ${String(res.status)}）：${detail}`);
  }
  return res.stdout;
}

/** 调用 hdc shell */
function hdcShell(serial: string, args: string[], label: string, options: RunOptions = {}): string {
  return runChecked('hdc', ['-t', serial, 'shell', ...args], label, options);
}

/** 从 PATH 中查找可执行文件的绝对路径 */
function findInPath(name: string): string | undefined {
  for (const dir of (process.env.PATH ?? '').split(delimiter)) {
    if (dir === '') {
      continue;
    }
    const candidate = resolve(dir, name);
    if (existsSync(candidate)) {
      return candidate;
    }
  }
  return undefined;
}

/** 返回 DevEco Studio 安装目录下的 Emulator 可执行文件（兼容 Studio 与 CLT 目录结构） */
function emulatorPathIn(root: string): string | undefined {
  const name = process.platform === 'win32' ? 'Emulator.exe' : 'Emulator';
  for (const candidate of [resolve(root, 'tools', 'emulator', name), resolve(root, 'emulator', name)]) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }
  return undefined;
}

/** 解析 DevEco Studio / CLT 安装根目录（用于 Emulator 与 hvigorw） */
function resolveDevEcoRoot(): string | undefined {
  const envRoots = [
    process.env.DEVECO_CLI_STUDIO_PATH,
    process.env.DEVECO_CLI_CLT_PATH,
    process.env.DEVECO_HOME,
    process.env.DEVECO_PATH,
  ];
  for (const value of envRoots) {
    if (value === undefined || value.trim() === '') {
      continue;
    }
    const root = resolve(value.trim());
    if (emulatorPathIn(root) !== undefined) {
      return root;
    }
  }
  // 环境变量缺失时从 PATH 中 hdc 的真实路径反推：<DevEco>/sdk/default/openharmony/toolchains/hdc
  const hdc = findInPath('hdc');
  if (hdc !== undefined) {
    let real = hdc;
    try {
      real = realpathSync(hdc);
    } catch {
      // 无法解析真实路径时按原路径判断
    }
    const marker = `${sep}sdk${sep}`;
    const index = real.indexOf(marker);
    if (index > 0) {
      const root = real.slice(0, index);
      if (emulatorPathIn(root) !== undefined) {
        return root;
      }
    }
  }
  return undefined;
}

/** 获取 Emulator 可执行文件及运行所需环境变量 */
function emulatorRuntime(): { bin: string; env: NodeJS.ProcessEnv } {
  const root = resolveDevEcoRoot();
  if (root === undefined) {
    throw new Error('未找到 DevEco Studio 安装目录（需要 Emulator 工具），请设置 DEVECO_HOME 或 DEVECO_CLI_STUDIO_PATH');
  }
  const bin = emulatorPathIn(root);
  if (bin === undefined) {
    throw new Error(`未在 DevEco Studio 目录中找到 Emulator：${root}`);
  }
  return { bin, env: { ...process.env, DEVECO_SDK_HOME: resolve(root, 'sdk') } };
}

/** 判断进程是否仍在运行 */
function isProcessAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/** 设备命名相关系统参数（按优先级解析显示名） */
const DEVICE_NAME_PARAMS = [
  'ohos.qemu.hvd.name',
  'const.product.name',
  'const.product.model',
  'const.product.brand',
  'const.product.devicetype',
  'const.build.product',
];

/** 过滤 param get 的错误输出并提取参数值 */
function parseParamValue(output: string): string | undefined {
  const lines = output
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line !== '');
  if (lines.length === 0) {
    return undefined;
  }
  const value = lines[lines.length - 1];
  if (/\[fail\]|\bfail!|not found|permission denied|device unauthorized/i.test(value)) {
    return undefined;
  }
  const eq = value.indexOf('=');
  return (eq === -1 ? value : value.slice(eq + 1)).trim() || undefined;
}

/** 批量读取设备参数，失败时回退逐个读取 */
function readDeviceParams(serial: string): Map<string, string> {
  const params = new Map<string, string>();
  const delimiterText = '__HANDSEND_PARAM_DELIM__';
  const command =
    `${DEVICE_NAME_PARAMS.map((key) => `param get ${key}`).join(`; echo ${delimiterText}; `)}; echo ${delimiterText}`;
  const batch = runCmd('hdc', ['-t', serial, 'shell', command], { timeoutMs: 15000 });
  if (batch.status === 0) {
    const parts = batch.stdout.split(delimiterText);
    for (let i = 0; i < DEVICE_NAME_PARAMS.length; i++) {
      const value = parseParamValue(parts[i] ?? '');
      if (value !== undefined) {
        params.set(DEVICE_NAME_PARAMS[i], value);
      }
    }
  }
  if (params.size > 0) {
    return params;
  }
  for (const key of DEVICE_NAME_PARAMS) {
    const result = runCmd('hdc', ['-t', serial, 'shell', 'param', 'get', key], { timeoutMs: 10000 });
    if (result.status !== 0) {
      continue;
    }
    const value = parseParamValue(result.stdout);
    if (value !== undefined) {
      params.set(key, value);
    }
  }
  return params;
}

/** 按 hdc 设备参数解析显示名（命名优先级与 DevEco Studio 一致） */
function extractDeviceDisplayName(params: Map<string, string>): string | undefined {
  const hvd = params.get('ohos.qemu.hvd.name');
  if (hvd !== undefined && hvd !== '') {
    return hvd;
  }
  const productName = params.get('const.product.name');
  if (productName !== undefined && productName !== '' && productName !== 'emulator') {
    return productName;
  }
  const model = params.get('const.product.model');
  if (model !== undefined && model !== '' && model !== 'emulator') {
    const brand = params.get('const.product.brand')?.trim() ?? '';
    if (brand !== '') {
      const prefix = new RegExp(`^${brand.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(\\s+|[-_]+)?`, 'i');
      const stripped = model.replace(prefix, '').trim();
      return stripped === '' ? model : stripped;
    }
    return model;
  }
  const buildProduct = params.get('const.build.product');
  if (buildProduct !== undefined && buildProduct !== '' && buildProduct !== 'emulator') {
    return buildProduct;
  }
  return undefined;
}

/** 列出当前 hdc 可用的设备（名称 + 序列号） */
function listDevices(): Array<{ name: string; serial: string }> {
  const targets = runCmd('hdc', ['list', 'targets'], { timeoutMs: 30000 });
  if (targets.status !== 0) {
    return [];
  }
  const devices: Array<{ name: string; serial: string }> = [];
  for (const line of targets.stdout.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed === '' || trimmed.startsWith('[Empty]')) {
      continue;
    }
    const parts = trimmed.split(/\s+/);
    const serial = parts[0];
    if (serial === undefined || serial === '' || serial.startsWith('[Empty]')) {
      continue;
    }
    const status = parts.length >= 2 ? parts[1] : 'device';
    if (status.toLowerCase() === 'unauthorized') {
      continue;
    }
    const name = extractDeviceDisplayName(readDeviceParams(serial)) ?? serial;
    devices.push({ name, serial });
  }
  return devices;
}

/** 模拟器实例信息（Emulator -list -details 输出） */
interface EmulatorInstance {
  name: string;
  isRunning: boolean;
  isHotBoot: boolean;
  instancePath?: string;
  imageRoot?: string;
}

/** 解析 Emulator -list -details 的 JSON 输出 */
function parseEmulatorList(out: string): EmulatorInstance[] {
  let parsed: unknown;
  try {
    parsed = JSON.parse(out);
  } catch {
    throw new Error('模拟器列表输出不是合法 JSON');
  }
  if (!Array.isArray(parsed)) {
    throw new Error('模拟器列表格式异常');
  }
  const list: EmulatorInstance[] = [];
  for (const item of parsed) {
    if (!isRecord(item) || typeof item.name !== 'string' || item.name === '') {
      continue;
    }
    const instance: EmulatorInstance = {
      name: item.name,
      isRunning: item.isRunning === true || String(item.isRunning).toLowerCase() === 'true',
      isHotBoot: item.isHotBoot === true || String(item.isHotBoot).toLowerCase() === 'true',
    };
    if (typeof item.instancePath === 'string' && item.instancePath !== '') {
      instance.instancePath = item.instancePath;
    }
    if (typeof item.imageRoot === 'string' && item.imageRoot !== '') {
      instance.imageRoot = item.imageRoot;
    }
    list.push(instance);
  }
  return list;
}

/** 列出本机模拟器实例 */
function listEmulators(bin: string, env: NodeJS.ProcessEnv): EmulatorInstance[] {
  const out = runChecked(bin, ['-list', '-details'], '查询模拟器列表', { timeoutMs: 30000, env });
  return parseEmulatorList(out);
}

/** 启动模拟器实例并等待其出现在 hdc 设备列表 */
function startEmulator(name: string): void {
  const { bin, env } = emulatorRuntime();
  const instance = listEmulators(bin, env).find((item) => item.name === name);
  if (instance === undefined) {
    throw new Error(`未找到模拟器实例：${name}`);
  }
  if (instance.isRunning || listDevices().some((item) => item.name === name)) {
    console.log(`模拟器已在运行：${name}`);
    return;
  }
  const bootMode = instance.isHotBoot ? 'snapshot' : 'coldboot';
  const attempts: string[][] = [['-start', name, '-bootmode', bootMode, '-noWindow']];
  if (instance.instancePath !== undefined) {
    const args = ['-hvd', name, '-path', dirname(resolve(instance.instancePath))];
    if (instance.imageRoot !== undefined) {
      args.push('-imageRoot', instance.imageRoot);
    }
    args.push('-bootmode', bootMode, '-noWindow');
    attempts.push(args);
  }
  const errors: string[] = [];
  for (let attempt = 0; attempt < attempts.length; attempt++) {
    const args = attempts[attempt];
    const logPath = resolve(tmpdir(), `handysend_capture_emulator_${process.pid}_${attempt}.log`);
    const fd = openSync(logPath, 'w');
    const child = spawn(bin, args, {
      detached: true,
      stdio: ['ignore', 'ignore', fd],
      env,
      windowsHide: true,
    });
    closeSync(fd);
    child.unref();
    const pid = child.pid;
    const deadline = Date.now() + 120000;
    let started = false;
    while (Date.now() < deadline) {
      if (listDevices().some((item) => item.name === name)) {
        started = true;
        break;
      }
      if (pid === undefined || !isProcessAlive(pid)) {
        break;
      }
      sleep(1500);
    }
    if (started) {
      rmSync(logPath, { force: true });
      return;
    }
    let detail = '';
    try {
      detail = readFileSync(logPath, 'utf8').trim().split('\n').slice(-5).join('\n');
    } catch {
      // 忽略日志读取失败
    }
    rmSync(logPath, { force: true });
    if (pid !== undefined && isProcessAlive(pid)) {
      try {
        process.kill(pid, 'SIGTERM');
      } catch {
        // 忽略进程退出失败
      }
    }
    errors.push(`${args.join(' ')}${detail === '' ? '' : `：${detail}`}`);
  }
  throw new Error(`启动模拟器失败：${name}（${errors.join('；')}）`);
}

/** 停止模拟器实例并等待其从 hdc 设备列表消失 */
function stopEmulator(name: string): void {
  if (!listDevices().some((item) => item.name === name)) {
    console.log(`模拟器未运行：${name}`);
    return;
  }
  const { bin, env } = emulatorRuntime();
  runChecked(bin, ['-stop', name], '停止模拟器', { timeoutMs: 60000, env });
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) {
    if (!listDevices().some((item) => item.name === name)) {
      return;
    }
    sleep(1500);
  }
  console.warn(`模拟器停止信号已发送，但仍出现在 hdc 设备列表中：${name}`);
}

/** 设置运行中模拟器的电量与充电状态 */
function setEmulatorBattery(name: string, level: number, charging: boolean): void {
  const { bin, env } = emulatorRuntime();
  runChecked(bin, ['-instance', name, '-batteryStatus', charging ? '1' : '0'], '设置模拟器充电状态', {
    timeoutMs: 15000,
    env,
  });
  runChecked(bin, ['-instance', name, '-battery', String(level)], '设置模拟器电量', {
    timeoutMs: 15000,
    env,
  });
}

/** 节点中心坐标 */
function nodeCenter(node: LayoutNode): { x: number; y: number } {
  if (node.bounds === undefined || node.bounds.length < 4) {
    throw new Error('目标节点缺少坐标边界');
  }
  const [x1, y1, x2, y2] = node.bounds;
  return { x: Math.round((x1 + x2) / 2), y: Math.round((y1 + y2) / 2) };
}

/** 深度优先遍历布局树并收集满足条件的首个节点 */
function findNode(root: LayoutNode | LayoutNode[], predicate: (node: LayoutNode) => boolean): LayoutNode | undefined {
  const nodes = Array.isArray(root) ? root : [root];
  for (const node of nodes) {
    if (predicate(node)) {
      return node;
    }
    if (node.children !== undefined) {
      const found = findNode(node.children, predicate);
      if (found !== undefined) {
        return found;
      }
    }
  }
  return undefined;
}

/** 收集布局树中的全部文本 */
function collectTexts(root: LayoutNode | LayoutNode[], out: string[]): void {
  const nodes = Array.isArray(root) ? root : [root];
  for (const node of nodes) {
    if (typeof node.text === 'string' && node.text !== '') {
      out.push(node.text);
    }
    if (node.children !== undefined) {
      collectTexts(node.children, out);
    }
  }
}

/** 原始布局节点（uitest dumpLayout -p 输出） */
interface RawLayoutNode {
  attributes?: Record<string, string>;
  children?: RawLayoutNode[];
}

/** 解析原始布局中的 bounds 字符串（形如 "[x,y][x,y]"） */
function parseBoundsString(value: unknown): number[] | undefined {
  if (typeof value !== 'string') {
    return undefined;
  }
  const nums = value.match(/-?\d+/g);
  if (nums === null || nums.length < 4) {
    return undefined;
  }
  return [Number(nums[0]), Number(nums[1]), Number(nums[2]), Number(nums[3])];
}

/** 将原始布局节点转换为脚本使用的简化结构 */
function convertRawNode(raw: RawLayoutNode): LayoutNode {
  const attrs = raw.attributes ?? {};
  const node: LayoutNode = {
    id: attrs.id !== undefined && attrs.id !== '' ? attrs.id : undefined,
    type: attrs.type !== undefined && attrs.type !== '' ? attrs.type : undefined,
    text: attrs.originalText || attrs.text || undefined,
    bounds: parseBoundsString(attrs.bounds),
    clickable: attrs.clickable === 'true' ? true : attrs.clickable === 'false' ? false : undefined,
    checked: attrs.checked === 'true',
  };
  if (raw.children !== undefined) {
    node.children = raw.children.map(convertRawNode);
  }
  return node;
}

/** 简化选择器（覆盖脚本用到的 id/text 相等、前缀、包含与下标形式） */
interface ParsedSelector {
  key: string;
  op: string;
  value: string;
  index: number;
}

/** 解析选择器字符串 */
function parseSelector(selector: string): ParsedSelector {
  let base = selector;
  let index = 0;
  const idxMatch = selector.match(/^(.*)\[(-?\d+)\]$/);
  if (idxMatch !== null) {
    base = idxMatch[1];
    index = Number(idxMatch[2]);
  }
  const match = base.match(/^([A-Za-z]+)(\^=|\*=|=)(.*)$/);
  if (match === null) {
    throw new Error(`不支持的选择器：${selector}`);
  }
  return {
    key: match[1],
    op: match[2],
    value: match[3],
    index
  };
}

/** 判断节点是否命中解析后的选择器 */
function matchesSelector(node: LayoutNode, parsed: ParsedSelector): boolean {
  const actual =
    parsed.key === 'id' ? node.id :
      parsed.key === 'text' ? node.text :
        undefined;
  if (actual === undefined) {
    return false;
  }
  if (parsed.op === '=') {
    return actual === parsed.value;
  }
  if (parsed.op === '^=') {
    return actual.startsWith(parsed.value);
  }
  if (parsed.op === '*=') {
    return actual.includes(parsed.value);
  }
  return false;
}

/** 在布局树中按选择器查找节点（支持下标） */
function findSelected(root: LayoutNode | LayoutNode[], parsed: ParsedSelector): LayoutNode | undefined {
  const matched: LayoutNode[] = [];
  const walk = (node: LayoutNode | LayoutNode[]): void => {
    const nodes = Array.isArray(node) ? node : [node];
    for (const item of nodes) {
      if (matchesSelector(item, parsed)) {
        matched.push(item);
      }
      if (item.children !== undefined) {
        walk(item.children);
      }
    }
  };
  walk(root);
  if (matched.length === 0) {
    return undefined;
  }
  const idx = parsed.index < 0 ? matched.length + parsed.index : parsed.index;
  return matched[idx];
}

/** UI 驱动封装：直接经 hdc/uitest 完成布局抓取、点击、输入、滑动与截图，减少进程启动开销 */
class Driver {
  readonly deviceName: string;
  readonly serial: string;
  private cache: { time: number; roots: LayoutNode[] } | undefined;

  constructor(deviceName: string, serial: string) {
    this.deviceName = deviceName;
    this.serial = serial;
  }

  /** 使布局缓存失效（任何会改变界面的操作后调用） */
  private invalidate(): void {
    this.cache = undefined;
  }

  /** 直接调用 uitest dumpLayout 并拉回解析，返回简化布局树 */
  private dumpRawLayout(): LayoutNode[] {
    const remote = `/data/local/tmp/handysend_capture_${process.pid}.json`;
    const local = resolve(tmpdir(), `handysend_capture_layout_${process.pid}.json`);
    hdcShell(this.serial, [`uitest dumpLayout -p ${remote}`], '读取界面布局', { timeoutMs: 15000 });
    rmSync(local, { force: true });
    runChecked('hdc', ['-t', this.serial, 'file', 'recv', remote, local], '拉取界面布局', { timeoutMs: 15000 });
    let raw: unknown;
    try {
      raw = JSON.parse(readFileSync(local, 'utf8'));
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      throw new Error(`解析界面布局失败：${message}`);
    }
    const list = Array.isArray(raw) ? raw : [raw];
    return list.map((item) => convertRawNode(item as RawLayoutNode));
  }

  /** 读取当前界面布局（默认 250ms 内复用缓存；force 强制刷新） */
  layout(force = false): LayoutNode[] {
    if (!force && this.cache !== undefined && Date.now() - this.cache.time < 250) {
      return this.cache.roots;
    }
    const roots = this.dumpRawLayout();
    this.cache = { time: Date.now(), roots };
    return roots;
  }

  /** 按选择器查找元素（支持等待出现），未找到返回 undefined */
  find(selector: string, timeoutMs = 4000): LayoutNode | undefined {
    const parsed = parseSelector(selector);
    const deadline = Date.now() + timeoutMs;
    let first = true;
    for (;; ) {
      const roots = this.layout(!first);
      const match = findSelected(roots, parsed);
      if (match !== undefined) {
        return match;
      }
      if (Date.now() >= deadline) {
        return undefined;
      }
      first = false;
      sleep(Math.min(120, Math.max(20, deadline - Date.now())));
    }
  }

  /** 点击坐标（直接走 uitest 注入） */
  click(x: number, y: number): void {
    hdcShell(this.serial, ['uitest', 'uiInput', 'click', String(x), String(y)], '点击');
    this.invalidate();
  }

  /** 点击节点中心 */
  clickNode(node: LayoutNode): void {
    const { x, y } = nodeCenter(node);
    this.click(x, y);
  }

  /** 查找并点击选择器命中的元素，未找到抛错 */
  clickSelector(selector: string, timeoutMs = 5000): LayoutNode {
    const node = this.find(selector, timeoutMs);
    if (node === undefined) {
      throw new Error(`未找到元素：${selector}（${this.deviceName}）`);
    }
    this.clickNode(node);
    return node;
  }

  /** 按 id 点击 */
  clickId(id: string, timeoutMs = 5000): LayoutNode {
    return this.clickSelector(`id=${id}`, timeoutMs);
  }

  /** 按文本前缀查找并点击（用于带角标的页签标签） */
  clickPrefix(prefix: string, timeoutMs = 5000): LayoutNode {
    return this.clickSelector(`text^=${prefix}[0]`, timeoutMs);
  }

  /** 长按坐标 */
  longClick(x: number, y: number): void {
    hdcShell(this.serial, ['uitest', 'uiInput', 'longClick', String(x), String(y)], '长按');
    this.invalidate();
  }

  /** 向当前已聚焦的输入框输入文本（Base64 避免 shell 特殊字符被解释） */
  inputText(text: string): void {
    const encoded = Buffer.from(text, 'utf8').toString('base64');
    const quoted = `"$(printf '%s' '${encoded}' | base64 -d)"`;
    hdcShell(this.serial, [`uitest uiInput text ${quoted}`], '输入文本');
    this.invalidate();
  }

  /** 滑动手势 */
  swipe(x1: number, y1: number, x2: number, y2: number): void {
    hdcShell(
      this.serial,
      ['uitest', 'uiInput', 'swipe', String(x1), String(y1), String(x2), String(y2)],
      '滑动手势',
    );
    this.invalidate();
  }

  /** 注入系统按键（Back/Home/Power） */
  keyEvent(name: string): void {
    hdcShell(this.serial, ['uitest', 'uiInput', 'keyEvent', name], `按键 ${name}`);
    this.invalidate();
  }

  /** 截图并原子替换目标文件（uitest screenCap 输出 PNG 数据） */
  screenshot(finalPath: string): void {
    mkdirSync(dirname(finalPath), { recursive: true });
    const remote = `/data/local/tmp/handysend_capture_${process.pid}.jpeg`;
    const tmpPath = `${finalPath}.capture-tmp.png`;
    rmSync(tmpPath, { force: true });
    hdcShell(
      this.serial,
      [`rm -f ${remote} && uitest screenCap -p ${remote}`],
      '设备截图',
      { timeoutMs: 15000 },
    );
    runChecked('hdc', ['-t', this.serial, 'file', 'recv', remote, tmpPath], '拉取截图', { timeoutMs: 15000 });
    // POSIX 上 rename 原子覆盖目标；Windows 不允许覆盖已存在文件，先删除
    if (process.platform === 'win32') {
      rmSync(finalPath, { force: true });
    }
    renameSync(tmpPath, finalPath);
  }
}

/** 等待设备出现在设备列表中，返回其序列号 */
function waitForDevice(name: string, timeoutMs: number): string | undefined {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const found = listDevices().find((item) => item.name === name);
    if (found !== undefined) {
      return found.serial;
    }
    sleep(1500);
  }
  return undefined;
}

/** 判断当前是否为某个页面的标题栏返回按钮 */
function findBackButton(driver: Driver): LayoutNode | undefined {
  const roots = driver.layout();
  const titleBar = findNode(roots, (node) => node.type === 'HdsTitleBar');
  if (titleBar === undefined || titleBar.children === undefined) {
    return undefined;
  }
  return findNode(
    titleBar.children,
    (node) => node.type === 'Button' && node.clickable === true && node.bounds !== undefined,
  );
}

/** 点击标题栏返回按钮 */
function clickBack(driver: Driver): void {
  const button = findBackButton(driver);
  if (button === undefined) {
    throw new Error('未找到标题栏返回按钮');
  }
  driver.clickNode(button);
}

/**
 * 处理首次启动权限引导与系统权限弹窗：按需点击「开启所需权限」并依次允许系统权限，
 * 返回是否处理了任一界面。allowGuideClick=false 时只处理后续系统权限弹窗，避免重复点击正在关闭的引导半屏。
 */
function handleStartupPermissionPrompts(driver: Driver, allowGuideClick: boolean = true): PermissionPromptOutcome {
  let handled = false;
  let guideClicked = false;
  for (let i = 0; i < 8; i++) {
    if (allowGuideClick && !guideClicked) {
      const guideEnable = driver.find('id=permission_guide_enable_button', 200);
      if (guideEnable !== undefined) {
        driver.clickNode(guideEnable);
        guideClicked = true;
        handled = true;
        sleep(300);
        continue;
      }
    }
    const appAllow = driver.find('id=permission_dialog_allow_button', 300);
    if (appAllow !== undefined) {
      driver.clickNode(appAllow);
      handled = true;
      sleep(300);
      continue;
    }
    // 单次读取布局树，在按钮节点中查找允许文案，避免逐个文案等待超时
    const allowTexts = new Set(ALLOW_BUTTON_TEXTS);
    const button = findNode(
      driver.layout(true),
      (node) =>
      node.text !== undefined &&
        allowTexts.has(node.text) &&
        node.bounds !== undefined &&
        node.type === 'Button',
    );
    if (button === undefined) {
      break;
    }
    driver.clickNode(button);
    handled = true;
    sleep(400);
  }
  return { handled, guideClicked };
}

/** 读取屏幕尺寸并缓存到上下文 */
function readScreenSize(driver: Driver): { width: number; height: number } {
  const roots = driver.layout();
  for (const node of roots) {
    if (node.bounds !== undefined && node.bounds.length === 4) {
      return { width: node.bounds[2] - node.bounds[0], height: node.bounds[3] - node.bounds[1] };
    }
  }
  return { width: 1280, height: 2832 };
}

/** 等待模拟器 UI 就绪（刚启动的实例在 hdc 可见后仍需时间完成系统启动） */
function waitForUi(driver: Driver, timeoutMs = 150000): { width: number; height: number } {
  const deadline = Date.now() + timeoutMs;
  let lastError = '';
  while (Date.now() < deadline) {
    try {
      return readScreenSize(driver);
    } catch (err) {
      lastError = err instanceof Error ? err.message : String(err);
      sleep(800);
    }
  }
  throw new Error(`模拟器 UI 未就绪（${lastError}）`);
}

/** 等应用回到发送页且演示设备已出现 */
function waitSendPageReady(ctx: CaptureContext, timeoutMs = 15000): void {
  const page = ctx.driver.find('id=send_content_zone', timeoutMs);
  if (page === undefined) {
    throw new Error('应用未进入发送页（可能被锁屏或系统弹窗遮挡）');
  }
  const devices = ctx.driver.find(`text=${DEMO_DEVICE_ALIAS}[0]`, 8000);
  if (devices === undefined) {
    throw new Error('发送页未出现演示设备，请确认已安装 demo/virtual-devices 构建且协议开关已开启');
  }
}

/**
 * 等待启动权限引导处理完毕且应用进入稳定页面：连续 STARTUP_QUIET_MS 无权限界面，
 * 并按需等待发送页可见（权限引导半屏最晚在启动准备超时 3s + 展示延迟 0.3s 后出现，安静窗口需覆盖）。
 * 引导按钮仅在本次等待尚未点击过时尝试，避免关闭动画期间重复点击；处理完成后才置 permissionsHandled。
 */
function waitForStartupReady(ctx: CaptureContext, timeoutMs: number, requireSendZone: boolean = true): boolean {
  const deadline = Date.now() + timeoutMs;
  let quietSince = -1;
  let guideClicked = false;
  while (Date.now() < deadline) {
    const outcome = handleStartupPermissionPrompts(ctx.driver, !guideClicked);
    if (outcome.guideClicked) {
      guideClicked = true;
    }
    if (outcome.handled) {
      quietSince = -1;
      sleep(200);
      continue;
    }
    const appReady = !requireSendZone || ctx.driver.find('id=send_content_zone', 0) !== undefined;
    if (appReady) {
      if (quietSince < 0) {
        quietSince = Date.now();
      }
      if (Date.now() - quietSince >= STARTUP_QUIET_MS) {
        ctx.permissionsHandled = true;
        return true;
      }
    } else {
      quietSince = -1;
    }
    sleep(150);
  }
  return false;
}

/** 平台开始时用 hdc 推送并安装演示 HAP、启动应用（安装一次，后续用快速重启） */
function deployDemoApp(ctx: CaptureContext): void {
  hdcShell(ctx.serial, ['aa', 'force-stop', 'com.huawei.hmos.filemanager'], '清理文件管理器');
  const hap = resolve(ctx.demoDir, DEMO_HAP_PATH);
  const remoteDir = `/data/local/tmp/handysend_capture_${process.pid}`;
  hdcShell(ctx.serial, ['mkdir', '-p', remoteDir], '创建临时安装目录');
  try {
    const sent = runChecked(
      'hdc',
      ['-t', ctx.serial, 'file', 'send', hap, `${remoteDir}/`],
      '推送演示构建',
      { timeoutMs: 180000 },
    );
    if (!sent.includes('FileTransfer finish')) {
      throw new Error(`推送演示构建失败：${sent.trim()}`);
    }
    const installed = hdcShell(
      ctx.serial,
      ['bm', 'install', '-r', '-p', remoteDir],
      '安装演示构建',
      { timeoutMs: 180000 },
    );
    if (!installed.includes('install bundle successfully.')) {
      throw new Error(`安装演示构建失败：${installed.trim()}`);
    }
    // 清理应用数据，避免上次采集遗留的速度任务混入任务列表截图
    hdcShell(ctx.serial, ['bm', 'clean', '-d', '-n', 'com.springtwr.handysend'], '清理应用数据');
  } finally {
    runCmd('hdc', ['-t', ctx.serial, 'shell', 'rm', '-rf', remoteDir], { timeoutMs: 15000 });
  }
  // 清理数据后首次启动会弹出应用内权限引导半屏：点击「开启所需权限」并允许通知/蓝牙系统权限弹窗，
  // 供 background 场景使用通知权限；等待权限界面处理完毕且发送页稳定后再继续
  runCmd('hdc', ['-t', ctx.serial, 'shell', 'power-shell', 'wakeup'], { timeoutMs: 10000 });
  hdcShell(ctx.serial, ['aa', 'start', '-a', 'EntryAbility', '-b', 'com.springtwr.handysend'], '启动应用');
  sleep(300);
  if (!waitForStartupReady(ctx, 15000)) {
    // 模拟器可能处于锁屏：上滑解锁后继续等待
    const { width, height } = ctx.screen;
    ctx.driver.swipe(Math.round(width / 2), Math.round(height * 0.98), Math.round(width / 2),
      Math.round(height * 0.48));
    sleep(300);
    if (!waitForStartupReady(ctx, 15000)) {
      throw new Error('应用启动后未进入发送页或权限引导/系统权限弹窗未处理完毕');
    }
  }
  waitSendPageReady(ctx);
}

/** 尝试用候选语言标签点击页签（界面语言未知时使用） */
function clickAnyTab(ctx: CaptureContext, labels: string[]): boolean {
  for (const label of labels) {
    const node = ctx.driver.find(`text^=${label}[0]`, 400);
    if (node !== undefined) {
      ctx.driver.clickNode(node);
      sleep(200);
      return true;
    }
  }
  return false;
}

/** 优先点击宽屏侧边栏导航项，找不到时回退到页签文本前缀 */
function clickNavOrPrefix(ctx: CaptureContext, navId: string, prefix: string, timeoutMs = 4000): void {
  const nav = ctx.driver.find(`id=${navId}`, 300);
  if (nav !== undefined) {
    ctx.driver.clickNode(nav);
    return;
  }
  ctx.driver.clickPrefix(prefix, timeoutMs);
}

/** 确保回到发送页（应用语言未知时也能处理详情页与设置/任务页签） */
function ensureSendTabAny(ctx: CaptureContext): void {
  if (ctx.driver.find('id=send_content_zone', 500) !== undefined) {
    return;
  }
  if (ctx.driver.find('id=session_detail_header', 500) !== undefined) {
    clickBack(ctx.driver);
    sleep(200);
  }
  const nav = ctx.driver.find('id=widescreen_nav_send', 300);
  if (nav !== undefined) {
    ctx.driver.clickNode(nav);
    sleep(200);
  } else {
    const labels = ALL_LOCALES.map((locale) => LOCALE_TEXTS[locale].tabSend);
    if (!clickAnyTab(ctx, labels)) {
      const back = findBackButton(ctx.driver);
      if (back !== undefined) {
        ctx.driver.clickNode(back);
        sleep(600);
      }
      clickAnyTab(ctx, labels);
    }
  }
  if (ctx.driver.find('id=send_content_zone', 5000) === undefined) {
    throw new Error('无法回到发送页');
  }
}

/** 切换到发送页签（界面语言已与目标一致时使用） */
function ensureSendTab(ctx: CaptureContext, locale: string): void {
  if (ctx.driver.find('id=send_content_zone', 500) !== undefined) {
    return;
  }
  if (ctx.driver.find('id=session_detail_header', 500) !== undefined) {
    clickBack(ctx.driver);
    sleep(200);
  }
  const texts = LOCALE_TEXTS[locale];
  const nav = ctx.driver.find('id=widescreen_nav_send', 300);
  if (nav !== undefined) {
    ctx.driver.clickNode(nav);
    sleep(200);
  } else if (!clickAnyTab(ctx, [texts.tabSend])) {
    ensureSendTabAny(ctx);
    return;
  }
  if (ctx.driver.find('id=send_content_zone', 5000) === undefined) {
    throw new Error('切换到发送页签失败');
  }
}

/** 判断应用界面当前是否显示目标语言的页签文案 */
function appMatchesLocale(ctx: CaptureContext, locale: string): boolean {
  return ctx.driver.find(`text^=${LOCALE_TEXTS[locale].tabSend}[0]`, 600) !== undefined;
}

/** 应用语言不是跟随系统时，在设置页把语言改回「跟随系统」（仅在语言不匹配时执行一次） */
function fixFollowSystemLanguage(ctx: CaptureContext, locale: string): void {
  if (ctx.driver.find('id=settings_alias_entry', 500) === undefined) {
    const nav = ctx.driver.find('id=widescreen_nav_settings', 300);
    if (nav !== undefined) {
      ctx.driver.clickNode(nav);
      sleep(200);
    } else {
      clickAnyTab(ctx, ALL_LOCALES.map((item) => LOCALE_TEXTS[item].tabSettings));
    }
  }
  if (ctx.driver.find('id=settings_alias_entry', 4000) === undefined) {
    throw new Error('无法进入应用设置页以修正应用语言');
  }
  const { width, height } = ctx.screen;
  let entry = scrollToSettingControl(ctx, 'settings_language_entry');
  // 语言入口可能被底部扩展页签遮挡，滚到可点击区域再点击
  while (entry.bounds !== undefined && entry.bounds[3] > Math.round(height * 0.82)) {
    ctx.driver.swipe(Math.round(width * 0.5), Math.round(height * 0.7), Math.round(width * 0.5),
      Math.round(height * 0.35));
    sleep(300);
    const next = ctx.driver.find('id=settings_language_entry', 800);
    if (next === undefined) {
      break;
    }
    entry = next;
  }
  ctx.driver.clickNode(entry);
  sleep(500);
  const options = ctx.driver.layout(true);
  const follow = findNode(options, (node) => node.id === 'settings_language_option');
  if (follow === undefined) {
    throw new Error('应用语言弹窗未出现');
  }
  ctx.driver.clickNode(follow);
  sleep(500);
  ensureSendTab(ctx, locale);
}

/** 快速重启应用（仅 force-stop + start，不重新安装、不切应用语言） */
function quickRestartApp(ctx: CaptureContext): void {
  hdcShell(ctx.serial, ['aa', 'force-stop', 'com.springtwr.handysend'], '结束应用');
  sleep(100);
  hdcShell(ctx.serial, ['aa', 'start', '-a', 'EntryAbility', '-b', 'com.springtwr.handysend'], '启动应用');
  sleep(300);
}

/** 将应用拉回前台；若系统未刷新前台或语言，则快速重启一次作为回退 */
function bringAppToForeground(ctx: CaptureContext, locale: string): void {
  hdcShell(ctx.serial, ['aa', 'start', '-a', 'EntryAbility', '-b', 'com.springtwr.handysend'], '回到应用');
  sleep(250);
  if (!ctx.permissionsHandled) {
    if (!waitForStartupReady(ctx, 10000, false)) {
      throw new Error('应用回到前台后未完成启动权限引导/系统权限弹窗处理');
    }
  }
  let ready = false;
  try {
    ensureSendTabAny(ctx);
    ready = appMatchesLocale(ctx, locale);
  } catch {
    ready = false;
  }
  if (!ready) {
    quickRestartApp(ctx);
    try {
      ensureSendTabAny(ctx);
    } catch {
      // 忽略，由下方最终校验报告
    }
    if (!appMatchesLocale(ctx, locale)) {
      fixFollowSystemLanguage(ctx, locale);
    }
  }
  waitSendPageReady(ctx, 8000);
}

/** 切换到任务页签 */
function goTasksTab(ctx: CaptureContext, locale: string): void {
  const texts = LOCALE_TEXTS[locale];
  clickNavOrPrefix(ctx, 'widescreen_nav_transfer', texts.tabTasks, 4000);
  const deadline = Date.now() + 6000;
  while (Date.now() < deadline) {
    if (
      ctx.driver.find('id^=transfer_center_session_item_', 500) !== undefined ||
        ctx.driver.find('id=transfer_center_empty_state', 500) !== undefined
    ) {
      return;
    }
    sleep(150);
  }
  throw new Error('切换到任务页签失败');
}

/** 切换到设置页签 */
function goSettingsTab(ctx: CaptureContext, locale: string): void {
  const texts = LOCALE_TEXTS[locale];
  clickNavOrPrefix(ctx, 'widescreen_nav_settings', texts.tabSettings, 4000);
  if (ctx.driver.find('id=settings_alias_entry', 5000) === undefined) {
    throw new Error('切换到设置页签失败');
  }
}

/** 在设置页滚动查找指定 id 的控件（找不到时持续上滑） */
function scrollToSettingControl(ctx: CaptureContext, id: string): LayoutNode {
  const { width, height } = ctx.screen;
  for (let i = 0; i < 14; i++) {
    const node = ctx.driver.find(`id=${id}`, 500);
    if (node !== undefined) {
      return node;
    }
    ctx.driver.swipe(
      Math.round(width * 0.5),
      Math.round(height * 0.72),
      Math.round(width * 0.5),
      Math.round(height * 0.3),
    );
    sleep(600);
  }
  throw new Error(`设置页未找到控件：${id}`);
}

/** 关闭发送页的互传连接警告横幅（模拟器无蓝牙会常驻提示，影响截图） */
function disableMtaConnectionWarnings(ctx: CaptureContext, locale: string): void {
  goSettingsTab(ctx, locale);
  let node = scrollToSettingControl(ctx, 'settings_mta_connection_warnings_toggle');
  if (node.checked === true) {
    ctx.driver.clickNode(node);
    sleep(300);
    node = scrollToSettingControl(ctx, 'settings_mta_connection_warnings_toggle');
    if (node.checked === true) {
      ctx.driver.clickNode(node);
      sleep(300);
    }
  }
  ensureSendTab(ctx, locale);
  ctx.driver.find(`text=${DEMO_DEVICE_ALIAS}[0]`, 8000);
}

/** 在模拟器上切换系统语言 */
function setSystemLanguage(ctx: CaptureContext, locale: string): void {
  const targetText = ctx.config.capture.systemLanguages[locale];
  hdcShell(ctx.serial, ['aa', 'force-stop', 'com.huawei.hmos.settings'], '结束系统设置');
  sleep(100);
  hdcShell(
    ctx.serial,
    ['aa', 'start', '-a', 'com.huawei.hmos.settings.MainAbility', '-b', 'com.huawei.hmos.settings'],
    '打开系统设置',
  );
  const systemRow = ctx.driver.find('id=system_and_updates', 8000);
  if (systemRow === undefined) {
    throw new Error('系统设置中未找到「系统」入口');
  }
  ctx.driver.clickNode(systemRow);
  // 手机/平板有 set_language 控件 id；2in1 桌面布局是「语言和地区」卡片，无固定 id
  const cards = ['语言和地区', '語言和地區', 'Language & region'];
  let entered = false;
  const languageId = ctx.driver.find('id=Setting.System.time_and_language.set_language', 600);
  if (languageId !== undefined) {
    ctx.driver.clickNode(languageId);
    entered = true;
  } else {
    for (const label of cards) {
      const card = ctx.driver.find(`text=${label}[0]`, 500);
      if (card !== undefined) {
        ctx.driver.clickNode(card);
        entered = true;
        break;
      }
    }
  }
  if (!entered) {
    throw new Error('系统设置中未找到「语言和地区」入口');
  }
  const targetRow = ctx.driver.find(`text=${targetText}[0]`, 5000);
  if (targetRow === undefined) {
    throw new Error(`语言与地区页未找到目标语言：${targetText}`);
  }
  ctx.driver.clickNode(targetRow);

  const expectedPrefix = SYSTEM_LOCALE_PREFIX[locale];
  const deadline = Date.now() + 8000;
  let actual = '';
  while (Date.now() < deadline) {
    actual = hdcShell(ctx.serial, ['param', 'get', 'persist.global.language'], '读取系统语言').trim();
    if (expectedPrefix !== undefined && actual.startsWith(expectedPrefix)) {
      break;
    }
    sleep(200);
  }
  if (expectedPrefix !== undefined && !actual.startsWith(expectedPrefix)) {
    throw new Error(`系统语言切换未生效：期望 ${expectedPrefix}*，实际 ${actual}`);
  }
  sleep(150);
  // 关闭系统设置窗口，避免 2in1 桌面截图里残留设置窗口
  hdcShell(ctx.serial, ['aa', 'force-stop', 'com.huawei.hmos.settings'], '关闭系统设置');
}

/** 每个平台采集结束后将设备系统语言切回简体中文 */
function restoreSystemLanguage(ctx: CaptureContext): void {
  setSystemLanguage(ctx, 'zh_Hans');
  try {
    bringAppToForeground(ctx, 'zh_Hans');
  } catch (err) {
    console.warn(`切回简体中文后回到应用失败（忽略）：${err instanceof Error ? err.message : String(err)}`);
  }
}

/** 保存单张 raw 截图到约定路径 raw/<端>/<语言>/<特性>.png */
function shotPath(ctx: CaptureContext, locale: string, feature: string): string {
  return resolve(ctx.rawDir, ctx.platform, locale, `${feature}.png`);
}

/** 截取 compat：发送页 LocalSend 设备列表 */
function captureCompat(ctx: CaptureContext, locale: string): void {
  ctx.driver.clickSelector('text=LocalSend[0]', 3000);
  if (ctx.driver.find(`text=${DEMO_DEVICE_ALIAS}[0]`, 5000) === undefined) {
    throw new Error('LocalSend 设备列表未出现');
  }
  sleep(200);
  const file = shotPath(ctx, locale, 'compat');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
}

/** 截取 mta：发送页互传设备列表 */
function captureMta(ctx: CaptureContext, locale: string): void {
  const texts = LOCALE_TEXTS[locale];
  ctx.driver.clickSelector(`text=${texts.mtaTab}[0]`, 3000);
  if (ctx.driver.find(`text=${DEMO_MTA_DEVICE_ALIAS}[0]`, 5000) === undefined) {
    throw new Error('互传设备列表未出现');
  }
  sleep(200);
  const file = shotPath(ctx, locale, 'mta');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
}

/** 删除上一语言截取 speed 时创建的演示任务（先取消进行中任务，再多选删除） */
function deletePreviousSpeedTask(ctx: CaptureContext, locale: string): void {
  const texts = LOCALE_TEXTS[locale];
  let topRow = ctx.driver.find('id^=transfer_center_session_item_', 5000);
  if (topRow === undefined) {
    return;
  }
  // 进行中的任务不可删除：先点行内「取消传输」使其进入可删除的终态
  const cancelButton = findNode(topRow, (node) => node.id === 'transfer_center_session_cancel_btn');
  if (cancelButton !== undefined) {
    ctx.driver.clickNode(cancelButton);
    const deadline = Date.now() + 6000;
    while (Date.now() < deadline) {
      if (ctx.driver.find('id=transfer_center_session_cancel_btn', 400) === undefined) {
        break;
      }
      sleep(200);
    }
    sleep(300);
  }
  // 长按最新任务进入多选（终态行会自动勾选）
  topRow = ctx.driver.find('id^=transfer_center_session_item_', 5000);
  if (topRow === undefined) {
    return;
  }
  const center = nodeCenter(topRow);
  ctx.driver.longClick(center.x, center.y);
  sleep(300);
  const deleteItem = ctx.driver.find(`text=${texts.deleteTask}[0]`, 3000);
  if (deleteItem === undefined) {
    throw new Error('进入任务多选后未找到删除入口');
  }
  ctx.driver.clickNode(deleteItem);
  sleep(300);
  const confirmButton = ctx.driver.find(`text=${texts.confirm}[0]`, 3000);
  if (confirmButton === undefined) {
    throw new Error('删除任务确认弹窗未出现');
  }
  ctx.driver.clickNode(confirmButton);
  // 等待删除完成并退出多选模式
  const deadline = Date.now() + 6000;
  while (Date.now() < deadline) {
    if (ctx.driver.find(`text=${texts.deleteTask}[0]`, 200) === undefined) {
      break;
    }
    sleep(200);
  }
  sleep(300);
}

/** 截取 tasks：任务中心列表 */
function captureTasks(ctx: CaptureContext, locale: string, cleanupSpeedTask: boolean): void {
  goTasksTab(ctx, locale);
  if (cleanupSpeedTask) {
    deletePreviousSpeedTask(ctx, locale);
  }
  if (ctx.driver.find('id^=transfer_center_session_item_', 5000) === undefined) {
    throw new Error('任务列表未出现记录');
  }
  sleep(200);
  const file = shotPath(ctx, locale, 'tasks');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
}

/** 处理首次使用输入法时弹出的系统引导页（隐私同意、键盘布局选择等） */
function dismissImeOnboarding(driver: Driver): void {
  const texts = new Set([
    '同意', 'Agree', '接受', 'Accept', '下一步', 'Next', '繼續', 'Continue',
    '开始使用', '開始使用', '完成', 'Done',
  ]);
  for (let i = 0; i < 5; i++) {
    const node = findNode(
      driver.layout(),
      (item) => item.text !== undefined && item.bounds !== undefined && texts.has(item.text),
    );
    if (node === undefined) {
      return;
    }
    driver.clickNode(node);
    sleep(700);
  }
}

/** 截取 web：网页传输面板（暂存一条文本避免无文件警告；不额外开启上传相关开关） */
function captureWeb(ctx: CaptureContext, locale: string): void {
  ensureSendTab(ctx, locale);
  ctx.driver.clickSelector('text=LocalSend[0]', 2000);
  const texts = LOCALE_TEXTS[locale];

  // 暂存一条文本，避免截图出现「未选择文件」警告横幅
  ctx.driver.clickId('send_pick_justify', 3000);
  ctx.driver.clickId('send_text_input', 3000);
  sleep(300);
  dismissImeOnboarding(ctx.driver);
  ctx.driver.inputText(DEMO_STAGED_TEXT);
  sleep(200);
  ctx.driver.clickSelector(`text=${texts.confirm}[0]`, 3000);
  sleep(200);
  mark('web-暂存文本');

  ctx.driver.clickId('send_method_web', 3000);
  const enable = ctx.driver.find('id=web_access_enable_send_btn', 1500);
  if (enable !== undefined) {
    ctx.driver.clickNode(enable);
  }
  if (ctx.driver.find('id=web_access_code', 5000) === undefined) {
    throw new Error('网页传输面板未进入开启状态');
  }
  mark('web-开启服务');

  const file = shotPath(ctx, locale, 'web');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
  mark('web-截图');

  // 关闭网页服务并返回发送页，清除暂存文本避免影响后续页面
  ctx.driver.clickId('web_access_stop_share_btn', 3000);
  sleep(200);
  clickBack(ctx.driver);
  if (ctx.driver.find('id=send_content_zone', 3000) === undefined) {
    throw new Error('未返回发送页');
  }
  const clear = ctx.driver.find('id=send_clear_files', 600);
  if (clear !== undefined) {
    ctx.driver.clickNode(clear);
  }
  mark('web-清理');
}

/** 确保设备 Documents 中存在演示 PDF（平板/2in1 模拟器默认没有预置 PDF） */
function ensureDemoPdfOnDevice(ctx: CaptureContext): void {
  const remote = `/storage/media/100/local/files/Docs/Documents/${DEMO_PDF_NAME}`;
  const check = runCmd(
    'hdc',
    ['-t', ctx.serial, 'shell', `[ -f '${remote}' ] && echo yes || echo no`],
    { timeoutMs: 15000 },
  );
  if (check.stdout.includes('yes')) {
    return;
  }
  const asset = resolve(toolRoot, 'assets', 'demo-share.pdf');
  if (!existsSync(asset)) {
    throw new Error(`缺少演示 PDF 素材：${asset}`);
  }
  runChecked('hdc', ['-t', ctx.serial, 'file', 'send', asset, remote], '推送演示 PDF', { timeoutMs: 30000 });
}

/** 截取 system：文件管理器长按演示 PDF → 系统分享面板 */
function captureSystem(ctx: CaptureContext, locale: string): void {
  const texts = LOCALE_TEXTS[locale];
  if (!ctx.systemPrepared) {
    ensureDemoPdfOnDevice(ctx);
    // 首次进入：重置文件管理器状态，避免受残留页面影响
    hdcShell(ctx.serial, ['aa', 'force-stop', 'com.huawei.hmos.filemanager'], '结束文件管理器');
    sleep(100);
    ctx.systemPrepared = true;
  }
  // 首次打开；后续语言只把文件管理器拉回前台，复用上次停留的 Documents 页面
  hdcShell(
    ctx.serial,
    ['aa', 'start', '-a', 'MainAbility', '-b', 'com.huawei.hmos.filemanager'],
    '打开文件管理器',
  );

  let fileNode: LayoutNode | undefined;
  if (ctx.platform === 'tablet' || ctx.platform === 'pc') {
    // 平板/2in1 文件管理器为桌面布局：等待窗口出现后从侧栏「文档」进入 Documents
    const documents = ctx.driver.find(`text=${texts.filesDocuments}[0]`, 12000);
    if (documents !== undefined) {
      ctx.driver.clickNode(documents);
      fileNode = ctx.driver.find(`text=${DEMO_PDF_NAME}[0]`, 4000);
      if (fileNode === undefined) {
        // 桌面端首次点击可能只激活窗口，重试一次
        const retry = ctx.driver.find(`text=${texts.filesDocuments}[0]`, 2000);
        if (retry !== undefined) {
          ctx.driver.clickNode(retry);
          fileNode = ctx.driver.find(`text=${DEMO_PDF_NAME}[0]`, 4000);
        }
      }
    }
  } else {
    fileNode = ctx.driver.find(`text=${DEMO_PDF_NAME}[0]`, 4000);
  }
  if (fileNode === undefined) {
    const browse = ctx.driver.find(`text=${texts.filesBrowse}[0]`, 600);
    if (browse !== undefined) {
      ctx.driver.clickNode(browse);
    }
    const phone = ctx.driver.find(`text=${texts.myPhone}[0]`, 2000);
    if (phone !== undefined) {
      ctx.driver.clickNode(phone);
    }
    const docs = ctx.driver.find('text=Documents[0]', 2000);
    if (docs !== undefined) {
      ctx.driver.clickNode(docs);
    }
    fileNode = ctx.driver.find(`text=${DEMO_PDF_NAME}[0]`, 3000);
  }
  if (fileNode === undefined) {
    throw new Error('文件管理器中未找到演示 PDF');
  }
  mark('system-导航到文件');
  const center = nodeCenter(fileNode);
  ctx.driver.longClick(center.x, center.y);
  ctx.driver.clickSelector(`text=${texts.share}[0]`, 3000);
  if (ctx.driver.find(`text=${texts.shareAppLabel}[0]`, 5000) === undefined) {
    throw new Error('系统分享面板未出现目标应用');
  }
  sleep(300);
  mark('system-打开分享面板');

  const file = shotPath(ctx, locale, 'system');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
  // 关闭分享面板，把文件管理器留在 Documents 列表页供下一语言直接复用
  ctx.driver.keyEvent('Back');
  sleep(200);
  if (ctx.platform === 'pc') {
    // 2in1 桌面窗口会出现在后续应用截图背景里：最小化窗口但保留进程与 Documents 现场
    const minimize = ctx.driver.find('id=EnhanceMinimizeBtn', 1500);
    if (minimize !== undefined) {
      ctx.driver.clickNode(minimize);
      sleep(300);
    }
  }
  mark('system-截图');
}

/** 一次布局读取同时获取任务详情页总进度与速度显示状态 */
function readDetailState(driver: Driver): { percent: number; speedReady: boolean } {
  const roots = driver.layout();
  const percentNode = findNode(roots, (item) => item.id === 'session_detail_overall_percent');
  let percent = -1;
  if (percentNode !== undefined && percentNode.text !== undefined) {
    const match = percentNode.text.match(/(\d+)/);
    percent = match === null ? -1 : Number(match[1]);
  }
  const texts: string[] = [];
  collectTexts(roots, texts);
  return {
    percent,
    speedReady: texts.some((text) => /\d+(\.\d+)?\s*(MB|KB)\/s/.test(text)),
  };
}

/** 退到桌面后下拉通知中心截取后台传输通知，再关闭通知中心 */
function captureNotificationCenter(ctx: CaptureContext, locale: string): void {
  const { width, height } = ctx.screen;
  // 应用退至后台后系统实况窗通知才会出现在通知中心
  ctx.driver.keyEvent('Home');
  sleep(800);
  ctx.driver.swipe(Math.round(width * 0.08), 2, Math.round(width * 0.08), Math.round(height * 0.6));
  sleep(800);
  const file = shotPath(ctx, locale, 'background');
  ctx.driver.screenshot(file);
  console.log(`  已截取 ${file}`);
  ctx.driver.keyEvent('Back');
  sleep(300);
}

/** 截取 speed 与 background：触发演示「发出文件传输」→ 任务详情截速度 → 通知中心截后台通知 */
function captureSpeedAndBackground(
  ctx: CaptureContext,
  locale: string,
  wantSpeed: boolean,
  wantBackgroundRequested: boolean,
): void {
  let wantBackground = wantBackgroundRequested;
  if (wantBackground && ctx.platform === 'pc') {
    console.warn('  2in1 端不采集 background（由特性图兜底）');
    wantBackground = false;
  }
  ensureSendTab(ctx, locale);
  ctx.driver.clickSelector('text=LocalSend[0]', 3000);
  ctx.driver.clickSelector(`text=${DEMO_DEVICE_ALIAS}[0]`, 5000);
  if (ctx.driver.find('id=demo_scenario_row_sendFiles', 4000) === undefined) {
    throw new Error('未打开演示场景菜单');
  }
  ctx.driver.clickId('demo_scenario_row_sendFiles', 3000);
  sleep(300);
  mark('speed-触发演示传输');

  goTasksTab(ctx, locale);
  const deadline = Date.now() + 6000;
  let firstItem: LayoutNode | undefined;
  while (Date.now() < deadline) {
    const roots = ctx.driver.layout();
    firstItem = findNode(
      roots,
      (node) => node.id !== undefined && node.id.startsWith('transfer_center_session_item_'),
    );
    if (firstItem !== undefined) {
      break;
    }
    sleep(300);
  }
  if (firstItem === undefined) {
    throw new Error('任务列表未出现进行中的演示任务');
  }
  ctx.driver.clickNode(firstItem);
  if (ctx.driver.find('id=session_detail_overall_percent', 6000) === undefined) {
    throw new Error('任务详情页未打开');
  }

  // 等待进度进入 15%–35% 区间且速度已显示，再截图
  const waitDeadline = Date.now() + 30000;
  let percent = -1;
  let speedReady = false;
  let matched = false;
  while (Date.now() < waitDeadline) {
    const state = readDetailState(ctx.driver);
    percent = state.percent;
    speedReady = state.speedReady;
    if (percent >= 15 && percent <= 35 && speedReady) {
      matched = true;
      break;
    }
    sleep(300);
  }
  if (!matched) {
    throw new Error(`未在预期进度与速度状态截图（当前进度 ${percent}%，速度是否显示=${speedReady}）`);
  }
  mark('speed-等待进度');
  if (wantSpeed) {
    const file = shotPath(ctx, locale, 'speed');
    ctx.driver.screenshot(file);
    console.log(`  已截取 ${file}（进度 ${percent}%）`);
  }
  if (wantBackground) {
    captureNotificationCenter(ctx, locale);
    mark('background-通知中心');
  }
}

/** 解析命令行参数 */
function parseOptions(argv: string[], config: Config): CliOptions {
  const values: Record<string, string[]> = {};
  let build = false;
  let startEmulators = false;
  let keepEmulators = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--build') {
      build = true;
    } else if (arg === '--start-emulators') {
      startEmulators = true;
    } else if (arg === '--keep-emulators') {
      keepEmulators = true;
    } else if (arg.startsWith('--')) {
      const key = arg.slice(2);
      const value = argv[i + 1];
      if (value === undefined || value.startsWith('--')) {
        throw new Error(`${arg} 需要一个参数值`);
      }
      i++;
      (values[key] ??= []).push(value);
    } else {
      throw new Error(`未知参数：${arg}`);
    }
  }

  const allowedKeys = new Set(['platform', 'locale', 'feature', 'raw-dir', 'demo-dir']);
  for (const key of Object.keys(values)) {
    if (!allowedKeys.has(key)) {
      throw new Error(`未知参数：--${key}`);
    }
  }

  const parseList = (key: string, allowed: string[]): string[] => {
    const raw = values[key];
    if (raw === undefined) {
      return allowed;
    }
    const items = raw.flatMap((item) => item.split(',')).map((item) => item.trim()).filter((item) => item !== '');
    for (const item of items) {
      if (!allowed.includes(item)) {
        throw new Error(`未知 ${key}：${item}（可用值：${allowed.join('、')}）`);
      }
    }
    return [...new Set(items)];
  };

  const platforms = parseList('platform', platformNames()) as PlatformName[];
  const locales = parseList('locale', config.locales);
  const features = parseList('feature', config.shots);
  const rawDir = values['raw-dir']?.[0] ?? 'raw';
  const demoDirRaw = values['demo-dir']?.[0];
  return {
    platforms,
    locales,
    features,
    rawDir: resolve(toolRoot, rawDir),
    demoDir: demoDirRaw === undefined ? undefined : resolve(demoDirRaw),
    build,
    startEmulators,
    keepEmulators,
  };
}

/** 从 git worktree 列表中查找指定分支对应的 worktree 目录 */
function findDemoWorktree(branch: string): string | undefined {
  const out = runChecked('git', ['worktree', 'list', '--porcelain'], '查询 git worktree 列表', {
    cwd: repoRoot,
    timeoutMs: 15000,
  });
  let path: string | undefined;
  let found: string | undefined;
  for (const line of out.split(/\r?\n/)) {
    if (line.startsWith('worktree ')) {
      path = line.slice('worktree '.length).trim();
    } else if (line.startsWith('branch ') && path !== undefined) {
      if (line.slice('branch '.length).trim() === `refs/heads/${branch}`) {
        found = path;
      }
      path = undefined;
    } else if (line.trim() === '') {
      path = undefined;
    }
  }
  return found;
}

/** 解析演示分支 worktree 目录：优先 --demo-dir，否则从 git worktree 列表自动定位 */
function resolveDemoDir(explicit: string | undefined, branch: string): string {
  const dir = explicit ?? findDemoWorktree(branch);
  if (dir === undefined) {
    throw new Error(
      `未找到分支 ${branch} 的 git worktree；请先创建 worktree（git worktree add <目录> ${branch}），或用 --demo-dir 指定演示分支目录`,
    );
  }
  if (!existsSync(dir)) {
    throw new Error(`演示分支目录不存在：${dir}`);
  }
  const current = runChecked('git', ['rev-parse', '--abbrev-ref', 'HEAD'], '读取演示分支', {
    cwd: dir,
    timeoutMs: 10000,
  }).trim();
  if (current !== branch) {
    throw new Error(`演示目录 ${dir} 当前分支为 ${current}，需要分支 ${branch}`);
  }
  return dir;
}

/** 确认演示构建产物存在；--build 时在演示 worktree 中用 hvigorw 构建 */
function prepareDemoBuild(demoDir: string, build: boolean): void {
  if (build) {
    const candidates: string[] = [];
    const pathHvigorw = findInPath('hvigorw');
    if (pathHvigorw !== undefined && existsSync(pathHvigorw)) {
      candidates.push(pathHvigorw);
    }
    const root = resolveDevEcoRoot();
    if (root !== undefined) {
      for (const candidate of [resolve(root, 'tools', 'bin', 'hvigorw'), resolve(root, 'tools', 'hvigor', 'bin', 'hvigorw')]) {
        if (existsSync(candidate)) {
          candidates.push(candidate);
        }
      }
    }
    const hvigorw = candidates[0];
    if (hvigorw === undefined) {
      throw new Error('未找到 hvigorw，请将 DevEco Studio 的 tools/hvigor/bin 加入 PATH，或设置 DEVECO_HOME');
    }
    runChecked(hvigorw, ['assembleHap', '--mode', 'module'], '构建演示工程', {
      cwd: demoDir,
      timeoutMs: 600000,
    });
  }
  const hap = resolve(demoDir, DEMO_HAP_PATH);
  if (!existsSync(hap)) {
    throw new Error(`未找到演示构建产物：${hap}（请先在演示分支 worktree 执行 hvigorw assembleHap --mode module，或加 --build）`);
  }
}

async function main(): Promise<void> {
  const config = loadConfig(resolve(toolRoot, 'config.json'));
  const options = parseOptions(process.argv.slice(2), config);
  const demoDir = resolveDemoDir(options.demoDir, config.capture.branch);
  prepareDemoBuild(demoDir, options.build);

  console.log(
    `开始采集：平台=${options.platforms.join(',')} 语言=${options.locales.join(',')} 特性=${options.features.join(',')}`,
  );

  for (const platform of options.platforms) {
    const deviceName = config.capture.devices[platform];
    let serial = listDevices().find((item) => item.name === deviceName)?.serial;
    let startedHere = false;
    if (serial === undefined) {
      if (!options.startEmulators) {
        throw new Error(`模拟器未运行：${deviceName}（请先启动，或加 --start-emulators）`);
      }
      console.log(`启动模拟器：${deviceName}`);
      startEmulator(deviceName);
      serial = waitForDevice(deviceName, 120000);
      if (serial === undefined) {
        throw new Error(`模拟器启动超时：${deviceName}`);
      }
      startedHere = true;
    }

    console.log(`\n[${PLATFORM_LABELS[platform]} ${platform}] 设备：${deviceName}（${serial}）`);
    const driver = new Driver(deviceName, serial);
    const screen = waitForUi(driver);
    const context: CaptureContext = {
      config,
      demoDir,
      rawDir: options.rawDir,
      platform,
      deviceName,
      serial,
      driver,
      screen,
      mtaWarningsHandled: false,
      permissionsHandled: false,
      systemPrepared: false,
    };
    // 电量统一拉满，避免各截图电量不一致（仅模拟器支持）
    if (serial.startsWith('127.0.0.1:')) {
      try {
        setEmulatorBattery(deviceName, 100, true);
      } catch (err) {
        console.warn(`设置电量失败（忽略）：${err instanceof Error ? err.message : String(err)}`);
      }
    }

    // 平台开始时部署一次演示构建，后续语言切换与重置用快速重启
    deployDemoApp(context);
    mark('部署演示构建');
    const wants = (feature: string): boolean => options.features.includes(feature);
    let speedTaskPending = false;

    for (const locale of options.locales) {
      if (!(locale in LOCALE_TEXTS)) {
        throw new Error(`缺少语言文案映射：${locale}`);
      }
      console.log(`\n  [${locale}]`);
      // 应用语言默认跟随系统：只切系统语言，再把应用拉回前台即可，无需重启或切应用语言
      setSystemLanguage(context, locale);
      mark('切换系统语言');
      bringAppToForeground(context, locale);
      mark('回到应用');
      if (!context.mtaWarningsHandled) {
        disableMtaConnectionWarnings(context, locale);
        mark('关闭互传警告横幅');
        context.mtaWarningsHandled = true;
      }

      if (wants('compat')) {
        captureCompat(context, locale);
        mark('compat');
      }
      if (wants('mta')) {
        captureMta(context, locale);
        mark('mta');
      }
      if (wants('tasks')) {
        captureTasks(context, locale, speedTaskPending);
        speedTaskPending = false;
        mark('tasks');
      }
      if (wants('web')) {
        captureWeb(context, locale);
        mark('web');
      }
      if (wants('speed') || wants('background')) {
        captureSpeedAndBackground(context, locale, wants('speed'), wants('background'));
        speedTaskPending = true;
        mark('speed/background');
      }
      if (wants('system')) {
        captureSystem(context, locale);
        mark('system');
      }
    }

    restoreSystemLanguage(context);
    mark('切回简体中文');
    if (startedHere && !options.keepEmulators) {
      stopEmulator(deviceName);
      console.log(`已停止本次启动的模拟器：${deviceName}`);
    }
  }

  console.log('\n目标截图采集完成。下一步：npm run generate 生成预览图，npm run upload 上传到开发者中心。');
}

main().catch((err: unknown) => {
  const message = err instanceof Error ? err.message : String(err);
  console.error(`错误：${message}`);
  process.exit(1);
});
