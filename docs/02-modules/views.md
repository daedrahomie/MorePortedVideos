# 界面视图层 `portable_config/scripts/liquid_glass_ui/views/`（L2）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[主控入口与状态机](main-and-state.md) · [基础绘制与动画原语](core-primitives.md) · [核心业务服务](services.md) ｜ 上游架构：[系统总体架构](../01-architecture/overview.md) · [渲染管线与着色器槽位](../01-architecture/rendering-and-shader.md)

本文件描述**磁盘上真实存在的 7 个视图模块**的布局、槽位、命中区与交互契约。所有槽位号、z 值、尺寸、阈值、菜单项文案均逐行核对源码；几何常量以 `core/theme.lua` 的 `M.metrics`（运行时权威）为准，并标注各视图内部的兜底默认值。

---

## 一、总览：7 视图 → Overlay 层 → GPU 玻璃槽 → 命中 z 区间

三个 `ass-events` 叠加层的创建与提交顺序见 `main.lua` 第 198–206 行，`render_frame()` 内的调用顺序见第 1685–1696 行：

| 视图 | 绘制/调用顺序 | Overlay 实例（`z`） | GPU 玻璃槽位 | 命中区 `z` 区间 | 可见性闸门 |
| :--- | :---: | :--- | :--- | :--- | :--- |
| `welcome.lua` | 1 | `ov_base`（`z=1`） | `s7` | `10 ~ 13` | `state.idle and not has_media`（idle）/ `has_media and is_audio_only and not audio_viz`（stage），否则 `slots[7]=nil` |
| `topbar.lua` | 2 | `ov_base`（`z=1`） | `s1`（左胶囊）、`s2`（右胶囊） | `5`（拖窗条）、`40`（按钮） | `alpha = idle and 1 or anim.ui_alpha`，`≤0.01` 清空两槽 |
| `dock.lua` | 3 | `ov_base`（`z=1`） | `s0`（岛体）、`s6`（悬停预览卡） | `10 / 20 / 30 / 34` | `idle or not has_media or ui_alpha≤0.01` → 清槽 + `thumbs.hide()` |
| `drawer.lua` | 4 | `ov_pop`（`z=2`） | `s3` | `30 / 40 ~ 46` | `anim.drawer_slide < 0.005` → `slots[3]=nil` |
| `toast.lua` | 5 | `ov_pop`（`z=2`） | `s4` | 无（纯 HUD，不注册命中） | `menu_open` 或 `menu_alpha>0.08`、`toast_alpha<0.01`、无内容 → `slots[4]=nil` |
| `context_menu.lua` | 6 | `ov_menu`（`z=3`） | `s5` / `s9` / `s10`（三级） | `95 ~ 120` | `menu_alpha<0.01` → 清三级槽 |
| `tooltip.lua` | 7 | `ov_menu`（`z=3`） | `s8` | 无（非交互） | `menu_open`/`mouse_down`/`drag_target~=nil`/`tt_a<0.01` → `slots[8]=nil` |

补充约定：

- 每帧 `hit:clear()` 且 `state.slots = {}`（`main.lua` 第 1678–1679 行），**视图必须自己重注册**；未注册即视为该帧不存在。
- 命中裁决规则（`core/hit_test.lua`）：先比 `z`（大者优先），同 `z` 比注册顺序 `seq`（后注册者优先，如 `drawer_tab`/`del` 按钮盖住行区域）。
- 缩略图位图经 mpv 原生 `overlay-add (id 42)` 绘制在 `s6` 玻璃框内，生命周期由 `services/thumbnails.lua` 管理，**不是** ASS 内容。
- `state.slots[i]` 的载荷同时含具名字段与位置字段：`{ x, y, w, h, r, a, [1]=x … [6]=a }`（`topbar`/`dock` 的 `slot()` 工厂）。

---

## 二、`views/topbar.lua` — 悬浮顶栏双胶囊（`s1` / `s2`）

`M.render(ass, hit, state, actions, ctx)`。

### 1. 布局

| 项 | 计算 |
| :--- | :--- |
| 可见性 | `alpha = state.idle and 1 or clamp(anim.ui_alpha, 0, 1)`；`≤0.01` 时 `slots[1]=slots[2]=nil` 并返回 |
| 下滑入场 | `slide_offset = (1 - anim.top_y) * (-26 * s)`（`state.idle` 时 `top_y` 强制 1） |
| 高度/圆角 | `top_h = floor(metrics.top_h(42) * s)`，`top_r = top_h * 0.5`（全高胶囊） |
| 边距 | `pad_x = floor(metrics.top_margin_x(18) * s)`，`y = floor(metrics.top_margin_t(14) * s + slide_offset)` |
| 双胶囊间隙 | `gap_caps = max(1, floor(18 * s))`，左胶囊右边界 `right_limit = rx - gap_caps`（**任何窗宽下两块玻璃都不接触**） |

### 2. 右胶囊 `slots[2]`（窗口控制）

`btn = top_h*0.68`、`gap = top_h*0.10`、`ipad = top_h*0.16`、`div_w = max(1, floor(1*s))`；总宽 `rw = ipad*2 + Σ(btn) + Σ(gap)`，超宽时按比例整体缩放（`k > 0.2` 才缩）。`rx = w_win - pad_x - rw` 并在 `rx < pad_x` 时夹紧。

按钮序列（`items` 表，源码顺序即视觉顺序）：

| id | 图标 | 动作 | tooltip | 备注 |
| :--- | :--- | :--- | :--- | :--- |
| `top_pin` | `pin` / `pin_filled` | `toggle_ontop` | 窗口置顶\|T（置顶中显示"取消窗口置顶\|T"） | 置顶时 `acc` 高亮 |
| `top_mini` | `mini` | `toggle_mini_mode` | 迷你悬浮窗\|Alt+M | 迷你模式高亮 |
| `top_info` | `info` | **`ctx.toggle_drawer("playlist")`** | 播放列表与进阶工具\|F6 | `drawer="playlist"`，`acc` 条件 = `drawer_open and drawer_tab=="playlist"`（同一个抽屉，默认落在播放列表页；`F8`/`I` 仍直达「工具」页） |
| （分隔线） | — | — | — | `0.18 * alpha` 竖线，`top_h*0.30…0.70` |
| `top_minimize` | `minimize` | `minimize` | 最小化窗口 | `mini_mode` 时**整项不生成** |
| `top_maximize` | `maximize` / `restore` / `fullscreen_exit` | `toggle_maximize`（全屏时 `toggle_fullscreen`） | 最大化窗口 / 还原窗口 / 退出全屏\|F | 图标随 `state.fullscreen`/`state.maximized` 切换 |
| `top_close` | `close` | `quit` | 退出播放器\|Ctrl+Q | `danger = true`（危险色 0.22 悬停底 + `6B6BFF`） |

`mini_mode = state.mini_mode or w_win < 600`：为真时隐藏 `top_info` 与 `top_minimize`。

### 3. 左胶囊 `slots[1]`（媒体标题 + 规格徽标，含纯音频遥测）

仅当 `state.has_media` 且 `right_limit - lx > 80*s` 时生成。内部依次为：文件夹快捷按钮（`top_open_files`）→ 标题（裁剪到 `t_limit`，`clip` 限定在胶囊内）→ 徽标组。

- 标题来源：`state.media_title` → `state.filename` → `"Untitled"`；字体 `theme.font_title`；自然宽度取 `ceil(estimate) + floor(2*s)` 后再受 `floor(340*s)` 封顶，避免胶囊取整后把 `probe.wav` 这类短文件名误截成 `probe.w...`。
- 徽标**仅在 `w_win >= 920`** 时生成：

