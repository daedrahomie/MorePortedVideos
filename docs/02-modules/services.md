# 核心业务服务层 `portable_config/scripts/liquid_glass_ui/services/`（L2）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[主控入口与状态机](main-and-state.md) · [基础绘制与动画原语](core-primitives.md) · [界面视图层](views.md) ｜ 上游架构：[系统总体架构](../01-architecture/overview.md) · [渲染管线与着色器槽位](../01-architecture/rendering-and-shader.md)

本文件描述 **`services/` 目录当前真实存在的 18 个 Lua 模块**的行为契约。音频迭代后，源码行号与部分历史快照已变化，定位时优先按函数/常量符号名；涉及值以当前源码和冻结契约为准。本文先列全量清单，再详述音频、播放列表、菜单、动作、对话框、缩略图与彩蛋服务；网页/B 站服务的细节见后文专门章节。

---

## 一、总览

| 文件 | 职责一句话 | 对外入口 / 关键对象 |
| :--- | :--- | :--- |
| `audio_engine.lua` | 音频配置、WASAPI 设备/独占端点初始化、SoXR/RG/DSP、Bit-Perfect 快照恢复与遥测（原地更新 `state.audio_status`） | `M.new(state, opts)` 返回引擎实例；`start/load_prefs/save_prefs/refresh_devices/set_*/sync_context/handle_command/get_dump` |
| `audio_presets.lua` | 20 个内置 18 段 EQ 预设、18 个固定频点、`.feq` 解析 | `M.FREQ_HZ`、`M.BUILTINS/M.PRESETS`、`M.list/find/parse_feq` |
| `shader_bridge.lua` | UI 几何 → `glsl-shader-opts`（86 参数、11 槽位、单飞合帧） | `M.push(state, now_sec, force)` / `reset/payload/param_names` |
| `playlist_manager.lua` | 多专辑播放列表引擎（持久化 / 自动载入 / 9 排序 / 搜索 / 拖拽 / 导入导出 / CUE 去重） | `M.new(state, actions, dialogs, toast_cb)` 返回 `PM` 实例 |
| `mpv_menu.lua` | 官方 `menu-data` 实时消费 + 静态兜底菜单、中文化与 LiquidGlass 动作覆盖 | `M.build_tree(state, actions, ctx)` / `M.exec(item, state, actions, ctx)` |
| `media_actions.lua` | 播放/音量/倍速/画面/字幕/截图/GIF/频谱动作，prefs 读改写合并，Bit-Perfect 音量锁，IPC 拉起 `lg-settings.exe` | `M.new(state, toast_cb)` 返回 `A` 实例 |
| `dialogs.lua` | 原生文件/目录/字幕/URL/播放列表选择器 + `.feq` 选择器，异步 subprocess + JSON 结果 | `M.open_files/open_folder/open_subtitle/open_url/open_playlist/open_eq_preset(cb)`；`M.scan_media/cue_references/cue_referenced` |
| `thumbnails.lua` | 进度条缩略图：mpv 抽帧 + `overlay-add`，4 槽并行、LIFO、预取、背景预热、LRU 128 帧 | `M.init/request/hide/clear` |
| `ui_sfx.lua` | 「眼之徽记」彩蛋音效总线：MCI 复音、5% 档 PCM 音量、动作/对话框/点击包裹 | `M.play/play_force/set_volume/wrap_actions/wrap_dialogs/click_sound` |
| `web_adapters.lua` | bilibili / YouTube 链接识别与规范化、能力矩阵 | `M.parse/normalize/site_of/short_host/with_time/with_page/capabilities` |
| `ytdlp.lua` | yt-dlp 定位、元数据探测、清晰度/格式映射、章节与 cookie provider | `M.locate/probe/qualities/format_for/chapters/set_cookie_provider/playback_options` |
| `danmaku.lua` | B 站弹幕 XML → 原生 ASS、分轨/模式/样式与播放时钟相位锁定 | `M.parse_xml/build_ass/fetch/apply/disable/status` |
| `bili_auth.lua` | DPAPI 加密登录态、Netscape cookie 文件与外部登录弹窗 | `M.login/verify/save/load/clear/cookie_file` |
| `bili_live.lua` | B 站直播地址/轮询/协议解析（由 `main.lua` 按能力可选加载） | `M.*` 直播探测与取流 |
| `bili_pgc.lua` | B 站番剧/影视 PGC、会员清晰度与剧集解析 | `M.*` PGC 探测 |
| `bili_vod.lua` | B 站普通点播、分 P 与音视频轨解析 | `M.*` 点播探测 |
| `web_buffer.lua` | 网页流自适应缓冲状态机与缓冲胶囊遥测 | `M.*` 缓冲策略/暂停状态 |
| `web_subtitles.lua` | 网页站点字幕（CC）抓取与 SRT 合成 | `M.*` 字幕获取与转换 |

**依赖注入约定**：`main.lua` 创建 `actions_raw = media_actions.new(state, show_toast)` 后经 `ui_sfx.wrap_actions` 代理，再创建 `sfx_dialogs = ui_sfx.wrap_dialogs(dialogs, state)`，随后构造 `playlist_manager` 与音频引擎，并把 `audio = audio` 注入 `ctx`。视图只读 `state` 并经 `ctx.audio` 调引擎方法；服务之间优先通过构造参数/回调注入，音频引擎仅读取同目录的 `services.audio_presets`。`dialogs` 的公开 API 是**点号函数**（`open_files(cb)`，无 `self`），调用方普遍采用 `pcall(fn, cb)` 失败后再试 `pcall(fn, dlg, cb)` 的双签名兼容。

---

## 二、`services/shader_bridge.lua` — GPU 玻璃参数桥

### 1. 槽位与参数总量

```lua
local PROP = "glsl-shader-opts"
local SLOT_COUNT = 11          -- s0 .. s10
```

- 发射循环：`for i = 0, SLOT_COUNT - 1 do emit_slot(parts, i, slot, ox, oy) end`。
- **总计 92 个参数** = 当前着色器 `//!PARAM` 总数（全局 + 悬停胶囊 + 11 个槽位 + 播放大按钮等；`SLOT_COUNT=11` 未变）：

| 分组 | 参数 | 个数 |
| :--- | :--- | :---: |
| 全局 | `u_time` `u_idle` `u_audio` `u_blur_str` `u_refract_str` `u_glass_opacity` `u_mx` `u_my` `u_smin_k` `u_dpi` `u_vid_x` `u_vid_y` `u_vid_w` `u_vid_h` | 14 |
| 悬停 | `hv_x` `hv_y` `hv_w` `hv_h` `hv_r` `hv_a` | 6 |
| 槽位 | `s0_x…s0_a` … `s10_x…s10_a` | 66 |

所有名字**必须**逐字存在于 `portable_config/shaders/liquid_glass.glsl` 的 `//!PARAM` 段（着色器侧同时以 `s0_a + … + s10_a` 做 `anyGlass` 早退判定）。

### 2. 序列化与量化

| 函数 | 规则 | 用途 |
| :--- | :--- | :--- |
| `f2(v)` | `floor(v*2+0.5)*0.5`（半像素对齐），输出 `%.1f`；`|v| < 0.005` 归零 | 所有几何 `x/y/w/h/r` |
| `f3(v)` | `floor(v*200+0.5)/200`（1/200 量化），输出 `%.3f`；`|v| < 0.0005` 归零 | 所有 alpha |
| `f5(v)` | 输出 `%.5f`；`|v| < 0.000005` 归零 | `u_vid_*` |

- 坐标系换算：`shift(v, origin) = num(v) - num(origin)`，`ox = state.ml`、`oy = state.mt`（窗口 ↔ 输出着色器像素偏移），鼠标默认值 `-1000` 表示"移出窗口"。
- 空槽压缩：`a <= 0.002` 时**只**输出 `sN_a=0.000`（不写 5 个几何字段），让忙帧 payload 更短、GPU 端解析更快。

### 3. 变化节流 / 缓存 / 单飞队列（性能关键）

```lua
local last_payload = nil
local in_flight   = false
local pending_payload = nil
```

1. `build_payload()` 生成整串后用 `payload == last_payload` 做**字符串去重**，未变化直接 `return false`（不打断 VO 线程）。
2. 常规帧走 `dispatch_async()`：`mp.command_native_async({"set", PROP, payload}, cb)` 异步下发；若 `in_flight` 已置位，只把最新 payload 存进 `pending_payload`（**单飞 + 只保留最新**，天然合并中间帧）。回调里若有 `pending_payload` 则递归再发一次。
3. `mp.command_native_async` 不可用时回落 `pcall(mp.set_property, PROP, payload)`。
4. `force = true` 时清空 `pending_payload` 并**同步** `mp.set_property`（用于首帧、复位、窗口尺寸突变）。
5. `u_time` 在非空闲态被冻结为 `0.0`：仅当 `idle_val > 0.005`（`state.idle` 或 `is_audio_only and not audio_viz`）时才输出按 1/30 s 量化的时间，从而把稳定播放时的属性写次数从 60 次/秒降到 0。

### 4. DPI 与视频矩形转发

```lua
"u_dpi="  .. f3(clamp(state.scale or state.dpi, 0.65, 2.5))
"u_vid_x=" .. f5(state.vid_x or 0.0)   -- 同理 y / w / h（默认 0,0,1,1）
"u_blur_str="     .. f3(clamp(..., 0.0, 3.0))   -- 默认 1.0
"u_refract_str="  .. f3(clamp(..., 0.0, 3.0))   -- 默认 1.0
"u_glass_opacity=".. f3(clamp(..., 0.15, 1.0))  -- 默认 0.85
"u_smin_k="       .. f2(clamp(..., 0.0, 64.0))  -- 默认 16.0
```

`u_vid_*` 是 `Pass 0 (OUTPUT)` 校幅后真实视频矩形（归一化），由 `main.lua` 的 `ctx.sync_video_rect()` 维护；`u_dpi` 驱动着色器内部像素级模糊半径。

### 5. 公开 API

| 函数 | 返回 | 说明 |
| :--- | :--- | :--- |
| `M.push(state, now_sec, force)` | `boolean` | 载荷变化并已下发则 `true` |
| `M.reset()` | `boolean` | 清 `last_payload` 后强制推一次全 0（坍缩所有槽位与悬停胶囊） |
| `M.payload()` | `string` | 当前缓存串（首帧前为 `""`），供测试断言 |
| `M.param_names()` | `table` | 发射顺序的参数名列表 |

