import { harTasks } from '@ohos/hvigor-ohos-plugin';
import { spawn } from 'child_process';
import * as path from 'path';
import * as fs from 'fs';
import * as crypto from 'crypto';

/**
 * 从 .env 文件加载环境变量。
 */
function loadEnvFile(envPath: string): void {
  if (fs.existsSync(envPath)) {
    const content = fs.readFileSync(envPath, 'utf-8');
    const lines = content.split('\n');
    const parsed: Record<string, string> = {};
    
    for (const line of lines) {
      const trimmed = line.trim();
      // 跳过空行与注释行
      if (!trimmed || trimmed.startsWith('#')) continue;
      
      const eqIndex = trimmed.indexOf('=');
      if (eqIndex > 0) {
        const key = trimmed.substring(0, eqIndex).trim();
        let value = trimmed.substring(eqIndex + 1).trim();
        // 去掉值两侧的单引号
        if (value.startsWith("'") && value.endsWith("'") && value.length >= 2) {
          value = value.substring(1, value.length - 1);
        }
        // 展开 $VAR 与 ${VAR} 引用：优先已解析的 .env 变量，未解析到时回退到系统环境变量
        value = value.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/g, (_, varName) => {
          if (parsed[varName] !== undefined) return parsed[varName];
          if (process.env[varName] !== undefined) return process.env[varName];
          return `\${${varName}}`;
        });
        value = value.replace(/\$([A-Za-z_][A-Za-z0-9_]*)/g, (_, varName) => {
          if (parsed[varName] !== undefined) return parsed[varName];
          if (process.env[varName] !== undefined) return process.env[varName];
          return `$${varName}`;
        });
        parsed[key] = value;
        // .env 值始终覆盖系统环境变量（.env 是项目本地配置的真实值，优先级最高）
        process.env[key] = value;
      }
    }
  }
}

/**
 * 从 Cargo.toml 读取版本号（版本号唯一来源）。
 */
function getCargoVersion(handysendCoreDir: string): string {
  const cargoTomlPath = path.join(handysendCoreDir, 'Cargo.toml');
  const cargoContent = fs.readFileSync(cargoTomlPath, 'utf-8');
  const match = cargoContent.match(/^version\s*=\s*"([^"]+)"/m);
  if (!match) {
    throw new Error('Could not read version from Cargo.toml');
  }
  return match[1];
}

/**
 * 将 Cargo.toml 的版本号同步到各依赖文件（版本号来源见 `getCargoVersion`）。
 */
function syncVersionFromCargo(handysendCoreDir: string, packageDir: string, projectRoot: string): void {
  const version = getCargoVersion(handysendCoreDir);
  
  const harOhPackagePath = path.join(packageDir, 'oh-package.json5');
  if (fs.existsSync(harOhPackagePath)) {
    let content = fs.readFileSync(harOhPackagePath, 'utf-8');
    const updated = content.replace(/"version"\s*:\s*"[^"]+"/, `"version": "${version}"`);
    if (content !== updated) {
      fs.writeFileSync(harOhPackagePath, updated, 'utf-8');
      console.log(`[VersionSync] oh-package.json5 → ${version}`);
    }
  }
  
  const typesOhPackagePath = path.join(packageDir, 'src', 'main', 'cpp', 'types', 'libhandysend_core', 'oh-package.json5');
  if (fs.existsSync(typesOhPackagePath)) {
    let content = fs.readFileSync(typesOhPackagePath, 'utf-8');
    const updated = content.replace(/"version"\s*:\s*"[^"]+"/, `"version": "${version}"`);
    if (content !== updated) {
      fs.writeFileSync(typesOhPackagePath, updated, 'utf-8');
      console.log(`[VersionSync] types/oh-package.json5 → ${version}`);
    }
  }
  
  const nativeBridgePath = path.join(projectRoot, 'entry', 'src', 'main', 'ets', 'service', 'NativeBridge.ets');
  if (fs.existsSync(nativeBridgePath)) {
    let content = fs.readFileSync(nativeBridgePath, 'utf-8');
    const updated = content.replace(
      /EXPECTED_NATIVE_VERSION\s*=\s*'[^']+'/,
      `EXPECTED_NATIVE_VERSION = '${version}'`
    );
    if (content !== updated) {
      fs.writeFileSync(nativeBridgePath, updated, 'utf-8');
      console.log(`[VersionSync] NativeBridge.ets → ${version}`);
    }
  }
  
  // 测试期望版本与 NativeBridge 同源，消除手工维护的漂移
  const versionTestPath = path.join(
    projectRoot, 'entry', 'src', 'ohosTest', 'ets', 'test', 'native', 'VersionNativeTest.test.ets'
  );
  if (fs.existsSync(versionTestPath)) {
    let content = fs.readFileSync(versionTestPath, 'utf-8');
    const updated = content.replace(
      /EXPECTED_NATIVE_VERSION\s*:\s*string\s*=\s*'[^']+'/,
      `EXPECTED_NATIVE_VERSION: string = '${version}'`
    );
    if (content !== updated) {
      fs.writeFileSync(versionTestPath, updated, 'utf-8');
      console.log(`[VersionSync] VersionNativeTest.test.ets → ${version}`);
    }
  }

  console.log(`[VersionSync] All versions synced to ${version} (source: Cargo.toml)`);
}