| 徽标 | 条件 | 底色 alpha |
| :--- | :--- | :---: |
| 纯音频源规格（如 `FLAC 24/96`、`DSD`、`AUDIO`） | `is_audio_only` 时读 `state.audio_status.source`：优先 `badge_spec`；缺失时用 `is_dsd` → `DSD`，否则由 `codec`/源位深/采样率拼回；无数据保留 `AUDIO`。不臆造 DSD 倍率 | 0.16 |
| `WASAPI EXC` | **仅** `is_audio_only` 且 `audio_status.exclusive_active == true`（真实遥测确认独占） | 0.22（accent） |
| `BIT-PERFECT` | **仅** `is_audio_only` 且 `audio_status.bitperfect_verified == true`（严格核验：真实独占且实际输出采样率/声道数/PCM 容器格式与源一致）；请求/待确认/降级/规格不匹配态不显示 | 0.24（success） |
| `4K` / `1440p` / `1080p` / `720p` / `<n>p` | 非纯音频按 `state.video_h` 阈值 2000/1400/1000/700，其余 `fmt("%dp", floor(vh+0.5))` | 0.16 |
| `state.hdr_label`（大写） | 非空字符串 | 0.22（`theme.warning`） |
| `<n>fps` | `state.fps > 1` | 0.14 |
| `REC GIF` | `state.gif_recording` | 0.26（`theme.danger`）+ `pulse01()` 呼吸（`0.70 + 0.30 * abs(sin(clock * 3.4))`） |

空间不足时先丢徽标（`t_limit < 40*s` 时从数组末尾依次裁掉，纯音频情况下先丢 `BIT-PERFECT` 再丢 `WASAPI EXC`，规格/标题保留），再不行整块胶囊不画（`t_limit < 16*s`）；原有 `w_win >= 920` 空间门控仍保留，不挤占右胶囊窗口按钮。

### 4. 命中区与拖窗

| id | z | 行为 |
| :--- | :---: | :--- |
| `top_open_files` | 40 | `ctx.dialogs.open_files(cb)` → `actions.load_files(paths, false)`；无 dialogs 时回落 `actions.open_files` |
| `top_title_drag` | **5** | `data = { window_drag = true }`，`on_dbl = toggle_maximize`；拖窗由 `main.lua` 的 FFI `SetWindowPos` 接管 |
| `top_brand_drag` | 5 | 无媒体且 `state.idle` 时铺满左区（欢迎页保持极简，只留隐形拖窗条） |
| 所有按钮 | 40 | `pill = true`（悬停液态高亮胶囊跟随） |

---

## 三、`views/dock.lua` — 底部悬浮控制岛（`s0` + `s6`）

`M.render(ass, hit, state, actions, ctx)`。

### 1. 几何与可见性

```lua
if state.idle or not state.has_media then slots[0]=nil; slots[6]=nil; hide_thumbs(); return false end
local alpha = clamp(anim.ui_alpha, 0, 1)   -- ≤0.01 同样清槽
```

| 项 | 公式 |
| :--- | :--- |
| 抽屉让位 | `avail_w = w - drawer_slide*(dw_px + dm_px + 18*s) - 20*s`（`< 160*s` 时取 `max(160*s, w*0.35)`） |
| 岛宽 | `dock_w = min(metrics.dock_max_w(820)*s, max(380*s, avail_w - 40*s))`，再受 `avail_w - 20*s` 夹紧，下限 `160*s` |
| 岛高 | `dock_h = metrics.dock_h(82)*s`；`state.mini_mode` 时基准改 70 |
| 圆角 | `dock_r = min(metrics.dock_r(27)*s, dock_h*0.42)` |
| 纵向 | `dock_y = h - dock_h - metrics.dock_margin_b(18)*s + (1 - anim.dock_y)*(34*s)` |
| 横向 | `dock_x = max(8*s, floor((avail_w - dock_w)*0.5))` |

`s0` 注册后立刻画 `dock_bg`（`z=10`，吞掉空白区点击，防止穿透到视频）。

### 2. 第一行：精准进度条（含章节 / A-B 循环）

- 轨道：`bar_x = dock_x + 22*s`、`bar_w = dock_w - 44*s`（过窄时退化为 8*s 边距）；`bar_cy = dock_y + 17*s`；命中高度 `hit_h = max(16, 22*s)`。
- 层叠顺序：底轨（`track_bg` 0.18）→ 缓存段（`cache_end/dur`，`track_cache` 0.30）→ **A-B 段**（`accent_cyan` 0.65，`ra..rb`，两端 2*s 竖标 + "A"/"B" 小字 0.90）→ 播放进度（`track_fill` 0.95）→ 章节刻线（`#chapters` 上限 400，白 0.42，`track_h*1.15`）→ 旋钮（白 0.98，半径 `5.5+3.0*seek_expand`，外环 accent 0.45）。
- 交互（`dock_seek`，`z=20`）：`on_down/on_drag/on_up` 全走 `do_seek(px, force, silent)`；**节流 0.04 s**（`os.clock()`），拖动中传 `silent=true` → `actions.seek_abs(t, true)` 不弹 toast，松手再发一次带 toast 的定位。拖动时 `state.drag_target = "seek"`。
- 悬停/拖动时写 `state.hover_seek = { active, x, time, chapter }`（`chapter_at()` 取"起点 ≤ t 的最后一个章节"），并置弹簧 `thumb_alpha = 1`、`seek_expand = 1`。

### 3. 第二行：三区控制（左 / 中 / 右）

行基线 `cy = dock_y + dock_h - 28*s`。

**左区（时间 + 可展开音量）**

- 时间：`cur / tot` 三段文本（当前 `bold` 0.98、分隔符 0.55、总时长 0.80），字体 `font_medium`。
- 音量图标分级：`mute 或 ≤0.5` → `vol_mute`；`< 34` → `vol_low`；`< 70` → `vol_mid`；其余 `vol_high`。
- 展开逻辑：`vol_expand` 由"悬停音量区 或 `drag_target == "volume"`"驱动；滑块满宽 `slider_full = 76*s`（`dock_w < 620*s` 时 `48*s`），并受 `volume_room = center_left - vx` 预算裁剪（不足 `20*s` 则完全收起）；实际宽 `vol_slider_w = slider_full * vol_expand`；百分比文字在 `vol_expand > 0.55` 时淡入。
- 命中：`dock_volume`（`z=30`，点击静音、滚轮 ±5，范围 0–150）、`dock_vol_slider`（`z=34`，仅在 `vol_expand > 0.35` 时注册，拖动 `set_volume(r*150, silent)`）。

**中区（回退 / 上一项 / 主播放 / 下一项）**

- `cxz = dock_x + dock_w*0.5`；`hero_r = max(10, 20*s)`；`center_box = max(16, 26*s)`。
- 响应式出现：`show_rewind = dock_w >= 520*s`；`show_prev = playlist_count > 1 or dock_w >= 620*s`；`d1 = 34*s`、`d2 = 66*s`、`d_outer = show_rewind and d2 or d1`。
- 主播放键（`dock_play`，`z=34`）三态图标：`eof_reached and pause` → `refresh`（提示"重新播放（从头开始）\|Space"）；`pause` → `play`；否则 `pause`。点击统一 `actions.toggle_pause()`。
- `dock_rewind` / `dock_forward`：`actions.seek(∓10)`；`dock_prev` / `dock_next`：`playlist_prev/next()`（`z=30`）。

**右区（速度 / 字幕 / A-B / 截图 / 抽屉 / 全屏，按窗宽响应式裁剪）**