> ⚠️ **陷阱**：`M.param_names()` 只列了 82 个名字（漏掉 `u_vid_x/y/w/h`），文件头注释还写着"`s0..s7`（8 slots × 6 params）"，两处都是**陈旧注释**。唯一可信来源是 `SLOT_COUNT = 11` 与 `build_payload()` 的 `parts` 实际内容。

---

## 二B、`services/audio_engine.lua` 与 `services/audio_presets.lua` — 音频引擎

完整架构、状态机与 foobar2000 能力对照见 [音频引擎与高保真链路](../01-architecture/audio-engine.md)；接口字段以 [冻结契约](../03-operations/audio-design-contract.md) 为准。这里列接手时最常用的入口与边界。

### 1. 构造与公开 API

```lua
local engine = audio_engine.new(state, {
    notify = show_toast,          -- function(icon, title, subtitle, progress, sec)
    dialogs = sfx_dialogs,        -- 需要含 open_eq_preset(cb)
    request_redraw = request_redraw,
})
engine:start()
```

- 启动/配置：`load_prefs()`、`save_prefs()`、`refresh_devices(silent)`、`sync_context()`。
- 设备与模式：`set_device(name)`、`set_exclusive(on)`、`set_bitperfect(on)`、`set_gapless(on)`、`set_spdif(on)`。
- 重采样与格式：`set_channel_mode(mode)`、`set_resample_mode(mode)`、`set_target_rate(rate)`、`set_output_format(mode)`。
- ReplayGain：`set_replaygain(mode)`、`set_replaygain_preamp(db)`、`set_replaygain_fallback(db)`、`set_replaygain_clip(on)`。
- EQ：`set_eq_enabled(on)`、`set_eq_preset(name)`、`select_eq_band(idx)`、`set_eq_band(idx, db)`、`reset_eq()`、`import_feq_file(path)`、`open_feq_dialog()`。
- DSP：`set_crossfeed(on)`、`set_crossfeed_strength(v)`、`set_limiter(on)`、`set_limiter_ceiling(db)`。
- 测试/脚本：`handle_command(key, value)`（布尔接受 `on/yes/true/1` 与 `off/no/false/0`；`dump` 以 `[audio] dump ...` 写日志）与 `get_dump()`。
- 模块内部 `M.defaults()` / `M.default_status()` 提供默认配置与状态；`M.parse_accepted` 解析 WASAPI 日志的 `Accepted as ... (exclusive|shared)`。

所有 `set_*` 的共同约定：校验范围 → 写入 `state.audio` → 应用 mpv 属性或 `@lg_*` → 更新 `state.audio_status` → `save_prefs()` → `request_redraw()`。EQ 单频段拖动允许约 70 ms 去抖后重建 `@lg_eq`，但配置与 `state.audio.eq_bands` 及时更新。`state.audio_status` 由引擎**原地更新**，不在每次遥测时替换为另一张表；普通 UI 只读它和 `state.audio`。

### 2. 状态与日志摘要

- `state.audio_status.source`（解码源规格）、`.output`（AO/设备/采样率/格式/位深/布局/独占确认）、`.devices`、`.presets`、`.path`（`source_text/dsp_text/output_text`）、状态位 `bitperfect_requested/active/verified/degraded`、`exclusive_requested/active`、`pending`、`trial_reason`、`downgrade_reason` 等见冻结契约 §4。`bitperfect_verified` 是严格核验：真实 `(exclusive)` + 实际输出采样率/声道数/PCM 容器格式均与源一致；仅独占但规格不匹配时 `bitperfect_active=true`、`verified=false`，`downgrade_reason` 写明差异。
- 引擎原地维护 `state.audio_samplerate/audio_bitdepth/audio_channels/codec` 兼容字段；`welcome.lua`/`topbar.lua` 优先消费 `audio_status`，对缺失 `audio_status` 做防御式回落。
- 音频初始化在 `main.lua` 用 `pcall(audio_engine.new, ...)` 包裹；失败只记录 `[audio] failed to initialize engine`，音频页仍可打开但控件安全 no-op。`audio.start()` 失败只记录错误，不拖垮整个 UI。
- 关键日志前缀为 `[audio]`：`start`、`cmd`、`ao accepted mode=...`、`trial candidate/success/fallback/degraded/resume media`、`filters sig=... labels=...`、`dump {...}`、`prefs invalid/save skipped`。正常降级不用 error 级别刷日志。`Accepted` 只是候选：需约 0.35 s 静默窗口且 `current-ao`/`audio-out-params` 存活匹配才结算；失败日志取消候选，避免被占用设备“先打印多条 Accepted 再初始化失败”的假成功欺骗。
- 运行期所有权：引擎写 `audio-*`、`replaygain*`、`af` 中三个 `@lg_*` 标签、Bit-Perfect 时的 `video-sync`/音量/静音/音高修正快照；**不写 `lavfi-complex`**，也不删除外部非 `@lg_*` AF。AO 初始化失败让 mpv 结束当前文件时，引擎在应用回退目标后按 trial 记住的原路径/位置重新载入媒体（不覆盖用户新选的其它真实文件）。

### 3. 预设库 `.feq`

- `FREQ_HZ` 为 18 个 foobar 频点；20 个内置预设以 `Flat`、`Classic V`、`Clear`、`Soft Bass`、`Air` 开头，其余按稳定顺序排列。`find(name)` 大小写不敏感并返回副本。
- `parse_feq(text)` 返回 `gains, nil` 或 `nil, err`：兼容 UTF-8 BOM、CRLF/CR/LF、空行与 `;#` 注释；恰好 18 个数值，范围 `[-20,20]`；拒绝 preamp、非数字、多余值或尾随垃圾。导入后由引擎保存到 `audio.imported_presets`，不修改 foobar 安装目录。
- `firequalizer` 逐点写入 18 个频点（含 0 dB），作为 SuperEQ 的 FIR 兼容近似；不承诺逐样本/相位一致。

---

## 三、`services/playlist_manager.lua` — PotPlayer 播放列表引擎

### 1. 索引约定（最容易踩坑的地方）

| 域 | 基准 | 说明 |
| :--- | :--- | :--- |
| 公开索引（`select_only/toggle_select/move_item/filter_list.orig_pos` 之外的入参） | **0-based，过滤视图** | 即 `state.playlist`（含抽屉渲染用的那份）中的位置 |
| `filter_list(...).orig_pos` | **1-based** | 直接对应 `state.playlist[i]` |
| mpv 命令参数（`playlist-move/-remove/-play-index`） | **0-based，原始队列** | 每次调用前经 `_pos_to_raw_now()` / `_raw_to_pos_now()` 从 `mp.get_property_native("playlist")` **实时重解析**，绝不缓存 |

虚拟极光占位项 `av://lavfi:color=c=black:s=64x36`（`AURORA_PREFIX`）在 `_filtered_raw_now()` 里被无条件剔除，与 `main.lua`/`mpv_menu.lua` 的过滤口径一致。

### 2. 构造与状态键

```lua
local pm = playlist_manager.new(state, actions, dialogs, toast_cb)
pm:load_albums()
mp.register_event("file-loaded", function() pm:on_file_loaded(mp.get_property("path")) end)
```

`new()` 会补齐 `state` 默认值：`pl_albums`（缺省单专辑 `{id="default", name="默认专辑"}`）、`pl_active_album`、`pl_selected = {}`、`playlist_auto_load = "similar"`、`playlist = {}`、`playlist_count`。运行期还会写 `pl_primary_sel`、`pl_autoload_busy`、`pl_album_switching`、`pl_drag`（视图层）、`pl_search_query/pl_search_active`（`main.lua`）。

### 3. 多专辑持久化

- 路径：`PM:albums_path()` = `~~/watch_later/lg_playlists.json`（`ALBUMS_SUBDIR = "watch_later"`、`ALBUMS_FILE = "lg_playlists.json"`），`ALBUMS_VERSION = 1`。
- 结构（`encode_albums` 手写序列化，UTF-8 Bit-Perfect + 控制字符转义）：

```json
{"version":1,"active":"default","auto_load":"similar",
 "albums":[{"id":"…","name":"…","active_idx":0,
            "items":[{"path":"…","title":"…","dur":0.00}]}]}
```

- `load_albums()`：去 BOM → `utils.parse_json` → 逐条 `normalize_album`（补 id/name、裁剪 `active_idx`）→ **id 去重** → `active` 非法时回落首个专辑；同时恢复 `state.playlist_auto_load`。
- 专辑操作：`new_album(name)`（自动命名"专辑 N"、id = `pl_<os.time>()[_k]`）、`rename_album(id,name)`、`switch_album(id)`（先 `sync_from_mpv()` 保存旧专辑，再 `_load_album_items(target, true)` 恢复播出位置，并开 0.65 s 的 `pl_album_switching` 窗口）、`delete_album(id)`（至少保留 1 个）、`sync_from_mpv()`（把实时队列写回当前专辑，含当前项 `active_idx`）。
- `_load_album_items()` 用 `_set_suppress(0.6)` + `clear_selection()` + `_drain_queue()` 换队列，**绝不触发自动载入**。注意 `playlist-clear` 会保留正在播放的那一项，所以 `_drain_queue()` 先读 `playlist-count`，再 `playlist-remove 0` 循环 `max(count,1)` 次把残留清干净。

### 4. 自动载入算法（`similar` / `folder` / `single`）

```lua
local AUTO_LOAD_ORDER = { "similar", "folder", "single" }
-- 标签：相似文件 / 同文件夹全部 / 仅当前文件
-- 提示：自动载入同目录同名剧集 / 自动载入同目录全部媒体 / 只播放当前文件
```

`PM:on_file_loaded(path, suppress)` 的放行闸门（任一不满足即返回 `false`）：`suppress` 为真 → `_suppressed()`（`pl_autoload_busy` 或 `mp.get_time() < _suppress_until`）→ `mode == "single"` → 路径为空 → `is_stream(path)`（`URL_SCHEMES` 含 `av:// edl:// memory:// http(s):// rtmp(s):// rtsp(s):// ftp:// smb:// mms:// udp:// rtp:// dvd:// bd:// bluray:// lavfi://`）→ `state.playlist_count > 1` → 目录为空 → `dialogs.scan_media(dir)` 返回 < 2 项。

