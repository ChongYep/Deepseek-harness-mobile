#!/usr/bin/env bash
# 移动版 Harness —— 离线补丁安装器（在手机上 Termux 里跑）
#
# 作用：在独立目录（默认 $HOME/.dsh-mobile，可通过 DSH_MOBILE_DIR 覆盖）中安装
#       @deepseek-ai/dsh@0.1.0-rc.6，并通过 package.json overrides 锁定全部未改动
#       的 @deepseek-ai/dsh-* 依赖为 0.1.0-rc.6、同时将 12 个本地改动包（0.1.0-rc.7）
#       真正覆盖到 dsh 的扁平 node_modules 依赖树中——含"移动单栏外壳"（ui-layout）、
#       "Termux 原生依赖可选化"（koffi/sharp/node-pty）、"安卓无硬链接回退"
#       （session-persistence-jsonl/fs-local/attachment-local 的 link(2)->rename 回退）、
#       "插件 bundle 可缓存"（client-modules）与"工作区目录选择加固"（directory-picker-browse）。
#
# 为什么不再使用 `npm install --global`：
#       1) npm global 安装会把 @deepseek-ai/dsh 的依赖隔离在 dsh/node_modules/ 内，
#          与同级全局包隔离，导致 12 个本地 rc.7 补丁包在运行时被静默绕过；
#       2) 上游发布 0.1.0-rc.8 后，^0.1.0-rc.6 会自动漂移拉取未打补丁的 0.1.0-rc.8，
#          不仅导致 npm 依赖冲突/崩溃，还会让 session-persistence-jsonl 失去安卓 link(2)
#          回退，从而在创建会话时失败、前端表现为"选择工作区目录后自动弹回 Choose workspace"。
#
# 用法：把整个 install/ 文件夹拷到手机（共享存储 / 直接放 Termux 主目录），
#       cd 进该目录后执行：
#           bash install.sh
#
# 前置（未装过时）：
#           pkg update -y && pkg upgrade -y
#           pkg install -y nodejs-lts git bash

set -euo pipefail

# 切到脚本所在目录（tarball、package.json 和脚本在同一处）
SRC_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
APP_DIR="${DSH_MOBILE_DIR:-$HOME/.dsh-mobile}"

echo "== 前置检查 =="
command -v node >/dev/null 2>&1 || { echo "缺少 node：先跑 pkg install -y nodejs-lts"; exit 1; }
command -v npm >/dev/null 2>&1 || { echo "缺少 npm：先跑 pkg install -y nodejs-lts"; exit 1; }
node -e "import('node:sqlite').then(()=>console.log('node:sqlite ok')).catch(()=>process.exit(1))" \
  || { echo "node:sqlite 不可用：先跑 pkg upgrade nodejs-lts（需 Node ^22.19 || >=24）"; exit 1; }

if [ ! -f "$SRC_DIR/package.json" ] || [ ! -f "$SRC_DIR/package-lock.json" ]; then
  echo "错误：缺少 $SRC_DIR/package.json 或 package-lock.json（请完整复制整个 install/ 目录）"
  exit 1
fi

echo
echo "== 准备独立安装目录：$APP_DIR =="
mkdir -p "$APP_DIR"
rm -rf "$APP_DIR/node_modules" "$APP_DIR/package-lock.json"
cp "$SRC_DIR/package.json" "$APP_DIR/package.json"
cp "$SRC_DIR/package-lock.json" "$APP_DIR/package-lock.json"
cp "$SRC_DIR"/deepseek-ai-dsh-*-0.1.0-rc.7.tgz "$APP_DIR/"

echo
echo "== 安装 CLI 0.1.0-rc.6（依赖全量锁定）+ 12 个本地补丁包 0.1.0-rc.7 =="
echo "   （koffi/sharp/node-pty 的原生编译警告是预期且无害的，安装会继续）"
(
  cd "$APP_DIR"
  npm ci --omit=dev --no-audit --no-fund
)

echo
echo "== 校验 dsh 运行时实际解析到的包版本 =="
node -e "
const { createRequire } = require('node:module');
const fs = require('node:fs');
const path = require('node:path');

const appDir = process.argv[1];
const anchor = path.join(appDir, 'node_modules', '@deepseek-ai', 'dsh', 'package.json');
if (!fs.existsSync(anchor)) {
  console.error('错误：未找到 ' + anchor);
  process.exit(1);
}
const req = createRequire(anchor);
const patched = [
  'dsh-client-ui-layout',
  'dsh-subprocess-local',
  'dsh-terminal-bash',
  'dsh-sandbox',
  'dsh-sandbox-local',
  'dsh-fs-local',
  'dsh-session-persistence-jsonl',
  'dsh-attachment-local',
  'dsh-host-directory-picker-native',
  'dsh-client-modules',
  'dsh-host-directory-picker-browse',
  'dsh-client-ui-directory-picker-browse',
];