| 序 | id | 出现条件 | 行为 |
| :---: | :--- | :--- | :--- |
| 1 | `dock_speed` | always | 文本 pill；点击按 `SPEED_CYCLE = {1.0, 1.25, 1.5, 2.0, 0.75}` 循环，滚轮 ±0.1 夹在 0.1–4.0；`abs(sp - 1) > 0.02` 时高亮 |
| 2 | `dock_subs` | always | `tab = "tracks"` → **`ctx.toggle_drawer("tracks")`**；`acc` = `sub_visible and (#sub_tracks > 0)` |
| 3 | `dock_ab` | `dock_w >= 680*s` | `actions.toggle_ab_loop()`；已设 A 点时高亮 |
| 4 | `dock_cam` | `dock_w >= 740*s` | `actions.screenshot("video")` |
| 5 | `dock_playlist` | always | **`ctx.toggle_drawer(nil)`**（无参 = 记忆标签语义，见红线 #4）；`acc` = `drawer_open` |
| 6 | `dock_fullscreen` | always | `actions.toggle_fullscreen()`；图标随 `state.fullscreen` 切换 |

右区**从右向左**排布（`rxx = rb_edge - right_total()`，`rb_edge = dock_x + dock_w - 22*s`），放不下时按固定顺序丢弃：**`dock_ab` → `dock_cam` → `dock_subs`**（`guard < 8` 次循环），保证最关键的速度/抽屉/全屏永远保留。

### 4. 悬停预览卡 `slots[6]`

- 触发：`state.hover_seek.active and dur > 0 and (thumb_alpha*alpha) > 0.02`；否则 `slots[6]=nil` + `thumbs.hide()`。
- 安全盒：顶部不高于顶栏下沿（`(top_margin_t + top_h + 18)*s`）、右侧让开抽屉、下方距岛 `card_gap = 14*s`；`v_budget = dock_y - card_gap - safe_top`，`h_budget = max(80*s, safe_right - safe_left)`。
- 图像模式：`thumb_w/thumb_h = 228/128 * s`（`is_audio_only` 或 `ctx.thumbnails` 缺失时不请求），**强制偶数化**（`tw/thh % 2`）以保持 BGRA 非缩放清晰；图下加 `cap_h = 26*s` 字幕条（时间 + 章节名）。
- 位图请求：`thumb_alpha > 0.55` 时 `thumbs.request(state.path, hov_t, tw, thh, card_x+pad, card_y+pad, dur)`（`pad = 8*s`）。
- 无图降级：时间 + 章节的玻璃胶囊（`pill_h = 34*s`）；竖直空间不足时直接 `slots[6]=nil` 而不是压到岛上；降级路径同时 `thumbs.hide()`。

---

## 四、`views/drawer.lua` — 右侧液态玻璃抽屉（`s3`）

`M.render(ass, hit, state, actions, ctx)`。

### 1. 纯 GPU 玻璃（无 ASS 暗底）

```lua
state.slots[3] = { x = dx, y = dy, w = dw, h = dh, r = dr, a = alpha }
ass:glass_fallback(dx, dy, dw, dh, dr, alpha, state)
-- Pure GPU Liquid Glass (zero extra ASS dark veil) …
```

抽屉**只**注册槽位 + 调 `glass_fallback`，**不铺任何半透明黑底/实心压底**（源码注释显式声明与其他面板"100% identical optical density"）。这是红线 #1 中最容易被新代码破坏的一处。

几何：

| 项 | 公式 |
| :--- | :--- |
| 宽 | `dw = max(290*s, floor(min(drawer_w(356)*s, sw*0.44)))` |
| 上沿 | `top_clear = floor((top_margin_t(14) + top_h(42) + 16) * s)` |
| 高 | `dh = max(260*s, sh - top_clear - drawer_margin(14)*s)` |
| 滑入 | `dx = target_x + (1 - slide) * (dw + 36*s)`，`target_x = sw - dw - drawer_margin*s` |
| 透明度 | `alpha = min(1, slide * 1.15)`（`slide < 0.005` → `slots[3]=nil`，无弹簧时默认 1.0） |

### 2. 页签：5 页签，视图 1-based 索引对齐 0-based `drawer_tab_x`

| 源 | 常量 | 基准 |
| :--- | :--- | :--- |
| `main.lua` | `TAB_INDEX = { playlist=0, tracks=1, video=2, tools=3, audio=4 }` | **0-based**，直接喂给弹簧 `drawer_tab_x`；`toggle_drawer` 合法性检查用它 |
| `views/drawer.lua` | `TABS` 五条，`TAB_INDEX` 由循环生成 `TAB_INDEX[TABS[i].id] = i` | **1-based**，仅用于本地；取弹簧值时减 1 |
| `views/drawer.lua` | `tab_f = clamp(anim.drawer_tab_x, 0, #TABS - 1)` | 夹取上限由表长度派生（现为 0…4） |
| `views/drawer.lua` | 点击第 `i` 个页签 → `anim_set(anim, "drawer_tab_x", i - 1)` | 与 0-based 弹簧一致 |

> 新增/调整页签时，保持 `main.lua` 的 0-based `TAB_INDEX` 与 `drawer.lua` 的 `TABS` 顺序对应；视图本地 1-based 映射已由表长度派生。`F9` 绑定 `script-message lg-toggle-drawer audio`，在 `input.conf` 与 `main.lua` 注册端同步维护。

五个页签（`M.TABS`，索引 = 视觉顺序；末尾追加音频以保持既有索引稳定）：

| # | id | 图标 | 标签 | tooltip |
| :---: | :--- | :--- | :--- | :--- |
| 1 | `playlist` | `playlist` | 列表 | 播放列表管理\|Tab |
| 2 | `tracks` | `tracks` | 轨道 | 音轨切换与字幕微调\|F7 |
| 3 | `video` | `video` | 画面 | 画质均衡器、比例与玻璃材质\|F5 |
| 4 | `tools` | `tools` | 工具 | 倍速、A-B 循环、GIF 与硬件信息\|F8 |
| 5 | `audio` | `audio` | 音频 | 音频输出、DSP 与 18 段均衡器\|F9 |

页签条：`bar_h = 38*s`（`bar_x = dx+14*s`，`bar_w = dw-28*s`），`tab_w` 按 5 个标签的可用宽度计算并在窄宽度下收紧 icon/gap/font，保持五个标签可读、不裁字/不重叠；滑动指示块 `ind_w = tab_w-6*s`、`ind_h = bar_h-6*s`；点击回调会写 `drawer_tab` + `last_drawer_tab`、`drawer_scroll = 0`、`anim.drawer_tab_x = i-1`，并调 `ctx.set_pl_search_active(false)` 与 `ctx.sync_playlist_keys()`（页签命中 `z=42`）。打开音频页时 `main.toggle_drawer` 会刷新设备列表。

### 3. 骨架、滚动与滚动条

- `drawer_bg`（`z=30`）：整卡拦截，滚轮按 `step = 44*s` 改 `state.drawer_scroll`（夹在 `0..drawer_max_scroll`）；右键 → `playlist` 页签调 `pm:build_context_menu(nil,nil,"bg")`，其他页签调 `ctx.open_menu(mx,my)`。
- 头部下沿发丝线 `y = dy + 57*s`；正文 `body_y = dy + 64*s`、`body_w = dw - 32*s`、`body_h = dh - 64*s - footer_h`；`footer_h` = `playlist` 页签 `52*s`，其余 `14*s`。
- 每个控件都通过 `W_hit()` 注册，**命中矩形会被垂直裁剪到 `L.clip` 视口**（`clip_hits = true`），因此滚出视口的行不会偷点击/偷 tooltip；`W_vis()` 对不在可见带（±40*s）内的行直接跳过绘制。
- 滚动总量：`content_h = (L.y + scroll) - content_top + 8*s`，`max_scroll = max(0, content_h - body_h)`；`max_scroll > 2` 时画 3.5*s 宽玻璃滚动条（0.28）。

### 4. 页签 1「列表」— PotPlayer 播放列表 UI

自上而下：

