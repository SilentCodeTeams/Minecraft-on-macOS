#!/usr/bin/env bash
# mcport — Minecraft Bedrock APK → macOS APP
# 用法:  ./mcport [--apk FILE] [--check] [--yes] [--dry-run] [--jobs N] [--lang zh|en]
# 无参数: 系统检测 → 环境检查 → 找 APK → 流水线
set -u

MC_VERSION="0.3.0"
PROG=$(basename "$0")
SELF_PATH="${BASH_SOURCE[0]}"
while [ -L "$SELF_PATH" ]; do
  SELFDIR=$(cd -P "$(dirname "$SELF_PATH")" && pwd)
  SELF_PATH=$(readlink "$SELF_PATH")
  case "$SELF_PATH" in /*) ;; *) SELF_PATH="$SELFDIR/$SELF_PATH" ;; esac
done
SCRIPT_DIR=$(cd -P "$(dirname "$SELF_PATH")" && pwd)
RUN_DIR=$(pwd)

# ---- language: auto-detect system language (macOS AppleLanguages → $LANG fallback) ----
LANG_CODE="${MC_LANG:-}"
if [ -z "$LANG_CODE" ]; then
  if [ "$(uname -s)" = "Darwin" ] && command -v defaults >/dev/null 2>&1; then
    _al=$(defaults read -g AppleLanguages 2>/dev/null | tr -d '\n' | head -c 200)
    case "$_al" in *"zh*|*zh-*) LANG_CODE=zh ;; *"en*|*en-*) LANG_CODE=en ;; esac
  fi
fi
if [ -z "$LANG_CODE" ]; then
  case "${LC_ALL:-${LANG:-}}" in *zh*) LANG_CODE=zh ;; *en*) LANG_CODE=en ;; *) LANG_CODE=en ;; esac
fi
L() { if [ "$LANG_CODE" = zh ]; then printf '%s' "$1"; else printf '%s' "$2"; fi }

if [ -t 1 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_OK=''; C_WARN=''; C_ERR=''; C_DIM=''; C_RST=''
fi
LOG_FILE=""
_tee_log() { if [ -n "$LOG_FILE" ]; then printf '%s\n' "$*" >> "$LOG_FILE"; fi; }
say()  { printf '%s\n' "$*"; _tee_log "$*"; }
ok()   { printf '%s[ok]%s %s\n' "$C_OK" "$C_RST" "$*"; _tee_log "[ok] $*"; }
warn() { printf '%s[!]%s  %s\n' "$C_WARN" "$C_RST" "$*"; _tee_log "[!] $*"; }
die()  { printf '%s[x]%s  %s\n' "$C_ERR" "$C_RST" "$*" >&2; _tee_log "[x] $*"; exit 1; }

OPT_CHECK=0; OPT_YES=0; OPT_DRYRUN=0; OPT_APK=""; OPT_JOBS=""; OPT_TELEMETRY="ask"; OPT_FORCE=0; OPT_DMG=0; OPT_SMOKE=1
OS=""; UNAME_S=$(uname -s); UNAME_M=$(uname -m)
TELEMETRY=0

usage() {
  if [ "$LANG_CODE" = zh ]; then
cat <<'EOF'
mcport — Minecraft Bedrock APK → macOS APP

用法:
  ./mcport                  默认: 系统检测 → 环境检查 → 找 APK → 流水线
  ./mcport --check          只做系统/环境检测
  ./mcport --apk <file>     指定 APK（默认扫运行目录和 ./apks/）
  ./mcport --yes            缺少依赖时用系统包管理器直接安装
  ./mcport --dry-run        只打印将要做的事
  ./mcport --force          忽略已解包/已编译的缓存，强制重来
  ./mcport --dmg            打包完后顺便出 DMG（dist/Minecraft-on-macOS-<ver>-arm64.dmg）
  ./mcport --smoke          打包后冒烟测试（默认开启）
  ./mcport --no-smoke       不跑冒烟测试（快速打包）
  ./mcport --jobs N         并行编译数
  ./mcport --lang zh|en     界面语言（默认跟 LANG）
  ./mcport --telemetry yes|no  是否允许上传构建日志（默认会问）
  ./mcport --version        版本
  ./mcport --help           本帮助

当前: macOS 完整流水线；Linux 仅系统检测后退出。
EOF
  else
cat <<'EOF'
mcport — Minecraft Bedrock APK → macOS APP

Usage:
  ./mcport                  default: system check → env check → find APK → pipeline
  ./mcport --check          system/environment check only
  ./mcport --apk <file>     specify the APK (default: scan cwd and ./apks/)
  ./mcport --yes            auto-install missing deps with the system package manager
  ./mcport --dry-run        print what would be done
  ./mcport --force          ignore existing unpack/build cache and redo
  ./mcport --dmg            also build a DMG (dist/Minecraft-on-macOS-<ver>-arm64.dmg)
  ./mcport --smoke          post-build smoke test (default on)
  ./mcport --no-smoke       skip the smoke test
  ./mcport --jobs N         parallel build jobs
  ./mcport --lang zh|en     UI language (default follows LANG)
  ./mcport --telemetry yes|no  allow build-log upload (asks otherwise)
  ./mcport --version        version
  ./mcport --help           this help

Now: full pipeline on macOS; Linux: system check only, then exit.
EOF
  fi
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      --version) say "$PROG $MC_VERSION"; exit 0 ;;
      --check) OPT_CHECK=1 ;;
      --yes|-y) OPT_YES=1 ;;
      --dry-run) OPT_DRYRUN=1 ;;
      --force) OPT_FORCE=1 ;;
      --dmg) OPT_DMG=1 ;;
      --smoke) OPT_SMOKE=1 ;;
      --no-smoke) OPT_SMOKE=0 ;;
      --apk) shift; [ $# -gt 0 ] || die "--apk needs a path"; OPT_APK=$1 ;;
      --apk=*) OPT_APK=${1#--apk=} ;;
      --jobs) shift; [ $# -gt 0 ] || die "--jobs needs a number"; OPT_JOBS=$1 ;;
      --jobs=*) OPT_JOBS=${1#--jobs=} ;;
      --lang) shift; [ $# -gt 0 ] || die "--lang needs zh|en"; LANG_CODE=$1 ;;
      --lang=*) LANG_CODE=${1#--lang=} ;;
      --telemetry) shift; [ $# -gt 0 ] || die "--telemetry needs yes|no"; OPT_TELEMETRY=$1 ;;
      --telemetry=*) OPT_TELEMETRY=${1#--telemetry=} ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
  done
  case "$LANG_CODE" in zh|en) ;; *) LANG_CODE=en ;; esac
}

start_log() {
  mkdir -p "$SCRIPT_DIR/.mcport/logs" 2>/dev/null || true
  LOG_FILE="$SCRIPT_DIR/.mcport/logs/$(date +%Y%m%d-%H%M%S).log"
  say "$(L '运行日志' 'Run log'): $LOG_FILE"
}

detect_os() {
  say "== $(L '系统检测' 'System check') =="
  say "  $(L '系统' 'OS')      : $UNAME_S $UNAME_M"
  case "$UNAME_S" in
    Darwin)
      OS=macos
      say "  macOS     : $(sw_vers -productVersion 2>/dev/null || echo '?')  ($(sysctl -n hw.model 2>/dev/null || echo '?'))"
      say "  $(L '核数' 'CPU cores')  : $(sysctl -n hw.ncpu 2>/dev/null || echo '?')   $(L '内存' 'RAM'): $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1048576 )) MB"
      ;;
    MINGW*|MSYS*|CYGWIN*|Windows_NT)
      OS=windows
      say ""
      warn "$(L '检测到 Windows —— 我们只支持 macOS 和 Linux，Windows 跑不了' 'Windows detected — only macOS and Linux are supported. Cannot run on Windows.')"
      exit 0
      ;;
    Linux)
      OS=linux
      say "  $(L '发行版' 'Distro')  : $( (. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-?}") || echo '?')"
      say ""
      say "  $(L 'Linux 模式' 'Linux mode'): $(L '使用 Linux 构建分支 (EGLUT)' 'using Linux build branch (EGLUT)')"
      ;;
    *) OS=other; warn "unsupported OS: $UNAME_S"; exit 0 ;;
  esac
  local avail; avail=$(df -k . 2>/dev/null | awk 'NR==2{print $4}')
  [ -n "$avail" ] && say "  $(L '磁盘可用' 'Disk free') : $(( avail / 1048576 )) GB"
}

have() { command -v "$1" >/dev/null 2>&1; }

env_check() {
  if [ "$OS" = linux ]; then linux_env_check; return 0; fi
  say ""
  say "== $(L '开发环境检查' 'Dev environment check') =="
  local missing=""
  if xcode-select -p >/dev/null 2>&1; then ok "Xcode CLT: $(xcode-select -p)"; else warn "$(L '缺 Xcode 命令行工具 → xcode-select --install' 'missing Xcode CLT → xcode-select --install')"; missing="$missing clt"; fi
  if have clang; then ok "clang: $(clang --version 2>/dev/null | head -1)"; else warn "missing clang"; missing="$missing clang"; fi
  if have cmake; then ok "cmake: $(cmake --version 2>/dev/null | head -1)"; else warn "$(L '缺 cmake → brew install cmake' 'missing cmake → brew install cmake')"; missing="$missing cmake"; fi
  for t in git curl unzip iconv codesign openssl; do
    if have $t; then ok "$t: $(command -v $t)"; else warn "missing $t"; missing="$missing $t"; fi
  done
  if have brew; then ok "Homebrew: $(brew --version 2>/dev/null | head -1)"; else warn "$(L '没装 Homebrew（要自动装依赖才需要）' 'no Homebrew (only needed for auto-install)')"; fi
  local avail; avail=$(df -k . 2>/dev/null | awk 'NR==2{print $4}')
  if [ -n "$avail" ] && [ "$avail" -lt 15000000 ] 2>/dev/null; then warn "$(L '磁盘可用 <15GB，可能不够构建用' 'disk free <15GB, may not be enough')"; fi
  if [ -n "$missing" ]; then
    say ""; say "$(L '缺少' 'missing'):$missing"
    if [ "$OPT_YES" = 1 ]; then
      if ! have brew; then die "$(L '没有 Homebrew，无法自动安装。先装 Homebrew：https://brew.sh' 'no Homebrew; cannot auto-install. Install it first: https://brew.sh')"; fi
      local pkgs=""
      case " $missing " in *" cmake "*) pkgs="$pkgs cmake" ;; esac
      if [ -n "$pkgs" ]; then
        say "→ brew install$pkgs"
        if [ "$OPT_DRYRUN" = 0 ]; then brew install $pkgs || die "brew install failed"; fi
      fi
      case " $missing " in *" clt "*) die "Xcode CLT: run xcode-select --install manually";; esac
    else
      say "$(L '（加 --yes 可用 brew 自动装；或手动装上面提示的）' '(use --yes to auto-install via brew, or install manually)')"
    fi
  fi
}


# ============================================================
# Linux 分支（macOS-only 的步骤全部跳过）
# ============================================================
linux_stage_prepare() {
  say ""
  say "== [2/5] $(L '准备源码与依赖 (Linux)' 'Prepare sources and deps (Linux)') =="
  SRC_DIR="$SCRIPT_DIR/src/mcpelauncher-manifest"
  [ -d "$SRC_DIR" ] || die "$(L '找不到源码树' 'source tree missing'): $SRC_DIR"
  ok "$(L '源码树已就位' 'source tree present'): $SRC_DIR"
  say "  $(L 'Linux: 跳过 ANGLE/MoltenVK，使用系统 EGL/GLES' 'Linux: skipping ANGLE/MoltenVK, using system EGL/GLES')"
}

linux_env_check() {
  say ""
  say "== $(L '开发环境检查 (Linux)' 'Dev environment check (Linux)') =="
  local missing=""
  for t in clang clang++ cmake ninja pkg-config gcc git curl unzip; do
    if have $t; then ok "$t: $(command -v $t)"; else warn "missing $t"; missing="$missing $t"; fi
  done
  local m
  for m in gtk+-3.0 webkit2gtk-4.1 ayatana-appindicator3-0.1; do
    if pkg-config --exists $m 2>/dev/null; then ok "pkg-config $m: $(pkg-config --modversion $m)"; else warn "missing $m"; missing="$missing pkg:$m"; fi
  done
  if [ -n "$missing" ]; then
    say ""; say "$(L '缺少' 'missing'):$missing"
    if [ "$OPT_YES" = 1 ] && have apt-get; then
      say "→ sudo apt-get install -y clang cmake ninja-build pkg-config libgtk-3-dev libwebkit2gtk-4.1-dev libayatana-appindicator3-dev"
      if [ "$OPT_DRYRUN" = 0 ]; then sudo apt-get install -y clang cmake ninja-build pkg-config libgtk-3-dev libwebkit2gtk-4.1-dev libayatana-appindicator3-dev || die "apt install failed"; fi
    else
      say "$(L '（可加 --yes 用 apt 自动装，或手动 apt install）' '(use --yes to auto-install with apt, or install manually)')"
    fi
  fi
}

linux_stage_build() {
  say ""
  say "== [3/5] $(L '编译 mcpelauncher-client (Linux)' 'Build mcpelauncher-client (Linux)') =="
  local manifest="$SCRIPT_DIR/src/mcpelauncher-manifest"
  BUILD_DIR="$manifest/build-linux-clang"
  local jobs="$OPT_JOBS"; [ -n "$jobs" ] || jobs=$(nproc 2>/dev/null || echo 4)
  if [ "$OPT_DRYRUN" = 1 ]; then say "[dry-run] cmake -DGAMEWINDOW_SYSTEM=EGLUT → $BUILD_DIR"; return 0; fi
  if [ ! -f "$BUILD_DIR/CMakeCache.txt" ]; then
    say "→ cmake configure (GAMEWINDOW_SYSTEM=EGLUT, clang)"
    cmake -S "$manifest" -B "$BUILD_DIR" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_UI=OFF -DBUILD_WEBVIEW=OFF \
      -DGAMEWINDOW_SYSTEM=EGLUT -DUSE_OWN_CURL=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
      -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ || die "cmake configure failed"
  fi
  cmake --build "$BUILD_DIR" -j"$jobs" --target mcpelauncher-client || die "cmake build failed"
  say "→ mcpelauncher-webview (GTK3 + WebKit2GTK)"
  gcc -O2 "$manifest/mcpelauncher-webview/mcpelauncher-webview-linux.c" \
    -o "$BUILD_DIR/mcpelauncher-client/mcpelauncher-webview" \
    $(pkg-config --cflags --libs gtk+-3.0 webkit2gtk-4.1) 2>>"$LOG_FILE" || warn "webview helper build failed"
}

linux_stage_package() {
  say ""
  say "== [4/5] $(L '打包 Linux 发行包' 'Package Linux distribution') =="
  LINUX_OUT="$SCRIPT_DIR/dist/Minecraft-on-Linux-$SHORT_VERSION"
  local tarname="Minecraft-on-Linux-$SHORT_VERSION-arm64.tar.zst"
  if [ "$OPT_DRYRUN" = 1 ]; then say "[dry-run] $LINUX_OUT + dist/$tarname"; return 0; fi
  _mcport_rmrf "$LINUX_OUT" || die "无法清理旧目录: $LINUX_OUT"
  mkdir -p "$LINUX_OUT/lib/arm64-v8a"
  cp "$BUILD_DIR/mcpelauncher-client/mcpelauncher-client" "$LINUX_OUT/mcpelauncher-client" || die "cp client failed"
  [ -f "$BUILD_DIR/mcpelauncher-client/mcpelauncher-webview" ] && cp "$BUILD_DIR/mcpelauncher-client/mcpelauncher-webview" "$LINUX_OUT/"
  [ -f "$SCRIPT_DIR/assets/minecraft-icon.png" ] && cp "$SCRIPT_DIR/assets/minecraft-icon.png" "$LINUX_OUT/"
  cp -a "$GAME_DIR" "$LINUX_OUT/game" || die "cp game failed"
  local libdir="$SCRIPT_DIR/src/mcpelauncher-manifest/mcpelauncher-mac-bin/lib/arm64-v8a"
  local f
  for f in libc.so liblog.so libjnivmsupport.so libsqliteX.so; do
    [ -f "$libdir/$f" ] && cp "$libdir/$f" "$LINUX_OUT/lib/arm64-v8a/" || warn "missing $f"
  done
  local gcdb="$SCRIPT_DIR/src/mcpelauncher-manifest/build-cocoa/gamecontrollerdb/gamecontrollerdb.txt"
  [ -f "$gcdb" ] && cp "$gcdb" "$LINUX_OUT/"
  cat > "$LINUX_OUT/run.sh" <<'EOS'
#!/bin/bash
DIR=$(cd "$(dirname "$0")" && pwd)
export PATH="$DIR:$PATH"
exec "$DIR/mcpelauncher-client" -dg "$DIR/game" -fes "$@"
EOS
  chmod +x "$LINUX_OUT/run.sh"
  cat > "$LINUX_OUT/minecraft-linux.desktop" <<EOS
[Desktop Entry]
Type=Application
Name=Minecraft on Linux
Comment=Minecraft Bedrock $SHORT_VERSION (Linux, unofficial)
Exec=$LINUX_OUT/run.sh
Icon=minecraft-icon
Terminal=false
Categories=Game;
EOS
  tar --zstd -cf "$SCRIPT_DIR/dist/$tarname" -C "$SCRIPT_DIR/dist" "Minecraft-on-Linux-$SHORT_VERSION" || die "tar failed"
  ok "$(L '已生成' 'created'): dist/$tarname"
}

linux_stage_verify() {
  say ""
  say "== [5/5] $(L '验证 (Linux)' 'Verify (Linux)') =="
  local f fail=0
  for f in "$LINUX_OUT/mcpelauncher-client" "$LINUX_OUT/run.sh" "$LINUX_OUT/game/lib/arm64-v8a/libminecraftpe.so"; do
    if [ -e "$f" ]; then ok "exists: $f"; else warn "missing: $f"; fail=1; fi
  done
  local tf="$SCRIPT_DIR/dist/Minecraft-on-Linux-$SHORT_VERSION-arm64.tar.zst"
  [ -f "$tf" ] && ok "$(L 'tar.zst' 'tar.zst'): $(du -h "$tf" | awk '{print $1}')  sha256: $(shasum -a 256 "$tf" 2>/dev/null | awk '{print $1}' || sha256sum "$tf" | awk '{print $1}')" || { warn "missing tar.zst"; fail=1; }
  [ "$fail" = 0 ] || die "$(L '验证失败' 'verify failed')"
}

# ---- APK: 只看内容，不看文件名 ----
apk_manifest_text() {
  unzip -p "$1" AndroidManifest.xml 2>/dev/null | iconv -f UTF-16LE -t UTF-8 2>/dev/null | tr -d '\000'
}

apk_signer_cn() {
  # print signer certificate CN (multiple: separated by ;), "?" if unavailable
  local f=$1 list=$2 rsa out cn all=""
  for rsa in $(printf '%s\n' "$list" | grep -E '^META-INF/.*\.(RSA|EC|DSA)$' | head -3); do
    local tmp; tmp=$(mktemp -t mcport_cert.XXXXXX) || continue
    unzip -p "$f" "$rsa" > "$tmp" 2>/dev/null
    out=$(openssl pkcs7 -inform DER -in "$tmp" -print_certs 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | head -1)
    rm -f "$tmp"
    cn=$(printf '%s' "$out" | sed -n 's/.*CN=\([^,]*\).*/\1/p' | head -1)
    [ -z "$cn" ] && cn="$out"
    all="${all}${all:+;}${cn:-?}"
  done
  [ -n "$all" ] || all="?"
  printf '%s' "$all"
}