/**
 * 递归获取目录下最新的修改时间；目录不存在时返回 0。
 */
function getLatestMtime(dir: string): number {
  if (!fs.existsSync(dir)) return 0;
  let latest = 0;
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  for (const entry of entries) {
    const fullPath = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      const subMtime = getLatestMtime(fullPath);
      if (subMtime > latest) latest = subMtime;
    } else {
      const stat = fs.statSync(fullPath);
      if (stat.mtimeMs > latest) latest = stat.mtimeMs;
    }
  }
  return latest;
}

/**
 * ohrs --arch 取值到 libs/ 子目录名的映射（arm64 对应 HarmonyOS 的 arm64-v8a ABI 目录）。
 */
const ARCH_LIB_DIR: Record<string, string> = {
  x86_64: 'x86_64',
  arm64: 'arm64-v8a',
};

/**
 * 计算文件的排序后内容哈希：排序消除 ohrs 导出顺序不确定造成的误报，只过滤空行与 `//` 开头的注释行。
 *
 * @param filePath - 要计算哈希的文件绝对路径
 * @returns 64 字符的十六进制 SHA-256 哈希字符串
 */
const computeSortedHash = (filePath: string): string => {
  const content = fs.readFileSync(filePath, 'utf-8');
  const lines = content.split('\n');
  const filtered = lines.filter(line => {
    const trimmed = line.trim();
    if (trimmed === '') return false;
    if (trimmed.startsWith('//')) return false;
    return true;
  });
  filtered.sort();
  const sorted = filtered.join('\n');
  return crypto.createHash('sha256').update(sorted, 'utf-8').digest('hex');
};

/**
 * 保存 index.d.ts 的排序后哈希到 dist 目录下的 .d.ts.hash 文件。
 * 哈希文件放在 dist/ 而非 index.d.ts 同目录，避免被打包进 HAR。
 * 
 * @param dtsPath - index.d.ts 的绝对路径
 * @param distDir - ohrs 输出目录（dist/）的绝对路径
 */
const saveDtsHash = (dtsPath: string, distDir: string): void => {
  const hash = computeSortedHash(dtsPath);
  const hashPath = path.join(distDir, '.d.ts.hash');
  fs.writeFileSync(hashPath, hash, 'utf-8');
};

/**
 * 检查 index.d.ts 是否存在且排序后哈希与 dist 目录下的 .d.ts.hash 一致。
 * 
 * @param dtsPath - index.d.ts 的绝对路径
 * @param distDir - ohrs 输出目录（dist/）的绝对路径
 * @returns true 表示文件存在且哈希一致；false 表示文件不存在或哈希不一致
 */
