# 主控入口与状态机（`main.lua`）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[基础绘制与动画原语](core-primitives.md) · [核心业务服务](services.md) · [界面视图层](views.md) ｜ 架构背景：[系统总体架构与数据流](../01-architecture/overview.md) · [液态玻璃着色器与渲染管线](../01-architecture/rendering-and-shader.md)

本篇描述 `portable_config/scripts/liquid_glass_ui/main.lua` 的主控入口、共享状态与接线契约。**当前源码已因网页/彩蛋/音频迭代增长到约 4.3k 行（2026-12-15 音频迭代）**；下文历史行号仅作早期快照参考，接手定位一律优先按符号名（如 `TAB_INDEX`、`audio_engine.new`、`ctx =`、`lg-audio`、`collect_media_info`、`toggle_drawer`、`toggle_sfx_theme`、`on_tick`）。`liquid_glass_ui` 当前共 **31 个 `.lua`**：`main.lua` 1 + `core/` 5 + `services/` 18 + `views/` 7。

> 音频迭代使 `main.lua` 新增：音频引擎加载与 `pcall` 安全初始化、`ctx.audio` 注入、`audio_status` 初始表、`lg-audio <key> <value...>` 脚本入口、切到音频页时刷新设备、`welcome_alpha` 舞台目标修复、音频引擎启动调用，以及纯音频舞台帧图管理（`sync_audio_stage_bg()`/`clear_audio_stage_bg()`）。旧状态/视图仍可工作：引擎未成功创建时 `audio=nil`，音频页控件经 `audio_call` 做安全 no-op。

---

## 一、模块定位：唯一入口 + 单点编排器

| 事实 | 位置 |
| :--- | :--- |
| mpv 自动加载的脚本入口（`scripts/<name>/main.lua`），项目**只有这一个**入口脚本 | 文件头 `1-14`：注入 `package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;"` |
| 依赖 `mp` / `mp.utils` / `mp.msg` | `7-9` |
| `core/` 五个原语在启动时同步 `require` | `theme`、`spring`、`ass_draw`、`icons`、`hit_test` |
| `services/` 同步 `require` 八个本地服务，另九个网页服务用 `pcall` 可选加载 | 同步：`shader_bridge`、`thumbnails`、`dialogs`、`media_actions`、`mpv_menu`、`playlist_manager`、`ui_sfx`、`audio_engine`；可选：`web_adapters/ytdlp/danmaku/bili_auth/bili_live/bili_pgc/bili_vod/web_subtitles/web_buffer` |
| `views/` 七个视图**延迟**到 `load_views()`（`pcall` 包裹，失败只记日志不崩） | `welcome/topbar/dock/drawer/toast/context_menu/tooltip` |
| 实例化与注入：`actions_raw = media_actions.new(state, show_toast)` → `ui_sfx.wrap_actions`；`sfx_dialogs = ui_sfx.wrap_dialogs(dialogs, state)`；`audio = audio_engine.new(state, {notify, dialogs=sfx_dialogs, request_redraw})`；`pm = playlist_manager.new(state, actions, sfx_dialogs, show_toast)` | 先建 actions，再建音频与 pm，最后把 `audio`/`sfx_dialogs`/`pm` 等放进 `ctx` |

职责边界（重要）：`main.lua` **不绘制任何像素**，只做四件事 —— ① 维护 `state`；② 每帧把 `hit` / `state` / `actions` / `ctx` 交给视图渲染进 3 个 ASS builder；③ 把 `state` 推给 GPU 着色器；④ 处理 mpv 属性观察器、脚本消息与 Windows 窗口拖动。视图只**读/写** `state`（原地修改，不得整体替换），不得直接 `create_osd_overlay`。

---

## 二、`state` 表结构（定义于 `81-194`，逐字段核对）

`state` 是全工程唯一的共享状态容器，按引用透传给所有 views/services。

### 1. 窗口与布局（`82-97`）

| 字段 | 初值 | 说明 |
| :--- | :--- | :--- |
| `w` `h` | `1280` `720` | 由 `osd-dimensions` 观察器写入（`710-721`） |
| `ml` `mr` `mt` `mb` | `0` | 黑边内缩（同上） |
| `vid_x` `vid_y` `vid_w` `vid_h` | `0.0 0.0 1.0 1.0` | 归一化视频矩形，由 `sync_video_rect()`（`648-699`）计算，供 `u_vid_*` 与 `glass_fallback` 使用 |
| `dpi` | `1.0` | `display-hidpi-scale` |
| `scale` | `1.0` | `theme.calc_scale(w, h, dpi)`（`629-637`） |
| `gpu_glass_active` | `true` | 传给 `ass_draw:glass_fallback` 决定是否铺 ASS 补偿底 |
| `fullscreen` `maximized` `ontop` `mini_mode` | `false` | 窗口态镜像 |
| `idle` `has_media` `eof_reached` | `true` `false` `false` | 播放阶段 |
| `is_audio_only` `audio_viz` | `false` `false` | 音频舞台 / 频谱分析开关 |

### 2. 指针与交互（`99-107`）

`mx` `my`（`-1000`，窗口外哨兵）、`mouse_in_window`、`mouse_down`、`drag_target`（`"volume"`/`"seek"`）、`active_drag_region`（当前按下命中的 region 对象）、`active_drag_moved`、`last_activity`（`mp.get_time()`，自动隐藏计时基准）、`ui_visible`。

### 3. 播放（`109-128`）

`pause` `time_pos` `duration` `cache_end` `volume`(85) `mute` `speed` `filename` `media_title` `path` `chapters` `playlist` `playlist_pos`(-1) `playlist_count` `loop_mode`("off") `ab_a` `ab_b` `gif_recording` `gif_start`。

### 4. 轨道与技术规格（`130-146`）

`video_codec` `video_w` `video_h` `fps` `estimated_fps` `hwdec_current` `hdr_label` `audio_codec` `audio_tracks` `sub_tracks` `sid` `sub_active` `sub_visible` `sub_scale` `sub_delay` `sub_pos`(100) `audio_delay`。
`sync_tracks()`（`530-573`）重建 `audio_tracks`/`sub_tracks`（字段 `id/title/lang/codec/selected[/external]`），并推出 `is_audio_only = has_media and not has_video and has_audio`。

