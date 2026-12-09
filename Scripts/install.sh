#!/bin/zsh
# AI Video Cutty 一键安装脚本（面向普通创作者，无需 Homebrew、Xcode 或管理员密码）。
# 用法：curl -fsSL https://raw.githubusercontent.com/swhwbobobo/ai-video-cutty/main/Scripts/install.sh | zsh

emulate -LR zsh
set -euo pipefail

readonly APP_NAME='AI Video Cutty'
readonly REPO='swhwbobobo/ai-video-cutty'
readonly DEFAULT_DMG_URL="https://github.com/${REPO}/releases/latest/download/AI-Video-Cutty-macOS.dmg"

dmg_url="$DEFAULT_DMG_URL"
local_dmg=''
app_dir=''
skip_ffmpeg=0
force_ffmpeg=0
no_launch=0
dry_run=0

work_dir=''
mount_dir=''
mounted=0

log() { print -- "[AI Video Cutty] $*"; }
warn() { print -u2 -- "[AI Video Cutty] 提示：$*"; }
fail() { print -u2 -- "[AI Video Cutty] 安装失败：$*"; exit 1; }

usage() {
  cat <<'EOF'
AI Video Cutty 一键安装脚本

用法：
  curl -fsSL https://raw.githubusercontent.com/swhwbobobo/ai-video-cutty/main/Scripts/install.sh | zsh
  zsh Scripts/install.sh [选项]

选项：
  --app-dir <路径>   指定安装目录（默认 /Applications，无权限时自动使用 ~/Applications）
  --dmg <路径>       从本地 DMG 安装（跳过下载）
  --url <地址>       指定 DMG 下载地址
  --skip-ffmpeg      只装应用，暂不安装 FFmpeg（普通预览与图片功能不受影响）
  --force-ffmpeg     即使已安装过 FFmpeg，也强制重新下载安装
  --no-launch        安装完成后不自动打开应用
  --dry-run          只打印会执行的步骤，不下载、不写入任何文件
  -h, --help         显示本帮助
EOF
}