const isDtsConsistent = (dtsPath: string, distDir: string): boolean => {
  if (!fs.existsSync(dtsPath)) return false;
  const hashPath = path.join(distDir, '.d.ts.hash');
  if (!fs.existsSync(hashPath)) return false;
  const storedHash = fs.readFileSync(hashPath, 'utf-8').trim();
  const currentHash = computeSortedHash(dtsPath);
  return storedHash === currentHash;
};

/**
 * 从 OHRS_BUILD_ARCHS 环境变量解析构建架构；缺省为 arm64（真机；模拟器需加 x86_64）。
 */
function getBuildArchs(): string[] {
  const envVal = process.env.OHRS_BUILD_ARCHS;
  if (envVal) {
    const archs = envVal.split(',').map(s => s.trim()).filter(Boolean);
    for (const arch of archs) {
      if (!ARCH_LIB_DIR[arch]) {
        throw new Error(`Unknown arch "${arch}" in OHRS_BUILD_ARCHS. Supported: ${Object.keys(ARCH_LIB_DIR).join(', ')}`);
      }
    }
    return archs;
  }
  return ['arm64'];
}

/**
 * 所有架构的 .so 均存在且新于 Rust 源文件、index.d.ts 哈希与基准一致时返回 true（可跳过 Rust 构建）。
 */
function isRustBuildUpToDate(handysendCoreDir: string, packageDir: string, archs: string[]): boolean {
  const libsDir = path.join(packageDir, 'libs');
  const distDir = path.join(handysendCoreDir, 'dist');
  const archLibDirs = archs.map(arch => ({ arch, libDir: ARCH_LIB_DIR[arch] }));
  
  // 确认所有架构的 .so 均已产出
  for (const { libDir } of archLibDirs) {
    const soPath = path.join(libsDir, libDir, 'libhandysend_core.so');
    if (!fs.existsSync(soPath)) return false;
  }
  
  // 比较 .so 修改时间与 Rust 源文件修改时间
  let oldestSoMtime = Infinity;
  for (const { libDir } of archLibDirs) {
    const soPath = path.join(libsDir, libDir, 'libhandysend_core.so');
    const soMtime = fs.statSync(soPath).mtimeMs;
    if (soMtime < oldestSoMtime) oldestSoMtime = soMtime;
  }
  
  // 检查 Rust 源目录
  const rustSrcDir = path.join(handysendCoreDir, 'rust');
  const thirdPartyDir = path.join(handysendCoreDir, 'third_party', 'localsend', 'packages', 'core', 'src');
  
  const rustSrcMtime = getLatestMtime(rustSrcDir);
  const thirdPartyMtime = getLatestMtime(thirdPartyDir);
  // 影响产物构建输入一并纳入增量判断：Cargo.toml/锁文件、构建脚本、cargo 配置与构建脚本自身
  const buildInputFiles = [
    path.join(handysendCoreDir, 'Cargo.toml'),
    path.join(handysendCoreDir, 'Cargo.lock'),
    path.join(handysendCoreDir, 'build.rs'),
    path.join(handysendCoreDir, '.cargo', 'config.toml'),
    path.join(packageDir, 'hvigorfile.ts'),
  ];
  let latestSourceMtime = Math.max(rustSrcMtime, thirdPartyMtime);
  for (const inputFile of buildInputFiles) {
    if (fs.existsSync(inputFile)) {
      latestSourceMtime = Math.max(latestSourceMtime, fs.statSync(inputFile).mtimeMs);
    }
  }
  
  if (oldestSoMtime <= latestSourceMtime) {
    return false;
  }
  
  // .so 时间戳检查通过后，额外校验 index.d.ts 一致性
  const dtsPath = path.join(packageDir, 'src', 'main', 'cpp', 'types', 'libhandysend_core', 'index.d.ts');
  if (!isDtsConsistent(dtsPath, distDir)) {
    console.log(`[DtsGuard] index.d.ts missing or hash mismatch, forcing rebuild`);
    return false;
  }
  
  console.log(`[Incremental] .so outputs are up-to-date (output: ${new Date(oldestSoMtime).toISOString()}, source: ${new Date(latestSourceMtime).toISOString()})`);
  return true;
}