### 5. 视频 EQ、几何与玻璃参数（`148-159`）

`brightness` `contrast` `saturation` `gamma`、`aspect`("auto") `stretch_mode` `rotate` `hflip` `vflip`、以及 4 个用户可调玻璃参数：`blur_str`(1.0)、`refract_str`(1.0)、`glass_opacity`(0.85)、`ui_autohide_sec`(1.8)（+ `ipc_pipe`、`audio_level`）。

彩蛋音效：`sfx_enabled`(false)、`sfx_ever`(false)、`sfx_quitting`(false)、`sfx_volume`(0.80)。`sfx_enabled` 是**唯一总开关**（只有 `ctx.sfx_toggle` 会翻转，欢迎页徽记与右侧栏徽记共用）；`sfx_ever` 是**闩存位**，彩蛋第一次被打开后置真，让右侧栏右下角的徽记在关闭彩蛋后仍然保留（否则就没法再点开）；`sfx_quitting` 是退出音的防重入锁；`sfx_volume` 是「音效大小」滑块的值（5% 档，实际增益见 [services.md](services.md) §8.1）。四者都**不做持久化**——重启即回到"彩蛋未激活、音量 80%"。`state.idle` 还会决定右键菜单里「回到主选单」是否置灰。

媒体信息卡：`info_rows`（`{ {label, value}, … }` 数组，约 31–38 条）与 `info_scroll`（卡片自己的滚动量，与 `drawer_scroll` 互不影响）。二者由 `collect_media_info()` 填充：**仅当 `drawer_open and drawer_tab == "tools"` 时、每 0.30 s 采样一次**（`on_tick` 里节流，采样后置 `dirty`），空闲播放器零开销。

### 5B. 音频配置与遥测（2026-12-15 音频迭代）

- `state.audio_status`：在 `state` 字面量里提供完整初始快照（`source/output/devices/presets/preset/preset_index/preset_dirty/quick_presets/imported_count/eq_* /resample_label/rate_label/format_label/rg_label/channel_label/crossfeed_label/limiter_label/dsp_text/path/bitperfect_*/exclusive_*/pending/trial_reason/downgrade_reason/updated_at`）。该表由 `audio_engine` **原地更新**；UI 只读。缺字段的旧状态/测试 fixture 由各视图自行回落。
- `state.audio`：音频偏好对象，初值由 `audio_engine.new` 注入并规范化；字段/范围见冻结契约 §2.1 与本文件后面的音频迭代专节。`state.audio_status` 与 `state.audio` 不应由视图直接改写。
- 旧幽灵字段：`state.audio_samplerate`、`state.audio_bitdepth`、`state.audio_channels`、`state.codec` 由引擎 `sync_telemetry()` 继续写入供兼容；新视图优先读取 `state.audio_status.source`。
- `state.is_audio_only` 仍由 `sync_tracks()` 计算（`has_media and not has_video and has_audio`）；`state.audio_viz` 仍由 `media_actions.toggle_audio_viz()` 管理。`welcome_alpha` 弹簧初值与目标对纯音频且未开频谱的 stage 均设为 1（旧版目标恒 0 导致舞台不可见的问题已修）。
- `state.audio_tracks/audio_codec/audio_delay` 继续为轨道/延迟兼容字段；`audio_tracks` 是 `track-list` 精选结果，不等同于引擎的 `audio_status.source/output` 遥测。

### 6. 抽屉 / 侧边栏 / 菜单 / PotPlayer 播放列表（`161-187`）

| 组 | 字段 |
| :--- | :--- |
| 抽屉 | `drawer_open`(false) `drawer_tab`("playlist") `last_drawer_tab`("playlist") `drawer_scroll` `drawer_max_scroll` `volume_expanded` |
| 菜单 | `menu_open` `menu_x` `menu_y` `menu_mode`("mpv"/"custom") `menu_tree` `menu_path` `menu_scroll` `menu_items` |
| 播放列表 | `playlist_auto_load`("similar") `pl_albums` `pl_active_album`("default") `pl_selected` `pl_primary_sel` `pl_search_query` `pl_search_active` `pl_drag` `pl_autoload_busy` |
| 浮层 | `toast = {active, icon, title, subtitle, progress, expire_at}`、`tooltip = {id, text, ax, ay, aw, ah, hover_since, positioned}`、`hover_seek = {active, x, time, chapter}`、`recent` |

> `state.pl_album_switching` 被 `sync_playlist()`（`599`）读取，但**不在** `state` 字面量里 —— 它由 `services/playlist_manager.lua:998 / 1004` 动态写入（未初始化即为 `nil`，语义为假）。

### 7. 着色器输出（`189-191`）

| 字段 | 说明 |
| :--- | :--- |
| `slots` | `0..10` 号玻璃槽位（`render_frame` 每帧 `state.slots = {}` 重置，`1679`），键含义见 [rendering-and-shader.md](../01-architecture/rendering-and-shader.md) |
| `hover_pill` | `{x, y, w, h, r, a}`，每帧从 6 轴弹簧 `hv_*` 抄入（`1699-1704`） |
| `anim` | 弹簧库本体 `anim`（`56-79`、`193`），视图经本地包装 `anim_get(state, name, default)`（如 `views/dock.lua:107`）读 `state.anim:get(name)` |

`anim` 弹簧名与参数（刚度/阻尼）：`ui_alpha 260/28`、`dock_y 300/27`、`top_y 300/27`、`drawer_slide 290/29`、`drawer_tab_x 380/30`、`vol_expand 320/28`、`seek_expand 360/28`、`thumb_alpha 340/30`、`toast_alpha 340/28`、`menu_alpha 420/32`、`welcome_alpha 220/25`（**初值 1.0；目标 = `(idle and not has_media) or (has_media and is_audio_only and not audio_viz)` 时为 1，否则 0**，修复纯音频舞台不显示）、**`eye_a 320/30`（欢迎页左下隐藏徽记的悬停不透明度，`0`~`1`，目标值在 `update_animation_targets` 内按命中 id `lg_welcome_eye` 推导）**、**`eye_d_a 320/30`（右侧栏右下角同款徽记，命中 id `lg_drawer_eye`，两条弹簧独立以免同时可见时互相带动）**、`pb_hov/pb_press`（欢迎播放按钮透镜弹簧）、`hv_x/hv_y/hv_w/hv_h/hv_r 460/34`、`hv_a 420/32`、`tt_x/tt_y/tt_w 420/32`、`tt_a 360/30`。

