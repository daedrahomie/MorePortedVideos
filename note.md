# LiquidGlass-MPV 工作区笔记（接手速查）

> 首次通读：2026-12-15。用途：本工作区局部记忆；改动前先读，收尾时增量更新。
> 依据：docs/ 全量工程文档 + 当前源码/配置/工具实测。**文档多为 2026-12-15 上午或更早的快照，部分已落后于当前源码，以源码与实测为准。**

## 1. 项目定位

- Windows 64 位绿色便携播放器：定制 mpv `v0.42.0-UNKNOWN` + 静态定制 libplacebo `v7.416.0` + FFmpeg `9.1`（`mpv.com --version` 在源码版 2026-12-12 构建，实测有效）。
- 核心卖点：LuaJIT FFI + ASS overlay 自绘的 Liquid Glass 界面、定制 `POSTSUB` 管线（字幕在玻璃之下、UI 始终最上层）、WASAPI 高保真音频链、B 站/YouTube 网页直连与原生弹幕/CC。
- 工作区**没有 git 仓库**；也没有 `lg_syntax.lua`。改动需自己留回滚副本。
- 根目录二进制：`mpv.exe`/`mpv.com`、`yt-dlp.exe`（启动器）+ `yt-dlp-core.exe`（真身，同级）、`d3dcompiler_43.dll`。`runtime/` 为 124 个私有 DLL，与 `runtime/runtime.manifest` 124 条一致（实测）。

## 2. 目录与入口

- `portable_config/mpv.conf`：唯一渲染/播放配置源（93 行）。关键：`vo=gpu-next`、`glsl-shader=~~/shaders/liquid_glass.glsl`、`blend-subtitles=yes`、`log-file=~~/cache/lg_last_run.log`、`window-dragging=no`、WASAPI 安全默认（`ao=wasapi audio-exclusive=no`，不写死 `audio-format`/`audio-samplerate`），末尾 `include=~~/advanced_overrides.conf`。
- `portable_config/input.conf`（77 行）：全部 `script-message lg-*` 路由；含 `d → lg-danmaku-toggle`、`Shift+C → lg-web-cc-menu`、`Ctrl+q → lg-quit`（文档未全收录）。`MBTN_LEFT`/`MBTN_LEFT_DBL`/`MOUSE_MOVE` 由 main.lua 强制绑定。
- `portable_config/scripts/liquid_glass_ui/`：**33 个 .lua**（main 1 + core 5 + services 18 + views 9）；另有 `portable_config/assets/nwn_eye_ass.lua`（1 个，共 34 个可 loadfile）。
  - `main.lua`（约 4657 行）：唯一入口/状态机/事件分发/帧循环/Win32 FFI 拖窗/网页会话/on_load 接管。
  - `core/`：`ass_draw`、`hit_test`、`spring`、`theme`、`icons`。
  - `services/`：`audio_engine`、`audio_presets`、`shader_bridge`、`playlist_manager`、`mpv_menu`、`media_actions`、`dialogs`、`thumbnails`、`ui_sfx`、`web_adapters`、`ytdlp`、`danmaku`、`bili_auth`、`bili_live`、`bili_pgc`、`bili_vod`、`web_subtitles`、`web_buffer`。
  - `views/`：`welcome`、`topbar`、`dock`、`drawer`、`drawer_modules`（新：18 个可拖拽模块）、`floating_panels`（新：剥离悬浮窗与拖拽覆盖层）、`toast`、`context_menu`、`tooltip`。
- `portable_config/shaders/liquid_glass.glsl`（39,805 B）：7 Pass（OUTPUT + 6 段 POSTSUB），**92 个 //!PARAM**；`LG_FROST_MUL = 0.0` 目前停用磨砂扩散（只留折射/压花）。`backups/` 有 v3/v4/v5 回退件。
- `portable_config/tools/`：`lg-dialog.exe`、`lg-settings.exe`、`lg-http-relay.exe`、`lg-bili-login.exe` + 对应 `.cs` 源码 + 公钥证书。`lg-settings.cs` 现为 7 分类（video/hdr/audio/subtitles/playback/network/interface）约 109 项设置，实际行为优先看源码。
- `portable_config/watch_later/`：运行期个人数据。当前有 `lg_ui_prefs.json`、`lg_playlists.json`（1 专辑 1 项）、`lg_recent.json`（11 条）、`lg_bili_auth.dat`（DPAPI 密文）及 42 个 mpv 进度哈希文件。**含个人路径/登录态，不回显、不提交、测试时用 `--no-config`/临时目录隔离。**
- `installer/build-portable.ps1`：打包生成根目录 `MorePortedVideos-Portable.zip`（当前不存在），排除 cache/screenshots/watch_later/advanced_overrides，只写默认 UI 偏好。
- `portable_config/cache/`、`screenshots/` 目前为空；本轮没有启动完整 UI，因此没有 `lg_last_run.log`，排除运行时无日志可查。

## 3. 核心机制速记