- `folder`：整目录扫描结果（必要时补入自身）全部入列。
- `similar`：`_similar_files()` 以 `_classify()`（audio/video/other）分族，用 `normalized_stem()`（剥 `[...] (...)` `【…】（…）「…」`、`sNNENN`/`EPnn`/`N集`/`第N` 标记、3 轮尾部数字）与 `same_series()`（去尾数字得 `series_core`，相等或前缀包含且长度 ≥ 2）判同剧；纯数字文件名（`01.mp4`）视为同一集合。自身必定恰好出现一次。
- 插入方式 `_insert_siblings()`：**不重启播放**——播放项之后的文件直接 `loadfile … append`；之前的文件先 append 再 `playlist-move <tail> <i-1>` 逐个挪到前面，最终顺序即 `files[1..pos-1]`。
- **CUE 去重（2026-12-15）**：`AUDIO_EXT` 现已包含 `cue/dsf/dff/aiff/aif/tak/tta/wv/alac/m4a/m4b/oga/eac3/mpc/adts` 等；`.cue` 归属音频，`.mka` 仍为音频，视频分族走 `VIDEO_EXT`。`on_file_loaded` 若发现当前媒体是**同目录 CUE 引用的底层音频**则直接返回 `false`，不自动载入目录；其余情况下在 `folder/similar` 入库前再次移除被 CUE 引用的底层音频，保留当前播放项，CUE 与视频永远保留。`dialogs.scan_media()` 的便利扫描也使用同一策略（见 §六）。
- `set_auto_load_mode(mode)` 会同时 `actions.save_ui_prefs()` + `save_albums()`（双写，两处都不丢）；`cycle_auto_load_mode()` 按 `similar → folder → single` 循环。

### 5. 9 种排序（原地重排，不打断播放）

| 键 | 标签 | 比较器要点 |
| :--- | :--- | :--- |
| `name_asc` | 按名称升序 | `natural_compare`（`E02` < `E10`） |
| `name_desc` | 按名称降序 | 升序结果整体反转 |
| `mtime_desc` / `mtime_asc` | 按修改时间 | `utils.file_info().mtime`，同值回落名称 |
| `size_desc` / `size_asc` | 按文件大小 | `.size`，同值回落名称 |
| `ext_asc` | 按扩展名 | 扩展名优先，同扩展名再比名称 |
| `shuffle` | 随机打乱 | `math.randomseed(os.time() + _shuffle_seq*7919)` + Fisher–Yates |
| `reverse` | 反转列表 | 直接反转 |

`_apply_raw_order(order_paths)` 是核心：mpv 的索引是**位置**而非身份，每次 `playlist-move` 都会重排索引，因此按"第 k 位该放谁"做**选择排序**——k 从 1 递增，在 `[k..n]` 里找目标，`playlist-move` 到 `list[k]` 之前，已就位的 `< k` 永不触碰。统计 `moved > 0` 作为成功返回。

### 6. 搜索、多选、拖拽

- `M.filter_list(playlist, query)` / `PM:filter_list(...)`：`trim(query):lower()` 对 `title .. " " .. filename` 做**纯文本** `find(q, 1, true)`；返回 `{ { item = …, orig_pos = i }, … }`（`orig_pos` 1-based）。
- 多选：`is_selected/toggle_select/select_only/select_range(anchor→idx)/select_all/clear_selection/selected_indices()`；选中集合是 `state.pl_selected`（数字键或字符串键皆认），锚点是 `state.pl_primary_sel`。
- `PM:move_item(from_idx, to_idx)`：两个 0-based 过滤位置；`index2 = to_raw`，若 `to_raw > from_raw` 则 `index2 = to_raw + 1`（"移到目标之后"），随后 `_shift_selection(from, to)` 同步选区。
- `PM:move_selected(±1)`：整块上/下移一格，遇到已选中邻居即跳过。
- 视图层的拖拽：`state.pl_drag = { from_pos, start_y, cur_y, target_pos, active }`，位移 > 6·s 才激活；松手若 `target_pos ~= from_pos` 才调 `move_item`。

### 7. 去重 / 清理 / 移除

| 方法 | 行为 |
| :--- | :--- |
| `deduplicate()` | 归一化路径（`/`→`\`、折叠 `\`、转小写）作为键，**倒序** `playlist-remove`；当前播放项先入 `seen` 永不被删 |
| `remove_missing()` | 非流式且 `utils.file_info()` 为 nil 的条目倒序移除 |
| `remove_selected()` | 选中项转 raw 后**降序**删除，避免索引漂移 |
| `clear_playlist()` | `_set_suppress(0.35)` + `_drain_queue()` + 清空当前专辑并落盘 |

### 8. 导入 / 导出（格式能力不对称！）

- 导入：`pick_import_playlist()` → 优先 `dialogs.open_playlist`（过滤器 `*.m3u;*.m3u8;*.pls;*.dpl;*.cue`），回落 `open_files/pick_files`；按扩展名分流，`PLAYLIST_EXT = { m3u, m3u8, pls, dpl }` 走 `import_playlist_file()`，其余当媒体 `load_files()`。
- 解析：`parse_playlist_text(text, kind, base_dir)`（BOM 剥离、`#EXTINF:<dur>,<title>` 双行、相对路径 `resolve_relative` 相对列表文件目录、绝对路径/UNC/POSIX 原样）：
  - `pls`：`FILE<n>=<path>`
  - `dpl`：PotPlayer 行 `"<n>*file*<path>"`（旧版 `"<n>*<path>"` 也兼容）
  - 其余（含 `m3u8`）：按 m3u 处理
- 导出：**只有 M3U8 一种**。`export_m3u()` 先 `sync_from_mpv()` 对齐，输出到 `~~/watch_later/playlists/<专辑名>_<YYYYmmdd_HHMMSS>.m3u8`，内容为 `#EXTM3U` + 每条 `#EXTINF:<sec>,<title>\n<path>\n`（`title` 走去 `\r\n` 清洗，文件名走 `sanitize_filename`：替换 `\/:*?"<>|`、去首尾空白、截断 60 字符）。
- `.cue` 不在 `PLAYLIST_EXT` 中：从“导入播放列表”选它时走 `load_files()` 交给 mpv 作为 CUE 音频容器播放，而不是被 `parse_playlist_file()` 当作 M3U/PLS 解析。项目不自研 CUE 分轨/曲目标题提取；播放列表条目显示 CUE 本地文件名。
- `reveal_in_explorer(path)`：`subprocess{ detach = true, args = { "explorer.exe", "/select," .. win } }`；流式路径直接拒绝（"网络流没有本地路径"）。

### 9. 目录创建：Windows 反斜杠是硬要求

```lua
local function ensure_dir(dir)
    local win_dir = dir:gsub("/", "\\")           -- ★ 关键
    ...
    mp.command_native({ name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { "cmd", "/c", "mkdir", win_dir } })  -- capture_stdout 防止控制台闪窗
```

`cmd /c mkdir` 对含 `/` 的路径会当成参数开关而失败，所以**必须**先把路径折成反斜杠；随后用 `utils.file_info()` 复核（失败只返回 `false`，调用方降级，不抛错）。对比：`media_actions.ensure_dir()` 与 `thumbnails.ensure_cache_dir()` 没有做这个 `gsub`，因为它们传入的路径已由 `join()` 生成纯反斜杠形式。

### 10. 本地文件名显示不变量（红线 #3）

```lua
local function display_name(path, title)
    if is_stream(p) then return trim(title) or basename(p) end  -- 流：允许用 title
    return basename(p)                                          -- 本地：只给文件名
end
```

`display_name()` 同时用于专辑持久化的 `items[i].title`、M3U8 的 `#EXTINF` 标题与 `filter_list` 的匹配串。抽屉行渲染处（`views/drawer.lua`）也是同一口径：`fn_str:match("^%a[%w+.-]*://")` 为真才用 `it.title`，否则 `basename(fn_str)`。因此**容器内嵌 `title` / RIFF `INAM` 永远不会顶替本地文件名**；CUE 条目也只显示 CUE 文件名，不把 CUE 内曲目标题写进本地文件名槽位。`mpv_menu.lua` 的 `playlist-play-index` 子项也遵守同一规则（见下一节）。

### 11. PotPlayer 右键菜单树

```lua
PM:build_context_menu(clicked_item, album_tab_id, mode) -- mode: item|bg|add|remove|sort|album
```

| mode | 内容 |
| :--- | :--- |
| `item` | 播放 / 上移一项（Ctrl+Up）/ 下移一项（Ctrl+Down）/ 打开文件所在位置 / 从列表移除（Del）/ 移除选中项（Shift+Del）+ 三个子菜单 |
| `bg`（或 `mode=""` 且无点击项） | 排序方式 / 整理列表 / 播放列表文件 |
| `add` | 添加文件…（Ctrl+O）/ 添加文件夹…（Ctrl+Shift+O）/ 添加网络流 URL…（Ctrl+U）/ 导入播放列表 (M3U/PLS/DPL)… |
| `remove` | 移除选中项 / 移除无效文件 / 去除重复项 / 清空播放列表（`danger`） |
| `sort` | 9 个排序项平铺（`checked = st.pl_sort_mode == key`） |
| `album` | 新建专辑 / 导出此专辑为 M3U8 / 删除此专辑（`danger`，`disabled = 专辑数 <= 1`） |

子菜单：`排序方式`（9 项）、`整理列表`（自动加载策略子菜单 + 移除无效 + 去重 + 清空）、`播放列表文件`（导入 / 导出）。节点结构：`{ type="item"|"sep"|"submenu", label, icon, shortcut, action, checked?, disabled?, danger?, hint? }`，由 `views/context_menu.lua` 直接消费。

---

## 四、`services/mpv_menu.lua` — 官方 MPV 菜单实时消费者

### 1. 数据来源