---

## 三、`ctx` 依赖注入契约

`ctx` 是 `main.lua` 交给视图/服务的**能力句柄表**（与服务实例区分：`services` 是对象，`ctx` 是闭包集合）。当前定义在 `local ctx = { ... }`（约 `main.lua:2047`，音频迭代后已含网页与音频键）；新增键只增不改，消费者仍做防御式取值：

| `ctx` 键 | 定义行 | 类型/行为 | 实际消费者（已 grep 核实） |
| :--- | :---: | :--- | :--- |
| `icons` | `449` | `core.icons` 模块 | `topbar`、`dock`、`drawer`、`context_menu`、`welcome`、`toast` |
| `theme` | `450` | `core.theme` 模块 | 同上多视图 |
| `thumbnails` | `451` | `services.thumbnails` | `dock`（进度条缩略图） |
| `dialogs` | `452` | `services.dialogs` | `drawer`、`services/mpv_menu` |
| `audio` | 当前 `ctx` 表 | `audio_engine` 实例或 `nil`（初始化失败时） | `views/drawer.lua`（`audio_call` 冒号调用各 set/open 方法）、音频页刷新流程 |
| `pm` | `453` | `playlist_manager` 实例 | `drawer`、`context_menu` |
| `mpv_menu` | `454` | `services.mpv_menu` | 菜单构建/执行 |
| `toggle_drawer(tab)` | `455` | 见第四节 | `dock`、`topbar`、`drawer` |
| `open_menu(x,y)` | `456` | 构建官方三层菜单 | `context_menu`、`mpv_menu` 项 |
| `open_custom_menu(tree,x,y)` | `457` | 打开自定义菜单树（`menu_mode="custom"`） | `drawer`、`dock`、`context_menu` |
| `set_pl_search_active(bool)` | `458` | 搜索态开关（见第六节） | `drawer` |
| `sync_playlist_keys()` | `459` | 重算播放列表模态键 | `drawer` |
| `show_toast(icon,title,sub,progress,sec)` | `460` | 定义于 `260-270`，默认 1.65s | 视图与服务 |
| `request_redraw()` | `461` | `dirty = true` + 唤醒 120Hz | `audio_engine.new` 的 `opts.request_redraw`（配置/遥测更新后请求重绘）；未来视图如需强制重绘可直接调用 |
| `enter_idle_aurora()` | `507`（追加） | 切回空闲极光 | `mpv_menu`（清空播放列表项）、`context_menu` |
| `sync_video_rect()` | `701`（追加） | 重算归一化视频矩形 | `mpv_menu`（改 `panscan`/`aspect` 后） |
| `sfx_toggle()` | `295` | 翻转 `state.sfx_enabled` 并播 `sdr_bardsong`（两向都播，无任何提示） | `views/welcome.lua` 与 `views/drawer.lua` 的两枚隐藏徽记 `on_click` |
| `set_sfx_volume(v)` | `~325` | clamp 到 `0..1` 写 `state.sfx_volume` 并转交 `ui_sfx.set_volume` | `views/drawer.lua` 工具页签「音效大小」滑块 |
| `web_* / danmaku_* / bili_*` | 当前 `ctx` 表 | 网页直连、清晰度/章节/弹幕/登录等回调（模块缺失时空操作） | 网页相关视图/菜单 |

契约规则：
1. 视图签名统一为 `render(ass, hit, state, actions, ctx)`（`1686-1696`），**顺序固定**。
2. 视图自行做 `ctx = ctx or {}` / `type(ctx)=="table"` 防御（`views/dock.lua:295`、`views/topbar.lua:196`、`views/drawer.lua:1670`），服务同样防御（`services/mpv_menu.lua:683`）。
3. `ctx` 只增不改：新增能力 = 往 `448-462` 加键 + 在用到它的视图里走防御式取值。

---

## 四、抽屉 / 侧边栏标签记忆状态机

### 1. 常量（0 基；音频迭代后为 5 页签）

```lua
TAB_INDEX = { playlist = 0, tracks = 1, video = 2, tools = 3, audio = 4 }
```

`drawer_tab_x` 弹簧的**目标值就是 `TAB_INDEX[tab]`**，视图据此做横向滑动指示器；`anim:snap("drawer_tab_x", ...)` 用于需立即跳变的场合。`views/drawer.lua` 的本地 1-based `TAB_INDEX` 由 `TABS` 表（列表/轨道/画面/工具/音频）派生，弹簧/夹取范围为 0…#TABS-1（现 0…4）。`toggle_drawer` 用 `TAB_INDEX[target]` 校验并设目标；任何 tab 打开/关闭都同步 `last_drawer_tab`。音频页首次打开/从其它页切入时调用 `refresh_audio_devices(true)`。

### 2. `toggle_drawer(tab)`（`278-322`）三分支

| 入参 | 行为 |
| :--- | :--- |
| `nil` / `""`（`280-296`） | **打开且当前开着** → `last_drawer_tab = drawer_tab`，关闭；**关着** → `target = last_drawer_tab or drawer_tab or "playlist"`，非法值回落 `"playlist"`，写回 `drawer_tab`/`last_drawer_tab`，`drawer_scroll = 0`，`drawer_tab_x` 吸附，打开 |
| 指定 `tab` 且与当前相同且已开（`297-299`） | 记住并关闭（同键切换 = 收起） |
| 指定 `tab` 其它（`300-311`） | 合法 tab 才切页（`TAB_INDEX[tab] ~= nil`），切页时 `set_pl_search_active(false)`，滚动归零，然后 `drawer_open = true` |

收尾（`312-321`）：关闭时清搜索态；`sync_playlist_keys()`；**无条件**关闭菜单（`menu_open=false`、`menu_tree=nil`、`menu_path={}`、`menu_scroll={}`）；`dirty` + 唤醒。

### 3. 「首次播放列表、此后记忆」不变式的实现