- UI 三层 `ass-events` overlay：`ov_base(z=1)` 欢迎/舞台→顶栏→底栏；`ov_pop(z=2)` 抽屉→toast→悬浮窗；`ov_menu(z=3)` 右键菜单→tooltip→拖拽覆盖层。每帧 `hit:clear()` + `state.slots={}`，视图必须每帧重新注册。`hit_test` 先比 z 再比 seq；无裁剪，靠视图自己收敛矩形。
- 着色器参数：92 个 = 14 全局 + 6 悬停胶囊 + 6 主播放按钮 `pb_*` + 11 槽 × 6。`shader_bridge.lua` 的 `SLOT_COUNT=11`、`param_names()` 已是 92 个（含 pb_* 与 u_vid_*），与 shader 逐字核对一致（实测）。
- **槽位已不是静态归属**：s5 现在也被 dock 的网页缓冲/解析胶囊占用；s6 缩略图、s7 欢迎卡；`floating_panels.lua` 会在 6/7/10/9/5 中按空闲条件借用（带 `floating_panel` 标记）。新增面板前先看实际占用。
- 抽屉：5 个固定页签（列表/轨道/画面/音频/工具）+ 动态第 6「自定义」。实际顺序 **TABS = playlist, tracks, video, audio, tools,(custom)**；main 的 `TAB_INDEX = {playlist=0, tracks=1, video=2, audio=3, tools=4, custom=5}`；view 侧 1-based `TAB_INDEX` 含 custom=6。音频页是第 4 个固定页（F9 直达）。
- 抽屉内容已模块化到 `views/drawer_modules.lua`：18 个模块（`pl_list`、`tracks_audio`、`tracks_sub`、`video_eq`、`video_aspect`、`video_geom`、`video_glass`、`tools_speed`、`tools_perf`、`tools_sfx`、`tools_media`、`tools_info`、`audio_chain`、`audio_output`、`audio_resample`、`audio_rg`、`audio_dsp`、`audio_eq`）。支持拖到自定义页或拖出为悬浮窗，位置经 `media_actions` 持久化到 `lg_ui_prefs.json` 的 `custom_modules`/`floating_panels`。
- `main.lua` 已把 `local ctx` 提前声明（约 line 1101）并在约 2137 赋值；旧文档说 `open_menu` 里 ctx 是全局 nil 的 bug 已不存在。`ctx` 现含 `audio`、`audio_shutdown`、`web_open/web_quality_menu/web_chapters_menu/web_cc_menu/web_select_page/danmaku_toggle/danmaku_settings/bili_login/bili_logout/bili_account_menu/web_caps` 等。
- `lg_ui_prefs.json` 现由 `media_actions` 读改写合并，保存字段包括旧 5 项 + `perf_mode`、`ui_font`、`ui_font_size`、`ui_charset`、`custom_modules`（≤32 去重）、`floating_panels`（≤18）；`audio` 子对象由 `audio_engine` 单独读改写，二者共存互不覆盖（无跨进程锁）。磁盘 JSON 损坏时 media_actions 拒绝覆盖。
- 性能分级现为 UI-only（`PERF_TIERS`）：high=120Hz / balanced=60Hz / lite=30Hz（同时影响 shader push 最小间隔、极光帧间隔、弹幕 lite）。`LG_PERF`/`--script-opts liquid_glass_ui:perf=` 的 quality→high；auto 看门狗每 3.0s 采样，连续 4 轮（UI/VO 丢帧≥15 或 render EWMA≥24ms）逐级降档、连续 10 轮良好逐级回升，**绝不改 video-sync/demuxer 缓存**（源码注释明确约束）。旧文档"降级改 video-sync=audio/demuxer"已过时。
- 网页直连：`main.lua` 用 `mp.add_hook("on_load", 5, ...)` 统一接管；b站/YouTube 解析后通过 `file-local-options` 注入（`ytdl=no` 绝不用 auto、`resume-playback=no`、`http-proxy`、`user-agent`、`audio-files` 等），不污染全局。`lg-http-relay.exe` 生命周期由 main 独占（端口 10801..10810、shutdown 时 abort）。`yt-dlp.exe` 启动器当前尝试客户端 `{"", tv_embedded, mweb, web_safari}` + 浏览器 cookie 兜底，**已彻底移除 android_vr**（源码注释与 youtube-streaming.md 一致）；`--extractor-args` 必须插在 `--`/URL 之前。`ytdlp.lua` 侧解析端优先 firefox cookie、再 tv_embedded 等。
- 网页扩展：`bili_live.lua`（直播）、`bili_pgc.lua`（番剧/影视）、`bili_vod.lua`（普通点播/分 P）、`web_subtitles.lua`（站内 CC → SRT/独立轨）、`web_buffer.lua`（自适应缓冲状态机）；`bili_auth.lua` DPAPI 登录态 + QR 登录窗 `lg-bili-login.exe`。`danmaku.lua` 已做逐帧原生 ASS 渲染（`set_perf_lite`），网页缓冲/解析悬浮胶囊使用 s5。`services.md` 的网页旧章节（android_vr/tools 路径等）已过时。
- 音频：`audio_engine.lua`（约 2771 行）是 `audio-*`、`replaygain*` 与 `@lg_eq/@lg_crossfeed/@lg_limiter` 的唯一写入者；`state.audio_status` 原地更新只读遥测；`@lg_*` 仅由引擎重建。三上下文（普通/纯音频常规/Bit-Perfect 请求态）+ trial 状态机（verbose 日志 `Accepted as`、约 0.35s 静默窗口 + 实际 `audio-out-params` 核对、2.5s 超时、三阶段回退、媒体恢复）与冻结契约一致。Bit-Perfect 仅在纯音频且真实独占 + 实际输出率/声道/PCM 容器格式与源一致才 `bitperfect_verified`，音量锁定在 media_actions 三层入口。`lavfi-complex` 的舞台图 `[lgbg]`/频谱由 main.sync_tracks 与 media_actions 管理，引擎只观察不写。
- 持久化/运行期数据：`lg_ui_prefs.json`（UI+audio）、`lg_playlists.json`（专辑）、`lg_recent.json`（≤12）；缩略图缓存在 `%TEMP%\lg_mpv_thumbs`；GIF/截图在 `screenshots/`；导出列表在 `watch_later/playlists/`。
- 工具与签名：`mpv.exe`/`mpv.com`/`lg-dialog.exe` 有本地证书签名（Subject `LiquidGlass-MPV Local Code Signing`，本机未信任根故状态 `UnknownError`，不是签名损坏）；`d3dcompiler_43.dll` 为微软原签 `Valid`；**`lg-settings.exe` 实测 `NotSigned`**（文件 359,424 B，与文档写的 356,800 B 已不同，像是重建后未重签）；`yt-dlp*.exe`、`lg-http-relay.exe`、`lg-bili-login.exe` 未签名。红线要求二进制改动后重签四件套，若要发布需处理 lg-settings.exe 签名。
- 帮助工具备注：`lg-http-relay.cs` 支持 CONNECT 隧道 + 绝对 URI、上游 Proxy-Authorization、握手 15s/隧道无限超时、431 排空；`lg-bili-login.cs` 内置二维码编码器（Version 1..10 ECC L）与手动 Cookie 兜底，输出无 BOM JSON；`lg-settings.cs` 通过命名管道 `\\.\pipe\lg_mpv_<pid>` 与 `lg-sync-ui-pref` 消息实时同步。

## 4. 本轮验证结果（实测）

1. `mpv.com --version`（PATH 仅 System32/Windows）：输出 `mpv v0.42.0-UNKNOWN`（built Dec 12 2026）、`libplacebo v7.416.0`、FFmpeg 9.1 / libavcodec 63.24.100 / libavformat 63.16.100 等。
2. Lua 语法门：用 `mpv.com --no-config --ao=null --vo=null --no-video --idle=yes --script=<临时脚本>` 对 33 个 UI 模块 + `assets/nwn_eye_ass.lua` 共 34 个 `loadfile`：`SYNTAX_TOTAL=34 FAIL=0`，退出码 0；临时脚本已删除。
3. Shader 契约：`//!PARAM` 数量 92 且唯一；bridge 收集的全局/hv/pb/s0..s10 名称也是 92，双向差集为空；`SLOT_COUNT=11`。
4. 清单：33 个 UI lua（main 1 / core 5 / services 18 / views 9）；`runtime` 124 DLL 与 manifest 124 条一致。
5. 签名：见上节（mpv.exe/mpv.com/lg-dialog UnknownError 同证书；lg-settings.exe NotSigned；d3dcompiler Valid）。
6. 运行期数据仅检查了结构与数量（未输出任何路径/标题/登录态）：prefs 顶层键 11 个、playlists 1 专辑 1 项、recent 11 条合法 JSON、watch_later 哈希 42 个、cache 0、screenshots 0、`lg_bili_auth.dat` 存在、docs 截图 9 张。

## 5. 文档漂移清单（读文档时别照抄）

| 文档说法 | 当前事实 |
|---|---|
| 31 个 Lua、views 7 个 | 33 个（views 9：新增 drawer_modules.lua、floating_panels.lua）；加 assets 共 34 可 loadfile |
| 5 页签，顺序 playlist/tracks/video/tools/audio（audio=4） | 5 固定页 + 动态 custom 第 6；顺序 playlist/tracks/video/audio/tools/custom；main TAB_INDEX audio=3/tools=4/custom=5 |
| shader_bridge 86/82 参数、param_names 漏 u_vid_* | 实际 92 个，param_names 已含 pb_* 与 u_vid_*，与 shader 1:1 |
| main.lua 约 4.3k 行、ctx bug 未修 | 约 4657 行；`local ctx` 已前向声明；ctx 含网页会话/音频关闭等新键 |
| 性能降级会改 `video-sync=audio`、demuxer 缓存、动画降到 60/20Hz | 现为 UI-only high/balanced/lite（120/60/30Hz），auto 看门狗 3s 一轮、4 坏降 10 好升，不改播放管线 |
| 槽位静态归属（s5 仅菜单、s9/s10 菜单） | s5 还被 dock 缓冲胶囊用；floating_panels 可从 6/7/10/9/5 借空闲槽（`floating_panel=true`）|
| 设置窗口 93 项 / 7 分类（旧列表） | 源码 7 分类：video/hdr/audio/subtitles/playback/network/interface，约 109 项 |
| 文档说 dashboard 工具页固定卡片等 | 抽屉已模块化到 drawer_modules.lua，每模块可拖到自定义或悬浮；默认页顺序不同 |
| config-and-tools 称 Ctrl+q 直接 quit、未提 d/Shift+C | input.conf 是 `lg-quit`，且有 `d → lg-danmaku-toggle`、`Shift+C → lg-web-cc-menu` |
| services.md 网页旧章节（android_vr 重试、yt-dlp 放 tools） | 源已移除 android_vr；yt-dlp.exe/core 在根目录；新增 PGC/VOD/live/CC/缓冲/QR 登录 |
| 文档列出的 `MorePortedVideos-Portable.zip` | 工作区当前不存在的构建产物；需要时跑 build-portable.ps1 生成（不修改源码） |
| AGENTS 提到 `lg_syntax.lua`（25 文件） | 工作区找不到该文件；本轮改用 mpv.com loadfile 临时脚本做语法门 |
| 文案中 `script-opts=ytdl_hook:try_ytdl_first=yes` | mpv.conf 现写 `ytdl_hook-try_ytdl_first=yes`（mpv 现行语法），不要机械改回冒号 |