1. **专辑胶囊行**（`alb_h = 26*s`）：最多显示 4 个（`max_tabs = min(#albums, 4)`，`tab_w ≤ 110*s`），激活项高亮；点击 → `pm:switch_album(id)`；右键 → `pm:build_context_menu(nil, id, "album")`；行尾 `+` 按钮（`drawer_pl_album_new`）→ `pm:new_album(nil)`。
2. **搜索框 + 自动载入徽标**（`sb_h = 28*s`）：占位文案 `搜索列表... (Ctrl+F)`；激活时文本尾部加 `|` 光标并把边框换成 accent；`query ≠ ""` 时出现清除按钮（`drawer_pl_search_clear`，`z=46`）；点击框体（`drawer_pl_search_box`）→ `ctx.set_pl_search_active(not active)`。
   自动载入徽标 `AUTO_LOAD_BADGE = { similar="相似", folder="全部", single="单文件" }`，`active = mode ≠ "single"`，点击 → `pm:cycle_auto_load_mode()`。
3. **计数说明行**：有查询 → `匹配 %d / 共 %d 项`；有当前项 → `第 %d / 共 %d 项 · 双击播放 / 拖动排序`；否则 `共 %d 项 · 双击播放 / 右键菜单`。
4. **行列表**：`row_h = 44*s`、行距 `gap = 5*s`（`row_pitch = 49*s`）。过滤走 `pm:filter_list(list, query)`。
   - 序号 `%02d`（`orig_pos`，1-based）；当前项左侧换成 `play`/`pause` 图标并整体高亮（accent 0.22 底 + 0.45 边）。
   - **本地文件名不变量**：`is_url = filename:match("^%a[%w+.-]*://")`；URL 才允许 `it.title`，本地一律 `basename(filename)`（红线 #3）。
   - 时长：当前项取 `state.duration`，其余查 `recent_duration_map(state)`（`state.recent` 的 `path→dur` 小写表）；无则留空。
   - 右侧 `close` 图标 + `drawer_pl_del_<n>`（`z=45`，`actions.playlist_remove(raw)`）。
   - 交互（`drawer_pl_<n>`，`z=40`）：`on_down` 建立 `state.pl_drag`；`on_drag` 位移 > 6*s 才 `active = true` 并 `pm:select_only(pos)`，目标位 `floor((my - list_y0)/row_pitch + 0.5)` 夹在 `0..#list-1`；`on_up` 若 `target_pos ≠ from_pos` → `pm:move_item(from, to)`，否则按命中范围做单击选中/取消；`on_dbl` → `actions.playlist_play(raw_idx)`；`on_rclick` → 确保选中后 `build_context_menu(item, nil, "item")`。
   - **拖拽插入指示线**：`ins_y = list_y0 + target*row_pitch - gap*0.5`（往下拖时用 `target+1`），`2.5*s` accent，0.96 alpha，夹在正文区内。
   - 拖动仅在有查询为空、`#filtered > 1`、`pm` 存在时允许（`can_drag`）。
5. 空态：无条目 → 92*s 卡片"播放列表为空，拖入文件或点击下方 + 添加"；有查询无匹配 → 72*s 卡片 `没有匹配 "…" 的项目`。

### 5. 页签 2「轨道」

- 音轨区：标题"音轨 (N)" + `高级选项`（`actions.open_advanced_settings("audio")`）；每轨 chip（`34*s`，选中 accent 0.18/0.42 + `check` 图标，右侧 `lang · codec`）；点击 `actions.set_audio(id)`。
- 音频延迟步进器 `drawer_adly`（±0.1 s，点值归零，非零时 `value_active`）。
- 字幕区：`+ 外挂`（`ctx.dialogs.open_subtitle` → `actions.load_sub_file`）、`开/关`（`actions.toggle_sub`）、"关闭字幕"行（`set_sub("no")`）、每轨 chip（`set_sub(id)`）。
- 三行细调卡片：`字号缩放`（±0.1，点值回 1.00x）、`字幕延迟`（±0.1 s）、`垂直位置`（"上移/下移" ±5，点值回到 100%）——**全部只在点击时触发**，不存在因抽屉打开而自动改字幕的路径（红线 #2）。
- `高级字幕与双语选项...` → `actions.open_advanced_settings("subtitles")`。

### 6. 页签 3「画面」

- 画质均衡器：4 条中心原点滑块（`brightness / contrast / saturation / gamma`，范围 −100…100，`integer`、`step = 1`），拖动时 `do_action(actions, "set_eq", key, nv, true)`（**silent，避免每帧 toast**）；右上 `复位` → `reset_eq()`。滑块值优先读 `state[row.key]`，回落 `state.eq[key]`（保证外部重置能反映到旋钮）。
- 画面比例：5 个按钮（`自动/16:9/21:9/4:3/1:1`，`state.aspect` 高亮）→ `set_aspect(mode)`。
- 几何与硬解 4 个瓷砖（`58*s` 高）：旋转（显示 `N°`，`cycle_rotate`）、水平镜像（`toggle_hflip`）、垂直镜像（`toggle_vflip`）、硬解（副标题显示 `state.hwdec_current`，`cycle_hwdec`）。
- Liquid Glass 光学材质 3 条滑块：**方格压花**（`drawer_glass_blur`，0.0–1.8，显示百分比，**0% = 关闭压花 / 纯磨砂玻璃**）、光学折射强度（0.0–1.8，同时放大压花单格透镜的折射幅度）、玻璃不透明度（0.15–1.0，显示百分比）；拖动时 `set_glass_*`（silent，自身会 `save_ui_prefs()`）。
- `高级视频与 HDR 渲染选项...` → `open_advanced_settings("video")`。

### 7. 页签 4「工具」

- 播放倍速：`SPEED_ROWS = {0.5 0.75 1.0 1.25 1.5 2.0 3.0}` 排 4 列 2 行，另加 `-0.1x` / `+0.1x` 两键。
- A-B 循环卡（`62*s`）：显示 `A mm:ss    B mm:ss`（未设为 `--:--`），`设置 A/B`（`toggle_ab_loop`，已设则高亮）、`清除`（`clear_ab_loop`）。
- 帧/捕获行 4 键：`上一帧`（`frame_back_step`）、`下一帧`（`frame_step`）、`截图`（`screenshot("video")`）、`录 GIF`（`toggle_gif_record`，录制中 `danger` 高亮）。
- `音频可视化`（`toggle_audio_viz`，`state.audio_viz` 高亮）、`打开网络流 URL`（`ctx.dialogs.open_url` → `load_files`）。
- **实时渲染与媒体信息卡（固定 6 行高度，内部滚动）**：卡片尺寸仍是 `row_h(24*s) * 6 + 12*s`，与改动前完全一致；里面渲染的是 `main.lua` 采样出的 **`state.info_rows`**（约 31–38 条，按「视频 / 音频 / 容器 / 渲染」四组前缀标注），行高 `24*s`，只有 6 行可见。
  - 滚动：`state.info_scroll` 独立于 `state.drawer_scroll`。卡片注册 `hit:add("drawer_info_scroll", …, z = 44)` 并带专属 `on_wheel`（每格 `row_h*2`），因为 `z` 高于 `drawer_bg`(30)，`hit:find_matching` 会把滚轮留给卡片 —— **在卡片上滚动时右侧栏本体不动**（实测三次 dump 中 `drawer_url y=227` / `drawer_info_scroll y=323` / `drawer_tools_adv y=599` 完全不变）。
  - 绘制：行文本临时把 `L.clip` 换到卡片内框（`clip_hits=false`），行不会溢出玻璃框；`info_max > 2` 时在卡片右缘画同款 3*s 细滚动条（0.30 白）。
  - 空态：`#info_rows == 0` 时居中显示「无媒体信息」。
- `全部高级选项 (mpv 完整设置)...` → `open_advanced_settings("playback")`。

### 8. 页签 5「音频」— 输出、DSP 与 18 段均衡器