- 启动时 `drawer_tab = last_drawer_tab = "playlist"`（`163-164`），故首次必为播放列表。
- 任何打开路径都会把实际 `tab` 写回 `last_drawer_tab`（`285-292`、`306`、`443`、`1317`、`1498`）。
- `lg-toggle-drawer` 消息（`1428-1432`）额外把旧别名 `"controls"` 归一化为 `"tracks"`，`""` 归一化为 `nil`（对应 `input.conf:60` 无参 `TAB`）。
- 强制关闭路径（都会先保存 `last_drawer_tab`）：
  1. `lg-escape`（`1442-1445`）；
  2. 空画布单击（`1315-1320`，位移 ≤ 5px 且 `has_media` 时：抽屉开着则关抽屉，否则 toggle pause）；
  3. `enter_idle_aurora()`（`492-497`，返回空闲页时关抽屉）；
  4. `lg-debug-set drawer off`（`1494-1502`）。

---

## 五、3 层级 `osd-overlay` 栈与帧循环

### 1. 叠加层（`196-206`）

| 实例 | 类型 | `z` | 行 | 绘制内容（`render_frame` `1685-1696`） |
| :--- | :--- | :---: | :---: | :--- |
| `ov_base` | `ass-events` | `1` | `201-202` | `welcome` → `topbar` → `dock` |
| `ov_pop` | `ass-events` | `2` | `203-204` | `drawer` → `toast` |
| `ov_menu` | `ass-events` | `3` | `205-206` | `context_menu` → `tooltip` |

去重缓存：`last_base_data` / `last_pop_data` / `last_menu_data`（`214-216`），仅在字符串变化**或**分辨率变化时 `overlay.data=...; overlay:update()`（`1710-1735`）。命中表 `hit = hit_test.new()`（`196`）。

### 2. 双速帧循环（`1738-1831`）

| 机制 | 位置 |
| :--- | :--- |
| 单一定时器 `mp.add_periodic_timer(1/120, on_tick)`，`high_rate_active = true` | `1860-1861` |
| `wake_anim_loop()`：`anim_timer.timeout = 1/120`，`kill()+resume()` 立即生效 | `226-233` |
| `sleep_anim_loop()`：`timeout = 0.05`（20Hz） | `235-242` |
| 升频条件：`moving or mouse_down or win_drag ~= nil or (tooltip.id ~= nil and tt_a < 0.99)` | `1817-1818` |
| 降频条件：`not aurora_live and not dirty` | `1819-1821` |
| 渲染条件：`moving or dirty or aurora_due`；`aurora_due` = 极光现场且距上次 ≥ `0.032s` | `1755`、`1775-1776`、`1823-1830` |
| 重绘主体 `render_frame(now)`：`hit:clear()` → `state.slots = {}` → 三 builder → 抄 `hover_pill` → `shader_bridge.push(state, now-start_time, false)` → 三层 overlay | `1677-1736` |

**深睡早退（`1779-1813`）**：当 `not aurora_live` 且所有弹簧 `ui_alpha/drawer_slide/toast_alpha/menu_alpha/tt_a < 0.002` 且 `not moving` 时，一次性把三个 overlay 的 `data` 清空（`""`）、`hit:clear()`、`slots={}`、`hover_pill.a=0`、推一次着色器，然后 `sleep_anim_loop()` 并**直接 return**（不进 `render_frame`）。`was_sleeping` 标志保证只执行一次清理。

**自动隐藏（`1564-1595`）**：`keep_ui = idle or is_audio_only or pause or drawer_open or menu_open or mouse_down or (active_drag_region ~= nil)`；否则当 `(not mouse_in_window and idle_elapsed >= min(0.6, hide_sec))` 或 `idle_elapsed >= hide_sec` 时置 `ui_visible = false`（`hide_sec = clamp(ui_autohide_sec, ≥0.5)`）。`ui_visible=false` 时 `hovered` 失效 → 悬浮胶囊/提示/缩略图全部收起。

同一函数还负责：`toast` 到期（`1607-1610`）、音量/进度条展开弹簧（`1613-1619`，命中 id 为 `dock_volume`/`dock_vol_slider`/`dock_seek`，已核实 `views/dock.lua:585/705/757`）、Tooltip 停留 0.24s 与相邻按钮瞬时接力（`1624-1651`）、6 轴悬浮胶囊 `hv_*`（`1653-1674`，首次出现用 `snap` 避免从 0 拉丝）。

---

## 六、Win32 LuaJIT FFI 异步拖窗（`987-1233`）

### 1. 初始化（`987-1084`）

- 前置：`pcall(require,"ffi")` + `jit.os == "Windows"`（`989-990`），失败则 `win_ffi = nil`（后续一切走降级路径）。
- `cdef`（`992-1006`）：私有 `lg_RECT` / `lg_POINT` / `lg_ENUMWNDPROC` + `GetCurrentProcessId`、`GetWindowThreadProcessId`、`EnumWindows`、`IsWindowVisible`、`GetClassNameA`、`GetWindowRect`、`GetCursorPos`、`ScreenToClient`、`GetAsyncKeyState`、`SetWindowPos`。
- `find_hwnd()`（`1019-1041`）：枚举本进程可见窗口，取类名 `== "mpv"`，结果缓存于 `cached_hwnd`。
- 导出（`1043-1080`）：`find_hwnd` / `cursor_pos` / `client_cursor`（`ScreenToClient`，用于**拖出窗口范围**仍继续拖滑块）/ `window_rect` / `move_window` / `lbutton_down`（`GetAsyncKeyState(0x01) & 0x8000`，用 `bit.band`）。

### 2. `move_window` 标志位（`1067-1076`）

```lua
-- SWP_NOSIZE(0x0001) | SWP_NOZORDER(0x0004) | SWP_NOACTIVATE(0x0010) | SWP_ASYNCWINDOWPOS(0x4000)
user32.SetWindowPos(h, nil, floor(x+0.5), floor(y+0.5), 0, 0, 0x4015)
```

`0x4015` = **`SWP_ASYNCWINDOWPOS`**，异步投递到窗口线程，避免 Lua 线程同步等待 D3D11/VO 线程（这是"拖动零卡顿"的核心，红线之一，见 [00-INDEX](../00-INDEX.md) 第 5 条）。`mpv.conf` 设 `window-dragging=no` 才使 FFI 路径独占。

### 3. 拖动状态机（`1086-1181`）

`win_drag = {sx0, sy0, wx0, wy0, pending_restore, ratio_x, off_y, started, last_nx, last_ny, paused_aurora}`（`1086`）。