- **首选**：`select.lua`（官方 `etc/menu.conf` / 内建 `default-menu` 解析结果）实时发布在 `menu-data` 属性上；`live_menu_data()` 读 `mp.get_property_native("menu-data")`，非空即走实时树（`env.derive_checked = false`）。
- **兜底**：`fallback_raw(env)` 手写镜像官方 `etc/menu.conf`（Play/Pause/Stop、Open{Clipboard,History,Watch later}、Playlist、Tracks、Playback、Chapters、Editions/Titles、Video、Audio、Subtitle、Window、View、Profiles、Tools、Quit），动态子菜单（轨道/设备/章节/版本/配置）由 `fb_tracks/fb_audio_devices/fb_chapters/fb_editions/fb_profiles` 现场展开，`derive_checked = true`（从 `set <prop> <value>` 反推单选勾选态）。
- 原始节点形态：`{ title, cmd, state = {"hidden"|"disabled"|"checked"}, shortcut, type="submenu"|"separator", submenu = {...} }`；归一化后：`{ type="item"|"submenu"|"sep", label, icon, shortcut, checked, disabled, danger, cmd, raw_title, action, children }`。
- 递归深度上限 12（`depth > 12` 直接丢弃），`clean_seps()` 去首尾/连续分隔符。

### 2. 简体中文翻译表

`local T = { ... }` 共 **100 条**精确映射（"Play"→"播放"、"Tracks"→"轨道切换"、"Set/clear A-B loop points"→"设置/清除 A-B 循环点"、"Quit and save position"→"退出并保存进度" …），导出为 `M.TRANSLATIONS`，并暴露 `M.translate_title`。

- 匹配是**精确查表，无启发式**；未命中原样返回。
- `demnemonic()` 先剥 upstream 的 `&` 助记符（`"Pla&y"`→`"Play"`，`"&&"`→`"&"`）。
- **动态标题永不翻译**：`DYNAMIC_CMD` 模式（`playlist-play-index`、`set video|audio-device|audio|sub|secondary-sid|chapter|edition`、`apply-profile`）命中时 `label = raw_title` 原样保留（否则轨道/设备/文件名会被误译）。

### 3.1 轨道条目文案（`fb_track_label`，`M.debug_track_label` 为测试钩子）

动态轨道的条目由 `fb_track_label(track, with_type)` 拼装，顺序固定：

| 段 | 来源 | 说明 |
| :--- | :--- | :--- |
| 语言 | `track.lang` | `und`/空 不显示，避免每条都挂 “und” |
| 标题 | `track.title` | 与语言**同时**显示（旧实现是 `title or lang`，只有其一） |
| 声道布局 | `track.channels`（退回 `demux-channel-count`） | 仅音频：1/2/3/6/8 → 单声道/立体声/2.1/5.1/7.1，其余 `N 声道` |
| 分辨率 | `demux-w` × `demux-h` | 仅视频 |
| 编码 | `track.codec` | 全部类型 |
| 标记 | `forced` / `external` / `default` | 强制 / 外挂 / 默认（默认仅在未选中时加，避免与勾选态重复） |
| 前缀 | `with_type` | 轨道总表用 `视频:/音频:/字幕:`，分类子菜单不加前缀 |

语言与标题都为空时退回 `ID <id>`。该函数是纯函数，`require` 后可直接用假 track 表单测（不要传真实 track-list 之外的字段）。

### 3. 极光过滤

```lua
local AURORA_URI = "av://lavfi:color=c=black:s=64x36"
```

- 标题或标签本身就是极光 URI → 节点丢弃；
- `playlist-play-index N` 项会反查 `playlist[N+1].filename/path/title`，若为极光同样丢弃；
- 兜底树 `fb_playlist()` 构造时即跳过极光项。

### 4. 播放列表子菜单的"本地文件名"不变量

```lua
local src = entry.filename or entry.path or entry.title or ""
if type(src) == "string" and src ~= "" and not src:match("^%a[%w+.-]*://") then
    label = src:match("([^/\\]+)$") or label     -- 本地文件：只显示文件名
end
```

即：本地条目即使容器里带 `title` 元数据也只显示文件名；`http(s)://` 等网络流保留流标题。`fb_playlist()` 同样按 `is_url` 分流。

### 5. 图标与快捷键

- 图标来源白名单 `ICON_OK`：运行时 `core.icons.names()` 的结果；取不到时用内置 **54** 名硬编码镜像（`ab_loop … wave`）。任何不在白名单的图标名一律回落到 `info`（再不行 `check`）。
- 解析顺序：`LABEL_ICON[译名]` → `CMD_ICON` 有序正则（如 `^playlist%-play%-index%s`→`playlist`、`^set%s+speed%s`→`speed`）→ `info`。
- 快捷键美化 `shorten(raw)`：逗号切分候选 → 丢弃 `*` 与纯数字 → `key_score()` 评分（指针键最低、`KEY_NAMES` 最高、`F1..F99`、单字符、`KP_`）→ 取最高分 → `pretty_key`（`MBTN_LEFT_DBL`→"双击"、`KP_1`→"Num1"、`Ctrl+q`→"Ctrl+Q"、`g-p`→"G P"）→ 超过 14 字符在 **UTF-8 边界**截断并加 `…`。导出为 `M.shorten_shortcut`。

### 6. LiquidGlass 动作覆盖

| 场景 | 实现 |
| :--- | :--- |
| **回到主选单** | `inject_home_node()` 把 `{id="lg_home", label="回到主选单", icon="home"}` 插到**第一条 Quit 类节点之前**（根层级，两个树源都插，含分隔符位置保持不变）。动作 = `mp.command("stop")` + `ctx.enter_idle_aurora()`；`state.idle` 为真时 `disabled = true`（已经在主选单上） |
| **Open 子菜单** | 命中 `raw_title == "Open"` 时，把 `lg_open_nodes()`（打开文件…Ctrl+O / 打开文件夹…Ctrl+Shift+O / 打开网络流…Ctrl+U）**前置**到官方 Clipboard/History/Watch later 之前，`action` 直接调用 `ctx.dialogs.open_files/open_folder/open_url`（缺失时 toast 提示"缺少 dialogs.xxx"） |
| **EOF 重播** | `cmd == "cycle pause"` 不走 `mp.command`，而是 `actions.toggle_pause()`；`media_actions.toggle_pause()` 内部对 `eof-reached` 或"暂停且已到片尾 0.25 s 内"执行 `seek 0 absolute exact` + 取消暂停 → 语义变成"重新播放" |
| **Stretch 同步** | `cmd` 含 `cycle keepaspect` 时：`checked = (state.stretch_mode == true)`、`disabled = false`；`M.exec` 里改为 `state.stretch_mode = not state.stretch_mode` + `mp.set_property_bool("keepaspect", false)`（**恒为 false**，画面几何由着色器 + `ctx.sync_video_rect()` 负责）+ toast "画面拉伸 / 已开启|已关闭" |
| **Stop** | `mp.command("stop")` 后调 `ctx.enter_idle_aurora()` 回到极光欢迎页 |
| **Quit** | `quit` / `quit-watch-later` 先 `mp.set_property("lavfi-complex", "")`（拆掉频谱滤镜）再退出 |
| **空闲态裁剪** | `state.idle` 时 Play/Stop/Copy path/Copy title 置 `disabled`，Pause 节点直接移除 |
| **危险项** | `raw_title` 为 `Quit` / `Quit and save position` 时 `danger = true`（红色文案） |

`M.exec(item, state, actions, ctx)` 的判定顺序：`disabled`/`sep`/`submenu` 早退 → `item.action` 函数 → Stretch → `cycle pause` → `stop` → `quit*` → 其余 `pcall(mp.command, cmd)`。

---

## 五、`services/media_actions.lua` — 播放与工具箱动作

```lua
local actions = media_actions.new(state, toast_cb)   -- toast_cb(icon, title, subtitle, progress)
actions:toggle_pause() ...
```

所有"有可感知副作用"的动作都会调 `A:_notify(icon, title, sub, prog)`（内部 `pcall` 包裹，视图/Toast 不可用时静默）。

### 1. 动作清单（按源码分组）

| 分组 | 方法 |
| :--- | :--- |
| 播放 | `toggle_pause()`（含片尾重播）、`seek(sec)`、`seek_abs(sec, silent)`、`frame_step()`、`frame_back_step()` |
| 音量/音频 | `add_volume(delta)`（上限读 `volume-max`，默认 150）、`set_volume(val, silent)`、`toggle_mute()`（三者受 Bit-Perfect 锁保护）、`cycle_audio()`、`set_audio(id)`、`add_audio_delay(delta)`、`reset_audio_delay()` |
| 倍速 | `set_speed(spd)`（clamp 0.125–8）、`step_speed(delta)`、`reset_speed()` |
| 字幕 | `toggle_sub()`、`cycle_sub()`、`set_sub(id)`、`add_sub_scale(delta)`、`set_sub_scale(val)`（0.2–10）、`add_sub_delay(delta)`、`reset_sub_delay()`、`add_sub_pos(delta)`（0–150）、`load_sub_file(path)` |
| 画质均衡 | `set_eq(prop, val, silent)` / `reset_eq()`，`EQ_PROPS = { brightness, contrast, saturation, gamma }`，范围 −100…100 |
| 几何 | `set_aspect(mode)`、`cycle_aspect()`（`ASPECT_MAP`：auto→`-1`、16:9、21:9→`2.35`、4:3、1:1）、`cycle_rotate()`（0/90/180/270）、`toggle_hflip()`、`toggle_vflip()`（走 `vf toggle`，老构建回落读 `vf` 串增删）、`cycle_hwdec()`（`auto-safe → d3d11va → nvdec → no`） |
| 玻璃材质 | `set_glass_blur(v)`（**方格压花强度 0–1.8**，0=关闭）、`set_glass_refract(v)`（0–1.8）、`set_glass_opacity(v)`（0.15–1.0）；三者都会写 `state.*` 并 `save_ui_prefs()` |
| A-B 循环 | `toggle_ab_loop()`（A 点→B 点→清除 三态）、`clear_ab_loop()` |
| 截图/录制/频谱 | `screenshot(mode)`（`video` / `window`）、`toggle_gif_record()`、`toggle_audio_viz()` |
| 播放列表 | `load_files(paths, append)`、`playlist_prev/next()`、`playlist_play(real_index)`、`playlist_remove(real_index)`、`playlist_clear()`、`cycle_loop_mode()`（`off → playlist → file → shuffle`） |
| 窗口 | `toggle_fullscreen()`、`toggle_ontop()`、`toggle_maximize()`、`minimize()`、`toggle_mini_mode()`（480×270 置顶悬浮，记录并恢复 geometry/ontop/fullscreen）、`quit()`（先关 GIF 状态、清 `lavfi-complex`） |
| 设置/历史 | `open_advanced_settings(tab)`、`ui_prefs_path/load_ui_prefs/save_ui_prefs`、`recent_path/load_recent/save_recent/record_current_recent/clear_recent` |