`tab_audio(L)` 只读规范化后的 `state.audio` 与 `state.audio_status`，所有变更经 `audio_call(ctx, "方法", ...)`（`pcall` 调 `ctx.audio` 的冒号方法；引擎初始化失败时页面仍可浏览、控件安全 no-op）。卡片/按钮/滑块/图表沿用 `W_rr/W_btn/W_slider/W_stepper/W_hit` 与 `theme` 令牌，不新增 ASS 暗底或 veil，整页仍由 `s3` 纯 GPU 玻璃承载；命中区走 `W_hit` 并受滚动视口裁剪（`clip_hits = true`）。自上而下：

1. **音频信号链卡**（`card_h = 142*s`，白色约 0.07 低 alpha + hairline；标题“音频信号链”带绿点）：三行“解码 / DSP / 输出”，数据来自 `status.path.source_text/dsp_text/output_text`（缺失时回落 `source.spec_text`、`status.dsp_text`、`output.desc` 或安全占位），按 `max_w` 裁剪。状态徽标按优先级显示：`pending` → “WASAPI · 端点初始化中…”；`bitperfect_degraded` → “Bit-Perfect 不可用 · 共享输出”；`bitperfect_active` 且严格 verified/无差异原因 → “Bit-Perfect · 按源规格输出”；仅独占确认但规格不匹配 → “Bit-Perfect 未满足 · 规格不匹配”；仅请求/待机 → “Bit-Perfect 待机 · 仅纯音频”。输出/DSP 行颜色随 Bit-Perfect/不可用/规格不匹配变化。
2. **WASAPI 输出端点**：区头右侧“刷新”按钮调 `refresh_devices(true)`；最多展示 `audio-device-list` 前 10 条（超出显示一行说明），`auto` 显示“自动选择（系统默认端点）”，当前项带高亮/勾选，点击调 `set_device(name)`，命中 id `drawer_audio_device_<i>`（z=41）。下方“WASAPI 独占”“Bit-Perfect”两开关（`drawer_audio_exclusive` / `drawer_audio_bitperfect`）显示已请求状态，并有独立状态行（WASAPI 共享 / 独占已选 / Bit-Perfect 待机 / 已核验 / 不可用 / 未满足）；再下方“无缝播放”“S/PDIF 比特流透传”两开关和声道三 chips（自动（安全）/ 立体声缩混 / 不限制布局）。
3. **SoXR 重采样与输出格式**：2×2 档位 `自动（默认） / SoXR HQ / SoXR VHQ·LP / SoXR VHQ·MP`，目标采样率 3×2 chips `不指定/44.1k/48k/88.2k/96k/192k`，输出格式三档 `跟随源格式/24-bit/32-bit float`，并带说明“‘24-bit’写入 s32 容器；实际位深由端点协商（见输出遥测）”。
4. **ReplayGain**：三 chips `关闭/音轨/专辑`，`预放大（Preamp）` 与 `Fallback 增益` 两条滑块（−15…+15 dB，步进 0.5，带符号显示 `%+.1f dB`），以及“ReplayGain 防削波”开关。
5. **DSP 与电平保护**：`Crossfeed 交叉馈送` 开关与 `Crossfeed 强度` 滑块（5%–80%，步进 0.05；关闭时仍可调，下次开启生效）；`alimiter 前视限幅器` 开关与 `限幅阈值` 滑块（−6.0…0.0 dBFS，步进 0.1）。
6. **18 段均衡器**：区头右侧 `EQ 开/关` 按钮；快速预设 chips 来自 `status.quick_presets`（默认 `Flat/Classic V/Clear/Soft Bass/Air`，自动换行）；预设 stepper（`drawer_audio_eq_preset`）循环全部内置+导入预设，曲线被微调时名称加 `*`；下方“导入 .feq”按钮调 `open_feq_dialog()`，“复位 0 dB”调 `reset_eq()`（归零工作曲线、回到 Flat，保留 EQ 开关）。18 柱迷你图高约 `80*s`，中心 0 dB 线、正/负柱向上下展开，选中柱高亮并有白点；每根柱注册命中 id `drawer_audio_eq_band_<i>`（z=43，`pill=false`），点击调 `select_eq_band(i)`；图下仅标 `55 / 1.2k / 20k` 三个刻度。选中频段滑块显示“频段 NN ·  freq”和 `%+.1f dB`，范围 −20…+20 dB、步进 0.5，拖动调 `set_eq_band(idx, v)`（引擎侧去抖重建 `@lg_eq`）。
7. **尾部提示**：三行 `text_secondary` 说明 Bit-Perfect 生效时旁路 SoXR、ReplayGain、EQ、Crossfeed、Limiter 并把软件音量固定为 unity gain；退出或切回视频恢复 DSP 与 `video-sync`。每行 `max_w` 裁剪，内容随抽屉正常纵向滚动。

非“列表”页签沿用 `footer_h = 14*s`（若彩蛋已解锁则 `14*s + eye_reserve`），无额外音频页脚；音频页内容总高度较大，滚动量由抽屉统一计算。

### 9. 页脚工具栏（仅「列表」页签）

`footer_h = 52*s`，上方发丝线；4 个等宽按钮（`pw = (body_w - 3*gap)/4`，`ph = 32*s`）：

| id | 图标 | 文案 | 行为 |
| :--- | :--- | :--- | :--- |
| `drawer_pl_add` | `plus` | 添加 | `pm:build_context_menu(nil, nil, "add")`（缺失时回落 `dialogs.open_files`） |
| `drawer_pl_delmenu` | `trash` | 删除 | `…("remove")`（缺失时 `actions.playlist_clear()`） |
| `drawer_pl_sort` | `refresh` | 排序 | `…("sort")` |
| `drawer_pl_loop` | `LOOP_ICON[mode]` | （纯图标） | `actions.cycle_loop_mode()`；tooltip 用 `LOOP_TIP` 明示当前模式 |

页脚渲染前会把 `L.clip` 放宽到整卡且 `clip_hits = false`（保证贴底按钮不被正文视口裁掉）。

### 10. 彩蛋专属：右下角徽记与「音效大小」滑块（`state.sfx_enabled == true` 时才存在）

| 项 | 实现 |
| :--- | :--- |
| 出现条件 | **闩存**：`state.sfx_ever` 一旦置真（彩蛋第一次被打开）就常驻，**关掉彩蛋也不消失**，用于再点一次重新开启。布局预留也随之常驻，避免点击时整页跳动 |
| 角落徽记 | 与欢迎页同一套 `nwn_eye_ass` 素材，`eye_sz = 16*s`、距边 `9*s`，锚在卡片右下角；`eye_d_a` 弹簧驱动显隐。**开启中**：冷银 `0.12→0.42` + 蓝宝石 `0.05→0.40` 双叠色；**已关闭**：只有更暗的冷银 `0.09→0.33`、无蓝调（`armed` 决定是否画第二层）。两者都**只 `ass:raw()` 矢量事件**，不调 `glass_fallback`、不占 `slots[3]` |
| 命中 | `hit:add("lg_drawer_eye", …, z = 50)`，盒 = 图标外扩 `4*s`；无 `pill`、无 `tooltip`；`on_click` 调 `ctx.sfx_toggle()` |
| **不冲突保证** | 徽记可见时几何会主动让位：**非「列表」页签**把 `footer_h` 从 `14*s` 抬到 `14*s + eye_reserve`（`eye_reserve = eye_sz + 12*s`，正文视口相应收缩）；**「列表」页签**把页脚 4 个按钮宽度从 `(body_w - gap*3)/4` 缩到 `(body_w - gap*3 - (eye_sz + 10*s))/4`。实测 720p 下徽记盒 `x=1210..1248`、`drawer_pl_loop` 右边界 `1182`，两者不重叠 |
| 音量滑块 | 工具页签里「播放倍速」与 ±0.1x 之后新增 `W_section("wave", "彩蛋音效")` + `W_slider("drawer_sfx_volume")`：`min 0 / max 1 / step 0.05`，右侧显示 `%d%%`，样式完全复用画面页签的玻璃滑块（同一条 `W_slider`）。`on_change` 写 `state.sfx_volume` 并调 `L.ctx.set_sfx_volume(nv)` —— **注意本函数内 `ctx` 不在作用域，必须用 `L.ctx`**；该滑块仍然只在彩蛋开启时出现 |