| 阶段 | 位置 | 行为 |
| :--- | :--- | :--- |
| `begin_smooth_window_drag(immediate)` | `1097-1134` | 全屏直接 `false`；无 ffi → `mp.command("begin-vo-dragging")` 降级；`immediate==true` 且 `idle and not has_media` 时先 `pause=true` 冻结极光；`state.maximized` 时 `pending_restore=true` 并记录横向比例 `ratio_x∈[0.15,0.85]`、纵向偏移 `off_y∈[12,48]` |
| 起拖阈值 | `1146-1157` | 位移平方 `<= 9`（3px）不算拖动，保证**双击最大化**不被吞；越过阈值才 `started=true` 并暂停极光 |
| 还原最大化 | `1159-1172` | 首次移动才 `window-maximized=false`，按比例把标题栏重新锚到光标下 |
| 逐帧移动 + 坐标去重 | `1174-1179` | `nx/ny` 与 `last_nx/last_ny` 相同则不调 `SetWindowPos`（去重，避免 DWM 重排风暴） |
| 结束 | `1089-1095` | 清 `win_drag`；若曾 `paused_aurora` 且仍空闲则 `pause=false` |

### 4. 与事件循环的咬合

- `on_tick` 顶部（`1744-1750`）：拖动中先 `step_smooth_window_drag()`，若已 `started` 则 `wake_anim_loop()` 后**直接 return** —— 拖动期间跳过 `render_frame` / 着色器推送（"极光欢迎页拖动零卡顿"）。
- 松键由 `step` 内的 `lbutton_down()` 轮询兜底（`1138-1142`）；另有一条只针对**滑块拖出窗口**的补偿分支（`1751-1769`，用 `client_cursor()` 续拖，必要时补发 `on_up`）。
- 空白区拖窗入口：`handle_pointer_move`（`1205-1213`）中 `blank_down` 位移超过阈值（`has_media` 时 25px²，否则 9px²）→ `begin_smooth_window_drag(true)`。
- `topbar.lua:626 / 640` 给品牌胶囊与窗口按钮区注册 `data = { window_drag = true }`，`on_mbtn_left` 命中即 `begin_smooth_window_drag(false)`（`1267-1271`）。

---

## 七、空闲极光生命周期

| 项 | 位置 | 内容 |
| :--- | :--- | :--- |
| 虚拟源 URI | `43` | `IDLE_AURORA_URI = "av://lavfi:color=c=black:s=64x36:r=60"`（64×36 只为让 `vo=gpu-next` 持续产帧驱动着色器，CPU≈0） |
| 识别 | `472-474` | `is_aurora_path(p)`：前缀匹配 `^av://lavfi:color=c=black:s=64x36` |
| 进入 | `476-505` | 幂等（`idle_loading` 门闩，`477`）；已是极光则只复位 `keepaspect=false` + `welcome_alpha=1`；否则关抽屉（先存 `last_drawer_tab`）、关菜单、`thumbnails.hide()`、`keepaspect=false`、`loop-file=true`、`loadfile(IDLE_AURORA_URI,"replace")` |
| 触发点 | `761-769` | `idle-active == true` 后延迟 `0.06s` 二次确认再进入 |
| 启动即空闲 | `1868-1873` | `0.08s` 后若 `path` 为空且仍 idle 则进入 |
| 剥离 | `509-524` | `strip_aurora_from_playlist()`：若队列中**存在真实条目**，则倒序 `playlist-remove`（0 基 `i-1`）剔除全部极光项；全为极光则不动 |
| 被剥离/过滤的位置 | `578-581`（`sync_playlist` 过滤，0 基 `index`）、`723-740`（`path` 观察器：极光则清空 `path/filename/media_title/duration/time_pos/ab_*`，真实媒体则 `loop-file=no`、`strip_aurora_from_playlist()`、`thumbnails.clear()`、`welcome_alpha=0`） | 极光 URI **永不**出现在播放列表 UI 与右键菜单 |
| 出口 | `771-777` | `file-loaded` 遇极光直接 `pause=false` 返回，不做轨道/HDR 同步 |

---

## 八、注册的 `script-message` 全量表（`1359-1558`）

> `input.conf` 的绑定只是"派发来源"，此处是唯一的**接收端**。新增消息必须两边同时改。

### 1. 交互 / 播放（`1359-1426`）

| 消息 | 行 | 参数 | 行为 |
| :--- | :---: | :--- | :--- |
| `lg-context-menu` | `1359` | — | 已开则关；否则命中区有 `on_rclick` 则交给它，否则 `open_menu(mx,my)` |
| `lg-wheel-up` | `1380` | — | `hit:find_matching(..., 有 on_wheel)` → 该区滚轮；否则 `add_volume(+5)` |
| `lg-wheel-down` | `1391` | — | 同上，`-5` |
| `lg-toggle-pause` | `1402` | — | 仅 `has_media` |
| `lg-seek` | `1403` | 秒 | `actions:seek(tonumber)` |
| `lg-frame-step` / `lg-frame-back-step` | `1404` / `1405` | — | 逐帧 |
| `lg-playlist-prev` / `lg-playlist-next` | `1406` / `1407` | — | 上/下一曲 |
| `lg-volume` | `1408` | 增量 | `add_volume` |
| `lg-toggle-mute` | `1409` | — | |
| `lg-cycle-audio` | `1410` | — | 切音轨 |
| `lg-toggle-audio-viz` | `1411` | — | 音频频谱舞台 |
| `lg-audio` | 当前注册端（约 `main.lua:3740`） | `key [value...]` | 转发给 `audio.handle_command(key, value)`；多个参数以空格重组（支持 `Classic V` 与带引号路径），失败记 `[audio] handle_command failed`；供脚本/自动化测试及 `mpv --script-message` 使用 |
| `lg-speed-step` | `1412` | 增量 | `step_speed` |
| `lg-speed-reset` | `1413` | — | |
| `lg-toggle-sub` / `lg-cycle-sub` | `1414` / `1415` | — | 字幕开关 / 切轨 |
| `lg-sub-scale` / `lg-sub-delay` | `1416` / `1417` | 增量 | |
| `lg-toggle-fullscreen` | `1418` | — | |
| `lg-toggle-ontop` | `1419` | — | |
| `lg-toggle-mini` | `1420` | — | 迷你模式 |
| `lg-cycle-rotate` | `1421` | — | |
| `lg-cycle-aspect` | `1422` | — | |
| `lg-ab-loop` | `1423` | — | A-B 循环 |
| `lg-screenshot` / `lg-screenshot-window` | `1424` / `1425` | — | `screenshot("video")` / `("window")` |
| `lg-toggle-gif-record` | `1426` | — | GIF 录制 |