let bad = 0;
for (const name of patched) {
  const full = '@deepseek-ai/' + name;
  let found;
  for (const sp of req.resolve.paths(full) || []) {
    const candidate = path.join(sp, full, 'package.json');
    if (fs.existsSync(candidate)) {
      found = candidate;
      break;
    }
  }
  const version = found ? JSON.parse(fs.readFileSync(found, 'utf8')).version : 'MISSING';
  const ok = version === '0.1.0-rc.7';
  if (!ok) bad++;
  console.log((ok ? 'OK ' : 'ERR') + ' ' + full + ' => ' + version);
}

const scopeDir = path.join(appDir, 'node_modules', '@deepseek-ai');
const patchedSet = new Set(patched);
const drifted = [];
for (const entry of fs.readdirSync(scopeDir)) {
  if (!entry.startsWith('dsh-')) continue;
  const pjPath = path.join(scopeDir, entry, 'package.json');
  if (!fs.existsSync(pjPath)) continue;
  const v = JSON.parse(fs.readFileSync(pjPath, 'utf8')).version;
  const expected = patchedSet.has(entry) ? '0.1.0-rc.7' : '0.1.0-rc.6';
  if (v !== expected) drifted.push(entry + '@' + v + ' (expected ' + expected + ')');
}

if (bad > 0 || drifted.length > 0) {
  if (bad > 0) console.error('错误：' + bad + ' 个本地补丁包未被 dsh 实际解析到 0.1.0-rc.7');
  if (drifted.length > 0) console.error('错误：检测到依赖版本漂移：' + drifted.join(', '));
  process.exit(1);
}
console.log('OK：12 个本地补丁包已由 dsh 运行时直接解析生效，无版本漂移');
" "$APP_DIR"

# 安装便捷启动命令 dsh-mobile（Termux 下写入 $PREFIX/bin/dsh-mobile）
BIN_DIR=""
if [ -n "${PREFIX:-}" ] && [ -d "$PREFIX/bin" ] && [ -w "$PREFIX/bin" ]; then
  BIN_DIR="$PREFIX/bin"
elif [ -d "$HOME/.local/bin" ] && [ -w "$HOME/.local/bin" ]; then
  BIN_DIR="$HOME/.local/bin"
fi

if [ -n "$BIN_DIR" ]; then
  cat > "$BIN_DIR/dsh-mobile" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export DSH_HOME="\${DSH_HOME:-\$HOME/.dsh}"
export DSH_PERMISSION_MODE="\${DSH_PERMISSION_MODE:-danger-full-access}"
export DSH_TELEMETRY_DISABLED="\${DSH_TELEMETRY_DISABLED:-1}"
if [ \$# -eq 0 ]; then
  set -- web --port 3080
fi
exec node --expose-internals "$APP_DIR/node_modules/@deepseek-ai/dsh/lib/bin.js" "\$@"
EOF
  chmod +x "$BIN_DIR/dsh-mobile"
  echo "OK：已写入启动命令 $BIN_DIR/dsh-mobile"
fi

# 提醒清理旧版全局安装的未打补丁 @deepseek-ai/dsh（避免误启动旧版）
OLD_GLOBAL="${PREFIX:-/data/data/com.termux/files/usr}/lib/node_modules/@deepseek-ai/dsh"
if [ -d "$OLD_GLOBAL" ]; then
  echo
  echo "提示：检测到旧版全局安装 $OLD_GLOBAL"
  echo "      请使用下方新命令启动，或执行 npm uninstall --global @deepseek-ai/dsh 清理旧版，避免误启未打补丁版本。"
fi

echo
cat <<EOF
== 下一步：启动移动版 agent ==

方式 A（推荐，直接运行便捷命令）：
  dsh-mobile

方式 B（显式启动）：
  export DSH_HOME="\$HOME/.dsh"
  export DSH_PERMISSION_MODE=danger-full-access
  export DSH_TELEMETRY_DISABLED=1
  node --expose-internals "$APP_DIR/node_modules/@deepseek-ai/dsh/lib/bin.js" web --port 3080

然后手机浏览器打开 http://127.0.0.1:3080 —— 视口 <=767px 自动渲染移动单栏外壳
（顶栏汉堡开侧栏抽屉、右侧详情抽屉、底部固定输入框）。

  - 保活：termux-wake-lock；建议在 tmux 里跑（Ctrl-b d 分离 / tmux attach 重连）
  - 安全：agent 无鉴权但只绑 127.0.0.1，不要加 --host 0.0.0.0
EOF