> 该滑块放在速度块下方而不是页签底部，是为了在 1280×720 + 125% DPI 下**无需滚动即可见**（实测命中盒 `y=543..584`）。

---

## 五、`views/context_menu.lua` — 三级级联玻璃菜单（`s5` / `s9` / `s10`）

```lua
local SLOT_BY_LEVEL = { [0] = 5, [1] = 9, [2] = 10 }
```

### 1. 层级、槽位与命中 z

| 级 | 槽位 | 槽 `z` 字段 | 遮罩命中 `z` | 条目命中 `z` |
| :---: | :---: | :---: | :---: | :---: |
| 0（根） | `s5` | `100` | `95`（`lg_menu_blocker_0`） | `100`（`lg_menu_item_0_<i>`） |
| 1（二级） | `s9` | `110` | `105` | `110` |
| 2（三级） | `s10` | `120` | `115` | `120` |

`slot.z = 100 + level*10`，命中 `z_base = 95 + level*10`，条目 `z_base + 5`。递归条件 `level < 2`，因此**最多三级**同时存在。

### 2. 尺寸与安全区夹紧（关键：借用 `slots[1]`/`slots[0]`）

```lua
local margin = floor(12 * s)
local top_bound, bot_bound = margin, sh - margin
if state.ui_visible then
    local s1 = state.slots[1] or state.slots[2]
    local s0 = state.slots[0]
    local ui_top = (s1 且 s1.a > 0.05) and floor(s1.y + s1.h + 6*s) or floor(62*s)
    local ui_bot = (s0 且 s0.a > 0.05) and floor(s0.y - 6*s)        or (sh - floor((mini_mode and 96 or 110)*s))
    if (ui_bot - ui_top) >= floor(200*s) then top_bound, bot_bound = ui_top, ui_bot end
end
```

即：菜单**从不覆盖顶栏胶囊，也不压到底栏岛**；只有可用带 ≥ 200*s 时才启用该夹紧（极小窗口下退回窗口边距）。

| 项 | 值 |
| :--- | :--- |
| 条目高 / 分隔高 / 内边距 / 圆角 | `item_h = 25*s`、`sep_h = 7*s`、`pad = 6*s`、`mr = 15*s` |
| 宽度 | `clamp(36*s + maxLabel + extra_r + 24*s, 210*s, min(360*s, sw - 28*s))`；`extra_r` 含快捷键列与 `chevron_right`/勾选点预留 |
| 高度 | `mh = min(raw_h, max(90*s, bot_bound - top_bound))` |

### 3. 每列独立滚动 + 紧凑化

- 超高时先**压缩行高**：`budget = max_h - pad*2 - n_seps*5*s`，`fit_h = budget/n_items`；`fit_h ≥ 18.5*s` 用它，否则降级 `20*s`（分隔符统一 5*s）。
- `max_scroll = max(0, content_h - view_h)`，滚动量存 `state.menu_scroll[level]`（**每级独立**），滚轮 `step = 34*s`，指针向上 `-step`；超出时在右缘画 3*s 宽玻璃滚动条（0.30）。

### 4. 边缘翻转与级联定位

- 根级：`px, py = ax, ay`；`px + mw > sw - margin` → `px -= mw`（向左翻）；`py + mh > bot_bound` → `py -= mh`（向上翻）。
- 子级：`px = parent.x + parent.w + 6*s`；若右侧越界则改为 `parent.x - mw - 6*s`（**向左展开**）；`py = ay - pad` 并夹到 `bot_bound - mh`。
- 最终统一 `clamp(px, margin, sw - mw - margin)`、`clamp(py, top_bound, bot_bound - mh)`。
- 默认锚点：`ax = sw - 252*s - 16*s`、`ay = sh*0.32`（无 `state.menu_x/menu_y` 时）。

### 5. `popVeil` 与着色器配对（红线 #1 的唯一豁免）

```lua
local opT = (clamp(state.glass_opacity, 0.15, 1.0) - 0.15) / 0.85
ass:round_rect(x, y, w, h, r, "22140E", (0.04 + 0.28 * opT) * a)   -- 与着色器 popVeil 完全同式
```

着色器侧对 `s5`/`s9`/`s10`（以及 `s8` tooltip）计算 `popVeil = 0.04 + 0.28 * opT_g` 并**从自身色调中减去该 alpha**，使"ASS 防重影薄纱 + GPU 玻璃"的最终透过率与其他面板 1:1。改动任一常量必须两侧同步（`views/context_menu.lua` 的 `glass_popover()` / `views/tooltip.lua` 与 `shaders/liquid_glass.glsl` 的 `popVeil`）。**常规面板（`s0~s4`、`s6`、`s7`）绝不允许出现这个 `round_rect`。**

### 6. 绘制与交互细节

- 级联驱动：用真实指针位置（`state.mx/my`）判断"指针是否在面板内 + 是否落在某行"，命中子菜单项即写 `state.menu_path[level+1] = i` 并清空更深层（`for k = level+2, 4`）；指针移到非子菜单项则清空后续层级。
- 行内：左侧 13*s 图标（`danger` 用 `theme.danger`、`checked` 用 accent）；右侧依序为 `chevron_right`（10*s）或勾选点（2.4*s 实心圆）→ 快捷键（9.2*s，右对齐 `align = 6`，`text_muted` 0.85）→ 主标签（11.4*s，`max_w` 预留）。
- `disabled` 行整体 `alpha_scale = 0.36`、`cursor = "arrow"` 且点击无效；`danger` 行红色文案（0.98）。
- 点击行为：子菜单 → 展开下一级并 `menu_scroll[level+1] = 0`（不关闭）；普通项 → `state.menu_mode == "mpv"` 时 `mpv_menu.exec(item, state, actions, ctx)`，否则 `pcall(item.action)`，随后 `close_menu(state)`；面板遮罩点击 → `close_menu(state)`（`menu_open=false`、清 `menu_path/menu_scroll/menu_tree`、清三级槽）。
- 数据来源优先级：`state.menu_tree` → `state.menu_items` → `M.build_items()`（内部委托 `mpv_menu.build_tree`）并缓存回 `state.menu_tree`。

---

## 六、`views/welcome.lua` — 极光欢迎页 / 音频舞台（`s7`）

### 1. 两模式共享 `s7`

```lua
function M.mode(state)
    if state.idle == true and not state.has_media then return "idle" end
    if state.has_media == true and state.is_audio_only == true and not state.audio_viz then return "stage" end
    return nil   -- 普通视频播放：slots[7] = nil，把槽位让给下一个使用者
end
```

### 2. 比例安全盒（与抽屉联动）

```lua
safe_top  = floor((top_margin_t + top_h + 18) * s)                         -- 永远留 18*s 给顶栏
safe_bot  = sh - floor(20 * s)                                             -- idle 模式
          = sh - floor((dock_margin_b + dock_h + 18) * s)                  -- stage 模式（让开底栏岛）
safe_left = floor(20 * s)
safe_right= sw - slide*(drawer_w*s_clamped + drawer_margin*s + 18*s) - (1-slide)*floor(20*s)
```

- 抽屉展开（`anim.drawer_slide → 1`）时 `safe_right` 收缩，卡片自动**重新居中**到剩余空间，永不被抽屉压住。
- 卡片尺寸：idle `min(620*s, avail_w) × min(408*s, avail_h)`，`r = 30*s`；stage 本轮扩大为 `min(480*s, avail_w) × min(232*s, avail_h)`，`r = 26*s`，仍按顶栏/底栏/抽屉让位后的安全盒夹紧。
- 弹簧入场：`rise = (1 - welcome_alpha) * 18*s`（轻微上浮），并在 `safe_top … safe_bot - ch` 间夹紧。`main.lua` 的 `welcome_alpha` 初值与 `update_animation_targets` 目标对纯音频舞台也设为 `1`，修复旧版目标恒 0 导致舞台不显示的问题；进入舞台即可见。
- 纵向紧凑化：idle `vy = clamp(ch/(408*s), 0.72, 1.0)`，stage `vy = clamp(ch/(232*s), 0.72, 1.0)`——小窗口下压缩内部节奏而不是裁掉内容。