/**
 * 在 HAR 打包前构建 Rust NAPI 原生库。
 *
 * 同步版本号、按产物时间戳与 d.ts 哈希做增量判断，构建成功后保存 index.d.ts 哈希基准；
 * 细节见 `docs/BUILD.md`。
 *
 * @returns hvigor 插件对象
 */
export function rustBuildPlugin() {
  return {
    pluginId: 'RustBuildPlugin',
    apply(pluginContext: any) {
      pluginContext.registerTask({
        name: 'BuildRustNapi',
        description: '构建 Rust NAPI 原生库（.so + index.d.ts）',
        run: async (taskContext: any) => {
          const modulePath = taskContext.modulePath;
          const moduleName = taskContext.moduleName;
          
          const packageDir = modulePath;
          const handysendCoreDir = path.dirname(packageDir);
          const projectRoot = path.dirname(handysendCoreDir);
          const distDir = path.join(handysendCoreDir, 'dist');
          const libsDir = path.join(packageDir, 'libs');
          
          const envFile = path.join(projectRoot, '.env');
          loadEnvFile(envFile);
          
          syncVersionFromCargo(handysendCoreDir, packageDir, projectRoot);
          
          // 提前解析架构供增量判断使用
          const archs = getBuildArchs();
          
          // 增量检查：产物已是最新则跳过构建
          if (isRustBuildUpToDate(handysendCoreDir, packageDir, archs)) {
            console.log('');
            console.log(`[${moduleName}] Rust NAPI is up-to-date, skipping build.`);
            console.log(`[${moduleName}] To force rebuild: delete libs/ or run clean.`);
            return;
          }
          
          console.log('');
          console.log('========================================');
          console.log(`[${moduleName}] Building Rust NAPI...`);
          console.log('========================================');
          
          // 检查 OHOS_NDK_HOME
          const ohosNdkHome = process.env.OHOS_NDK_HOME;
          if (!ohosNdkHome) {
            console.error(`[${moduleName}] ERROR: OHOS_NDK_HOME not set`);
            console.error(`[${moduleName}] Please create .env file in project root with:`);
            console.error(`[${moduleName}]   OHOS_NDK_HOME=<your_sdk_path>/openharmony`);
            throw new Error('OHOS_NDK_HOME not set');
          }
          
          // 确保 ~/.cargo/bin 在 PATH 中（DevEco Studio 可能未继承 shell PATH）
          const homeDir = process.env.HOME || process.env.USERPROFILE || '';
          const cargoBin = process.env.CARGO_HOME
            ? path.join(process.env.CARGO_HOME, 'bin')
            : path.join(homeDir, '.cargo', 'bin');
          const currentPath = process.env.PATH || '';
          if (!currentPath.split(path.delimiter).includes(cargoBin)) {
            process.env.PATH = cargoBin + path.delimiter + currentPath;
          }
          
          console.log(`[${moduleName}] OHOS_NDK_HOME: ${ohosNdkHome}`);
          console.log(`[${moduleName}] Working directory: ${handysendCoreDir}`);
          console.log(`[${moduleName}] Build architectures: ${archs.join(', ')}`);

          // 单次 ohrs build 传入所有架构，避免多进程争抢 cargo 全局锁导致实际串行
          const archArgs: string[] = [];
          for (const arch of archs) {
            archArgs.push('-a', arch);
          }

          try {
            await new Promise<void>((resolve, reject) => {
              const child = spawn('ohrs', ['build', '--release', ...archArgs], {
                cwd: handysendCoreDir,
                stdio: 'inherit',
                env: {
                  ...process.env,
                  OHOS_NDK_HOME: ohosNdkHome
                }
              });
              const timeout = setTimeout(() => {
                child.kill();
                reject(new Error(`Rust build timed out (15 min)`));
              }, 900000);
              child.on('close', (code: number) => {
                clearTimeout(timeout);
                if (code === 0) {
                  console.log(`[${moduleName}] Rust build succeeded.`);
                  resolve();
                } else {
                  reject(new Error(`Rust build failed with exit code ${code}`));
                }
              });
              child.on('error', (err: Error) => {
                clearTimeout(timeout);
                reject(err);
              });
            });
          } catch (error: any) {
            console.error(`[${moduleName}] Build failed:`, error.message);
            throw error;
          }

          for (const arch of archs) {
            const libArch = arch === 'arm64' ? 'arm64-v8a' : arch;
            let srcSoDir = path.join(distDir, libArch);
            
            // ohrs 对 arm64 可能输出到 aarch64 目录，做兼容回退
            if (!fs.existsSync(srcSoDir) && arch === 'arm64') {
              srcSoDir = path.join(distDir, 'aarch64');
            }
            
            const srcSo = path.join(srcSoDir, 'libhandysend_core.so');
            const dstSoDir = path.join(libsDir, libArch);
            const dstSo = path.join(dstSoDir, 'libhandysend_core.so');
            
            if (!fs.existsSync(srcSo)) {
              throw new Error(`Built .so not found: ${srcSo}`);
            }
            
            if (!fs.existsSync(dstSoDir)) {
              fs.mkdirSync(dstSoDir, { recursive: true });
            }
            
            fs.copyFileSync(srcSo, dstSo);
            console.log(`[${moduleName}] Copied .so to libs/${libArch}/`);
          }
          
          // 复制 index.d.ts 到 cpp/types/ 供 DevEco 类型解析
          const srcIndex = path.join(distDir, 'index.d.ts');
          const typesDir = path.join(packageDir, 'src', 'main', 'cpp', 'types', 'libhandysend_core');
          const dstTypesIndex = path.join(typesDir, 'index.d.ts');  // DevEco 侧要求小写文件名
          
          if (fs.existsSync(srcIndex)) {
            if (!fs.existsSync(typesDir)) {
              fs.mkdirSync(typesDir, { recursive: true });
            }
            fs.copyFileSync(srcIndex, dstTypesIndex);
            console.log(`[${moduleName}] Copied index.d.ts to cpp/types/`);
            // 保存 index.d.ts 的排序后哈希基准到 dist/，用于后续增量构建一致性检查
            saveDtsHash(dstTypesIndex, distDir);
            console.log(`[DtsGuard] Saved .d.ts.hash`);
          } else {
            throw new Error(`index.d.ts not found: ${srcIndex}`);
          }
          
          console.log('');
          console.log(`[${moduleName}] Rust NAPI build complete!`);
          console.log('========================================');
        },
        // 在 PreBuild 之后、BuildNativeWithCmake 之前执行
        dependencies: ['default@PreBuild'],
        postDependencies: ['default@BuildNativeWithCmake']
      });
    }
  };
}

