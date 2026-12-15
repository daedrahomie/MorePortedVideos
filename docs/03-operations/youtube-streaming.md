# YouTube 与网页直连：当前架构与验证记录

> 更新于 2026-12-14：YouTube 直连流式播放已打通，无需全文件下载到本地缓存。

## 一、当前状态

| 项目 | 状态 |
| :--- | :--- |
| 哔哩哔哩网页直连（弹幕、清晰度、DPAPI 登录态） | **可用**（`file-local-options` 隔离，无全局污染） |
| YouTube 网页直连（720p/1080p 双轨流式播放、章节、清晰度） | **可用**（实时走 `lg-http-relay` 隧道流式播放） |
| 本地文件播放（含断点续播）/ 着色器 / 液态玻璃 UI | **可用** |

## 二、YouTube 卡点根因与最终方案

1. **旧卡点 1（参数位置错误）**：`yt-dlp-launcher.cs` 此前将 `--extractor-args` 拼在命令行末尾，落在了 mpv `ytdl_hook` 传入的 `--` 之后，导致 `yt-dlp` 报错 `'--extractor-args' is not a valid URL`。
   - **修复**：`yt-dlp-launcher.cs` 的 `FindInsertIndex()` 严格将注入参数插在第一个 `--` 或首个 URL 之前；`RunOnce()` 使用双后台线程异步读取 stdout/stderr + 55s 超时强杀，消除 4 KB 管道死锁。
2. **旧卡点 2（`android_vr` 客户端 403）**：`android_vr` 产出的直链受 PO token 绑定限制，对 `ffmpeg` 一律返回 HTTP 403。
   - **修复**：彻底移除 `android_vr`；实测 `default`（不传 `player_client`）与 `tv_embedded` 均可稳定解析 `KYt8nPFgPmQ` 并直接流式播放。
3. **旧卡点 3（代理 400 与 UA 一致性）**：本机 `ffmpeg` 直连上游代理 `127.0.0.1:10080` 返回 400，且长暂停超过 30 秒旧版中转会超时断开。
   - **修复**：
     - `lg-http-relay.cs` 升级：解析 `[user:pass@]host:port`（支持 `Proxy-Authorization`）、握手 15s 超时、隧道建立后设 `Timeout.Infinite`、431 有界排空、`Pump` 半关闭不截断反向流。
     - `main.lua` 独占管理 `lg-http-relay.exe` 生命周期（端口 10801..10810 自动避让、`shutdown` 主动中止，不留孤儿进程）。
     - `main.lua` 用 `mp.add_hook("on_load", 5, ...)` 统一接管网页链接：YouTube 走 `ytdlp.resolve_youtube()` 获取音视频直链及 `yt-dlp` 返回的精确 `User-Agent`，通过 `file-local-options`（`ytdl=no`、`http-proxy`、`user-agent`、`audio-files`、`force-media-title`、`resume-playback=no`）直接流式起播，绝不污染全局 mpv 属性，也不影响本地视频的断点续播。

## 三、核心组件一览

| 文件 | 作用 |
| :--- | :--- |
| `yt-dlp.exe`（源码 `portable_config/tools/yt-dlp-launcher.cs`） | 钉 `TEMP/TMP/TMPDIR`、修正引号与参数注入位置、移除 `android_vr`、55s 超时保护 |
| `portable_config/tools/lg-http-relay.exe`（源码 `lg-http-relay.cs`） | 本地 HTTP/CONNECT 中转（规范为 HTTP/1.1 + 无限隧道超时 + 半关闭） |
| `services/web_adapters.lua` | 站点域名严格边界校验、短链识别、`ensure_scheme()`、能力矩阵 |
| `services/ytdlp.lua` | `resolve_youtube()` 多客户端轮换（`default` → `tv_embedded` → `firefox` cookies）提取直链、UA 与章节 |
| `services/danmaku.lua` | UTF-8 码点排版、缓存归入 `~~/cache/lg_danmaku`、精确按 id 增删弹幕轨（不动 `sub-visibility`） |
| `services/bili_auth.lua` | DPAPI 加密登录态、`kernel32.LocalFree` 释放、`cleanup_temp()` 退出清理明文 cookie |
| `core/icons.lua` & `views/dock.lua` | 5 枚网页专用矢量图标（`danmaku`、`danmaku_settings`、`chapters`、`quality`、`account`）与窄窗口收缩优先级 |

## 四、已知规范与禁忌（回退会复发）

1. `yt-dlp.exe` 必须位于项目根或 `portable_config/`（`ytdl_hook` 搜索路径）。
2. `mp.set_property("ytdl", "no")` 允许；**绝不可传 `"auto"`**（会导致 mpv fatal 退出）。
3. 严禁全局修改 `sub-visibility` 或调用无参 `sub-remove`（破坏 ASS 特效字幕结构）。
4. 严禁在 `file-loaded` 里做 seek/pause 循环。
5. `pcall(mp.command_native_async, ...)` 只返回 `ok, handle` 两个值。