### 3. idle 欢迎卡内容

自上而下：矢量 mpv 徽标（银白环 + `61215B` 紫盘 + `400D3B` 深紫偏心盘 + `F7F2F5` 白核 + 紫色播放三角）→ `MPV` 标题 → **3 张主操作卡**（打开文件 `Ctrl+O` / 打开文件夹 `Ctrl+Shift+O` / 打开网络流 `Ctrl+U`，`row_h = 68*s*vy`）→ "最近播放"标题（有历史时右侧出现"清空"）→ **最近播放列表**（最多 4 条，`eh = 38*s*vy`）。

| 命中 id | z | 说明 |
| :--- | :---: | :--- |
| `lg_welcome_action_1..3` | 10 | 分别 `dialogs.open_files` / `open_folder` / `open_url` → `actions.load_files(..., false)` |
| `lg_welcome_clear_recent` | 11 | `actions.clear_recent()` |
| `lg_welcome_recent_<i>` | 10 | `actions.load_files({ item.path }, false)`；`data = item` |

最近播放行：`play` 图标（accent）+ 标题（缺 `title` 回落 `basename(path)`，再回落"未命名媒体"）+ 右侧 `mm:ss / mm:ss` + **底部 1~2*s 的进度细线**（`fill = pos/dur`，accent 0.88）。`dur ≤ 0` 时不画进度线与时间。历史为空时改为 96*s 高的空态投放区（"将视频或音频文件拖放到窗口任意位置即可播放"）。

### 4. stage（音频舞台）内容（2026-12-15 已接线）

- 左列发光 `music` 圆章，右列文本块依次为：标题（`state.media_title`，缺省“未知音频”）→ 规格胶囊 → 两行信号路径（`DSP` / `输出`）→ 明确状态摘要 → 频谱胶囊按钮。全部文本带 `max_w`/`clip` 限定在玻璃卡内。
- **规格胶囊**：优先 `status.source.spec_text`（如 `FLAC · 24 bit · 96 kHz · 2ch stereo`），否则用 `status.source` 的 `codec/badge_spec/is_dsd/bitdepth/samplerate/channels/layout` 结构化回落，再否则用旧幽灵字段拼装，最终占位“高解析音频”。DSD 源显示 `DSD`，不编造倍率。
- **DSP/输出行**：DSP 取 `status.path.dsp_text`（回退 `status.dsp_text`；“Bit-Perfect · DSP 全旁路”/“无 DSP 处理”），输出取 `status.path.output_text`（回退 `output.desc` /“输出端点未打开”）。Bit-Perfect 已核验用 success 色，不可用/规格不满足/端点初始化中用 warning 色，普通态用次级文字色。
- **状态摘要**（按优先级）：Bit-Perfect 不可用 → 端点初始化中 → Bit-Perfect 生效（严格 verified 显示 `Bit-Perfect 已核验 · BIT-PERFECT`；仅确认独占但规格不匹配时显示 warning 色 `Bit-Perfect 未满足 · 设备 48 kHz ≠ 源 44.1 kHz；格式 s32 ≠ 源 s16` 等实际原因；无原因时显示 `Bit-Perfect 已核验 · WASAPI 独占`）→ Bit-Perfect 待机 → 独占输出/待确认 → 共享输出。DSP/输出行在未核验时同样用 warning 色，输出内容是 `audio-out-params` 的真实规格。
- **频谱按钮**：“点击开启实时音频频谱分析”，命中 `lg_welcome_audio_viz`（z=12），调用 `actions.toggle_audio_viz()`；它是频谱入口，不修改音频引擎配置。旧 `audio_spec()` 仅作为兼容辅助，不再是主显示来源。
- **真实帧与玻璃背景**：纯音频没有视频轨，仅靠 OSD 不会触发 `OUTPUT` 着色器。`main.lua` 在纯音频且未开频谱时挂载 64×36 `showwaves` 舞台帧图（`lavfi-complex` 的 `[lgbg]` 标记），着色器 `u_idle=1` 用极光覆盖该微小波形，舞台/抽屉/顶栏因此有真实折射场景，`screenshot-to-file ... window` 也可用；没有给 `s7` 或任何常规面板加 ASS 暗底。

### 5. idle 专属：左下角隐藏徽记按钮（`lg_welcome_eye`）

`render_eye()` 是 idle 分支最后一条绘制，`M.mode(state)` 为 `"stage"` 或 `nil` 时**完全不执行**（音频舞台与普通播放都不会出现）。

| 项 | 实现 |
| :--- | :--- |
| 素材 | `portable_config/assets/nwn_eye_ass.lua` 的 `M.render_icon(cx, cy, size, color, alpha, clip)`；由 `main.lua` 的 `~~/assets/` `package.path` 注入加载，模块缺失时 `load_mod` 返回 `nil`，徽记静默不画也不注册命中 |
| 几何 | `size = max(12, floor(18*s))`（100% DPI≈23 px，125%≈30 px）、`margin = max(8, floor(14*s))`，圆心固定在左下角；若与 `slots[7]` 的卡片盒相交则**整块跳过**（小窗口优先保证卡片） |
| 绘制 | 同一 `\p1` 路径叠两遍：冷银 `theme.text_secondary`（静止 `0.12` → 悬停 `0.42`）+ 蓝宝石 `theme.accent`（静止 `0.05` → 悬停 `0.45`），叠合后约 **16% → 68%**；`eye_a` 弹簧过 `smoothstep` 缓动 |
| 红线 | **只 `ass:raw()` 矢量事件**，不调 `glass_fallback`、不铺 `round_rect`、不占任何 `slots[]`——常规面板 `assVeil = 0` 不变量不受影响 |
| 命中 | `hit:add("lg_welcome_eye", …, z = 13, cursor = "hand")`，命中盒为图标外扩 `5*s`；**故意不给 `pill` 也不给 `tooltip`**（浮动胶囊/说明气泡会剧透隐藏要素，不透明度提升是唯一交互暗示） |
| 点击 | `on_click` 调 `ctx.sfx_toggle()`：播放 `sdr_bardsong`（4.26 s）并翻转 `state.sfx_enabled`（两向都播），**刻意不给任何 toast/tooltip 提示** |
| 可调常量 | `views/welcome.lua` 的 `EYE_BASE_PX` / `EYE_REST_A` / `EYE_HOVER_A` / `EYE_REST_TINT` / `EYE_HOVER_TINT` |

---

## 七、`views/toast.lua` — 瞬时状态 HUD（`s4`）

`M.render(...)` 返回 `0/1`（是否绘制），别名 `M.draw`。

- **让位规则**：`state.menu_open` 或 `anim.menu_alpha > 0.08` 时立即 `slots[4]=nil`（Toast 绝不压在右键菜单上）。
- 内容闸门：`toast_alpha < 0.01`、`state.toast` 非表、`title/subtitle` 皆空且 `progress` 非数字 → 清槽。
- 尺寸随内容：`padx = 16*s`、图标 `18*s` + 间距 `9*s`、标题 `14*s`、副标题 `13*s`、间距 `8*s`；宽度 `clamp(padx*2 + icon_block + text_need, 168*s, 520*s)`；**图标若 `icons.exists(name) ~= true` 则不占宽度**（避免空图标把文字推偏）；高度 `54*s`（带进度条）/ `44*s`，`r = h/2`。
- 定位：在 `[20*s, safe_right]` 内水平居中（`safe_right` 让开抽屉），纵向 `y = (top_margin_t + top_h + 14)*s + (1 - a)*10*s`（从顶栏下 14*s 处轻微下落淡入）。
- 内容：`[icon + gap + text]` 作为整体精确居中（无图标时按胶囊中线对齐）；`progress` 为数字时底部画 `4*s` 高进度条（轨道 0.18 + accent 0.95）。
- **不注册任何命中区**：Toast 是纯 HUD，点击穿透。

