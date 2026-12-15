# AGENTS.md — 本项目补充约定

通用规则（语境优先、镜像对称、不说教）写在用户全局文件 `~/.dsh/AGENTS.md` 里，任何工作区都会加载，这里不重复。

本文件只写**本项目专属**的补充内容，避免两份文字日后改动不同步。

---

## 1. 与本项目相关的行为例子

全局规则里「先看语境、别套模板」在这里有个具体版本：

- 讨论本项目时，判断依据一律是**日志与实测**，不是印象。用户侧日志固定在
  `portable_config/cache/lg_last_run.log`（每次启动覆盖）。
- 不要问用户"你看到什么报错"——先去读那个文件，读不到再问。

## 2. 排查顺序（吃过亏）

本项目 2026-12-13 的 YouTube 排查，因为**先套现成方案、后测环境事实**，白跑九轮：

1. 先确认事实：目标域名/端口在本机是否可达、走不走代理、需要什么请求头（用 `curl` 分别试）。
2. 再确认工具链：`yt-dlp` 能否起来（`%TEMP%` 是否可写）、mpv 的 hook 是否真的找到了它。
3. 最后才改代码，并且**一次只动一处**，动完立刻验：能否播放 + UI 是否还能点。

反面教材：同一次修复里叠加"中转 + 客户端轮换 + 续播纠正"，其中第三方把 UI 弄卡死，用户看到的是"黑屏 + 点击无效 + 特效消失"。

## 3. 改动纪律

- 改 `main.lua` 后必过语法门（`lg_syntax.lua`，25 个文件）。
- 改着色器必保 `//!PARAM` 与 `shader_bridge.lua` 一一对应，`SLOT_COUNT = 11` 不动。
- 交付前清干净：`cache/*`、`screenshots/*`、临时进程；`watch_later` 三个 JSON 保持有效可解析。

## 4. 已知的坑（回退会复发）

- `yt-dlp.exe` 必须在项目根或 `portable_config/`（mpv 的 `ytdl_hook` 只搜这两处 + PATH）。
- 启动器不钉 `TEMP` 时，PyInstaller 版 yt-dlp 报 `Could not create temporary directory!`。
- `mp.set_property("ytdl", "auto")` 会让 mpv **fatal 退出**（只接受 yes/no）。
- `--extractor-args` 必须插在 hook 命令行的 `--` **之前**，否则被当成 URL。
- 不要在 `file-loaded` 里做 seek/pause 循环：与 mpv 抢状态，表现为点击失效 + 特效停更。
- 待机极光载入会**杀掉**正在解析的 yt-dlp 子进程（需 `web_pending` 保护）。
- YouTube 完整结论与下一步实验见 `docs/03-operations/youtube-streaming.md`。
- **双击 exe 弹“打开文件 - 安全警告”**：先查 `icacls <ROOT>` 与 exe 的 Mandatory Label；根目录/文件若为 **Low Mandatory Level**，Explorer 会拦截（即使无 Zone.Identifier/已移除签名）。管理员执行 `icacls "<ROOT>" /setintegritylevel "(OI)(CI)Medium" /T /C /Q`，并确认新文件继承 Medium；网络下载的 `Zone.Identifier` 用 `mpv-register.bat`（第 2 步递归 `Unblock-File`）或 `Unblock-File` 清理。`mpv.exe`/`mpv.com`/`lg-dialog.exe`/`lg-settings.exe` 发布保持 `NotSigned`，不要用本地自签名证书重签，不要再分发 `LiquidGlassMPV-CodeSign.cer`；只有公共受信 Authenticode 证书可在任意电脑免除“未知发布者”。