## 6. 待办/注意事项

- 文档同步是后续可选项：以源码为准先修 settings/服务/视图/性能分级的过期段落；本轮只读，未改任何文档或源码，只新增本笔记。
- `lg-settings.exe` 未签名：发布前需确认私钥证书在 `Cert:\CurrentUser\My`/`LocalMachine\My`（Thumbprint `631135A9249FD420B2C5439D83E8A150C466B650`）并按 docs §5.2 用 SHA-256 重签、复验；当前未擅自签发。
- 改 main.lua 后按 AGENTS：语法门全部模块 + 红线审计（无新增 ASS 暗底、不自动写 sub-pos/sub-visibility、TAB_INDEX/视图一致、SLOT_COUNT=11 与 shader 契约、本地文件名不变量）；改 shader 保持 92 PARAM 对齐。
- 不要直接清 `watch_later/` 里的用户进度、最近播放、登录密文或播放列表；测试用 `--no-config` + 临时 watch-later/日志目录。
- 排查顺序：先测可达性/工具链，再改代码，一次一处；用户侧日志固定 `portable_config/cache/lg_last_run.log`（本次未生成，需运行时才会有）。
- 运行 UI 用 `mpv.com`（控制台版）而非 GUI 的 `mpv.exe`；先备份或使用临时目录；完成测试清理 cache/screenshots/临时进程。

## 7. 2026-12-15 下午迭代（8 项需求已完成）

备份：`%TEMP%\lg_iter_backup_20261215_1255`（改动前 13 个文件）；着色器另存 `portable_config/shaders/backups/liquid_glass.glsl.pre-overlap-20261215.bak`。

### 新约定/实现摘要
- **右键菜单**：`services/mpv_menu.lua` 在 live+fallback 两棵树根级注入 `id=lg_advanced_settings`，位于“回到主选单”之后、退出项之前，图标 settings，action → `actions:open_advanced_settings("ui")`。
- **高级设置**：`lg-settings.exe` 由 .NET Framework csc 重编（`/codepage:65001 /win32icon:installer\mpv-icon.ico`，359936 B，**NotSigned**，本机证书存储无私钥），分类顺序 = `ui(用户界面,6项) → video → hdr → audio → subtitles → playback → network → screenshot(截图,8项)`；旧 `--tab interface`→ui，未知/空→ui，无 `--tab` 仍默认 video。删除 glass_opacity/blur_str/refract_str 定义；`SaveUiPreferences` 不再写这三键（避免覆盖右栏值），`numericKeys` 仅 `ui_autohide_sec`；也不再自动补写 `playlist_auto_load`。`keepaspect`（label 精确“保留视频原始宽高比”，默认 true，**UiPref**，移入 video 分类）与 `keepaspect-window`（原生，移入 video）。新增 UiPref：`recent_history` Toggle(ui, 默认 true)、`screenshot_conflict` Combo(screenshot, 默认 rename；skip/overwrite)。`screenshot-directory` label 改“文件处理规则 · 截图保存位置”，新增 label“文件处理规则 · 同名冲突处理”。JSON 管理键 8 个：ui_font(str)、ui_font_size(num)、ui_charset(num)、perf_mode(str)、ui_autohide_sec(num)、keepaspect(bool)、recent_history(bool)、screenshot_conflict(str)；IPC `lg-sync-ui-pref <key> yes|no|rename|skip|overwrite|...`，设置保存保留未知字段/audio/custom_modules/floating_panels/旧玻璃数值。
- **主栏按钮**：`views/dock.lua` 的 `dock_subs` tooltip 改为 `"字幕开/关|F7"`；全仓旧文案无残留。
- **玻璃重叠透明度**：仅改 `shaders/liquid_glass.glsl`（1056 行，PARAM 仍 92、SLOT_COUNT=11 不变）。`hook` 维护 `rawCol`、`throughGlass=1`；每个 Apple 层/PB 按钮把当前下层合成 `baseCol` 与累计透射 `T` 传入，`refracted = baseCol + T*(refracted_raw - rawCol)`；更新 `throughGlass *= 1 - mask*(1 - paneTransmit)`，Apple 的 `paneTransmit=(1-gpuTint)*grooveDim`（hover 时 mix 0.85），PB 同理。单层/无下层时 T=1 完全走原公式（子代理逐像素验证空/单 s3/单 s3+hover/单 s5 popup/单 PB 差异 0）；重叠才变暗、保留下层高光并受上层透射衰减；最坏全层吞吐约降 3–5%。ASS popVeil 不重复计入。
- **最近播放根缓存**：`media_actions.recent_path()` → 可识别 portable_config 时取父目录（项目根）`lg_recent.json`，否则配置目录内。根目录 `lg_recent.json` 已从旧 `portable_config/watch_later/lg_recent.json` 复制（当前 11 条、合法；不回显内容）；旧文件保留。根缺失且旧存在时自动迁移；根存在但损坏读空不覆盖旧。`build-portable.ps1` 在 staging 根写入干净 `[]`，不外带个人历史。
- **历史开关** `recent_history`：默认 true；`main.lua` 的 file-loaded/end-file/shutdown 记录入口均检查；JSON/消息接受 bool/yes/no/on/off/1/0；禁用时 record/普通 save 不写盘，load 清空 state 并返回 {}，欢迎页显示“最近播放已关闭/已停止记录最近播放，可在高级设置中重新开启”，隐藏清空/记录；重新开启重读；clear 仍写 `[]`。
- **默认保留宽高比**：`main.lua`/`media_actions` 新状态 `preserve_aspect=true`，`keepaspect` 键为 UiPref；`stretch_mode = not preserve_aspect`，启动加载后与 `lg-sync-ui-pref keepaspect` 都调用 `sync_video_rect()` 并持久化；mpv 原生 keepaspect 仍始终 false，画面比例由 shader 重装盒负责；`mpv_menu` Stretch 切换同步 `preserve_aspect` 并保存。
- **截图冲突规则**：`media_actions.screenshot()` 读 `state.screenshot_conflict` 默认 rename。rename：原生 mpv screenshot（含 %n 自动递增）；固定模板冲突原生失败时临时加 `_%02n` 重试并恢复模板。skip/overwrite：在 `%TEMP%` 建唯一 staging 目录，临时切 `screenshot-directory` 截图（保留原模板/格式/video|window flag），恢复原目录后取 staged basename 作为真实目录目标：skip 同名存在则删 staged 并提示“截图已跳过：同名文件已存在”返回 false；overwrite 经同目录 `.part`/`.bak` 事务替换；rename 直接原生。mpv 实测 `screenshot` 返回 `{filename=...}`；固定模板同名原生报 already exists 并返回 null；`%02n` 跨进程自动递增。staging/模板/目录属性在所有路径恢复；极端断电可能留 `.lg-shot-*.part/.bak`。
- **打开文件/文件夹修复**：根因 = `lg-dialog.exe` 把 JSON 写 **stdout**（exit 0），不创建 `--out` 文件；旧 `dialogs.lua` 只读 out 文件 → 空列表。现 `read_result_file` 按 stdout → out 文件 → stderr 解析（BOM/空白/单字符串/数组、半失败仍可取有效 JSON），消耗后删 tmp。新增模块级 `busy` 单飞：一个选择器活跃时所有 `open_*` 立即返回 false 不启动新进程；三级回退 exe→dotnet→PowerShell 期间保持，完成/取消/失败/回调异常释放后才回调（pcall）。`ui_sfx.wrap_dialogs` 先 orig，返回 false 不播开/关音。`lg-dialog.exe` 实测 open-files 输出 `["C:\\...\\probe.wav"]`、open-folder 输出 `["D:\\...\\media"]`，均在 stdout。