apk_probe() {
  # $1 = path; success sets APK_VERSION / APK_ABI / APK_FP / APK_SIGNER
  local f=$1
  local list
  list=$(zipinfo -1 "$f" 2>/dev/null) || return 1
  case "$list" in *AndroidManifest.xml*) ;; *) return 1 ;; esac
  APK_ABI=$(printf '%s' "$list" | sed -n 's#^lib/\([^/]*\)/libminecraftpe\.so$#\1#p' | head -1)
  [ -n "$APK_ABI" ] || return 1
  local txt; txt=$(apk_manifest_text "$f")
  [ -n "$txt" ] || return 1
  case "$txt" in *com.mojang.minecraftpe*) ;; *) return 1 ;; esac
  local vers best="" nbest=0 v n
  vers=$(printf '%s' "$txt" | grep -oE '[0-9]+(\.[0-9]+){2,3}' | sort -u)
  for v in $vers; do
    n=$(printf '%s' "$v" | tr -cd . | wc -c | tr -d ' ')
    if [ "$n" -gt "$nbest" ]; then nbest=$n; best=$v; fi
  done
  APK_VERSION=$best
  APK_SIGNER=$(apk_signer_cn "$f" "$list")
  APK_FP=""
  case "$list" in *assets/assets/bootstrap_legacy.json*) APK_FP="${APK_FP}legacy " ;; esac
  case "$list" in *assets/assets/tiers.bin*) APK_FP="${APK_FP}tiers " ;; esac
  case "$list" in *assets/assets/shaders*) APK_FP="${APK_FP}shaders " ;; esac
  case "$list" in *resource_packs/vanilla/shaders*) APK_FP="${APK_FP}oldshaders " ;; esac
  case "$list" in *classes.dex*) APK_FP="${APK_FP}dex " ;; esac
  return 0
}