### 2. UI 与抽屉（`1428-1490`）

| 消息 | 行 | 参数 | 行为 |
| :--- | :---: | :--- | :--- |
| `lg-toggle-drawer` | 当前注册端 | `tab`（可空） | `"controls"`→`"tracks"`，`""`→`nil`，然后 `toggle_drawer(tab)`（`input.conf`：`TAB` 无参、`F6`=playlist、`F7`=controls、`F5`=video、`F8`/`i`=tools、`F9`=audio）；打开音频页时刷新设备 |
| `lg-escape` | `1434` | — | 优先级：关搜索 → 关菜单 → 关抽屉 → 退出全屏（`1435-1448`） |
| `lg-open-files` | `1452` | — | `dialogs.open_files` → `actions:load_files(paths, false)` |
| `lg-open-folder` | `1458` | — | 同上，目录 |
| `lg-open-url` | `1464` | — | `dialogs.open_url` |
| `lg-open-advanced` | `1470` | `tab`（默认 `"video"`） | `actions:open_advanced_settings(tab)` |
| `lg-sync-ui-pref` | `1474` | `key, val` | `blur_str∈[0,1.8]`（方格压花强度）、`refract_str∈[0,1.8]`、`glass_opacity∈[0.15,1.0]`、`ui_autohide_sec∈[0.5,10]`（同时写 `cursor-autohide` 毫秒）、`reload_prefs` → `actions:load_ui_prefs()` |

### 3. 调试钩子 `lg-debug-set`（`1493-1558`）

供自动化多场景视觉验证（截图脚本）直接摆位，**生产逻辑不得依赖它**：

| `key` | 取值 | 效果 |
| :--- | :--- | :--- |
| `drawer` | `on`/`off`/`playlist`/`tracks`/`video`/`tools`/`audio` | `off/false/0` 关闭；合法 tab 值同时切页并 `snap(drawer_tab_x)`；`snap(drawer_slide)`；`sync_playlist_keys()`；`val=="audio"` 时刷新音频设备 |
| `menu` | `on` / 其它 | `on` → 在 `(0.42w, 0.22h)` 开官方菜单并 `snap(menu_alpha,1)`；否则关（`1503-1512`） |
| `submenu` | 序号 | 必要时开菜单，置 `menu_path={[1]=idx}`、`menu_scroll={0,0,0}`（`1513-1520`） |
| `search` | 文本 | 直接填 `pl_search_query` 并滚动归零（`1521-1523`） |
| `toast` | 标题文本 | `show_toast("vol_high", 文本, "RTX 4070 液态玻璃", 0.85, 5.0)` + `snap(toast_alpha,1)`（`1524-1526`） |
| `ui` | `off`/其它 | `snap(ui_alpha/dock_y/top_y)`（`1527-1531`） |
| `mouse` | `"x,y"` | 伪造指针坐标并 `touch_activity()`（`1532-1539`） |
| `sfx` | `on`/`off` | 强制彩蛋音效主题开关（走 `toggle_sfx_theme()`，与真实点击徽记完全同路径，含开关音） |
| `info` | — | 立即跑一次 `collect_media_info()` 并把每条打成 `[info] label value`（末尾 `[info] total=N`），用于验证侧栏媒体信息卡的内容而无需滚动截图 |
| `hitdump` | — | 把当前帧命中注册表逐条打成 `[hit] id x y w h z pill=… btn=…`（`btn` 即 `ui_sfx.is_button_region` 的判定结果；配合 `PostMessage` 注入的点击/悬停做坐标驱动测试） |
| `tooltip` | 文本 / `off` | 以 `id="debug_tt"` 伪造 Tooltip（`1540-1555`），`update_animation_targets` 对此 id 有专门分支（`1646-1650`） |

---

## 九、强制键位绑定（`add_forced_key_binding`，优先于 `input.conf`）

| 绑定键 | 名字 | 行 | 说明 |
| :--- | :--- | :---: | :--- |
| `MBTN_LEFT`（`complex = true`） | `lg-mbtn-left` | `1355` | 左键总入口 `on_mbtn_left`（`1239-1329`）：菜单外点关闭（`z<90`，`1251-1260`）、点外部退搜索（`1262-1264`）、`window_drag` 区起拖（`1267-1271`）、`on_down/on_drag/on_up/on_click` 分派（`1272-1280`、`1302-1310`）、空白区记 `blank_down` 判单击 vs 拖动（`1281-1284`、`1311-1327`） |
| `MBTN_LEFT_DBL` | `lg-mbtn-dbl` | `1356` | `on_mbtn_dbl`（`1331-1352`）：优先 `on_dbl`；`z>=10` 的控件不触发窗口行为；有媒体 → 0.38s 内撤销误触发的单击暂停再切全屏；空闲 → 最大化 |
| `MOUSE_MOVE` | `lg-mouse-move` | `1219` | `mp.get_mouse_pos()` → `handle_pointer_move`，**同步**绑定保证 120/240Hz 滑块拖动不断线（`mouse-pos` 观察器 `1224-1233` 只作补充） |
| `DEL` | `lg-pl-del` | `430` | **播放列表模态**：`pm:remove_selected()` |
| `Ctrl+f` | `lg-pl-find` | `433` | 切换搜索态 |
| `Ctrl+a` | `lg-pl-selall` | `436` | 全选（搜索态下跳过） |
| `ANY_UNICODE`（`repeatable`） | `lg-pl-search-char` | `372` | **搜索模态**：追加字符（`byte(1) >= 32`） |
| `BS`（`repeatable`） | `lg-pl-search-bs` | `380` | UTF-8 安全退格（`utf8_pop`，`353-360`） |
| `ENTER` | `lg-pl-search-enter` | `386` | 退出搜索态 |
| `ESC` | `lg-pl-search-esc` | `389` | 有文本先清空，否则退出搜索态 |
| `Ctrl+v` | `lg-pl-search-paste` | `399` | 读 `clipboard/text`，换行压成空格 |