/**
 * 从 DevEco Studio 运行 Rust 测试的 hvigor 插件。
 *
 * 注册三个 hvigor task，对应 BUILD.md 中的三种 Rust 测试：
 *   - RustTestUnit：      桥接层单元测试（--no-default-features --lib）
 *   - RustTestIntegration：桥接层集成测试（handysend_core/tests/ 独立 crate）
 *   - RustTestUpstream：   上游 localsend crate 测试
 *
 * 在 DevEco Studio 侧边 hvigor 工具面板中执行，或命令行：hvigorw RustTestUnit -p module=handysend_core
 */
export function rustTestPlugin() {
  return {
    pluginId: 'RustTestPlugin',
    apply(pluginContext: any) {
      // 桥接层单元测试
      pluginContext.registerTask({
        name: 'RustTestUnit',
        description: '桥接层单元测试（--no-default-features --lib）',
        run: async (taskContext: any) => {
          const handysendCoreDir = path.dirname(taskContext.modulePath);
          loadEnvFile(path.join(path.dirname(handysendCoreDir), '.env'));
          ensureCargoInPath();
          await runCargo(
            handysendCoreDir,
            ['test', '--target', 'x86_64-unknown-linux-gnu', '--no-default-features', '--lib'],
            '桥接层单元测试'
          );
        },
        dependencies: [],
        postDependencies: []
      });

      // 桥接层集成测试
      pluginContext.registerTask({
        name: 'RustTestIntegration',
        description: '桥接层集成测试（handysend_core/tests/ 独立 crate）',
        run: async (taskContext: any) => {
          const handysendCoreDir = path.dirname(taskContext.modulePath);
          loadEnvFile(path.join(path.dirname(handysendCoreDir), '.env'));
          ensureCargoInPath();
          await runCargo(
            path.join(handysendCoreDir, 'tests'),
            ['test', '--target', 'x86_64-unknown-linux-gnu'],
            '桥接层集成测试'
          );
        },
        dependencies: [],
        postDependencies: []
      });

      // 上游 localsend crate 测试
      pluginContext.registerTask({
        name: 'RustTestUpstream',
        description: '上游 localsend crate 测试（crypto,discovery,http,multicast）',
        run: async (taskContext: any) => {
          const handysendCoreDir = path.dirname(taskContext.modulePath);
          loadEnvFile(path.join(path.dirname(handysendCoreDir), '.env'));
          ensureCargoInPath();
          await runCargo(
            path.join(handysendCoreDir, 'third_party', 'localsend'),
            ['test', '--target', 'x86_64-unknown-linux-gnu', '-p', 'localsend', '--features', 'crypto,discovery,http,multicast'],
            '上游 localsend crate 测试'
          );
        },
        dependencies: [],
        postDependencies: []
      });
    }
  };
}