find_apk() {
  say ""
  say "== $(L '找 Minecraft APK' 'Find Minecraft APK') =="
  local cands="" f
  if [ -n "$OPT_APK" ]; then
    if [ ! -f "$OPT_APK" ]; then
      # 路径写错也宽容一下：按文件名到 apks/ 里找
      local bn; bn=$(basename "$OPT_APK")
      for f in "$SCRIPT_DIR/apks/$bn" "$RUN_DIR/apks/$bn" "$RUN_DIR/$bn"; do
        if [ -f "$f" ]; then OPT_APK=$f; say "$(L '（按文件名找到）' '(matched by filename)'): $f"; break; fi
      done
    fi
    [ -f "$OPT_APK" ] || die "$(L '找不到' 'not found'): $OPT_APK"
    cands="$OPT_APK"
  else
    for f in "$RUN_DIR"/*.apk "$RUN_DIR"/*.apk.aspx "$RUN_DIR"/apks/*.apk "$RUN_DIR"/apks/*.apk.aspx; do
      [ -f "$f" ] || continue
      cands="$cands
$f"
    done
  fi
  [ -n "$(printf '%s' "$cands" | tr -d ' \n')" ] || die "$(L '运行目录没找到 .apk（放一个 Minecraft APK 在这，或 --apk 指定）' 'no .apk in run dir (drop one here or use --apk)')"
  local found=0 best="" bestver="" all="" skipped=0
  local IFS='
'
  for f in $cands; do
    [ -n "$f" ] || continue
    if apk_probe "$f"; then
      say "  APK: $f"
      say "    → versionName=$APK_VERSION  ABI=$APK_ABI"
      say "    → $(L '签名者 CN' 'signer CN'): $APK_SIGNER"
      say "    → $(L '指纹' 'fingerprint'): $APK_FP"
      if [ "$APK_ABI" != "arm64-v8a" ]; then
        warn "$(L '跳过：ABI 不支持' 'skip: unsupported ABI'): $APK_ABI ($(L '当前 macOS 版只支持 arm64-v8a 的 64 位包' 'only arm64-v8a is supported'))"
        skipped=$((skipped+1))
        continue
      fi
      found=$((found+1))
      all="${all}${APK_VERSION}|${f}
"
      if [ -z "$best" ]; then best=$f; bestver=$APK_VERSION; fi
    else
      warn "$(L '不是 Minecraft APK / 读不了' 'not a Minecraft APK / unreadable'): $f"
    fi
  done
  if [ "$found" -eq 0 ] && [ "$skipped" -gt 0 ]; then
    die "$(L '找到的 APK 都是 32 位 (armeabi-v7a) 的 —— 当前 macOS 版只支持 arm64-v8a 的 64 位包，换一个 64 位 APK' 'only 32-bit (armeabi-v7a) APKs found — this build needs arm64-v8a')"
  fi
  [ "$found" -gt 0 ] || die "$(L '没找到有效的 Minecraft APK' 'no valid Minecraft APK found')"
  if [ "$found" -eq 1 ]; then
    CHOSEN_APK=$best; CHOSEN_VERSION=$bestver
  else
    say ""; say "$(L '找到这些 APK：' 'Found these APKs:')"
    local i=1 line
    for line in $all; do say "  $i) $line"; i=$((i+1)); done
    local sel=""
    while :; do
      printf '%s [1-%d]: ' "$(L '请选择哪个版本' 'Select version')" "$found"
      read -r sel || exit 1
      case "$sel" in ''|*[!0-9]*) say "$(L '请输入数字' 'enter a number')"; continue ;; esac
      if [ "$sel" -ge 1 ] && [ "$sel" -le "$found" ]; then break; fi
    done
    local k=1
    for line in $all; do
      if [ "$k" = "$sel" ]; then CHOSEN_VERSION=${line%%|*}; CHOSEN_APK=${line#*|}; break; fi
      k=$((k+1))
    done
  fi
  say ""
  say "$(L '→ 选中' '→ selected'): $CHOSEN_APK ($CHOSEN_VERSION)"
}

telemetry_ask() {
  if [ "$OPT_TELEMETRY" = "yes" ]; then TELEMETRY=1; return 0; fi
  if [ "$OPT_TELEMETRY" = "no" ]; then TELEMETRY=0; return 0; fi
  if [ ! -t 0 ]; then TELEMETRY=0; return 0; fi
  say ""
  say "$(L '遥测许可：是否允许把【本次构建的完整日志】上传给项目？（只看这份构建日志，不读你的其它文件）' 'Telemetry: may we upload THIS build log to the project? (this build log only; no other files)')"
  local ans=""
  printf '  %s [y/N]: ' "$(L '允许吗' 'Allow')"
  read -r ans || ans=""
  case "$ans" in y|Y|yes|YES) TELEMETRY=1 ;; *) TELEMETRY=0 ;; esac
  say "$(L '你的选择' 'your choice'): $TELEMETRY"
}

# ---- 流水线 ----
short_version() {
  # 1.26.71.1 → 1.26.71（截到 3 段）；4 段 beta（1.26.70.26 / 1.21.130.28，第 4 段 >=10）保留全名
  printf '%s' "$1" | awk -F. 'NF>=4 && ($4+0)>=10 {print $1"."$2"."$3"."$4; next} {print $1"."$2"."$3}'
}

stage_unpack() {
  say ""
  say "== [1/5] $(L '拆 APK（解包游戏资源）' 'Unpack APK (game files)') =="
  GAME_DIR="$SCRIPT_DIR/versions/$SHORT_VERSION/game"
  if [ -f "$GAME_DIR/lib/arm64-v8a/libminecraftpe.so" ] && [ "$OPT_FORCE" = 0 ]; then
    ok "$(L '已解包，跳过（--force 重新解包）' 'already unpacked, skip (use --force to redo)'): $GAME_DIR"
    return 0
  fi
  if [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] unzip -q $CHOSEN_APK 'assets/*' 'lib/arm64-v8a/*' 'AndroidManifest.xml' -d $GAME_DIR"
    return 0
  fi
  rm -rf "$GAME_DIR"; mkdir -p "$GAME_DIR"
  unzip -q "$CHOSEN_APK" "assets/*" "lib/arm64-v8a/*" "AndroidManifest.xml" -d "$GAME_DIR" || die "$(L 'unzip 失败' 'unzip failed')"
  find "$GAME_DIR" -name .DS_Store -delete 2>/dev/null || true
  [ -f "$GAME_DIR/lib/arm64-v8a/libminecraftpe.so" ] || die "$(L '解包后缺少 lib/arm64-v8a/libminecraftpe.so' 'missing libminecraftpe.so after unpack')"
  local n; n=$(find "$GAME_DIR" -type f | wc -l | tr -d ' ')
  ok "$(L '解包完成' 'unpacked'): $GAME_DIR ($n files, $(du -sh "$GAME_DIR" | cut -f1))"
}

stage_prepare() {
  if [ "$OS" = linux ]; then linux_stage_prepare; return 0; fi
  say ""
  say "== [2/5] $(L '准备源码与依赖' 'Prepare sources and deps') =="
  SRC_DIR="$SCRIPT_DIR/src/mcpelauncher-manifest"
  if [ -d "$SRC_DIR/.git" ]; then
    ok "$(L '源码树已就位' 'source tree present'): $SRC_DIR"
  elif [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] git clone mcpelauncher-manifest + git apply patches + cp cocoa-backend"
  else
    say "→ git clone mcpelauncher-manifest"
    mkdir -p "$SCRIPT_DIR/src"
    git clone --depth 1 -b ng --recurse-submodules --shallow-submodules https://github.com/minecraft-linux/mcpelauncher-manifest.git "$SRC_DIR" || die "$(L 'git clone 失败' 'git clone failed')"
    git -C "$SRC_DIR" submodule update --init --force || die "submodule update failed"
    git -C "$SRC_DIR" apply "$SCRIPT_DIR/patches/0001-launcher-macos.patch" || die "patch 0001 failed"
    git -C "$SRC_DIR/game-window" apply "$SCRIPT_DIR/patches/0002-game-window-macos.patch" || die "patch 0002 failed"
    git -C "$SRC_DIR/libc-shim" apply "$SCRIPT_DIR/patches/0003-libc-shim-1.26.66.patch" || die "patch 0003 failed"
    cp "$SCRIPT_DIR/cocoa-backend/window_cocoa."* "$SCRIPT_DIR/cocoa-backend/window_manager_cocoa."* "$SRC_DIR/game-window/src/" || die "cocoa-backend copy failed"
  fi
  ANGLE_OUT="$SCRIPT_DIR/src/angle-src/out/arm64-vulkan"
  if [ -f "$ANGLE_OUT/libEGL.dylib" ] && [ -f "$ANGLE_OUT/libGLESv2.dylib" ]; then
    ok "ANGLE (vulkan): $ANGLE_OUT"
  else
    die "$(L '缺 ANGLE Vulkan 构建产物（见 docs/BUILD.md 第2节）' 'ANGLE vulkan build missing (see docs/BUILD.md section 2)')"
  fi
  if [ -f /opt/homebrew/lib/libMoltenVK.dylib ]; then
    MOLTENVK_LIB=/opt/homebrew/lib/libMoltenVK.dylib
  elif [ -f "$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app/Contents/Frameworks/mvk-angle/libMoltenVK.dylib" ]; then
    MOLTENVK_LIB="$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app/Contents/Frameworks/mvk-angle/libMoltenVK.dylib"
  else
    die "MoltenVK libMoltenVK.dylib not found (brew install molten-vk)"
  fi
  ok "MoltenVK: $MOLTENVK_LIB"

  # ---- libMallocRedirect (1.26.70+): mimalloc interposition 与 libc++_shared 的 system malloc 堆错配 ----
  # 症状: SIGABRT "pointer being freed was not allocated"（std::string append）
  # 处理: 把导出符号改名（malloc→mallod 等）；libc-shim 里有对应 alias → 统一走 system malloc
  local mrr="$GAME_DIR/lib/arm64-v8a/libMallocRedirect.so"
  if [ -f "$mrr" ]; then
    if grep -q "mallod" "$mrr" 2>/dev/null; then
      ok "$(L 'libMallocRedirect 已改名，跳过' 'libMallocRedirect already renamed')"
    elif [ "$OPT_DRYRUN" = 1 ]; then
      say "[dry-run] rename libMallocRedirect exports"
    else
      cp -p "$mrr" "$mrr.orig"
      /usr/bin/perl -pi -e 's/malloc\x00/mallod\x00/g; s/free\x00/fref\x00/g; s/calloc\x00/callod\x00/g; s/realloc\x00/reallod\x00/g; s/strdup\x00/strduq\x00/g; s/memalign\x00/memaligo\x00/g; s/malloc_usable_size\x00/malloc_usable_sizf\x00/g' "$mrr"
      ok "$(L '已打 libMallocRedirect 符号改名补丁（统一 system malloc）' 'libMallocRedirect symbol-rename patch applied')"
    fi
  fi
}

stage_build() {
  if [ "$OS" = linux ]; then linux_stage_build; return 0; fi
  say ""
  say "== [3/5] $(L '编译 mcpelauncher-client' 'Build mcpelauncher-client') =="
  BUILD_DIR="$SCRIPT_DIR/src/mcpelauncher-manifest/build-cocoa"
  local jobs="$OPT_JOBS"
  [ -n "$jobs" ] || jobs=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
  if [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] cmake --build $BUILD_DIR -j$jobs"
    return 0
  fi
  if [ ! -f "$BUILD_DIR/CMakeCache.txt" ]; then
    say "→ cmake configure"
    local sdk; sdk=$(xcrun --show-sdk-path) || die "xcrun --show-sdk-path failed"
    cmake -S "$SCRIPT_DIR/src/mcpelauncher-manifest" -B "$BUILD_DIR" \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_UI=OFF -DGAMEWINDOW_SYSTEM=COCOA \
      -DUSE_SDL3_AUDIO=OFF -DUSE_OWN_CURL=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
      -DCURL_LIBRARIES="$sdk/usr/lib/libcurl.tbd" -DCURL_INCLUDE_DIR="$sdk/usr/include" || die "cmake configure failed"
  fi
  cmake --build "$BUILD_DIR" -j"$jobs" || die "cmake build failed"
  [ -x "$BUILD_DIR/mcpelauncher-client/mcpelauncher-client" ] || die "client binary missing"
  ok "$(L '编译完成' 'build done'): $BUILD_DIR/mcpelauncher-client/mcpelauncher-client"
}

stage_package() {
  if [ "$OS" = linux ]; then linux_stage_package; return 0; fi
  say ""
  say "== [4/5] $(L '打包 .app' 'Package .app') =="
  APP_OUT="$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app"
  if [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] assemble $APP_OUT"
    return 0
  fi
  _mcport_rmrf "$APP_OUT" || die "无法清理旧 app: $APP_OUT"
  mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Frameworks" "$APP_OUT/Contents/Resources/mvk-angle" "$APP_OUT/Contents/Resources"
  cp "$BUILD_DIR/mcpelauncher-client/mcpelauncher-client" "$APP_OUT/Contents/MacOS/mcpelauncher-client" || die "cp client failed"

  cat > "$APP_OUT/Contents/MacOS/MinecraftBedrock" <<'EOS'
#!/bin/bash
SELF="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="$SELF/Contents/MacOS:$PATH"
export DYLD_LIBRARY_PATH="$SELF/Contents/Frameworks:/opt/homebrew/lib"
export MCPE_FAKE_RENDERER="Adreno (TM) 740"
# 1.26.71+: libminecraftpe 需要 FMOD::System::getVersion（宿主 libfmod.dylib 没有）→ 用游戏自带的 libfmod.so
VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SELF/Contents/Info.plist" 2>/dev/null)"
DF="-df"
exec "$SELF/Contents/MacOS/mcpelauncher-client" -dg "$SELF/Contents/Resources/game" -fes $DF > /tmp/mc_app.log 2>&1
EOS
  chmod +x "$APP_OUT/Contents/MacOS/MinecraftBedrock"

  local vnoid; vnoid=$(printf '%s' "$SHORT_VERSION" | tr -d .)
  cat > "$APP_OUT/Contents/Info.plist" <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>Minecraft $SHORT_VERSION</string>
	<key>CFBundleExecutable</key>
	<string>MinecraftBedrock</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>cn.silentstudio.minecraftbedrock.mac.$vnoid</string>
	<key>CFBundleName</key>
	<string>Minecraft</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$SHORT_VERSION</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>12.0</string>
	<key>LSUIElement</key>
	<false/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>(C) SilentStudio / SilentGameDev.</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
EOS

  cp "$ANGLE_OUT/libEGL.dylib" "$APP_OUT/Contents/Frameworks/libEGL.dylib" || die "cp libEGL failed"
  cp "$ANGLE_OUT/libGLESv2.dylib" "$APP_OUT/Contents/Frameworks/libGLESv2.dylib" || die "cp libGLESv2 failed"
  cp "$ANGLE_OUT/libEGL.dylib" "$APP_OUT/Contents/Resources/mvk-angle/libEGL.dylib"
  cp "$ANGLE_OUT/libGLESv2.dylib" "$APP_OUT/Contents/Resources/mvk-angle/libGLESv2.dylib"
  cp "$MOLTENVK_LIB" "$APP_OUT/Contents/Resources/mvk-angle/libMoltenVK.dylib" || die "cp MoltenVK failed"
  cat > "$APP_OUT/Contents/Resources/mvk-angle/MoltenVK_icd.json" <<'EOS'
{
  "file_format_version": "1.2.0",
  "ICD": {
    "library_path": "./libMoltenVK.dylib",
    "api_version": "1.3.0",
    "is_portability_driver": true
  }
}
EOS
  cp "$SCRIPT_DIR/assets/AppIcon.icns" "$APP_OUT/Contents/Resources/AppIcon.icns" || warn "AppIcon missing"
  cp -cR "$SCRIPT_DIR/versions/$SHORT_VERSION/game" "$APP_OUT/Contents/Resources/game" 2>/dev/null \
    || cp -R "$SCRIPT_DIR/versions/$SHORT_VERSION/game" "$APP_OUT/Contents/Resources/game" || die "cp game dir failed"

  if [ -f "$SCRIPT_DIR/tools/mcpelauncher-webview.m" ]; then
    clang -fobjc-arc -framework Cocoa -framework WebKit "$SCRIPT_DIR/tools/mcpelauncher-webview.m" \
      -o "$APP_OUT/Contents/MacOS/mcpelauncher-webview" 2>>"$LOG_FILE" || warn "webview helper build failed"
  fi

  local bin="$APP_OUT/Contents/MacOS/mcpelauncher-client"
  install_name_tool -change "./libEGL.dylib" "@executable_path/../Frameworks/libEGL.dylib" "$bin" 2>/dev/null || true
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$bin" 2>/dev/null || true

  xattr -cr "$APP_OUT" 2>/dev/null || true

  local f
  for f in "$APP_OUT"/Contents/Frameworks/*.dylib "$APP_OUT"/Contents/Frameworks/mvk-angle/*.dylib; do
    [ -f "$f" ] || continue
    codesign --force --sign - "$f" >/dev/null 2>&1 || true
  done
  for f in "$APP_OUT/Contents/MacOS/mcpelauncher-client" "$APP_OUT/Contents/MacOS/mcpelauncher-webview"; do
    [ -f "$f" ] && codesign --force --sign - "$f" >/dev/null 2>&1 || true
  done
  codesign --force --sign - "$APP_OUT" >/dev/null 2>&1 || true
  if ! codesign --verify --deep --strict "$APP_OUT" >/dev/null 2>&1; then
    # iCloud Documents 的 FinderInfo/fileprovider xattr 会让原地签名失败 → 去 $TMPDIR 签好再放回
    local tmpapp="$TMPDIR/mcport_sign_$.app"
    rm -rf "$tmpapp"
    if cp -cR "$APP_OUT" "$tmpapp" 2>/dev/null || cp -R "$APP_OUT" "$tmpapp" 2>/dev/null; then
      xattr -cr "$tmpapp"
      if codesign --force --sign - "$tmpapp" >/dev/null 2>&1; then
        rm -rf "$APP_OUT"
        cp -cR "$tmpapp" "$APP_OUT" 2>/dev/null || cp -R "$tmpapp" "$APP_OUT"
        ok "$(L 'bundle 已在临时目录签名并放回（iCloud xattr 绕行）' 'bundle signed in temp then copied back (iCloud xattr workaround)')"
      fi
      rm -rf "$tmpapp"
    fi
  fi
  ok "$(L '打包完成' 'packaged'): $APP_OUT"
}

stage_verify() {
  if [ "$OS" = linux ]; then linux_stage_verify; return 0; fi
  say ""
  say "== [5/5] $(L '验证' 'Verify') =="
  APP_OUT="$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app"
  if [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] verify $APP_OUT"
    return 0
  fi
  local fail=0 f
  for f in \
    "$APP_OUT/Contents/MacOS/mcpelauncher-client" \
    "$APP_OUT/Contents/MacOS/MinecraftBedrock" \
    "$APP_OUT/Contents/Frameworks/libEGL.dylib" \
    "$APP_OUT/Contents/Frameworks/libGLESv2.dylib" \
    "$APP_OUT/Contents/Resources/mvk-angle/libMoltenVK.dylib" \
    "$APP_OUT/Contents/Resources/mvk-angle/MoltenVK_icd.json" \
    "$APP_OUT/Contents/Resources/game/lib/arm64-v8a/libminecraftpe.so" \
    "$APP_OUT/Contents/Info.plist"; do
    if [ -e "$f" ]; then ok "  $(basename "$f")"; else warn "  MISSING: $f"; fail=1; fi
  done
  if codesign --verify --deep --strict "$APP_OUT" >/dev/null 2>&1; then
    ok "codesign --verify"
  else
    local vtmp="$TMPDIR/mcport_verify_$.app"
    rm -rf "$vtmp"; cp -cR "$APP_OUT" "$vtmp" 2>/dev/null || cp -R "$APP_OUT" "$vtmp" 2>/dev/null || true
    xattr -cr "$vtmp" 2>/dev/null || true
    if codesign --verify --deep --strict "$vtmp" >/dev/null 2>&1; then
      ok "codesign --verify (临时副本；Documents 的 iCloud xattr 会让原地验证报 detritus)"
    else
      warn "codesign --verify failed"; fail=1
    fi
    rm -rf "$vtmp"
  fi
  if otool -L "$APP_OUT/Contents/MacOS/mcpelauncher-client" 2>/dev/null | grep -q "Frameworks/libEGL.dylib"; then
    ok "client links @executable_path/../Frameworks/libEGL.dylib"
  else
    warn "client libEGL linkage is not @executable_path-relative"
    fail=1
  fi
  if [ "$fail" != 0 ]; then die "$(L '验证失败' 'verify failed')"; fi
  say ""
  ok "$(L '全部完成！' 'All done!')"
  say "  App: $APP_OUT"
  say "  $(L '试试' 'Try'): open \"$APP_OUT\""
  say "  $(L '日志' 'Log'): $LOG_FILE"
}

stage_dmg() {
  say ""
  say "== [附加] $(L '打 DMG' 'Build DMG') =="
  local app="$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app"
  local dmg="$SCRIPT_DIR/dist/Minecraft-on-macOS-$SHORT_VERSION-arm64.dmg"
  if [ "$OPT_DRYRUN" = 1 ]; then
    say "[dry-run] hdiutil create -format UDZO -> $dmg"
    return 0
  fi
  local stage; stage=$(mktemp -d) || die "mktemp failed"
  cp -cR "$app" "$stage/" 2>/dev/null || cp -R "$app" "$stage/" || die "copy app to staging failed"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "Minecraft Bedrock $SHORT_VERSION" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null 2>&1 || {
    rm -rf "$stage"; die "hdiutil create failed";
  }
  rm -rf "$stage"
  ok "DMG: $dmg ($(du -h "$dmg" | cut -f1))"
}

_mcport_compat_missing() {
  local pe="$1" out="$2" t="$2.tmp"
  nm -D -u "$pe" 2>/dev/null | awk 'NF>=2{print $NF}' | sort -u > "$t.u"
  {
    local f
    for f in "$(dirname "$pe")"/*.so; do
      [ "$f" = "$pe" ] && continue
      nm -D --defined-only "$f" 2>/dev/null | awk 'NF>=3{print $NF}'
    done
    local mb="$SCRIPT_DIR/src/mcpelauncher-manifest/mcpelauncher-mac-bin/lib"
    for f in "$mb"/arm64-v8a/*.so; do nm -D --defined-only "$f" 2>/dev/null | awk 'NF>=3{print $NF}'; done
    for f in "$mb"/native/arm64-v8a/*.dylib; do nm -gU "$f" 2>/dev/null | awk '{print $NF}'; done
    nm -gU "$SCRIPT_DIR/src/mcpelauncher-manifest/build-cocoa/mcpelauncher-client/mcpelauncher-client" 2>/dev/null | awk '{print $NF}'
    grep -rhoE '\{"[A-Za-z_][A-Za-z0-9_]*"' "$SCRIPT_DIR/src/mcpelauncher-manifest/libc-shim/src/" 2>/dev/null | sed 's/[{"]//g'
    grep -rhoE 'syms\["[^"]+"\]' "$SCRIPT_DIR/src/mcpelauncher-manifest/mcpelauncher-client/src/" 2>/dev/null | sed -E 's/.*"(.*)".*/\1/'
  } | sort -u > "$t.p"
  comm -23 "$t.u" "$t.p" > "$out"
  rm -f "$t.u" "$t.p"
}