模态启停：搜索键在 `set_pl_search_active(true)` 首次绑定时一次装齐（`369-409`），关闭时 `pcall(mp.remove_key_binding, ...)` 全部解绑（`411-419`）；播放列表键由 `sync_playlist_keys()`（`424-446`）在 `drawer_open and drawer_tab=="playlist"` 为真时装、为假时卸，且用 `pl_keys_bound`/`search_keys_bound` 去抖。

> 已知覆盖关系（属设计取舍，改动前须知）：搜索态下 `BS` 覆盖 `input.conf:37` 的 `BS=lg-speed-reset`、`ESC` 覆盖 `input.conf:53` 的 `ESC=lg-escape`；播放列表页打开时 `Ctrl+a` 覆盖 `input.conf:32` 的 `lg-toggle-audio-viz`。

### 音效彩蛋与窗口标题的接线点（`state.sfx_enabled` 为真时才发声）

| 位置 | 现 `main.lua` 行 | 行为 |
| :--- | :---: | :--- |
| `toggle_sfx_theme()` | `295` | 唯一开关：翻转 `state.sfx_enabled` + `ui_sfx.play_force("toggle")`（`sdr_bardsong`），无 toast；`ctx.sfx_toggle` 与 `lg-debug-set sfx` 复用同一函数 |
| `set_sfx_volume()` | `~325` | 右侧栏「音效大小」滑块的落点，clamp 后转交 `ui_sfx.set_volume` |
| `apply_window_title()` | `~285` | 窗口标题：极光/空载页固定 `MPV`，真实媒体恢复 mpv 默认模板。**必须写 `options/title`**——实测 `set_property("title", …)` 只改存储值、不重绘 OS 标题栏 |
| `collect_media_info()` | `~381` | 采样约 31–38 条媒体/渲染信息写入 `state.info_rows`（视频 → 音频 → 容器 → 渲染四段；音频段含 音轨#/语言/标题、编码(+短名)、声道布局(源 → 输出)、采样率(源 → 输出)、采样格式、码率、输出链路(AO·格式)、输出设备、延迟、音量；无音轨时只留一行「无音轨」）（`mp.get_property*` 逐项读，空值自动跳过）；由 `on_tick` 在 0.30 s 节流下调用，**仅当工具页签可见** |
| actions / dialogs 代理 | `~308` | `ui_sfx.wrap_actions` / `wrap_dialogs` 的返回值替换掉 `actions`、`ctx.dialogs` 与 `pm` 构造参数 —— **所有视图、菜单、键位自动继承** |
| 点击总线 | `1349` | `on_mbtn_left` 的 `up` 分支里，`r.on_click` 分发**之前**先按 `ui_sfx.click_sound(cur.id)` 播通用点击音；控件自带音效（如高级选项）随后覆盖它 |
| 悬停 / 抽屉边沿 | `1666-1683` | `update_animation_targets` 内：`state.drawer_open` 跳变 → `drawerop`/`drawercl`；`last_hover_sfx_id` 检测指针进入新的可点击 region → `hover`（按住鼠标或拖动中不响） |

> 行为变更（本地测试锚点）：空白区单击原先被 `state.has_media` 整体门控，现在**打开着的抽屉在任何状态下都会被空白单击收起**（否则空载欢迎页的抽屉只能靠 Esc 关），暂停切换仍要求 `has_media`。

---

## 十、属性观察器与事件（`639-977`、`1224-1233`）

全部 `mp.observe_property` 目标（`dirty = true` + 按需 `wake_anim_loop()`）：

`display-hidpi-scale`(639) · `osd-dimensions`(710) · `path`(723) · `idle-active`(761) · `eof-reached`(809) · `pause`(819) · `time-pos`(830) · `duration`(848) · `demuxer-cache-time`(855) · `volume`(866) · `mute`(870) · `speed`(874) · `filename`(878) · `media-title`(884) · `chapter-list`(890) · `playlist`(894) · `track-list`(895) · `video-params`(896) · `video-out-params`(901) · `video-aspect-override`(905) · `video-rotate`(909) · `panscan`(913) · `container-fps`(917) · `estimated-vf-fps`(921) · `hwdec-current`(929) · `fullscreen`(933) · `window-maximized`(937) · `ontop`(941) · `sid`(945) · `sub-visibility`(950) · `sub-scale`(955) · `sub-delay`(959) · `sub-pos`(963) · `audio-delay`(967) · `brightness`(971) · `contrast`(972) · `saturation`(973) · `gamma`(974) · `video-rotate`(975，**重复注册**) · `ab-loop-a`(976) · `ab-loop-b`(977) · `mouse-pos`(1224)。

事件：`file-loaded`(771，重取 DPI/轨道/列表/HDR/矩形 → `record_current_recent` → `pm:on_file_loaded` + `pm:sync_from_mpv`) · `end-file`(793) · `shutdown`(801，两者都落盘最近播放与列表)。

节流技巧：`time-pos` 仅在整秒变化或位移 ≥1.5px 且 `≥0.12s` 时置脏（`830-846`）；`demuxer-cache-time` 需变化 ≥1.0s（`855-864`）；`estimated-vf-fps` 需 ≥0.25（`921-928`）且仅在抽屉 `tools` 页。

音频引擎启动后还**自行**注册一组原生观察器（`audio-params`、`audio-out-params`、`audio-device`、`audio-device-list`、`current-ao`、`af`、`lavfi-complex`、`replaygain`、`audio-samplerate`、`audio-exclusive`、`audio-format`）并监听 `log-message`（用于 WASAPI 端点初始化/回退）。`main.lua` 侧重 UI 的观察器与引擎观察器并存，职责不混：`main.lua` 不写音频 DSP 属性，引擎不写 UI `dirty`（通过注入的 `request_redraw` 触发重绘）。

---

## 十一、启动引导（当前约 `main.lua:4235+`）