/**
 * 确保 ~/.cargo/bin 在 PATH 中（DevEco Studio 可能不继承 shell PATH）
 */
function ensureCargoInPath(): void {
  const homeDir = process.env.HOME || process.env.USERPROFILE || '';
  const cargoBin = process.env.CARGO_HOME
    ? path.join(process.env.CARGO_HOME, 'bin')
    : path.join(homeDir, '.cargo', 'bin');
  const currentPath = process.env.PATH || '';
  if (!currentPath.split(path.delimiter).includes(cargoBin)) {
    process.env.PATH = cargoBin + path.delimiter + currentPath;
  }
}

/**
 * 执行 cargo 命令并等待完成
 */
async function runCargo(cwd: string, args: string[], label: string): Promise<void> {
  console.log('');
  console.log('========================================');
  console.log(`[RustTest] ${label}`);
  console.log(`[RustTest] 工作目录: ${cwd}`);
  console.log(`[RustTest] 命令: cargo ${args.join(' ')}`);
  console.log('========================================');

  await new Promise<void>((resolve, reject) => {
    const child = spawn('cargo', args, {
      cwd: cwd,
      stdio: 'inherit',
    });
    const timeout = setTimeout(() => {
      child.kill();
      reject(new Error(`${label}超时 (10 min)`));
    }, 600000);
    child.on('close', (code: number) => {
      clearTimeout(timeout);
      if (code === 0) {
        console.log(`[RustTest] ${label} 通过`);
        resolve();
      } else {
        reject(new Error(`${label}失败，退出码 ${code}`));
      }
    });
    child.on('error', (err: Error) => {
      clearTimeout(timeout);
      reject(err);
    });
  });
}

export default {
  system: harTasks,  /* 内置插件（模板生成） */
  plugins: [rustBuildPlugin(), rustTestPlugin()]  /* Rust 构建与测试自定义插件 */
}