### 2. `lg_ui_prefs.json`（UI 偏好持久化）

- 路径：`A:ui_prefs_path()` = `<config_dir()>/watch_later/lg_ui_prefs.json`。
- 旧 5 字段示例（现在通常还并存 `audio` 子对象）：

```json
{"blur_str":1.000,"refract_str":1.000,"glass_opacity":0.850,"ui_autohide_sec":1.80,"playlist_auto_load":"similar"}
```

- 读取（`load_ui_prefs`）仍只逐项 clamp 后写回 `state`：`blur_str`（方格压花强度）0–1.8、`refract_str` 0–1.8、`glass_opacity` 0.15–1.0、`ui_autohide_sec` 0.5–10.0（同时 `mp.set_property_number("cursor-autohide", sec*1000)`）、`playlist_auto_load` 仅接受 `similar|folder|single`。`audio` 子对象由 `audio_engine.load_prefs()` 单独读取。
- **写入已改为读改写合并（2026-12-15）**：`save_ui_prefs()` 先读磁盘现有 JSON 对象（剥 BOM、容错解析）作为底稿，再写入当前 5 个 UI 字段，最后用 `utils.format_json(data)` 编码回盘；未知顶层字段、`audio` 及其内部未知字段/数组都被保留。旧 5 字段在 state 值缺失或非法时优先保留磁盘上的合法值，仍缺失才回落历史默认；文件损坏/非对象时从 `{}` 开始。保存不再整文件重写成仅 5 字段，因此可与音频引擎的 `save_prefs()` 并存而不互相抹掉设置（两写入者无跨进程锁，见 [音频架构](../01-architecture/audio-engine.md) §三）。
- `config_dir()` 解析顺序：`expand("~~/")`（剔除字面 `~~` 残留）→ `mp.find_config_file(".")`（去尾 `.`）→ `%APPDATA%\mpv` → `TEMP`。
- **Bit-Perfect 音量锁**：`add_volume(delta)` / `set_volume(val, silent)` / `toggle_mute()` 先检查 `type(state.audio_status)=="table" and state.audio_status.bitperfect_active == true`；成立时不调用 `mp.set_property_number("volume", ...)` 或 `mp.commandv("cycle","mute")`，不更新 `state.volume`，返回当前实际值并 Toast 标题 `Bit-Perfect 已锁定音量`（副标题“关闭 Bit-Perfect 或切回视频后恢复调节”）。`state.audio_status` 缺失或 `bitperfect_active` 非真时保持原行为。

### 3. `lg_recent.json`（最近播放，上限 12）

- 路径：`<config_dir()>/watch_later/lg_recent.json`，`RECENT_MAX = 12`。
- 每条：`{"path":"…","title":"…","pos":0.00,"dur":0.00,"ts":0}`（手写 `encode_recent`，`json_escape` 处理 `"`、`\`、`\n`、`\r`、`\t` 与控制字符）。
- `record_current_recent()`：虚拟流（`av://`/`edl://`/`memory://`）直接跳过；按 `path` 去重（新条目置顶）；`title` 取 `media-title`（回落 basename）。
- `load_recent()`：剥 BOM、容错解析、`title` 缺失回落 basename；`clear_recent()` 写空数组。视图层（`views/welcome.lua`）只用 `title/pos/dur` 画进度条。

### 4. 拉起 `lg-settings.exe`（IPC）

```lua
local exe = join(join(config_dir(), "tools"), "lg-settings.exe")
args = { exe, "--config-dir", cfg, "--tab", tostring(tab or "video") }
-- 可选追加：
--   "--pipe", <input-ipc-server 属性 或 state.ipc_pipe>
--   "--icon", <mpv 根>/installer/mpv-icon.ico
mp.command_native_async({ name="subprocess", playback_only=false, detach=true, args=args }, function() end)
```

缺 `lg-settings.exe` 时 toast "未找到高级设置工具 / 缺少 tools\lg-settings.exe"。抽屉里的三个入口分别传 `"audio"`、`"subtitles"`、`"video"`、`"playback"`。

### 5. GIF 录制与音频频谱

- GIF：两段式（点一次记 `state.gif_start`/`gif_recording=true`，再点一次导出）。时长夹在 `0.3 → 1.0 s`（过短补 1 s）与 `15 s`（过长截断）；虚拟流拒绝导出（"当前是虚拟流"）；输出 `~~/screenshots/clip_<YYYYmmdd_HHMMSS>.gif`；命令行为 `mpv.exe --no-config --no-audio --no-sub --no-osc --no-terminal --msg-level=all=no --start=<s> --end=<e> --of=gif --ovc=gif --vf=fps=15,scale=640:-2:flags=lanczos --o=<out> <media>`，异步子进程 + 完成后 `file_info` 校验大小。
- 频谱与纯音频舞台帧：纯音频且未开频谱时，`main.lua` 的 `sync_tracks()` 挂载 `[aidN]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]`，给 OUTPUT 极光着色器提供真实帧；`[ao]` 是 asplit Bit-Perfect，不改变 DSP。开启频谱时 `toggle_audio_viz()` 换成 `lavfi-complex = [aidN]asplit[ao][lgv];[lgv]showspectrum=s=1280x720:mode=combined:slide=scroll:scale=log:color=intensity,format=rgb24[vo]`（失败回落 `s=960x540`，再失败提示"此构建不支持 lavfi-complex"）；关闭频谱时若仍在纯音频播放则恢复舞台帧图，否则置空（`quit()` 会清空）。切音轨（`cycle_audio`/`set_audio`）前会释放绑定旧 `[aidN]` 的舞台图，`sync_tracks()` 再按新的 `track-list.selected` 重新挂载；`cycle_audio()` 不再依赖常为 `"no"` 的 `aid` 属性判断当前轨。`audio_engine` 只管理 `af` 中的 `@lg_eq/@lg_crossfeed/@lg_limiter` 与音频输出属性，只观察 `lavfi-complex`，不写它。

### 6. 字幕方法"只能手动触发"（红线 #2）

- 本模块**提供** `add_sub_pos / set_sub_scale / add_sub_delay / toggle_sub / set_sub` 等能力，但**全库唯一的调用点**是 `views/drawer.lua` 中 `tab_tracks` 的步进器/开关按钮点击回调（`do_action(actions, "add_sub_pos", ±5)` 等）。
- `main.lua` 对 `sub-visibility`、`sub-pos` 只做 `mp.observe_property` **只读镜像**到 `state`（第 950、963 行），从不写入；全库不存在因 UI/抽屉/菜单显隐而自动修改 `sub-pos / secondary-sub-pos / sub-margin-* / sub-ass-style-overrides / sub-visibility` 的代码路径。
- 结论：新增任何"打开抽屉/菜单时顺手调字幕参数"的逻辑都属于破坏红线 #2（会毁掉 `\pos`/卡拉 OK 特效 ASS 结构）。

### 7. 已知小瑕疵

`A:_notify(icon, title, sub, prog)` 只有 4 个形参，而 `open_advanced_settings()` 内部调用时传了第 5 个 `1.2`（想指定 toast 时长），该值被静默丢弃——toast 存活时间由 `main.lua` 的 `show_toast` 决定。需要自定义时长时应改 `show_toast`，不要指望这里。

---

## 六、`services/dialogs.lua` — 非阻塞原生对话框

### 1. 定位与探测

```lua
local EXE_REL = "~~/tools/lg-dialog.exe"
M.locate()      -- 缓存绝对路径：expand-path 优先，回落 find_config_file(".")/tools/lg-dialog.exe
M.available()   -- locate() 且 utils.file_info 存在
```

`lg-dialog.exe` 是 WinExe（无控制台闪窗）。若 exe 缺失，依次尝试 `dotnet <tools>/lg-dialog/bin/Release/net8.0-windows/win-x64/lg-dialog.dll`，最后回落 PowerShell WinForms 脚本（`-NoProfile -NonInteractive -WindowStyle Hidden -STA -ExecutionPolicy Bypass`）。

### 2. 调用链（`run(mode, cb)`）

1. 生成临时结果文件：`%TEMP%\lg_dlg_<os.time()>_<seq>.json`（`seq` 全局自增，避免并发撞名）。
2. `mp.command_native_async{ name="subprocess", playback_only=false, capture_stdout=true, capture_stderr=true, args = { exe, mode, "--out", tmp } }` → **立即返回**，不阻塞 GUI 线程。
3. 回调里校验 `success` 与 `res.status == 0`；失败按"exe → dotnet dll → PowerShell"降级一次。
4. `read_result_file()` 读 JSON 数组、剥 UTF-8 BOM、`os.remove(tmp)`、`utils.parse_json` 容错，得到字符串列表后交给 `cb`。
5. `PS_ONLY_MODES = { ["open-playlist"]=true, ["open-feq"]=true }` 中的模式跳过 exe/dll 分支，直接走同一 `run()` 的 PowerShell/WinForms 回退。已签名的 `lg-dialog.exe` 只实现 `open-files/open-sub/open-folder/open-url`，不传未知 mode 给它，避免依赖未定义行为。

### 3. 六种选择器