cleanup() {
  local exit_status=$?
  if (( mounted )) && [[ -n "$mount_dir" ]]; then
    hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || hdiutil detach -force "$mount_dir" -quiet >/dev/null 2>&1 || true
  fi
  if [[ -n "$work_dir" && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
  exit "$exit_status"
}
trap cleanup EXIT HUP INT TERM

while (( $# )); do
  case "$1" in
    --app-dir)
      shift
      (( $# )) || fail '--app-dir 需要提供目录路径。'
      app_dir="$1"
      ;;
    --dmg)
      shift
      (( $# )) || fail '--dmg 需要提供本地 DMG 路径。'
      local_dmg="$1"
      ;;
    --url)
      shift
      (( $# )) || fail '--url 需要提供下载地址。'
      dmg_url="$1"
      ;;
    --skip-ffmpeg) skip_ffmpeg=1 ;;
    --force-ffmpeg) force_ffmpeg=1 ;;
    --no-launch) no_launch=1 ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "不认识的参数：$1（可用 --help 查看用法）" ;;
  esac
  shift
done

[[ "$(uname -s)" == 'Darwin' ]] || fail 'AI Video Cutty 仅支持 macOS。'

if [[ -z "$app_dir" ]]; then
  if [[ -d '/Applications' && -w '/Applications' ]]; then
    app_dir='/Applications'
  else
    app_dir="${HOME}/Applications"
  fi
fi

target_app="${app_dir}/${APP_NAME}.app"

if (( dry_run )); then
  log '演练模式（不会下载或修改任何文件）：'
  if [[ -n "$local_dmg" ]]; then
    log "1. 使用本地安装包：${local_dmg}"
  else
    log "1. 从 GitHub 下载最新版安装包：${dmg_url}"
  fi
  log "2. 安装到：${target_app}"
  log '3. 自动清理首次下载拦截标记，避免系统弹窗阻止打开'
  if (( skip_ffmpeg )); then
    log '4. 已跳过 FFmpeg 安装（可随时在应用内再装）'
  else
    log '4. 自动安装用户级 FFmpeg/ffprobe（无需 Homebrew 或密码）'
  fi
  exit 0
fi

command -v hdiutil >/dev/null 2>&1 || fail '系统缺少 hdiutil，无法挂载 DMG。'
command -v ditto >/dev/null 2>&1 || fail '系统缺少 ditto，无法复制应用。'

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-video-cutty-install.XXXXXX")" || fail '无法创建临时目录。'
mount_dir="${work_dir}/mount"
mkdir -p -- "$mount_dir"

dmg_path="$local_dmg"
if [[ -z "$dmg_path" ]]; then
  command -v curl >/dev/null 2>&1 || fail '系统缺少 curl，无法下载安装包。'
  dmg_path="${work_dir}/AI-Video-Cutty-macOS.dmg"
  log '正在从 GitHub 下载最新版 AI Video Cutty…'
  curl --fail --location --proto '=https' --tlsv1.2 --connect-timeout 20 --retry 2 --retry-delay 1 \
    --progress-bar --output "$dmg_path" "$dmg_url" || fail '下载失败，请检查网络连接后重试。'
else
  [[ -f "$dmg_path" ]] || fail "找不到本地安装包：${dmg_path}"
fi

log '正在打开安装包…'
hdiutil_err=''
if ! hdiutil_err="$(hdiutil attach -readonly -nobrowse -noverify -mountpoint "$mount_dir" "$dmg_path" 2>&1 >/dev/null)"; then
  fail "无法打开 DMG 安装包：${hdiutil_err:-请确认安装包完整后重试}"
fi
mounted=1

source_app="${mount_dir}/${APP_NAME}.app"
[[ -d "$source_app" ]] || fail "安装包中未找到 ${APP_NAME}.app。"

mkdir -p -- "$app_dir" || fail "无法创建安装目录：${app_dir}"
[[ -w "$app_dir" ]] || fail "没有写入权限：${app_dir}（可用 --app-dir \"$HOME/Applications\" 安装到个人目录）"

staged_app="${app_dir}/.${APP_NAME}.app.installing.$$"
backup_app="${app_dir}/.${APP_NAME}.app.previous.$$"
rm -rf -- "$staged_app" "$backup_app"

log "正在安装到 ${target_app}…"
ditto "$source_app" "$staged_app" || { rm -rf -- "$staged_app"; fail '复制应用失败。'; }

# 清理浏览器/下载目录可能带入的隔离标记，避免朋友首次打开时被系统拦截弹窗困扰。
xattr -dr com.apple.quarantine "$staged_app" >/dev/null 2>&1 || true

# 若正在升级标准目录中的旧版本且允许启动，先平滑退出旧进程，避免替换后仍停留在旧版本。
if (( ! no_launch )) && [[ -e "$target_app" ]] && [[ "$app_dir" == '/Applications' || "$app_dir" == "${HOME}/Applications" ]]; then
  if pgrep -x 'MediaPreview' >/dev/null 2>&1; then
    osascript -e 'tell application "AI Video Cutty" to quit' >/dev/null 2>&1 || true
    sleep 0.5
  fi
fi

# 原子替换旧版本，若替换失败自动还原旧版本。
if [[ -e "$target_app" ]]; then
  mv -- "$target_app" "$backup_app" || { rm -rf -- "$staged_app"; fail "无法替换现有应用：${target_app}"; }
fi
if ! mv -- "$staged_app" "$target_app"; then
  if [[ -e "$backup_app" ]]; then
    mv -- "$backup_app" "$target_app" || true
  fi
  rm -rf -- "$staged_app"
  fail "无法写入目标路径：${target_app}"
fi
rm -rf -- "$backup_app"

hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || true
mounted=0

if (( ! skip_ffmpeg )); then
  ffmpeg_bin_dir="${AI_VIDEO_CUTTY_BIN_DIR:-${FINDER_MEDIA_PREVIEW_BIN_DIR:-${HOME}/Library/Application Support/AI Video Cutty/bin}}"
  ffmpeg_script="${target_app}/Contents/Resources/install_ffmpeg.sh"
  if (( ! force_ffmpeg )) && [[ -x "${ffmpeg_bin_dir}/ffmpeg" && -x "${ffmpeg_bin_dir}/ffprobe" ]] && \
     "${ffmpeg_bin_dir}/ffmpeg" -version >/dev/null 2>&1 && "${ffmpeg_bin_dir}/ffprobe" -version >/dev/null 2>&1; then
    log '已检测到可用的 FFmpeg / ffprobe，跳过重复下载。'
  elif [[ -x "$ffmpeg_script" ]]; then
    log '正在准备 FFmpeg（用于视频 A/B 裁切导出与音频提取，无需 Homebrew 或密码）…'
    if ! zsh "$ffmpeg_script"; then
      warn 'FFmpeg 暂未安装成功（不影响普通预览和图片功能），稍后可在应用内点击“安装 FFmpeg…”重试。'
    fi
  fi
fi

if (( ! no_launch )); then
  log '正在启动 AI Video Cutty（注册访达右键服务）…'
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target_app" >/dev/null 2>&1 || true
  /System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
  open -a "$target_app" >/dev/null 2>&1 || true
fi

print -- ''
log "安装完成！已装到：${target_app}"
log '使用方法：在访达（Finder）里选中任意视频、音频或图片，按 ⌘S（或在「访达 → 服务 → 显示 AI Video Cutty」）即可秒开。'
log '提示：若 ⌘S 未生效，可在「系统设置 → 键盘 → 键盘快捷键 → 服务」里为「显示 AI Video Cutty」绑定 ⌘S。'
