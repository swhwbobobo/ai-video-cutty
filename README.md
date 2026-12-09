# AI Video Cutty

看个素材而已，没必要先把达芬奇或剪映启动起来，再等它加载半天。

AI Video Cutty 就是为这件小事做的：在访达（Finder）里选中本地视频、音频或图片，直接秒开。粗大的缩略图时间线一眼就能找画面，还能逐帧看、设 A/B 点循环、自由拖四角改画幅裁切并直接导出。完全免费、纯本地运行，不上传你的任何素材。

---

## 怎么安装（macOS 13 及以上）

### 方式一：一行命令全自动安装（最省心，推荐）

打开 macOS 自带的「终端（Terminal）」，复制粘贴下面这一行后按回车：

```zsh
curl -fsSL https://raw.githubusercontent.com/swhwbobobo/ai-video-cutty/main/Scripts/install.sh | zsh
```

这一行会自动帮你完成全部事情：**下载最新版应用 → 安装到「应用程序」→ 避开首次打开的系统拦截弹窗 → 自动配好视频导出所需的 FFmpeg（走国内高速源，无需 Homebrew、无需密码）→ 启动并注册访达服务**。全程约 10 秒，装完即用。

### 方式二：直接点链接下载安装包（不想用终端）

1. 点这里直接下载：[⬇️ 下载最新版 AI Video Cutty（macOS 安装包）](https://github.com/swhwbobobo/ai-video-cutty/releases/latest/download/AI-Video-Cutty-macOS.dmg)
2. 双击打开下载好的 DMG，把 **AI Video Cutty** 拖到旁边的 **Applications（应用程序）** 里。
3. 打开 **AI Video Cutty**：
   - 如果 macOS 弹出“无法验证开发者”或拦截提示，请打开 **系统设置 → 隐私与安全性**，滑到最下面找到 AI Video Cutty，点 **仍要打开**（只需要点这一次，以后直接打开）。
4. 普通看片、截图、图片裁切压缩都已开箱即用；如果需要视频 A/B 裁切导出或提取音频，再双击安装包里的 **安装 FFmpeg（无需 Homebrew）.command** 即可（不需要 Homebrew，也不需要管理员密码）。

---

## 怎么快速打开素材（访达 `⌘S`）

装好并至少打开过一次 AI Video Cutty 后：

1. 在访达（Finder）里点选任意一个视频、音频或图片。
2. 按 `⌘S`（或顶部菜单 **访达 → 服务 → 显示 AI Video Cutty**）即可秒开预览。
3. 如果按 `⌘S` 没有反应，打开 **系统设置 → 键盘 → 键盘快捷键 → 服务**，找到 **显示 AI Video Cutty**，给它填上 `⌘S` 就行。

---

## 它能做什么

- **秒开素材**：访达里选中视频、音频或图片就能开，不用等大型剪辑软件加载。
- **粗大的缩略图时间线**：直接铺开缩略图，鼠标划到哪儿就看到哪儿；设好 A/B 点后还能拖顶部黄色条整体平移选区。
- **A/B 点循环与无损优先裁切**：反复看一个动作或一句对白；目标大小留空时尽量保留原码流（支持 HEVC / ProRes / H.264），只处理切点必要部分；填目标大小或改画幅/变速时自动高质量导出，绝不改原片。
- **自由拖动四角改画幅 / 裁切**：支持原始比例、1:1、4:3 / 3:4、16:9 / 9:16、2.39:1 与自由框选，四个角都能精准拖动，并支持横竖画幅一键切换、适应画布补黑边、头/尾补黑或补首帧。
- **逐帧查看与快捷键穿梭**：暂停后 `←` / `→` 逐帧；播放时按住 `←` / `→` 临时 1.5× 倒放/快进；`⌘←` / `⌘→` 前后跳 5%；支持 J/K/L 与 0.5×–8× 倍速。
- **视频旋转、镜像、缩放与一键原画截图**：横竖错了现场转，触控板捏合放大看细节，一键保存同分辨率当前帧 JPG。
- **图片裁切、转 JPG 与按目标体积压缩**：四角直接拖着裁，支持另存新文件或覆盖原图；平台限体积时直接填 MB 上限自动压到目标以下。
- **一键提取音频**：支持 WAV（默认）、MP3、AAC（M4A），有 A/B 点导出选段，没设则导出整轨。
- **顶部直出媒体参数**：分辨率、帧率、码率、编码、色彩（含 HDR HLG/PQ）与音频信息一目了然。
- **快捷键自定义**：除了 `⌘S` 固定留给访达入口，其它常用操作都能在右上角「快捷键设置」里按习惯改。

## 常用默认快捷键

| 操作 | 默认快捷键 |
| --- | --- |
| 播放 / 暂停 | `Space` |
| 关闭预览 | `⌘Q` |
| 后跳 / 前跳 5% | `⌘←` / `⌘→` |
| 跳到 A 点 / B 点 | `⌘↑` / `⌘↓` |
| 倒向穿梭 / 暂停 / 正向穿梭 | `J` / `K` / `L` |
| 设置 A / B 标记 | `I` / `O` |
| 从开头重新播放 | `R` |
| 切换循环 | `P` |
| 清除 A/B 标记 | `X` |
| 静音 / 取消静音 | `M` |
| 重置视频或图像缩放 | `0` |
| 暂停视频时逐帧 | `←` / `→` |
| 播放视频时临时穿梭 | 按住 `←` / `→` |
| 降低 / 提高音量 | `↓` / `↑` |

---

## 隐私说明

所有预览、元数据读取、裁切、截图和导出都在你的本机完成。没有任何账号登录、数据上报或云端上传；唯一联网场景只有你主动安装应用或 FFmpeg 时从 GitHub / 国内镜像拉取安装包。

---

<details>
<summary>开发者从源码构建、测试与开源说明（普通用户无需展开）</summary>

### 从源码构建与测试

需要 macOS 13+ 与支持 Swift 6 的 Xcode Command Line Tools：

```zsh
git clone https://github.com/swhwbobobo/ai-video-cutty.git
cd ai-video-cutty
swift build -c release
swift test
```

若 Apple Silicon 机器的终端运行在 Rosetta/x86 环境，请使用：

```zsh
arch -arm64 swift test
```

构建应用包与 DMG 安装盘：

```zsh
Scripts/build.sh
Scripts/package_dmg.sh
```

- `Scripts/build.sh` 输出 `build/AI Video Cutty.app`（含图标、中文使用说明、`smart_trim.py` 与可选 FFmpeg 安装脚本）。
- `Scripts/package_dmg.sh` 输出 `dist/AI-Video-Cutty-macOS.dmg`（不覆盖已有 DMG）。

### FFmpeg 运行时与开源许可

- AI Video Cutty 本体采用 [MIT License](LICENSE)，应用包内不捆绑 FFmpeg 二进制文件。
- 可选安装脚本将 `ffmpeg-static b6.1.1`（GPL-3.0-or-later）安装到 `~/Library/Application Support/AI Video Cutty/bin`，优先国内 `npmmirror`、连接失败时回退 GitHub 上游，并校验固定 SHA-256；详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- 详细文档：[中文使用说明](Docs/使用说明.md) · [架构说明](Docs/ARCHITECTURE.md) · [安全策略](SECURITY.md) · [贡献指南](CONTRIBUTING.md) · [更新日志](CHANGELOG.md)

</details>