---

## 八、`views/tooltip.lua` — 非交互悬停说明胶囊（`s8`）

- **非交互**：不调用 `hit:add`，纯装饰；`state.menu_open` / `mouse_down` / `drag_target ~= nil` 时立即 `slots[8]=nil`。
- 文案格式：`"说明|快捷键"`（`split_tooltip` 以 `|` 切分，两端 trim；快捷键为空则视为无）。字号：说明 `12.2*s`、快捷键 `10.5*s`；`pad_x = 14*s`、`h = 32*s`、`r = h/2`；宽度 `clamp(76*s, pad_x*2 + 内容宽, 460*s)`。
- 锚定与翻转：默认悬于目标上方 `margin = 10*s`；若 `target_y < 10*s` 或 `anchor_y < 90*s`（典型如顶栏）则**翻到下方**；再若超出底边则翻回上方。水平夹在 `[12*s, w - target_w - 12*s]`。
- 动画：首次出现（`tt_a < 0.08` 或 `not tt.positioned`）用 `anim:snap` 直接落位，之后 `anim:set` 平滑跟随（横滑相邻按钮时胶囊平滑过渡而不闪现）；淡入位移 `rise = (1-a) * (±6*s)`（翻转时取负）。
- 玻璃与薄纱：`glass_fallback` + `round_rect("22140E", (0.04 + 0.28*opT) * a)`，与着色器 `s8` 的 `popVeil` 配对（同 §5.5）。
- **0.24 s 停留延迟在 `main.lua`，不在此文件**：`update_animation_targets()` 里 `tt.hover_since` 记录首次悬停时刻，`(now - hover_since) >= 0.24` 才 `show_tt = true`；若 `tt_a > 0.25`（胶囊已可见）则把 `hover_since` 回拨 0.30 s → **相邻按钮间瞬间handoff，不重复等待**。任何"改 tooltip 延迟"的需求都应改 `main.lua` 的 `0.24`，改本文件无效。

---

## 九、跨视图不变量与常见误改

1. **槽位唯一归属**：`s0` dock、`s1`/`s2` topbar、`s3` drawer、`s4` toast、`s5`/`s9`/`s10` 菜单三级、`s6` 缩略图卡、`s7` welcome/stage、`s8` tooltip。两个视图抢同一槽 = 后注册者覆盖前者，且 `a` 抖动会导致玻璃闪烁。
2. **`assVeil = 0` 的 6 个面板**（`s0/s1/s2/s3/s4/s6/s7`）严禁 `round_rect` 铺底；只有 `s5/s9/s10/s8` 允许 `0.04 + 0.28*opT` 的 `22140E` 薄纱，并且必须与着色器 `popVeil` 同式。
3. **顶栏与底栏是命中安全区**：菜单夹紧直接读 `state.slots[1]`（或 `[2]`）与 `state.slots[0]` 的实时几何。若给顶栏/底栏加了新的绘制但**忘了注册槽位**，菜单会压到它们身上。
4. **抽屉五页签与双 `TAB_INDEX`**（0-based 弹簧 vs 1-based 本地）必须同步；`drawer_tab_x` 夹取范围为 0…4，页签宽度/循环由 `#TABS` 派生，`F9` 对应 `audio`。
5. **`drag_target` 是全局互斥量**：`"seek"` / `"volume"` 期间 tooltip、toast、菜单全部让位；新增拖拽（如音量条扩展）必须沿用该字段并负责在 `on_up` 清空，否则 tooltip 永久不出现。
6. **弹簧名不可乱写**：视图只读 `state.anim:get(name)`，实际定义在 `main.lua` 第 57–79 行（`ui_alpha dock_y top_y drawer_slide drawer_tab_x vol_expand seek_expand thumb_alpha toast_alpha menu_alpha welcome_alpha hv_* tt_a`）。拼错名字不会报错，只会永远拿到默认值（典型症状："这个动画永远不动"）。
7. **命中矩形需跟随滚动裁剪**：抽屉内经 `W_hit` + `clip_hits = true` 自动裁剪；新写列表务必走 `W_hit/W_vis`，否则滚出视口的行仍会拦截点击。
8. **`theme.metrics` 里有几个值视图并未使用**（`toast_h = 46`、`toast_r = 23`、`menu_w = 260`、`menu_r = 16`、`menu_item_h = 36`）：`views/toast.lua` 硬编码 `44/54*s`，`views/context_menu.lua` 硬编码 `25*s` 行高。改主题里的这几个数字**不会**生效，需直接改视图常量（或把视图改成读 metrics）。

---

## 十、快速验证

| 检查 | 期望 |
| :--- | :--- |
| 悬停顶栏 `info` 按钮点一下 | 按当前实现打开抽屉（`top_info` 的跳转以源码为准，音频规格徽章只在 `w_win >= 920` 显示在左胶囊） |
| 点底栏侧边栏按钮（`dock_playlist`） | `toggle_drawer(nil)` → 首次打开显示"列表"，此后恢复上次页签（红线 #4） |
| 点底栏字幕按钮（`dock_subs`） | 抽屉打开并切到"轨道"页签 |
| 播放中把窗口缩到 700 宽 | 底栏先丢 A-B、再丢截图、再丢字幕按钮，速度/抽屉/全屏仍在 |
| 右键空白处 | 三级玻璃菜单出现，顶部不盖顶栏、底部不压底栏（读 `slots[1]`/`slots[0]`） |
| 悬停任意按钮 0.24 s | 说明胶囊出现；横滑到相邻按钮时立即跟随、不重新计时 |
| 抽屉展开时看欢迎页/Toast | 卡片与 Toast 自动右移让位，不被抽屉压住 |
| 悬停进度条 | `s6` 出现 228×128 缩略图卡 + 时间/章节字幕条；移出即消失且缓存保留 |
| 空载欢迎页左下角 | 一枚极暗的眼形徽记（约 16% 不透明度）；指针移上去 0.3 s 内升到约 68% 并泛蓝；点一下播 `sdr_bardsong` 并开启全局音效彩蛋、再点一次同一个音并关闭（**无任何屏幕提示**）；加载任意媒体后彻底不出现 |
| 彩蛋开启后的右侧栏 | 右下角出现同款徽记（`lg_drawer_eye`，`z=50`），悬停泛蓝、点击即关闭彩蛋并消失；工具页签顶部多出「彩蛋音效 → 音效大小」滑块（默认 80%，5% 步进），拖动即时改变后续音效音量 |
| 工具页签 → 实时渲染与媒体信息卡 | 卡片高度不变（6 行），内容约 31–38 条（含音频段）；指针停在卡片上滚轮只滚卡片内部（右侧栏本体不动），右缘可见细滚动条 |
| 按 `F9`（或 `lg-toggle-drawer audio`） | 抽屉打开并停在第五页签“音频”，高亮块对齐最右页签；刷新设备列表，内容可滚动至 EQ 底部；切到其它页再按 `F9` 仍能直接进入 |
| 播放纯音频（未开频谱）且 `audio_status` 正常 | `s7` 画面舞台可见，显示源规格、DSP/输出两行与状态摘要；状态缺失的旧 fixture 直接调视图也不崩 |
| 顶栏只读遥测 | `FLAC 24/96`/`DSD`/`AUDIO` 等源徽章正常；仅 `exclusive_active==true` 出现 `WASAPI EXC`，仅 `bitperfect_verified==true` 出现 `BIT-PERFECT`；窄宽先丢这两个遥测徽章 |