| API | 模式 | 原生控件 | 过滤器 / 交互 | 回调 |
| :--- | :--- | :--- | :--- | :--- |
| `M.open_files(cb)` | `open-files` | `OpenFileDialog`（多选） | `MEDIA_EXT_ORDER` 生成的音视频/无损/高解析/CUE 过滤器 + 备用“所有文件 (*.*)” | `cb(paths_list)` |
| `M.open_folder(cb)` | `open-folder` | `FolderBrowserDialog` | 选择目录后调用 `M.scan_media(dir)` 做**一层**扫描（CUE 去重） | `cb(media_paths, folder_path)` |
| `M.open_subtitle(cb)` | `open-sub` | `OpenFileDialog`（单选） | `*.ass;*.ssa;*.srt;*.vtt;*.sub;*.idx;*.sup;*.lrc` | `cb(sub_path or nil)` |
| `M.open_url(cb)` | `open-url` | `Microsoft.VisualBasic.Interaction.InputBox` | 提示 HTTP/HTTPS/RTSP/M3U8 | `cb(url or nil)` |
| `M.open_playlist(cb)` | `open-playlist` | `OpenFileDialog`（单选） | `*.m3u;*.m3u8;*.pls;*.dpl;*.cue` | `cb(path or nil)` |
| `M.open_eq_preset(cb)` | `open-feq` | `OpenFileDialog`（单选，PowerShell 回退） | 首过滤器 `foobar2000 EQ 预设 (*.feq)`（`*.feq`），备用“所有文件 `*.*`”；标题“导入 foobar2000 均衡器预设” | `cb(path or nil)` |

- `MEDIA_EXT_ORDER` 是扫描表与 PowerShell 过滤器的**单一来源**：同时覆盖既有视频扩展名与无损/高解析扩展名（`flac/ape/wav/wv/alac/m4a/m4b/aac/ogg/oga/opus/wma/tak/tta/dts/dtshd/ac3/eac3/mka/dsf/dff/aiff/aif/cue/amr/midi/mid/ra/mpc/adts` 等）。PS `open-files` 的 `$d.Filter` 由该表拼出，不再手写第二份扩展名列表。
- `M.scan_media(dir)`：`utils.readdir(dir, "files")` 非递归，按 `MEDIA_EXT` 过滤，`natural_less()` 排序（数字段按数值比较，`E02` 在 `E10` 前）。扫描前调用 `M.cue_references(dir)` 解析同目录 `.cue` 的 `FILE "name.wav" WAVE` / `FILE name.wav WAVE`；被 CUE 引用的底层音频从扫描结果中隐藏，CUE 本身保留，视频不受影响。`M.cue_referenced(path)` 供单文件判定；`dialogs.open_files` 的显式多选不被隐式改写。策略与播放列表侧一致，详见 [音频架构](../01-architecture/audio-engine.md) §七。
- 全部 API 返回 `run()` 的 `started`（布尔），供调用方判断是否成功派发。

---

## 七、`services/thumbnails.lua` — 进度条悬停缩略图

### 1. 资源与常量

```lua
local CACHE_SUBDIR  = "lg_mpv_thumbs"
local OVERLAY_ID    = 42
local MAX_CACHE     = 128
local MAX_SLOTS     = 4          -- 并行抽取槽位（单次实测 ~180 ms）
local MAX_QUEUE     = 6          -- 待抽取队列上限
local PREFETCH_IDLE = 0.22       -- 悬停静止多久后预取相邻桶
local NEAR_SNAP     = 12         -- 最近已缓存帧允许的最大桶距离
local WARM_CAP      = 120        -- 单文件背景预热的最大帧数
local WARM_GAP      = 0.35       -- 预热帧之间的间隔（避免占满一个核）
local NON_LOCAL     = { "http://", "https://", "av://", "edl://", "memory://" }
```

- 缓存目录：`%TEMP%\lg_mpv_thumbs\`（`TEMP`→`TMP`→`.`；创建失败时降级为 `TEMP` 根，绝不每帧报错）。
- 缓存文件：`<djb2哈希(小写路径) 8位hex>_<bucket>_<w>x<h>.bgra`。
- 用 mpv **自身**抽帧（不带 ffmpeg）：`mpv.exe --no-config --no-audio --no-sub --no-osc --no-terminal --msg-level=all=no --hwdec=no --hr-seek=no --vd-lavc-threads=1 --vd-lavc-skiploopfilter=all --no-cache --start=<bucket> --frames=1 --vf=scale=<w>:<h>:flags=fast_bilinear,format=bgra --of=rawvideo --ovc=rawvideo --o=<out> <path>`；`subprocess` **不捕获管道**（结果已写进 `--o=`，捕获只会多两个句柄）。
- 尺寸校验：只有 `file_size(out) == w*h*4` 才入缓存，否则删文件并记 verbose 日志。

### 2. 位图生命周期（`overlay-add`）

```lua
mp.command_native({ "overlay-add", tostring(42), x, y, path, "0", "bgra",
                    tostring(w), tostring(h), tostring(w * 4) })   -- stride = w*4
```

`overlay-add` 无返回值，所以以 `pcall` 未抛错视为成功（`return ok`）。`shown` 保存当前显示项 `{key,path,bucket,w,h,x,y,out_file}`。

| API | 行为 |
| :--- | :--- |
| `M.init(cb)` | 记录 `cb`（每次新帧可用时回调，`main.lua` 用它置 `dirty`）、解析 `mpv.exe`、建缓存目录 |
| `M.request(media_path, time_sec, w, h, disp_x, disp_y, duration)` | 仅本地路径；`w/h` 夹在 1–4096；`bucket` 步长 1 s（`duration > 1200` → 2 s，`> 3600` → 4 s）。**① 内存索引精确命中** → 立即 `show()`；**② 未命中** → 先用同文件同尺寸的**最近已缓存帧**（桶距 ≤ `NEAR_SNAP`）顶上去，位置跟手；**③ 再排队抽取**；**④ 悬停静止 0.22 s** 后预取 `±1/±2` 桶 |
| `M.move(disp_x, disp_y)` | 只重发 `overlay-add` 复用已加载位图，坐标不变则返回 `false` |
| `M.hide()` | `overlay-remove 42` + 清空队列/预取定时器 + 中止非交互在跑的抽取（**保留缓存**） |
| `M.clear()` | `hide()` + 清队列 + 清索引 + 删除目录内所有 `*.bgra` |
| `M.overlay_id()/M.stats()/M.cache_path()/M.mpv_exe_path()` | 自检与调试辅助（`stats()` 含 `cached/running/queued/slots/shown/shown_key`） |
| `M._set_extractor(fn)` | **测试钩子**：替换真实抽取实现 `fn(req, done)`，供验证脚本在无法 spawn 子进程的环境里验证调度 |

### 3. 并发 / 抢占 / 预取（2026-12-12 重做）

原实现是**单飞行 + 0.065 s 防抖**：一次只能跑一个子进程，拖动进度条时请求排队，预览长时间停在旧帧上，看起来"不跟鼠标"。

现在：

- **4 个并行槽位**：`running < MAX_SLOTS` 时持续从队列取活，`pump()` 在启动与每次完成后驱动。
- **最新请求优先（LIFO）**：`queue` 尾部是最新交互请求，`pump()` 从尾部取 → 光标下的那一帧永远第一个开工。
- **抢占**：新目标与某个在跑的交互抽取桶距 ≥ 2×step 时 `mp.abort_async_command()` 直接掐掉，`req.aborted` 让回调不再写缓存。
- **最近帧兜底**：`nearest_cached(tag, w, h, bucket, NEAR_SNAP*step)` 提供"立即有画面"的体验，精确帧到达后再替换。
- **预取**：悬停静止 `PREFETCH_IDLE` 后把相邻桶以低优先级入队（`prio=false`），左右微调时命中缓存。
- **背景预热**：首次悬停某文件后按网格（≤20 min→10 s、≤3 h→20 s、更长→40 s，且不小于 `ceil(duration/WARM_CAP)`）把整条时间轴的稀疏帧逐步备好；`pump_warm()` 严格让路——**有交互请求排队或在跑时一动不动**，帧间还留 `WARM_GAP`，最多 `WARM_CAP` 帧。预热完成后任意位置都能被「最近帧兜底」立刻覆盖。
- 队列上限 `MAX_QUEUE`，超限从队首丢最旧/预取条目；`index[key] = { path, size, used, tag, bucket, w, h }`，`evict()` 按 `used` 升序删到 `MAX_CACHE = 128`。
- 非本地协议（`NON_LOCAL` 前缀或非 `file:` 的 `scheme://`）在 `request()` 直接返回 `false`，避免对网络流狂起子进程。

### 4. 与视图的契约

`views/dock.lua` 在悬停进度条且 `thumb_alpha > 0.55` 时调用：

```lua
thumbs.request(state.path, hov_t, tw, thh, card_x + pad, card_y + pad, dur)
```

即"位图左上角 = 卡片内缩 `pad` 处"，卡片本体（`s6` 槽）由 dock 自己绘制并注册玻璃。音频模式 / 无服务 / 空间不足时 dock 不请求位图而改画时间+章节玻璃胶囊，并调用 `thumbs.hide()` 收回 overlay。

---

## 八、`services/ui_sfx.lua` — 彩蛋音效总线

> 总开关只有一处：`state.sfx_enabled`（默认 `false`），由空载欢迎页左下角那枚隐藏徽记的点击（`ctx.sfx_toggle()`）翻转。

### 1. 播放层：MCI，不碰 mpv

- `FILE` 表把 15 个逻辑名映射到 `portable_config/sfx/*.wav`（`toggle / hover / ontop / mini / button / quit / advanced / drawerop / drawercl / files_op / files_cl / folder_op / folder_cl / url_op / url_cl`）。
- `M.init()`：`expand-path "~~/sfx/"` 解析目录（失败回落 `mp.find_config_file(".") .. "/sfx/"`），对每个文件用 `io.open` 走 RIFF 分块解析出**精确时长**（`fmt ` 取的 `byte_rate`，`data` 取的 `data_bytes`），再用 `MultiByteToWideChar(CP_UTF8)` 把 UTF-8 路径转成 `wchar_t*` 缓存。
- **播放：`mciSendStringW` + 每音效一个常驻 `waveaudio` 别名**（`lg_sfx_<logical>`）：
  - **真复音**：不同音效同时发声互不打断，只有同一音效再次触发时才 `play <alias> from 0` 从头重播。这是选 MCI 而不是 `PlaySound` 的唯一理由（`PlaySound` 是单声道，新音会掐断旧音）。
  - `M.status(logical)` 用 `status <alias> mode` 读 `playing/stopped`，`M.diagnostics()` 汇总，供自检与自动化断言。