### 本轮验证证据
- 全量 Lua loadfile：`SYNTAX_TOTAL=34 FAIL=0`（33 liquid_glass_ui + assets/nwn_eye_ass.lua）；mpv 退出码 0。
- Shader PARAM 92/unique 92/bridge 92 双向差集空；HOOK=7，SAVE=5。隔离完整 app 运行日志 `shaderc compile status 'success' (0 errors, 0 warnings)`。
- 设置源码 harness 355 断言 0 失败；无头 `--screenshot` 从工作区路径实测 `ui` 108615 B、`screenshot` 97462 B（1462×1076），截图审阅确认“用户界面”6 项在首、“截图”8 项在末、三玻璃项已消失、记录最近播放默认开；`interface`/未知 tab 与 `ui` 图 sha 相同。注意：经测试根下 tools junction 启动 --screenshot 返回 exit2（环境特异），从工作区真实 exe 路径正常；不是代码回归。
- 完整隔离 app（D 盘测试根，全新 watch_later，不改真实用户数据）：空载欢迎+右键菜单底部截图可见“回到主选单 → 高级设置 → 退出”；打开“音频”抽屉与欢迎卡重叠截图正常、无 GLSL/Lua 错误；播放本地 wav 后项目根 `lg_recent.json` 自动生成 1 条、旧 watch_later 无新文件；`recent_history=false` 时不生成根文件且欢迎页显示已关闭；实时 `lg-sync-ui-pref` 三项后 prefs 合并保留 audio.custom/unknown_top/list，且 root 历史重新记录成功。
- 真实桌面对话框端到端：测试根启动完整 app，连续发送两次 `lg-open-files` 后仅 1 个 lg-dialog 进程/1 个“选择媒体文件” #32770 窗口，自动选择 probe.wav 后主程序 path 变为该本地文件（成功加载）；连续两次 `lg-open-folder` 仅 1 窗口，经 Win32 控件消息(Edit id=1152 + 选择文件夹按钮)选择 media 目录后同样成功加载 probe.wav。两轮测试根、临时截图、缓存探针已删除；真实 watch_later JSON 哈希未变；无残留 mpv/lg-dialog 进程。
- 关键文件当前长度：lg-settings.cs 188774、lg-settings.exe 359936；main.lua 188972->实际 4719 行级；liquid_glass.glsl 42281。真实 `portable_config/watch_later/lg_ui_prefs.json` 仍为原 225 B（新键在下次加载/保存时按默认补齐；C# 保存会写 8 键并保留旧 11 键中的 audio/custom_modules/floating_panels/旧玻璃数值等，已由 harness 验证）。

## 8. 2026-12-15 13:37 追加修复：重叠仍透（下层 ASS 文本在 shader 之上）

用户截图反馈第一版只乘 GPU 玻璃 body，菜单/抽屉重叠时下层 ASS 文本/图标仍完整压在上层玻璃上，看起来没有变不透明。根因：所有 Lua UI ASS 都在定制的 POSTSUB shader 之后绘制到 target->overlays，GPU 的 tint 无法作用到下层 ASS 内容。第二轮方案 = **shader 延迟基础 tint + Lua ASS 并集遮挡填充**。备份：`%TEMP%\lg_overlapfix_backup_20261215_1340`（8 个改前文件）。

### 实现
- **shader** `portable_config/shaders/liquid_glass.glsl`（1067 行，sha256 `907B33520959701B79BCC492F4B84D5D4E1E22DB48D9EC89757CE936876E2709`）：仅 Apple 面板函数 `evalAppleLiquidGlass` 改动，`evalPlayGlassButton` 原逻辑未动。记录 `hasLowerPane = throughGlass < 0.9999`；有下层玻璃 body 时 `lgTint = 0.0`（本层 tint 全部交给 ASS 遮挡），无下层时 `lgTint = gpuTint` 原样；`glassCol=mix(...,lgTint)`；`bodyTransmit=(1-lgTint)*grooveDim` 更新 `throughGlass`。其余折射、光泽、hover、groove、ASS veil 补偿、92 PARAM/7 HOOK/5 SAVE 均不变。子代理实测无下层场景（empty、单 s3、单 s5、单 s3+hover、单 PB）改前/改后原始帧 SHA-256 完全一致（0 字节差异）。
- **新增 `core/occlusion.lua`**（213 行）：`M.fill(ass,state,x,y,w,h,r,a,opts)`；`opK=clamp(玻璃不透明度,0.15,1)`，`opT=(opK-0.15)/0.85`，`T_nom=clamp(0.06+0.72*opT,0.04,0.86)`，`B=T_nom*a`，已有 veil `v=opts.veil`；仅当 `B>v+0.0005` 时计算 `add=(B-v)/max(1-v,0.001)`，在“上层圆角形状 ∩ 所有 lower slot AABB 并集”上画颜色 `22140E` 的 ASS 填充。并集用坐标压缩网格+行列合并，每像素只加一次；AABB 近似忽略下层圆角；`opts.exclude` 排除自身槽，lower 阈值 `slot.a>0.004`。无相交/无下层不画任何填充，单层红线保持不变。alpha 经 ASS 8bit 量化（0.85 时 opacity≈0.653 对应 `\1a&H59&`，即透明度字节 89/255）。
- **视图接线**（在各自设置 slot + glass_fallback 之后、绘制自身文本/图标之前调用，均带容错守卫）：
  * 新建模块 + base 视图：`views/topbar.lua`（右胶囊 slot2 L413、左胶囊 slot1 L655）、`views/dock.lua`（缓冲/解析胶囊 slot5 L472、主岛 slot0 L649、预览图像卡 slot6 L1548、紧凑预览胶囊 slot6 L1611）、`views/toast.lua`（slot4 L259）。
  * 弹层：`views/drawer.lua`（slot3 L413-415，veil=0）；`views/context_menu.lua`（每级 slot 5/9/10，后接 `glass_popover`，传 `veil=(0.04+0.28*popT)*a`，与 `glass_popover` 同一 opT）；`views/tooltip.lua`（slot8，已画 veil 后传同一 popVeil*a）；`views/floating_panels.lua`（仅 slot_idx 非 nil，veil 对槽 5/9/10 传已含 ui_alpha 的 popVeil，6/7 传 0；slot_idx nil fallback 不调用）。
  * 其余绘制/几何/命中/动画/文案/菜单/滚动未改；`views/welcome.lua` 最先绘制无需 helper。
