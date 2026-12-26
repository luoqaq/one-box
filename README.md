# OneBox

macOS 菜单栏工具箱。本机运行，工具数据不做云同步。

## 功能

- **工具箱**：分类、搜索、固定工具；菜单栏或 ⌃⌥Space 打开
- **剪贴板历史**：文本/图片，搜索、置顶、清理；⌃⌥V
- **截图、标注与短录屏**：区域/窗口截图，箭头/文字/矩形/打码、原地贴图（Pin）、暂存条（单张移除 / 纵横拼接 / 轻量压缩 / 拖出）以及选区/全屏短录屏与转 GIF；⌃⌥⇧4
- **屏幕取色器**：吸取色值（HEX / RGB / OKLCH）；⌃⌥C（默认关闭，可在工具箱启用）
- **电脑管家**：磁盘清理（本机卷总览、开发产物（Git worktree / SwiftPM / pnpm / Xcode / Rust / Homebrew）与本机模型缓存盘点、废纸篓安全清理与操作账本、内存）与防休眠开关
- **划词助手**：在工具箱独立启用，允许辅助功能并准备系统英译简中语言包。默认在提供辅助功能选区的应用中生效；点击划词浮条右侧的 ×，可仅关闭这次或在当前应用中不再显示（也支持右键浮条停用），也可在划词助手设置中添加排除项或恢复。跳过密码框和可编辑输入区。在可读取的正文中拖选或双击英文（最多 500 字），点翻译后本地处理。取词不模拟复制，不保存选文。可另开划词搜索（中英文，最多 100 字），仅点选 X、B 站、知乎或抖音后，通过默认浏览器将关键词交给相应网站。
- **实时字幕**：⌃⌥L 找回独立浮窗，点播放并确认后才听系统输出，当前只识别英语并使用本地 Hy-MT3 翻译为简体中文，不发送字幕文本或音频到云端。说话时先显示带省略号的短语草稿，句末可能校正。当前组固定在上方，上一组英中字幕下移后整体淡显，可隐藏原文或暂停。点浮窗的滑块图标可分别调整英语和中文的字号、颜色，调整后自动保存。其他语言可能误识为英语。

截图暂存属于当前会话。清空时删除尚未复制或拖出的 PNG，已复制或拖出的文件继续保留 24 小时供接收应用读取。文件位于系统临时目录的私有会话目录，后续启动时清理最后活动超过 24 小时且进程已退出的会话目录。

要求：macOS 15.2+。技术栈：SwiftPM + SwiftUI/AppKit + ScreenCaptureKit。

## 构建与运行

```bash
./Scripts/package-app.sh
open Scripts/build/OneBox.app
```

常用脚本：

```bash
./Scripts/reload-app.sh   # 打包并替换当前正在运行的 OneBox
./Scripts/run-tests.sh    # 非 UI 模块测试
```

图标已在 `Resources/`。首次签名会由 `Scripts/ensure-codesign-identity.sh` 在本机创建「OneBox Local」身份（仅本地开发用）。

## 实时字幕本地试用

仅 Apple Silicon 开发环境，需自行备好本机实验目录。默认读取 `$HOME/Projects/local-model-lab`，可用 `ONEBOX_CAPTIONS_LAB` 在构建和运行时指定同一路径。缺少文件不会自动下载或使用云服务。

- `asr-2026-12-21/nemotron/` 下的 `model.gguf` 为 NVIDIA Nemotron 3.5 streaming 0.6B Q8，旁边是 `nemo-speech-0.3.1-macos-aarch64-metal/{include,lib}`。打包脚本用本机头文件和库构建识别程序。
- `mt-1221/` 下的 `Hy-MT3-1.8B-Q8_0.gguf` 及 `llama-b13566/llama-server` 与配套动态库。翻译只使用当前会话的私有 Unix 套接字。

运行 `ONEBOX_CAPTIONS_PREVIEW=1 ./Scripts/package-app.sh` 后，从 Finder 打开 `Scripts/build/OneBoxCaptions.app`。独立包只展示字幕窗，不启动主应用、热键和剪贴板。首次播放按浮窗说明确认，系统提示时核对申请方，只需要系统录音权限。通知和通话也可能被识别，请先关闭其他音源。关闭浮窗退出试用包。

## 贡献

欢迎 Issue 与 PR。请保持改动聚焦；涉及 UI / 原生行为时，用 `./Scripts/reload-app.sh` 在真机验证后再提交。

## 许可

[MIT](LICENSE)