1. `pcall(load_views)`。
2. `refresh_dpi_scale()` → `actions:load_recent()` → `actions:load_ui_prefs()`（仅旧 5 字段）→ **`audio.start()`**（若引擎创建成功；内部再次 `load_prefs()` 读取 `audio` 子对象、注册观察器/日志监听、刷新设备并 `sync_context()`）→ `pm:load_albums()` → `update_sub_active()`。
3. 无 `input-ipc-server` 时自建命名管道 `\\.\pipe\lg_mpv_<pid>` 并存入 `state.ipc_pipe`，供 `lg-settings.exe` 双向 JSON IPC。
4. `anim_timer = mp.add_periodic_timer(1/120, on_tick)` 与性能看门狗（`LG_PERF=lite/quality` 语义保留）。
5. `0.15s` / `0.40s` 两次补 `refresh_dpi_scale()`；`0.08s` 后按需 `enter_idle_aurora()`。

---

## 十一B、音频迭代接线与脚本测试入口（2026-12-15）

- **初始化/失败隔离**：`main.lua` 顶部同步 `require("services.audio_engine")`，随后用 `pcall(audio_engine.new, state, {...})` 创建 `audio`；失败只写 `[audio] failed to initialize engine`，`ctx.audio=nil`，视图经 `audio_call()` 安全跳过。`audio.start()` 同样 `pcall` 包裹，错误不影响其它 UI。
- **状态/回调注入**：传给引擎的回调为 `notify=show_toast`、`dialogs=sfx_dialogs`（经 `ui_sfx.wrap_dialogs`，保留 `open_eq_preset` 的字段透传）、`request_redraw=request_redraw`。`ctx.audio = audio`，`toggle_drawer` 检测从非音频页进入/首次打开音频页时 `refresh_audio_devices(true)`。
- **纯音频舞台帧图**：`sync_tracks()` 末尾在更新 `is_audio_only` 后调用 `sync_audio_stage_bg()`；纯音频且未开频谱时向 `lavfi-complex` 写入 `[aidN]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]`。`path` 观察器切换真实文件前会 `clear_audio_stage_bg()` 清掉旧的 `[lgbg]` 图，待新 `track-list` 到达再由 `sync_tracks()` 决定是否重挂；`enter_idle_aurora()`/路径回空闲时同样清理。`media_actions` 负责频谱开关时替换并恢复该图；`audio_engine` 只观察 `lavfi-complex`，不写它。这样纯音频也能渲染真实极光/玻璃并可被 `screenshot-to-file ... window` 截取。
- **上下文同步点**：`audio_sync_context()` 在 `sync_tracks()` 末尾、`file-loaded` 同步之后、`enter_idle_aurora()` 和 `path` 回空闲时调用引擎 `sync_context()`；切设备/切音轨/失败回退时引擎会按上下文重新应用属性并恢复媒体。
- **脚本入口**：

```text
mpv --script-message "lg-audio dump"
mpv --script-message "lg-audio exclusive on"
mpv --script-message "lg-audio bitperfect on"
mpv --script-message "lg-audio preset Classic V"
mpv --script-message "lg-audio eqgain 2,3.5"   # 也接受 "eqgain 2 3.5" / "2/3.5" / "2;3.5"
mpv --script-message "lg-audio import C:\path\to\preset.feq"
```

  `main.lua` 把 `key` 与后续参数重组为 `value`（多词值以空格连接）后调用 `audio.handle_command(key, value)`；完整 key 别名、布尔字面量与 `dump` 行为见冻结契约 §4 及 [音频架构](../01-architecture/audio-engine.md)。`lg-debug-set drawer audio` 可把抽屉直接切到音频页，`lg-debug-set hitdump` 会输出 `drawer_audio_*` 命中区供坐标驱动测试。
- **只读 UI**：`views/drawer.lua` 读 `state.audio`/`state.audio_status` 并通过 `ctx.audio` 调用 `set_device/set_exclusive/set_bitperfect/.../open_feq_dialog`；`views/topbar.lua` 与 `views/welcome.lua` 只读 `audio_status`，对缺失字段安全回落。
- **音频相关文件边界**：`audio_engine.lua`/`audio_presets.lua` 归音频核；`main.lua`、`views/drawer.lua`、`views/welcome.lua`、`views/topbar.lua` 等归 UI 接线；`mpv.conf`、`input.conf`、`services/{dialogs,playlist_manager,media_actions}.lua` 与文档/README 归配置文档。冻结契约及其它着色器/二进制不改。

---

## 十二、接手必读的坑与歧义（已核实，未擅自修改）

1. **`open_menu` 里的 `ctx` 是全局 nil**：`local function open_menu` 定义在 `324`，而 `local ctx` 在 `448` —— 按 Lua 词法作用域，`331` 的 `ctx` 编译为**全局访问**，运行时恒为 `nil`（脚本环境无人写全局 `ctx`）。因此 `mpv_menu.build_tree(state, actions, nil)` 里的"打开文件/文件夹/URL"三项会走 `services/mpv_menu.lua:701-750` 的空 ctx 降级分支（toast 提示"未找到文件选择器"）。同一问题也影响 `open_custom_menu` 之外的其它提前定义函数（`show_toast` 等不涉及）。修法：把 `ctx` 提到 `278` 之前声明为 `local ctx`，再在 `448` 处 `ctx = {...}`（本文件当前未修）。
2. **`video-rotate` 观察器注册两次**（`909` 与 `975`）：一个调 `sync_video_rect()`，一个写 `state.rotate`，两者都会执行，非致命但属冗余。
3. **`ctx.request_redraw` 的消费者**：音频引擎在配置/遥测更新后经注入回调调用它；其它视图仍可依靠自身 `dirty` 或下一帧弹簧驱动，需要强制重绘时可直接调用。
4. **`state.pl_album_switching` 不在 `state` 字面量中**（见第二节注释），由 `playlist_manager` 写入，`sync_playlist()` 读它防重入。
5. **`anim:step_all(dt)` 的 `dt` 被 `core/spring.lua` 夹到 `0.001..0.05`**：帧循环从 120Hz 降到 20Hz 时单帧 `dt≈0.05`，动画仍收敛（`dt > 0.02` 时自动 2 子步）。
6. `ass_draw`/`icons` 内部各自有一份 `theme` 兜底表（`core/ass_draw.lua:42-49`），若 `core.theme` 加载失败不会报错而是退回默认字体/颜色 —— 看似"配色丢失"时先查 require 路径。
7. `lg-wheel-up/down` 在没有滚轮命中区时会**改音量**（`1385-1387`），这是"滚轮即音量"的既有设计，不要误当 bug。