- 结果语义：单层不重叠=与原版逐像素一致；重叠时上层玻璃的总 tint（nominal body tint）经 ASS 填充同时压在下层 ASS 文本/图标和下层 GPU 玻璃体上，再叠加 shader 的折射/高光；两层/多层透明度的透射乘积生效，下层 ASS 内容不再“浮”在上层玻璃表面。ASS popVeil（菜单/提示原有轻补偿）与附加填充互补：`existing veil + add → B`。
- **14:03 追加：重叠加深**（只改 `core/occlusion.lua` 常量/公式，不动 shader 与单层路径）：`T_overlap = clamp(T_nom * 1.20, 0.04, 0.92)`，`B = T_overlap * a`。实测遮挡 alpha：glass_opacity 0.60 → 0.5294（原 0.4412），0.85 → 0.7835（原 0.6529），1.00 → 0.92 封顶（原 0.78）；mpv 无头调用与 8 个相关文件 loadfile 均通过。若要再强/再弱只调 `OVERLAP_TINT_BOOST`（现 1.20）与 `OVERLAP_TINT_MAX`（现 0.92），单层外观不受影响。
- 已知折中：上层位于重叠区的高光/边缘也位于该 ASS 填充之下，会比单层略暗；这是只用 Lua ASS 遮挡、不改 C 引擎的限制。极端下层圆角/分数几何可能有 ±1px 近似；下沉的 ASS 文本按 1-T_nom 透出（opacity=0.85 时约35%，0.6 时约56%，1.0 时约22%）。

## 9. 2026-12-15 14:15–14:30 迭代：高级设置随主窗关闭 + 全新快捷键设置界面

备份：`%TEMP%\lg_iter3_backup_20261215_1415`（lg-settings.cs/exe、main.lua、media_actions.lua、mpv_menu.lua、input.conf、README.md）。

### 1) 高级设置随播放器主窗口关闭
- `services/media_actions.lua` 的 `A:open_advanced_settings(tab)` 启动参数新增 `--parent-pid <mp.get_property_number("pid")>`（仅正数时传）。
- `lg-settings.cs` Program 解析 `--parent-pid <pid>` / `--Parent-Pid=<pid>`（非法/缺失/<=0 忽略）；`SettingsForm` 新可选构造参数 `parentPid=0`，复用 300ms `_switchTimer` 在 UI 线程检查父进程：Process.GetProcessById 抛 ArgumentException/HasExited/进程名不是 mpv（防 PID 复用）→ `_closing=true; Close()`；其它异常忽略下次再查。截图模式/独立启动不传该参数时行为不变。
- 重新编译 `portable_config/tools/lg-settings.exe`：360,960 B，SHA256 `93A79BC4B63E77F69E52AC80997EF04B702140C1CDD6157180E789BA67F9A06A`，**NotSigned**（本机无签名私钥）。源码 SHA256 `4BA34069E59B898AD3B8DE9F1D8222D768E8CFDA76954600618823BFC19AEBCA`（源码 184,522 字符）。
- 子代理 15 项矩阵通过（临时副本；真实父 PID 停止后 ~0.2s 自关，独立启动/非法值/截图模式/handoff 正常）。root 端到端：隔离测试根真实 mpv 触发 lg-open-advanced，子进程 `lg-settings.exe --config-dir <testroot>/portable_config --tab video --parent-pid 40272 --pipe ...` 在主窗存活期间存活；mpv 正常退出后 ≤1.2s lg-settings 进程消失，测试根残留 0。**注意子代理曾遇工作区路径直启该 exe 在 ~1.3s 退出0的宿主特异现象；真实集成（测试根副本 + 实际 mpv 父进程）正常。**

### 2) 全新液态玻璃快捷键设置界面
- **新增 `services/keybindings.lua`**（约 35KB）：7 个分类、42 个动作（播放控制7 / 声音与速度6 / 字幕与轨道6 / 窗口控制5 / 面板导航5 / 截图与文件8 / 工具与其他5），每个动作含 id/cat/label/desc/msg/args/def_keys；提供 `M.new(state,opts)` 实例方法 `categories/actions/effective_keys/is_overridden/set_override/reset_action/reset_all/begin_capture/end_capture/capturing_id/message/set_message/start/shutdown/shortcuts_path/reason_label` 等。
  * 覆盖逻辑：有 override 的动作用 forced key bindings 屏蔽全部默认键（`lg_sc_off_...` no-op），新键用 `lg_sc_bind_<id>` 调 `mp.commandv("script-message", msg, unpack(args))`；无 override 不注册任何强制绑定，保留 input.conf 默认。冲突检查：其他动作默认键 → 其他 override → input.conf 静态键（含鼠标/滚轮/预留键），归一化 trim+lower；设置本动作默认键等价恢复默认。
  * 捕获：`begin_capture` 暂时卸下已应用绑定，注册 309 个候选键（字母/数字/符号/F1–F12/方向导航/常见 Ctrl/Alt/Shift 组合）+ ESC 取消（共310个 forced binding）；`mp.commandv("keypress", key)` 合成键已实测可触发。成功/冲突/取消更新 `kb:message()`；冲突保持捕获。`end_capture` 清理捕获并恢复 apply。
  * 持久化：`portable_config/lg_shortcuts.json`，`{"version":1,"bindings":{"action_id":"Key",...}}`，UTF-8 无 BOM，先写 .tmp 再替换；损坏/未知/冲突项清洗；真实目录目前无此文件（首次自定义保存才生成）。路径解析兼容 `--no-config`（expand-path 相对名时拼 config-dir）。
  * 子代理隔离真实 mpv 测试 62/62 通过（保存重载、冲突、屏蔽默认键、捕获成功/取消/冲突、参数派发、异常 JSON、写入失败回滚、shutdown 清理）。
- **新增 `views/shortcut_manager.lua`**（约 1402 行）：`M.render(ass,hit,state,actions,ctx)`，状态 `state.shortcut_manager_open`，UI 子状态 `state.shortcut_mgr`。
  * 全屏外围四块遮罩只压暗卡片外；居中玻璃卡 `min(900*s, sw-72*s) × min(600*s, sh-64*s)`，圆角28*s；从 `{10,9,5,8,6,3}` 借第一个空闲 `state.slots` 槽（`shortcut_manager=true`），5/8/9/10 画 popVeil `22140E` + `core.occlusion.fill(exclude,veil)` + glass_fallback，3/6 无 veil；全占用时 1C1410/0.72 兜底。
  * 顶部 icon settings + 标题“快捷键设置” + 副标题“选择一项功能后按下新按键，修改立即生效并自动保存” + 右上圆形 × 关闭（tooltip 关闭|Esc）。
  * 左侧 7 个分类 chip（图标+标题+选中高亮；小字“自定义会覆盖默认键，原默认键自动停用”）；右侧分类标题/项目数 + 可滚动动作列表（每行圆角卡片：中文 label、最多两行自动换行 desc、右侧玻璃 keycap 多键/折叠“首键+N”、自定义徽标、未绑定胶囊；捕获中显示“请按下新按键…（Esc 取消）”）。滚轮滚动/滚动条/裁剪命中，保证选中项可见；点击整行 `kb:begin_capture(id)`。
  * 底栏：状态消息（用户/服务中文提示）、按钮“恢复当前默认”“全部恢复到默认”（两击 2.5s 确认）“关闭”，提示保存路径 `portable_config/lg_shortcuts.json` 与 Esc 操作。
  * 子代理无头真实 ass_draw 测试 116 断言全过（关闭零输出、1280×720/900×600 几何/分类/裁剪/滚动/捕获/恢复确认/关闭清理/缺服务兜底）。