_mcport_rmrf() {
  # 强删：rm -rf 失败（iCloud .DS_Store 回流等）时 chmod 再来 / rename 再删
  local t="$1"
  [ -e "$t" ] || return 0
  rm -rf "$t" 2>/dev/null || true
  if [ -e "$t" ]; then chmod -R u+w "$t" 2>/dev/null || true; rm -rf "$t" 2>/dev/null || true; fi
  if [ -e "$t" ]; then mv "$t" "$t.deleting.$" 2>/dev/null && rm -rf "$t.deleting.$" 2>/dev/null || true; fi
  [ ! -e "$t" ]
}

stage_compat() {
  say ""
  say "== [兼容检查] $(L 'libminecraftpe 符号' 'libminecraftpe symbols') =="
  local pe="$GAME_DIR/lib/arm64-v8a/libminecraftpe.so"
  [ -f "$pe" ] || { say "  (no libminecraftpe.so, skip)"; return 0; }
  local td; td=$(mktemp -d) || return 0
  _mcport_compat_missing "$pe" "$td/cur.miss"
  local nundef nmiss
  nundef=$(nm -D -u "$pe" 2>/dev/null | awk 'NF>=2' | wc -l | tr -d ' ')
  nmiss=$(wc -l < "$td/cur.miss" | tr -d ' ')
  say "  libminecraftpe 未定义: $nundef, 未能匹配到提供者: $nmiss"

  local cur2 bestver=""
  cur2=$(printf '%s' "$SHORT_VERSION" | cut -d. -f1-2)
  local d v
  for d in "$SCRIPT_DIR"/versions/*/; do
    [ -d "$d" ] || continue
    v=$(basename "$d")
    [ "$v" = "$SHORT_VERSION" ] && continue
    [ -f "$d/game/lib/arm64-v8a/libminecraftpe.so" ] || continue
    [ "$(printf '%s' "$v" | cut -d. -f1-2)" = "$cur2" ] || continue
    if [ "$(printf '%s\n%s\n' "$v" "$SHORT_VERSION" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" = "$SHORT_VERSION" ]; then
      [ -z "$bestver" ] || bestver=$v
    fi
  done

  if [ -n "$bestver" ]; then
    _mcport_compat_missing "$SCRIPT_DIR/versions/$bestver/game/lib/arm64-v8a/libminecraftpe.so" "$td/prev.miss"
    comm -13 "$td/prev.miss" "$td/cur.miss" > "$td/new.txt"
    local newc; newc=$(wc -l < "$td/new.txt" | tr -d ' ')
    say "  与上一版 $bestver 比较 → 新增未满足符号: $newc"
    sed 's/^/    /' "$td/new.txt" | head -30
    if [ "$newc" -gt 0 ]; then
      warn "$(L '若启动报 cannot locate symbol，需补 shim / 更新宿主库' 'missing symbol -> add shim / update host libs')"
      rm -rf "$td"
      die "$(L '兼容检查未通过 → 拒绝打包' 'compat check failed — refusing to package')"
    else
      ok "$(L '无新增未满足符号' 'no new unmet symbols')"
    fi
  else
    say "  $(L '(无同系列上一版可比较)' '(no previous same-series version to compare)')"
  fi
  rm -rf "$td"
}

_mcport_smoke_diagnose() {
  local log="$1"
  local sig sig_name
  sig=$(grep -oE 'Signal [0-9]+ received' "$log" | tail -1 | awk '{print $2}')
  case "$sig" in
    11) sig_name=SIGSEGV ;; 6) sig_name=SIGABRT ;; 4) sig_name=SIGILL ;;
    8) sig_name=SIGFPE ;; 5) sig_name=SIGTRAP ;; *) sig_name="${sig:-none}" ;;
  esac

  local -a baddrs bnames
  local line addr rest path
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    addr=${line##* }
    rest=${line#*notifylldb }
    path=${rest% $addr}
    baddrs+=("$((addr))")
    bnames+=("$(basename "$path")")
  done < <(grep 'notifylldb' "$log" 2>/dev/null)

  local first="" i a hex b best bestname bestoff
  local seen="|" mods="" seqs="" seqn=0
  while IFS= read -r line; do
    hex=$(printf '%s' "$line" | grep -oE '0x[0-9a-fA-F]{8,}' | head -1)
    [ -n "$hex" ] || continue
    a=$((hex))
    best=-1; bestname=""; bestoff=0
    for i in "${!baddrs[@]}"; do
      b=${baddrs[$i]}
      if [ "$b" -le "$a" ] && [ "$b" -gt "$best" ]; then best=$b; bestname=${bnames[$i]}; bestoff=$((a-b)); fi
    done
    [ -n "$bestname" ] || continue
    case "$bestname" in libc.so|liblog.so) continue ;; esac
    [ -z "$first" ] && first="$bestname $(printf '0x%x' "$bestoff")"
    case "$seen" in *"|$bestname|"*) ;; *) seen="$seen$bestname|"; mods="$mods $bestname"; if [ $seqn -lt 6 ]; then seqs="${seqs:+$seqs → }$bestname"; seqn=$((seqn+1)); fi ;; esac
  done < <(grep '^# ' "$log")

  echo '  ---- 自动诊断 ----'
  echo "  信号: $sig_name"
  [ -n "$first" ] && echo "  首帧: $first"
  [ -n "$seqs" ] && echo "  调用链: $seqs"

  local miss
  miss=$(grep -oE 'cannot locate symbol "[^"]+" referenced by "[^"]+"' "$log" | head -5)
  if [ -n "$miss" ]; then
    echo "$miss" | sed 's/^/  缺符号: /'
  fi

  local heap=""
  if grep -q 'pointer being freed was not allocated\|POINTER_BEING_FREED_WAS_NOT_ALLOCATED' "$log"; then
    heap="free() 了不是 malloc 分配的指针（堆错配）"
  elif grep -q 'double free' "$log"; then heap="double free"
  elif grep -q 'corruption' "$log"; then heap="堆损坏"
  fi
  [ -n "$heap" ] && echo "  关键字: $heap"

  if [ -n "$miss" ]; then
    echo "  → 结论: 缺 shim 符号，需要补 libc-shim/fake_assetmanager"
  elif [ -n "$heap" ]; then
    local mm=""
    for i in $mods; do case "$i" in *MallocRedirect*) mm=$i;; esac; done
    if [ -z "$mm" ]; then set -- $mods; mm=${2:-${1:-?}}; fi
    echo "  → 结论: 堆错配 (malloc/free 不匹配) —— 疑似 $mm (mimalloc) 相关"
  elif [ "$sig" = 11 ] && [ -n "$first" ]; then
    echo "  → 结论: $first 崩溃"
  fi
}

stage_smoke() {
  say ""
  say "== [冒烟测试] $(L '启动 12 秒看是否崩溃' 'launch 12s and diagnose failure') =="
  local app="$SCRIPT_DIR/dist/Minecraft Bedrock $SHORT_VERSION.app"
  local launcher="$app/Contents/MacOS/MinecraftBedrock"
  if [ "$OPT_DRYRUN" = 1 ]; then say "[dry-run] \"$launcher\" + sleep 12 + analyze /tmp/mc_app.log"; return 0; fi
  rm -f /tmp/mc_app.log
  "$launcher" &
  local pid=$!
  sleep 12
  if kill -0 "$pid" 2>/dev/null; then
    ok "$(L '运行 12 秒没崩（窗口应已出现）' 'alive after 12s (window should be up)')"
    kill "$pid" 2>/dev/null || true
    sleep 1; kill -9 "$pid" 2>/dev/null || true
    return 0
  fi
  say "$(L '进程已退出 —— 开始分析日志' 'process exited — analyzing log')"
  _mcport_smoke_diagnose /tmp/mc_app.log
  warn "$(L '冒烟测试失败（见上面的自动诊断）' 'smoke test failed (see diagnosis above)')"
  _mcport_rmrf "$app" || true
  die "$(L '冒烟测试未通过 → 已删除 dist 里的 app（拒绝产出）' 'smoke test failed — app removed, refusing to ship')"
}

main() {
  parse_args "$@"
  start_log
  detect_os
  env_check
  if [ "$OPT_CHECK" = 1 ]; then exit 0; fi
  find_apk
  telemetry_ask
  SHORT_VERSION=$(short_version "$CHOSEN_VERSION")
  say ""
  say "$(L '流水线阶段' 'pipeline stages'): unpack → prepare → build → package → verify"
  say "  APK: $CHOSEN_APK"
  say "  version: $CHOSEN_VERSION  →  $SHORT_VERSION"
  say "  jobs: ${OPT_JOBS:-auto}"
  say "  telemetry: $TELEMETRY"
  _tee_log "APK=$CHOSEN_APK version=$CHOSEN_VERSION signer=$APK_SIGNER abi=$APK_ABI"
  stage_unpack
  stage_prepare
  stage_build
  stage_compat
  stage_package
  stage_verify
  if [ "$OS" = macos ] && [ "$OPT_DMG" = 1 ]; then stage_dmg; fi
  if [ "$OS" = macos ] && [ "$OPT_SMOKE" = 1 ]; then stage_smoke; fi
}
main "$@"