- **音量：PCM 重缩放，不用 `setaudio volume`**。实测当前 Windows 的 waveaudio 设备对该属性返回 **261（MCIERR_INVALID_DEVICE_NAME）**，因此引擎按 **5% 一档（21 档）** 在 `%TEMP%`（不可写时回落 `portable_config\cache\`）生成 `lgvol<NN>_<名字>.wav` 缩放副本，切换档位时重绑别名；`ffi.copy` + `int16` 原地缩放，百 KB 级文件耗时毫秒级。100% 档直接用原始文件、不生成副本；`M.close_all()`（`shutdown` 事件）统一关闭别名并删除副本。
  - 由此产生的行为边界：**音量只影响之后触发的音效**，正在发声的那一个会以原音量播完。
- 因此音效**不受 mpv `volume` / `mute` 影响**，不进播放列表、不进 `watch_later`、不占渲染线程；winmm 不可用或 `sfx/` 缺失时 `M.ready()` 为 `false`，一切静默且不报错。

### 2. 门控与入口

| API | 行为 |
| :--- | :--- |
| `M.play(state, key)` | `state.sfx_enabled ~= true` 时直接返回 0（所有常规入口都走这里） |
| `M.play_force(key)` | 不门控，返回时长；仅三处使用：徽记开关音、退出提示音、对话框两段音 |
| `M.set_volume(v)` / `M.volume()` | 彩蛋增益 0..1（5% 档），进程内生效；实体见 §8.1 |
| `M.status(key)` / `M.diagnostics()` | `playing`/`stopped` 查询与汇总快照（自检、自动化测试用） |
| `M.click_sound(region_id)` | `dock_*` / `drawer_*` 前缀 → `button`；`CLICK_SKIP` 内的 `drawer_bg`、`lg_welcome_eye`、`lg_drawer_eye`、四个 `drawer_*_adv` → `nil` |
| `M.is_button_region(region)` | 悬停音判据，见下 |

**悬停音只认"真按钮"**（`is_button_region`）：`on_click` 存在，**或**同时存在 `on_dbl + on_drag`（可拖动排序的播放列表行），并且 id 不属于噪声族（`*_bg` 背景捕获区、`lg_menu_blocker*` 菜单遮罩）。

- 这样 `dock_bg`（挂着一个空的 `on_click` 只为吞点击）与 `drawer_bg`（只挂 `on_rclick`/`on_wheel`）都被排除 —— 否则鼠标从按钮滑到面板上会**再响一次**（这是实机反馈过的 bug，2026-12-12 修复）。
- 滑块类（`dock_seek`、`dock_vol_slider`、`drawer_sfx_volume`、`drawer_eq_*`、`drawer_glass_*`）只注册 `on_down/on_drag`，因此不发声；拖窗条（`top_title_drag`、`top_brand_drag`）只有 `on_dbl`，同样不发声。

### 3. 三处包裹（谁在什么时候响）

| 包裹 | 目标 | 触发规则 |
| :--- | :--- | :--- |
| `M.wrap_actions(actions, state)` | `media_actions` 实例的**元表代理** | `toggle_ontop`→`ontop`、`toggle_mini_mode`→`mini`、`open_advanced_settings`→`advanced`；`quit` 特判：先播 `quit`（1.99 s），`mp.add_timeout(dur + 0.10)` 后才真正执行原 `quit`，并用 `state.sfx_quitting` 去重 |
| `M.wrap_dialogs(dialogs, state)` | `services/dialogs` 的浅代理 | `open_files`/`open_folder`/`open_url` → 调用前播 `*_op`；回调返回时**无条件**播 `*_cl`（**取消也播**：箱盖照样合上），再把结果原样转交 |
| `main.lua` 内两处直连 | 点击总线 + 抽屉边沿 | `on_mbtn_left` 的 `on_click` 分发前调 `M.click_sound`；`update_animation_targets` 里检测 `state.drawer_open` 跳变播 `drawerop`/`drawercl`，并用 `last_hover_sfx_id` 检测指针进入新的可点击 region 播 `hover` |

> 代理是惰性 `__index`（命中的方法才建闭包并缓存），非目标方法原样返回原函数，`self.state` 之类的字段访问也透传，所以 `media_actions` 内部 `self:` 调用链不受影响。

### 4. 与主控的接线点（`main.lua`）

```lua
local actions = ui_sfx.wrap_actions(actions_raw, state)   -- 视图/菜单/键位共用
local sfx_dialogs = ui_sfx.wrap_dialogs(dialogs, state)  -- ctx.dialogs + pm 构造参数
ctx.sfx_toggle = toggle_sfx_theme                        -- 徽记点击 => 翻转 + 播 sdr_bardsong
ctx.set_sfx_volume = set_sfx_volume                      -- 工具页签「音效大小」=> 换档
```

修改「哪个按钮响什么」时：通用点击改 `ui_sfx.click_sound()`；动作级改 `ACTION_SOUND`；对话框改 `DIALOG_SOUND`；单点特例（如徽记、退出）改 `main.lua` 的对应钩子。**不要**在视图里直接 require 本模块（保持服务层单向依赖）。

---

## 九、跨模块红线与排查清单

1. **92 个参数名必须与 `shaders/liquid_glass.glsl` 的 `//!PARAM` 逐字一致**；新增 UI 面板要先加 `//!PARAM sN_*` 与 `anyGlass` 求和项，再改 `SLOT_COUNT`，否则 `${}` 静默丢失（着色器读不到就等于该槽 alpha 恒 0）。
2. **不要在服务层写 `require("services.xxx")`** 形成环依赖；一律从构造参数 / `ctx` 注入（`pm`、`dialogs`、`thumbnails`）。
3. **一切 mpv playlist 命令前必须重解析 raw 索引**（`_pos_to_raw_now`）；缓存索引 = 必现的错位 bug。
4. **本地文件永远显示文件名**（`display_name()` 与 `mpv_menu` 的 `playlist-play-index` 分支是两个必须同时维护的点）。
5. **字幕参数只由用户点击驱动**；观察 ≠ 写入。
6. 持久化三件套都在 `portable_config/watch_later/`：`lg_playlists.json`（专辑）、`lg_ui_prefs.json`（玻璃/自动隐藏/自动载入策略）、`lg_recent.json`（最近播放 ≤12）。导出列表在 `watch_later/playlists/`，GIF 在 `screenshots/`，缩略图缓存在 `%TEMP%\lg_mpv_thumbs\`。
7. 所有外部进程都走 `mp.command_native_async{ name="subprocess", playback_only=false, capture_stdout=true, capture_stderr=true }`（需要脱离父进程时加 `detach=true`），保证"零控制台闪窗 + 不阻塞渲染线程"。

---

## 十、快速验证（30 秒自检）

```lua
-- 在 mpv console（` 键）逐条粘贴
print(#require("services.shader_bridge").param_names())          -- 82（注意：不是 86，见 §2.5）
print(require("services.playlist_manager").natural_compare("E02","E10"))  -- -1
print(require("services.playlist_manager").normalized_stem("[Sub] Show S01E03 1080p.mkv"))  -- "show"
print(require("services.thumbnails").overlay_id())               -- 42
print(require("services.thumbnails").cache_path())               -- %TEMP%\lg_mpv_thumbs
print(require("services.dialogs").available())                   -- true
```

再核对 `~~/watch_later/lg_playlists.json` 是否随专辑增删即时更新、`~~/watch_later/lg_ui_prefs.json` 是否随玻璃滑块即时更新（拖一次玻璃模糊后 1 秒内文件 `blur_str` 应改变）。

---

## 八、网页直连适配（bilibili / YouTube，2026-12-12）

四个新服务，均为「缺了就降级」的可选依赖：

| 模块 | 职责 | 关键 API |
| :--- | :--- | :--- |
| `web_adapters.lua` | 纯函数：站点识别、短链判定、干净链接规范化、能力矩阵 | `M.parse/normalize/site_of/short_host/with_time/with_page/capabilities` |
| `ytdlp.lua` | 定位 `yt-dlp.exe`、异步 `-J` 取元数据、清晰度→`--ytdl-format`、章节提取 | `M.locate/probe/qualities/format_for/chapters/set_cookie_provider/playback_options` |
| `danmaku.lua` | 哔哩哔哩弹幕 XML → ASS（原生 libass 渲染），分轨/模式/样式 | `M.parse_xml/build_ass/fetch/apply/disable/status` |
| `bili_auth.lua` | DPAPI 加密登录态、Netscape cookie 文件、外部登录弹窗 | `M.login/verify/save/load/clear/cookie_file/_encrypt/_decrypt` |

### 1. 链接规范化

| 输入 | 规范化输出 |
| :--- | :--- |
| `https://m.bilibili.com/video/BV1GJ411x7h7?spm_id_from=...` | `https://www.bilibili.com/video/BV1GJ411x7h7/` |
| `bilibili.com/video/881178960` | `https://www.bilibili.com/video/av881178960/` |
| `.../video/BVxxx/?p=3` | 保留 `?p=3` |
| `youtu.be/<id>?t=1h2m3s` | `https://www.youtube.com/watch?v=<id>&t=3723` |
| `youtube.com/shorts` / `embed` / `live/<id>` | 统一成 `watch?v=<id>` |
| `b23.tv/xxxx` | 需联网 302 展开（`curl -sIL`），随后再规范化 |

`youtu.be` **不需要**联网展开（id 就在路径里）；只有 `b23.tv` / `bili2233.cn` 需要。

### 2. 依赖与降级

- 高清直链必须由 `yt-dlp.exe` 解析（mpv 自带 `ytdl_hook` 也是调它）。

  **放置位置有硬性要求**：mpv 的 `ytdl_hook` 只搜索 **mpv.exe 同级目录** 与 **`portable_config/`**，外加 `PATH`；
  **不搜索 `portable_config/tools/`**。放错目录时日志会写
  `[global] config path: 'yt-dlp.exe' -/-> ...` 与 `No youtube-dl found with path yt-dlp.exe`，
  表现为「打开链接什么都不播」。本项目把 `yt-dlp.exe` 放在**项目根（与 mpv.exe 同级）**。

- **必须开启 `try_ytdl_first`**（已写进 `mpv.conf`）：`script-opts=ytdl_hook:try_ytdl_first=yes`。
  哔哩哔哩页面 URL 直连必然失败（返回 HTML / 400），mpv 只有在 `try_ytdl_first` 下才会先交给 yt-dlp。
  `*me­dia 扩展名` 仍在 ytdl_hook 的 exclude 列表内，本地文件与 `av://` / `edl://` 流不受影响（已实测待机极光正常）。