- **main.lua 接线**：顶部 pcall require services.keybindings；load_views pcall require views.shortcut_manager；state 新 `shortcut_manager_open=false`；新增 `open_shortcut_manager()`（关闭搜索/菜单/抽屉/tooltip，清 capture，置 open、activity、dirty/wake）与 `close_shortcut_manager()`；ctx 加 `open_shortcut_manager/close_shortcut_manager/keybindings`；startup 里 `keybind:start()`，shutdown 里 `keybind:shutdown()`；`lg-shortcuts` 脚本消息打开面板；`lg-escape` 优先关闭面板；`toggle_drawer` 若面板开着先关面板与捕获；`keep_ui` 与 `all_hidden` 加入 `shortcut_manager_open`（修复视频播放空闲0.6s自动隐藏把面板清掉的问题）；`render_frame` 中 `shortcut_manager_open` 为真时只渲染 shortcut_manager 到 ass_menu（隐藏 welcome/topbar/dock/drawer/toast/floating/menu/tooltip，避免底层控件透出、提升可读性），关闭恢复。
- **mpv_menu.lua**：新增根级 `id=lg_shortcut_settings`“快捷键设置”（icon settings，位于高级设置附近/Quit前；action 优先 ctx.open_shortcut_manager，fallback script-message lg-shortcuts）；`replace_legacy_shortcut_nodes` 递归把上游 “Key bindings / Edit key bindings / 快捷键列表 / 编辑 input.conf” 节点替换为打开新界面（不再显示旧文本/打开原始 input.conf）。
- **截图快捷键**：`input.conf` 在 `s script-message lg-screenshot` 后新增 `F12 script-message lg-screenshot`；快捷键服务 screenshot 动作 def_keys `{"s","F12"}`，并有 screenshot_window `{"Shift+S"}`、gif_record、open_files/folder/url、advanced、quit 等“截图与文件”分类项及说明；README 快捷键表已更新 F12。
- **验证（root）**：Lua loadfile 全量：UI 36 个 + assets/nwn_eye_ass.lua = **37 全过，0 失败**；mpv_menu harness：fallback 根有“快捷键设置”，live menu-data 中旧两个条目被替换（old_edit_left=false/old_list_left=false，共3个“快捷键设置”节点），action 调用 ctx.open_shortcut_manager 成功；完整隔离 app：`lg-shortcuts` 打开面板并截图确认液态玻璃卡片/分类/说明/keycap/按钮正常（1280×720 播放视频与空载均检查）；默认按 F12 生成截图文件；写入测试 `lg_shortcuts.json` override screenshot→Ctrl+k 后，合成 `keypress Ctrl+k` 生成截图、`keypress F12` 被屏蔽不再截图（证明 main 启动加载/强制绑定/默认键屏蔽真实生效）；无 Lua error/traceback，shader 编译 success。测试根及探针均已清理，真实 watch_later 未被本轮测试改动（lg_ui_prefs 仍为14:07用户版本，真实 lg_shortcuts.json 尚不存在）。
- 接手提示：如需再调快捷键目录/默认键，改 `services/keybindings.lua` 的 ACTIONS 定义与 `input.conf`（二者默认键应保持一致；服务会按 input.conf 当前内容计算保留键）。界面外观/排版在 `views/shortcut_manager.lua`。若要加新动作，只需给动作填已注册的 script-message + args，无需改视图。

## 10. 2026-12-15 14:45 小修：快捷键窗口圆角遮罩 / 按钮音效 / 菜单位置

- **圆角遮罩清理**（`views/shortcut_manager.lua` 约 L530）：原外围遮罩只画卡片包围盒外的四条矩形，包围盒内、圆角玻璃外的四个方角没有被压暗，出现亮角/方框边。现额外用 `ass:raw` 绘制四块“圆角外补片”（square corner minus 与 `round_rect_path` 同参数的 cubic 圆弧；四块互不相交的实心 path，不依赖孔洞 winding），颜色 `000000` alpha 0.42 与外围一致；`round_rect` 玻璃卡/veil/occlusion 绘制顺序不变。实机 1280×720 视频上截图确认四角与外圈暗幕连续，无亮角/方框。
- **彩蛋音效**（`services/ui_sfx.lua`）：`click_sound` 新增 `lg_shortcut_` 前缀 → `"button"`，但排除 `lg_shortcut_blocker` 与 `lg_shortcut_list_bg`（吞点击/滚动背景）。覆盖 `lg_shortcut_close`、`lg_shortcut_cat_*`、`lg_shortcut_row_*`、`lg_shortcut_btn_close/reset_current/reset_all`；主程序既有点击分发 `ui_sfx.click_sound(cur.id)` 自动生效；`is_noise_region` 将 `lg_shortcut_blocker` 加入噪声族，避免鼠标进入全屏遮罩时误触发 hover 音，行/分类/按钮的 hover 音照常。
- **右键菜单挪位**（`services/mpv_menu.lua`）：移除根级 `快捷键设置` 注入；新的 `install_shortcuts_under_tools` 递归定位 `Tools/工具` 子菜单，把其中的旧 `Key bindings / Edit key bindings / 快捷键列表 / 编辑 input.conf` 合并替换成唯一的 `快捷键设置` 项（若工具菜单没有旧项则在最前插入；保留分隔符整洁）；`View` 下的统计用 `Key bindings` 不再误改。若未来菜单无 Tools 子菜单则兜底创建一个含该项的“工具”子菜单。harness 结果：`root_has=false tools_sc_count=1 tools_legacy=0 view_keybindings=true action_opened=true fallback_tools_sc=1`。
- 验证：Lua loadfile 37/37 通过；`click_sound` 检查 → 关闭/分类/行/三按钮均 `"button"`，blocker/list_bg 为 nil；隔离完整 app 1280×720 播放视频打开面板截图确认圆角修复、界面无 Lua error。测试根 `D:\LiquidGlass-MPV-testroot-20261215d` 已删除，无残留进程，真实 watch_later 未被本轮测试改写（用户自己在 14:41 运行 app 更新了 prefs）。

## 11. 2026-12-15 14:50–15:10 迭代：菜单层级 / 快捷键面板不透明度 / 弹幕密度滑块 / 在线面板替代右键菜单

备份：`%TEMP%\lg_iter4_backup_20261215_1455`（mpv_menu、ui_sfx、shortcut_manager、danmaku、main、dock、context_menu 改前版）。

### 1) “快捷键设置”按钮位置（再次修正）
- 用户澄清要放在右键菜单 **“工具”按钮的正下方（同级下一项）**，不是工具子菜单里。
- `services/mpv_menu.lua`：`arrange_shortcut_menu` 先在 `Tools/工具` 子树中移除旧 `Key bindings / Edit key bindings / 快捷键列表 / 编辑 input.conf`（`strip_legacy_shortcuts_in_tools` + `tidy_submenu` 清理重复/首尾分隔符）；然后在根级 `Tools` 节点之后（index+1）插入唯一的 `lg_shortcut_settings`“快捷键设置”。`View` 下统计用 Key bindings 保留。若树中无 Tools 则在首个 Quit 前插入。
- 验证（mpv harness）：live `tools_i=2 shortcut_i=3 directly_below=true tools_shortcut_count=0`；fallback 同为紧邻下一项且工具内无重复（此前 harness 结果 fallback tools_i=21 shortcut_i=22 is_next=true tools_sc=0）。根菜单不再有其它位置的同名项。

### 2) 快捷键设置面板专属高不透明度
- 只改 `views/shortcut_manager.lua`：保留原 glass/槽/popVeil/occlusion，再叠加一层同色 `"22140E"` ASS veil 精确补足到目标 opacity（用 `1-(1-G)(1-E)=P` 反算 E；G 为 shader 卡体中心名义 tint = clamp(0.06+0.72*opT_g,0.04,0.86)）。
- 规则：基础可见不透明度 **0.75（75%）**，当全局 `state.glass_opacity` 低于默认 0.85 时仍保持 75% 基础；当全局设置从 0.85 向 1.0 调高时线性增强，名义强度最高 `1.75×0.85=1.4875`（默认不透明度设置的 175%），可见不透明度以 **98.5%** 封顶（`CARD_BASE_OPACITY=0.75`, `CARD_MAX_NOMINAL=1.75*0.85`, `CARD_MAX_VISIBLE=0.985`）。其他面板完全不受影响。
- 实机隔离测试截图确认卡片比之前更实（背景视频被明显压暗染色但仍保留轻微透光），文字/分类/keycap 无溢出或异常。

### 3) Bilibili 弹幕默认密度最高 + 密度滑块
- `services/danmaku.lua`：`M.DEFAULT.density = 1.6`（原 1.0；范围仍 0.3~1.6），两处运行时 fallback `or 1.0`→`or 1.6`；`M.defaults()`、开启弹幕默认路径、恢复默认均得到最高密度 1.6。
- `main.lua` 的 `danmaku_settings_menu()` 重写：不再产生右键菜单节点 (+/-)；改为 `state.web_panel={kind="danmaku", title="弹幕设置", sliders=4条, reset=...}`。调用 `present_web_panel`；每条 slider 通过闭包读写 `state.danmaku_opts`（reset 后换新副本也能读到），滑块的设置走 0.12s 防抖后 `danmaku.apply(nil, opts)`。滑块定义：字号 font_scale 0.5–2.5 step0.1（"%.2f×"）、不透明度 opacity 0.2–1.0 step0.05（"%d%%"）、滚动速度 speed 0.4–2.5 step0.1（"%.1fx"）、同屏密度 density 0.3–1.6 step0.1（"%.1f"，desc 写明 bilibili 默认最高 1.6，可拖动调低）；底部“恢复默认”“关闭”，点恢复会取消 pending timer、替换 defaults 副本、必要时立即 apply 并 toast；量化修正 0.95 step0.1 浮点舍入（+1e-9）。
- 新建 `views/web_panel.lua`（约 40KB）：专属在线播放 Liquid Glass 模态面板。菜单模式渲染 title/icon/checked/disabled/danger/sep 的可滚动列表，点击动作后关闭；弹幕模式渲染滑块轨道/accent 填充/knob/当前值/说明/重置关闭。GPU 槽借用 `{3,6,10,9,5,8}`，popup 槽画 popVeil + occlusion.fill + glass_fallback；遮罩四边+四角补片不留亮角；全屏 blocker z300，列表/滑块 z311，底部按钮 z312，关闭 z313；滚轮只滚可视列表，长列表可视裁剪 hit。root 调整：弹幕 4 条滑块在 1280×720 不再被挤出：min_pitch 由 66*s 降到 50*s，矮行用紧凑三段式（标题 / 单行说明 / 轨道）排版；为轨道两端预留 knob halo 半径并用 content_right 右对齐数值，1.6 满档 knob 不再被裁剪。实机 1280×720 截图确认四条滑块（含“同屏密度 1.6”满档）全部一屏可见，文字说明清晰。
- 验证：agent harness 148 项断言全通过（默认密度1.6、density=nil/1.6 与旧1.0结果不同、范围 clamp、滑块 hit 仅 on_down/on_drag、点击/拖动量化值、重置、列表滚动/裁剪、槽位/遮罩、1280×720/900×600 几何）；root 真实 app（隔离测试根 + fake bilibili 状态）点击底部“清晰度”按钮实测：打开的是新的居中 Liquid Glass 模态面板（标题“清晰度”、1080P/720P/最佳列表带选中勾），`state.menu_open` 不再被设置、不再出现右键 context_menu 样式，面板保持显示；通过测试钩子打开弹幕设置面板并截图确认四条滑块，合成鼠标点击密度轨道 x=500,y=506 后显示值由 1.6 变为 0.7、knob 跟随移动；释放后无 Lua error/traceback，窗口日志 shaderc 正常。
- `main.lua` 接线：load_views pcall require views.web_panel；state 新 `web_panel=nil`、`web_panel_ui=nil`；新增 `present_web_panel(panel)`（关闭右键菜单/快捷键面板/tooltip，写入 state.web_panel 并唤醒）与 `close_web_panel()`（清状态、结束面板内拖动、dirty/wake/request_redraw）；ctx 加 `close_web_panel`；`open_web_menu(nodes,title)` 改走 present_web_panel 的 `{kind="menu"}`，不再写 menu_open/menu_mode="web"/menu_tree；`toggle_drawer/open_shortcut_manager/open_menu/open_custom_menu` 打开时清 web_panel；`lg-escape` 在 shortcut_manager 之后关闭 web_panel；`lg-context-menu` 若 web_panel 开着只关闭面板不叠右键菜单；`render_frame`：shortcut_manager_open → 面板独占；否则 web_panel 存在 → web_panel.render(ass_menu) 独占（不再渲染 base/pop/menu，关闭恢复）；`keep_ui` 加 `or state.web_panel`，`all_hidden` 加 `and (not state.web_panel)` 防自动隐藏清面板。旧 `menu_mode="web"` / `menu_tree=nodes` 路径已不存在；在线底部按钮左键不再打开右键菜单。
- 最终语法门：UI 37 个 .lua（含新 web_panel.lua）+ assets/nwn_eye_ass.lua 共 **38 个 loadfile 全部通过，0 失败**；`M.defaults().density == 1.6`；menu harness 结果 `tools_i=2 shortcut_i=3 directly_below=true tools_shortcut_count=0`。
- 测试根 `D:\LiquidGlass-MPV-testroot-20261215e` 已删除；real_pres mtime 仍为 14:41:31 用户版本，真实 lg_shortcuts.json 未生成、workspace screenshots 0、无残留进程。
- 注意：`lg_debug_set("web","bilibili")` 是既有的在线布局测试钩子；本次 root 用测试根临时 patch 注入 fake web_qualities/chapters 并调用 danmaku_settings_menu 做视觉测试，未改生产 main 的测试接口。

## 12. 2026-12-15 15:22 runtime 文件夹体积清理