- 找不到时按钮仍在，点击提示「缺少 yt-dlp.exe（放到 portable_config/tools/）」，本地播放完全不受影响。
- 弹幕走公开接口 `api.bilibili.com/x/v1/dm/list.so?oid=<cid>`，用 `curl --compressed` 解压，**不需要登录**；
  cid 取自 yt-dlp 元数据或 `x/web-interface/view?bvid=`。

### 3. UI

识别到网页直连时，底栏右侧胶囊追加按钮（宽度 `dock_w ≥ 700·s` 才出现）：

| 站点 | 按钮 |
| :--- | :--- |
| 哔哩哔哩 | 弹幕开关（`wave`，点亮=已开启）、弹幕设置（`settings`）、清晰度（`sparkles`）、登录（`pin`） |
| YouTube | 章节（`playlist`）、清晰度（`sparkles`）、登录（`pin`） |

弹幕设置菜单项：字号 ±、透明度 ±、速度 ±、密度 ±、恢复默认——改完立即重建 ASS 并重挂字幕轨。
清晰度菜单来自 `yt-dlp -J` 的 `formats`（去重按高度降序）；选择后设 `ytdl-format` 并重新载入同一干净链接。
章节菜单优先用 yt-dlp 的 `chapters`，没有则退回 mpv 的 `chapter-list`。

### 4. 登录与数据安全

- 不内嵌浏览器：弹窗提供「打开登录页」（系统浏览器）→「从浏览器导入」，
  由 `yt-dlp --cookies-from-browser edge|chrome|firefox` 读取并落成 Netscape 文件，
  本项目只做搬运；也支持手动粘贴 `SESSDATA` 兜底。
- **落盘一律 DPAPI**（当前用户作用域 + 附加熵 `LiquidGlassMPV.bili`），
  文件 `portable_config/watch_later/lg_bili_auth.dat` 是 base64 密文；换用户/换机器不可解。
- 供 yt-dlp 用的明文 Netscape 文件写在 `%TEMP%\lg_bili_cookies.txt`，每次使用前重写，`M.clear()` 会删除。
- 登录后用 `x/web-interface/nav` 校验并回显昵称；成功后会重新探测清晰度。

### 5. 验证状态（2026-12-12，含真实联网实测）

实机环境实测（Ryzen 9 9950X3D + 核显，`yt-dlp 2026.12.06`，本机走 HTTP 代理 `127.0.0.1:10080`）：

| 项目 | 结果 |
| :--- | :--- |
| yt-dlp 定位（`~~/tools` → `find_config_file` → exe 同级 → cwd 便携目录 → PATH） | ✅ 命中 `portable_config/tools/yt-dlp.exe` |
| 哔哩哔哩元数据 `yt-dlp -J` | ✅ 标题/UP主/时长 212 s/**15 个格式** → 清晰度 1080p、720p、480p、360p |
| YouTube 元数据 | ✅ 标题/**48 个格式** → 2160p…144p |
| 清晰度 → `--ytdl-format` | ✅ `bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b` |
| 章节提取 `chapters` | ✅ 逻辑单测通过；示例视频本身无章节（返回 0，UI 会提示"该视频没有章节信息"并回退 `chapter-list`） |
| 弹幕全链路 | ✅ `x/web-interface/view` → cid=137649199 → `list.so` **129,690 B XML** → **1200 条** → ASS **887 事件 / 109,175 B**（分轨上限导致 <1200，符合预期） |
| 短链展开（`curl -sIL`） | ✅ 302 跟随到最终 URL（以 GitHub 重定向验证机制；`b23.tv` 需真实短链现场验证） |
| 登录校验（无 cookie） | ✅ `x/web-interface/nav` → `isLogin=false`，无异常 |
| DPAPI 加密/解密、Netscape 解析 | ✅ 真加解密往返、密文不含明文 |
| 链接识别/规范化（26 例）、弹幕 XML→ASS、颜色/转义/分轨 | ✅ 47 条断言全绿 |
| 底栏按钮按站点出现 | ✅ `hitdump`：bilibili → `dock_dm/dock_dm_set/dock_quality/dock_weblogin`；YouTube → `dock_chapters/dock_quality/dock_weblogin` |
| **媒体流播放** | ⚠️ **本机受阻**：出口代理对该 CDN 直链返回 `HTTP 400`（`[ffmpeg] httpproxy`），`--http-proxy=` 与 `NO_PROXY=*` 均无效，属于 ffmpeg 与本机代理的交互问题，与本项目代码无关。浏览器/无代理环境应正常。 |

补充：`yt-dlp.exe` 是 PyInstaller 打包的，启动时需要可写临时目录；`ytdlp.lua` 为此生成了
`%TEMP%\lg_ytdlp_wrap.cmd` 包装器，把 `TEMP/TMP/TMPDIR` 钉到 `%TEMP%\lg_ytdlp_tmp` 再转发参数，
避免受限环境里报 `Could not create temporary directory`。

### 6. 实机自查清单

```bat
:: 1) 放好 yt-dlp
copy yt-dlp.exe portable_config\tools\yt-dlp.exe

:: 2) 打开一个干净链接
::    （UI：底栏「打开网络流 URL」，或 Ctrl+u）
https://www.bilibili.com/video/BV1GJ411x7h7/

:: 3) 期望：底栏出现 弹幕/弹幕设置/清晰度/登录；点弹幕 ~1 s 内出弹幕
:: 4) YouTube：https://youtu.be/dQw4w9WgXcQ → 出现 章节/清晰度/登录
:: 5) 登录：点「登录」→ 打开登录页 → 完成登录 → 「从浏览器导入」
```

排查日志：`--msg-level=all=warn` 下看 `[web]`、`[perf]` 与 `liquid_glass_ui` 输出。

#### 用户实测链接（2026-12-13，真实 mpv.conf）

| 链接 | yt-dlp 解析结果 |
| :--- | :--- |
| `https://www.bilibili.com/video/av881178960/` | 美国警车的警灯同步系统 · 15 格式 · 1080/720/480/360 → `hev1.1.6.L150.90 w=1920 h=1080 fps=30` |
| `https://www.youtube.com/watch?v=RgIhSxVxFy0` | Bad Brains Live at CBGB 1982 · 31 格式 · 480…27 → `av01.0.04M… w=632 h=480 fps=30` + 预解析章节 |

两条都成功走到 `streamurl: edl://...`；CDN 取流在本机被出口代理拦成 `HTTP 400`（`[ffmpeg] httpproxy`），属环境限制。

> 附注：yt-dlp 的哔哩哔哩解析器会把弹幕作为一条 **XML 字幕轨**塞进来（`adding subtitle [danmaku]`），mpv 无法渲染 XML。
> `danmaku.apply()` 在挂载自己的 ASS 前，会按标题先 `sub-remove <id>` 移除这条轨。

### 7. 直链取流的硬性请求头（2026-12-13 实测）

哔哩哔哩 CDN 对直链请求做双重校验，同一台机器、同一网络下实测：

| 请求头 | HTTP |
| :--- | :--- |
| 无 | 403 |
| 仅 `Referer: https://www.bilibili.com/` | 403 |
| `Referer` + 浏览器 `User-Agent` | **206** |

因此 `web_open` 在载入直链前必须设置：

```lua
mp.set_property_native("http-header-fields", {
    "User-Agent: Mozilla/5.0 … Chrome/131.0.0.0 Safari/537.36",
    "Referer: https://www.bilibili.com/",
    "Origin: https://www.bilibili.com",
})
```

只设 Referer 的后果就是「直链解析成功、取流 403」——本轮用户反馈的正是这个。
YouTube 侧只需 `User-Agent`，不设 `Referer`（否则部分 CDN 会拒绝）。

> 环境注记：本开发机出口代理会让 ffmpeg 的 HTTP 请求返回 400（curl 同 URL 用同样头是 206，
> 因为 curl 走 CONNECT 而 ffmpeg 走绝对 URI），所以"能否真正播出画面"只能在用户机器上确认。

### 8. YouTube 播放链路（2026-12-13 打通）

YouTube 在本机比哔哩哔哩多三道坎，逐一解决：

| 障碍 | 现象 | 解决 |
| :--- | :--- | :--- |
| 反爬 | `Sign in to confirm you're not a bot` / 只返回 storyboard | 启动器默认加 `--extractor-args youtube:player_client=android_vr` |
| 反爬复发（IP 限流） | 同一条命令时好时坏 | 启动器内置重试：`android_vr → ios → tv_embedded → mweb`，仅对反爬类错误重试 |
| 网络 | googlevideo 直连 `000`，仅经上游代理可达；ffmpeg 走该代理必 `400` | 本地中转 `tools/lg-http-relay.exe`：ffmpeg → 本地 CONNECT 隧道 → 上游代理 |
| 续播 | 从上次的 3470 s、暂停态打开 | `mpv.conf` 的 `watch-later-options` 去掉 `start`/`pause` |

组件：

- `portable_config/tools/yt-dlp-launcher.cs` → 编译成项目根的 `yt-dlp.exe`；
  真身是 `yt-dlp-core.exe`。启动器负责 TEMP 钉定、android_vr、重试、stdout 转发。
  注意：`--extractor-args` 必须插在 hook 的 `--` **之前**，否则会被当成 URL 解析。
- `portable_config/tools/lg-http-relay.cs` → `lg-http-relay.exe`；
  Lua 侧 `ensure_relay()` 在需要时启动（上游取 `HTTPS_PROXY`/`HTTP_PROXY`），
  哔哩哔哩走 `http-proxy=direct`，YouTube 走 `http://127.0.0.1:10801`。

实测（真实 app，`--volume=0`）：

```
[web] 接管外部打开的链接: https://www.youtube.com/watch?v=RgIhSxVxFy0
[web] 本地中转 已启动 (上游 127.0.0.1:10080)
Selected decoder: h264 / libdav1d, aac
AO: [wasapi] 44100Hz stereo 2ch float
pos 1.03 → 7.04（时间轴在走）
```

代价：`watch-later-options` 不再保存播放位置，任何文件都从头播放（音量/静音/轨道选择仍记忆）。
若想恢复位置记忆，删掉 `mpv.conf` 里那一行即可（网页链接会重新从上次位置续播）。