- 现象：资源管理器属性显示 `D:\LiquidGlass-MPV\runtime` 约 40.5GB / 32,125 文件 / 257 文件夹；实际顶层只有 124 DLL + runtime.manifest（161.5MB）。
- 根因：`runtime\runtime\runtime...` 出现 315 层递归副本（每层都是完整 125 个文件 / 161.5MB，第 1 层与顶层 125 文件 SHA256 全相同、无缺失）；最内层路径长度 2546 字符，首次创建时间 13:06:25，最近 30 分钟无文件更新、无活跃复制进程（已稳定，不是仍在增长）。属于历史递归复制事故，不是打包脚本 `installer/build-portable.ps1` 引起（它只复制到临时 stage）。
- 处理：仅删除 `D:\LiquidGlass-MPV\runtime\runtime`（用 `\\?\` 扩展路径 `Remove-Item -LiteralPath ('\\?\'+$nested) -Recurse -Force`，22.8 秒）；保留顶层私有程序集。未删除/改动任何顶层 DLL、manifest 或其它目录。
- 结果：`runtime` 剩余 125 个文件（124 个 DLL + runtime.manifest，无子目录），体积 **161.5MB**；manifest 124 条与 DLL 数一致。纯 `PATH=C:\Windows\System32;C:\Windows` 下 `mpv.com --version` 正常输出 mpv v0.42.0 / FFmpeg 9.1，exit 0。其它顶层目录：portable_config 37.4MB、docs 6.2MB、installer 0.3MB。后续不要再把 runtime 复制到其自身子目录；如需隔离测试，复制/硬链接到独立测试根目录（如 `D:\LiquidGlass-MPV-testroot-*`）。

## 13. 2026-12-15 15:35 “打开文件 - 安全警告”根因与修复

- 用户截图：双击 `D:\LiquidGlass-MPV\mpv.exe` 弹“打开文件 - 安全警告 / 无法验证发布者 / 没有有效的数字签名”。
- 实测排查：
  1. `Get-Item mpv.exe -Stream *`、整个 workspace 递归：**0 个 Zone.Identifier**（MOTW 不是本次原因）。
  2. `Get-AuthenticodeSignature`：mpv.exe / mpv.com / lg-dialog.exe 由旧本地证书 `CN=LiquidGlass-MPV Local Code Signing`（Thumbprint `631135A9249FD420B2C5439D83E8A150C466B650`）签名，但当前系统 Root/TrustedPublisher 里只有新证书 `FEE10BD282EECAB211633D51784D6A1ED3AB350E`，旧证书不在 → 状态 `UnknownError`（untrusted root）；`portable_config\tools\LiquidGlassMPV-CodeSign.cer` 是旧证书。其他 exe 均 `NotSigned`，d3dcompiler_43.dll `Valid`(Microsoft)。
  3. **真正触发源**：`icacls D:\LiquidGlass-MPV` 显示根目录 `Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)`，所有子文件继承 Low Mandatory Level。资源管理器对 Low 完整性级别的 exe 双击直接弹“打开文件 - 安全警告”（即使无 MOTW、已 strip 签名、把未签名的 lg-settings.exe 放在同目录也会弹；复制到 %TEMP%（Medium）的未签名 lg-settings.exe 正常启动无警告）。所以根因是目录/文件的 **Low 完整性标签**，不是播放器/GPU/签名损坏。临时目录里的测试 exe 缺少该 low 标签所以不弹。
- 修复动作：
  1. 管理员 `icacls "D:\LiquidGlass-MPV" /setintegritylevel "(OI)(CI)Medium" /Q` 后所有子项继承 Medium；再用 `/T /C /Q` 递归保证所有显式子文件也 Medium。验证根目录 `Medium Mandatory Level:(OI)(CI)(NW)`，mpv.exe/tools/runtime/note 全部 Medium；新建探针 `integrity_probe.tmp` 继承 `(I)(NW)` Medium（创建即继承，已删探针）。全 workspace 递归检查 Low label 文件 0 个、Zone.Identifier 文件 0 个。
  2. 用 `C:\Program Files (x86)\Windows Kits\10\bin\10.0.22621.0\x64\signtool.exe remove /s` 移除 mpv.exe / mpv.com / lg-dialog.exe 的旧不受信任签名（移除前备份到 %TEMP%，验证后已删）。大小：mpv.exe 4,563,904 → 4,562,432；mpv.com 14,784 → 13,312；lg-dialog.exe 162,440 → 160,968。全部 `NotSigned`，`d3dcompiler_43.dll` 保持 `Valid`；删除旧 `portable_config\tools\LiquidGlassMPV-CodeSign.cer`（备份已随临时目录删）。
  3. **实机验证**：修复后 `Start-Process explorer.exe '"D:\LiquidGlass-MPV\mpv.exe"'`（真实 Explorer 双击路径）→ 4 秒内出现 mpv 进程，`MainWindowTitle=MPV`、Responding=True、`打开文件 - 安全警告`窗口数 **0**；停止测试进程。纯 `PATH=C:\Windows\System32;C:\Windows` 下 `mpv.com --version` exit 0。注意未修复前用 explorer.exe 打开 mpv.exe / lg-settings.exe 都能稳定复现警告窗口计数 1。
- 持久化 / 防复发：
  - `mpv-register.bat` 更新：提权提示改为完整性修复/解除下载锁定；第 1 步改为 `icacls "%ROOT%." /setintegritylevel "(OI)(CI)Medium" /T /C /Q`，保留四个 exe 逐个 Medium；删除 `CERT` 变量和整个旧证书导入步骤，第 2 步改为递归 `Unblock-File` 清除 `Zone.Identifier`（`/no-cert` 保留为跳过此步的兼容参数）；修正了 `echo ... (/no-cert)/(/no-assoc)/(/no-mpvreg)` 在括号块内的 cmd 解析错误为全角括号。实测 `cmd /c mpv-register.bat /silent /no-assoc /no-startmenu /no-mpvreg` exit 0，[1/4] 完成、[2/4] 解除锁定检查 315 个文件、[3/4][4/4] 按参数跳过；运行后再查 mpv.exe 仍 Medium。
  - `installer/build-portable.ps1`：新增打包前 `Unblock-File` 暂存目录；枚举 `.exe/.com`（初版用 `-Include` 搭配 LiteralPath 误含所有文件已改回 `Where-Object Extension -ieq '.exe' -or '.com'`），拒绝 Signer Subject 含 `LiquidGlass-MPV` 或 Status 非 `NotSigned/Valid` 的 exe/com。PowerShell AST parse 0 错误；在 workspace 上 dry-run 检查 8 个可执行文件，bad=0。
  - 文档：README 删除“已签本地代码签名/证书”说明，改为未签名 + `mpv-register.bat` 修完整性/解除锁定；docs/00-INDEX 红线 7 改为“禁止本地自签名；保持未签名或公共受信证书；Medium 完整性”；docs/03-operations/config-and-tools.md §五 整节替换为签名/警告排障（原旧证书重签流程移除），并更新 §4.3 脚本说明/参数表/故障表；engine-patches.md、overview.md、verification-and-handoff.md 同步。项目 `AGENTS.md` §4 增加该坑条目。
- 关于“任意电脑”：本地/拷文件夹（Medium 完整性、无 MOTW）已实测不再弹；带本地自签名证书反而在未装证书的其它电脑弹“未知发布者”，故移除。互联网下载产生的 MOTW 只能由“先运行 mpv-register.bat/Unblock-File”或使用**公共受信 Authenticode 证书**（本项目无此证书）来解决；仅靠自签名/程序自身无法在未执行任何操作前让任意 PC 的 Windows 免除 MOTW 警告（已在文档写明，无自签名伪方案）。
- 清理：备份 `%TEMP%\lg_signfix_backup_20261215_1535` 已删除；临时 probe exe 已删除；无残留 mpv 进程；真实用户偏好未改动。

### 验证（第二轮）
- Lua loadfile：`SYNTAX_TOTAL=35 FAIL=0`（UI 34 个含新 core/occlusion.lua + assets/nwn_eye_ass.lua），退出码0；shader PARAM=92 唯一92，HOOK=7，sha256 如上。
- 子代理 harness：occlusion 并集/排除/veil/alpha/畸形输入/无下层不画等断言全通过（最终公式 7+ 项断言）；四个弹层视图 spy 74/74 + 真实 helper 集成 52/52；base 视图无头渲染 fill 次数/顺序正确。
- 完整隔离 app（D 盘测试根 `D:\LiquidGlass-MPV-testroot-20261215b`，硬链接 runtime，复制当前 scripts/shaders；测试后已删）：1280×720 播放 lavfi testsrc2 + 打开音频抽屉 + 在抽屉上右键菜单，截图观察下层抽屉的标签/音频链/端点文字被上层菜单明显压暗并染成深蓝，菜单自身文字保持明亮；空载欢迎卡 + 右键菜单同样压暗欢迎卡内 logo/按钮；单开抽屉（无重叠）画面保持原样、无多余遮挡。mpv 退出码0，日志 shaderc `success (0 errors, 0 warnings)`、无 Lua error/traceback。测试产物/进程已清，真实 watch_later 文件未被本轮测试改动（用户自己在 13:36 运行的 app 已将真实玻璃不透明度设为0.6并写入新键，属于用户操作，勿回滚）。备份目录保留。
