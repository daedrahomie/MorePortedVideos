# 基础绘制与动画原语（`core/`）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[主控入口与状态机](main-and-state.md) · [核心业务服务](services.md) · [界面视图层](views.md) ｜ 渲染侧：[液态玻璃着色器与渲染管线](../01-architecture/rendering-and-shader.md)

`portable_config/scripts/liquid_glass_ui/core/` 下 5 个模块是**零业务依赖**的底层原语：`ass_draw`（几何/文本/图标 → ASS 事件串）、`hit_test`（每帧重建的命中注册表）、`spring`（阻尼弹簧积分器）、`theme`（设计令牌）、`icons`（SF Symbols 风格矢量图标库）。它们只被 `main.lua`、`views/*`、`services/*` 调用，自身不 `require` 任何视图或服务。

| 文件 | 行数 | 角色 | 全局实例 |
| :--- | :---: | :--- | :--- |
| `core/ass_draw.lua` | 657 | ASS 矢量/文本/图标/裁剪事件构造器 | 每帧 3 个 `Builder`（base/pop/menu） |
| `core/hit_test.lua` | 106 | 命中区注册与 z/seq 裁决 | `hit`（`main.lua:196`） |
| `core/spring.lua` | 194 | 二阶阻尼弹簧 + 命名弹簧库 | `anim`（`main.lua:56`，22 条弹簧） |
| `core/theme.lua` | 178 | 字体、配色（ASS BGR）、DPI 缩放、尺寸令牌 | 单例表 |
| `core/icons.lua` | 460 | 55 个矢量图标与渲染缓存 | 单例表 |

---

## 一、`core/ass_draw.lua` — ASS 矢量绘制引擎

### 1. 坐标系契约（决定一切摆放精度）

- 每条形如 `{\an7\pos(0,0)...}` + **绝对像素坐标**（`\an7` = 左上锚点，`\pos(0,0)` 消除对齐漂移）。文件头 `14-20` 明确：libass 把 `\p1` 路径单位 **1:1** 映射到脚本像素，字号不参与绘图缩放。
- 输出是**完整事件体**（不含 `Dialogue:` 与时间轴），由 `ass-events` overlay 拼接（视图层 `ass_draw.new()` → `ass:build()` → `overlay.data`）。
- `M.clip(x1,y1,x2,y2)`（`94-96`）构造裁剪表；凡带 `clip` 参数的 API 都接受 `{x1,y1,x2,y2}` 或 `{x,y,w,h}`/数组形式（`clip_tag` `81-91` 会把坐标排序、取整、输出 `\clip(x1,y1,x2,y2)`）。

### 2. 静态工具

| API | 行 | 语义 |
| :--- | :---: | :--- |
| `M.alpha_hex(a01)` | `103-106` | 不透明度 `0..1` → ASS alpha 字节：`1.0 → "00"`（不透明）、`0.0 → "FF"`（全透）。**注意是反相的** |
| `M.escape(str)` | `109-119` | 广告牌安全：换行压空格 → `\`→`\\` → `{`→`\{` → `}`→`\}`，用户文本永远无法开启 override 块 |
| `M.fmt_time(sec)` | `122-135` | `MM:SS` 或 `H:MM:SS`；`nil`/NaN/负数/`math.huge` → `"00:00"` |
| `M.decode_utf8(s, i)` | `141-167`（导出 `169`） | 返回 `codepoint, next_index, byte_len`；畸形序列退化为单字节消费 |
| `M.estimate_text_width(str, fs)` | `207-220` | 逐码点累加 `char_em * fs`（再乘 `theme.font_boost`，见 `198-204`） |
| `M.truncate(str, max_px, fs)` | `223-249` | 按像素预算截断并补 `"..."`，绝不切断多字节序列 |
| `M.round_rect_path(x,y,w,h,r)` | `257-295` | 圆角矩形路径，四角三次贝塞尔，`k = 0.55228475 * r`；`r ≤ 0.05` 退化为直角；`r` 自动夹到 `min(w,h)*0.5` |
| `M.circle_path(cx,cy,r)` | `298-310` | 四段贝塞尔圆 |

字宽校准（`char_em` `190-196`）：ASCII `0.48em`、东亚宽字符/Emoji `0.85em`、其它多字节 `0.78em`、Latin-1/西里尔/希腊 `0.50em`；宽字符判定见 `is_wide` `172-187`（含 `0x1F300-0x1F9FF` Emoji 与 `0x20000+` CJK 扩展）。

### 3. `Builder`（`316-655`）

`ass_draw.new()`（`319-321`）→ `{lines = {}, n = 0}`；`build()`（`336-338`）= `concat(lines, "\n")`；`count()`（`340`）；`raw(line)`（`332-334`）追加已成型事件。

| 方法 | 行 | 签名要点 |
| :--- | :---: | :--- |
| `rect` | `369-384` | `(x,y,w,h,color_bgr,alpha01,clip)`；`w/h` 负数自动翻正；`alpha ≤ 0` 直接跳过 |
| `round_rect` | `388-415` | `(x,y,w,h,r,color_bgr,alpha01,border_w,border_bgr,border_alpha01,clip)`；**填充与描边是两条独立事件**（`fill_tag` + `stroke_tag`），`a ≤ 0` 时只剩描边，`border_alpha01` 缺省继承 `a` |
| `circle` | `419-439` | 同上语义的圆形 |
| `pill` | `443-448` | 胶囊 = `round_rect` 且 `r = min(|w|,|h|)*0.5` |
| `line` | `531-553` | 用**闭合四边形**画线段（不用旋转标签，保持像素精确），法向半宽 `t*0.5` |
| `text` | `562-609` | `opts = {size, font, color, alpha, align, bold, shadow, clip, max_w, spacing, italic}` |
| `icon` | `628-655` | `(cx, cy, size, name, color_bgr, alpha01, icons_mod, clip)`；兼容省略 `icons_mod` 的调用（`629-634` 会把它识别为 clip） |
| `glass_fallback` | `459-525` | 见下节 |

`text` 的三个"非显然"细节：
1. **合成粗体抑制**（`573-575`）：`font` 匹配 `^HYQiHei` 或 `Medium$` 时强制 `\b0`，避免 libass 对专用字重面做假粗。
2. 垂直光学补偿（`585-590`）：`align ∈ {4,5,6}`（水平居中系）时 `py = y - size*0.028`。
3. 阴影固定为 `\4c&H000000&\4a&HB8&` + `\shad<opts.shadow|0.6>`；`max_w` 触发的截断使用**原始字号**而非 `font_boost` 后的字号（`580`）。

### 4. `glass_fallback` —— 为什么常规面板"没有不透明 ASS 底"（红线实现处）

签名 `(x, y, w, h, r, alpha01, state)`，`state` 只读 `w/h/ml/mr/mt/mb/gpu_glass_active`（`469-481`）。三分支：

| 分支 | 条件 | 行 | 输出 |
| :--- | :--- | :---: | :--- |
| ① GPU 玻璃不可用 | `state.gpu_glass_active == false` 或视频区退化（`vx2<=vx1+0.5` 等） | `487-490` | **整块** `round_rect(bg, 0.72*a, 1, rim, 0.24*a)`：`theme.glass_fallback_bg`(`1C1410`) 72% + 1px `glass_rim` 24% |
| ② 完全落在视频区内 | `x>=vx1-0.01 and y>=vy1-0.01 and x+w<=vx2+0.01 and y+h<=vy2+0.01` | `492-498` | **直接 `return self`，一条事件都不产生** —— 纯 GPU 玻璃，零 ASS 遮罩 |
| ③ 跨黑边 | 其余 | `500-522` | 把矩形与 4 条黑边（上/下/左/右）求交，逐条 `round_rect(..., clip = 交集)`，只有黑边里的像素被涂，视频区像素保持 GPU 折射 |

> 结论（也是硬性红线）：**常规面板（`s0`/`s1`/`s2`/`s3`/`s4`/`s6`/`s7`）永远走分支 ②，ASS 层不铺任何半透明黑底**；只有弹窗/菜单/Tooltip 才在外层另加极轻 `popVeil`（见 [00-INDEX](../00-INDEX.md) 第 1 条与各视图）。任何"顺手加个黑底让文字更清楚"的改动都会直接毁掉液态玻璃。
>
> 分支 ③ 用 `0.72*a` / `0.24*a` 的比例与分支 ① 相同，仅靠 `\clip` 限制范围；`bg`/`rim` 取自 `theme`（缺省 `1C1410` / `FFFFFF`，`483-484`）。

### 5. 依赖与兜底

`34-49`：先 `pcall(require,"core.theme")`，失败再 `require("theme")`，两者皆失败则用内置 `{font_ui="HarmonyOS Sans SC", text_primary="FFFFFF", glass_fallback_bg="1C1410", glass_rim="FFFFFF"}`（`43-49`）。`Builder:icon` 同理兜底加载 `core.icons`（`637-646`），拿不到就静默不画。
`alpha_hex` 在本文件（`103`）、`core/theme.lua`（`73`）、`core/icons.lua`（`380`）各有一份**独立实现**，改配色语义时三处必须同步。

---

## 二、`core/hit_test.lua` — 命中注册表

### 1. 数据结构（`7-13`）

```lua
hit = { regions = {},   -- 数组，逐次 append，绘制顺序 == 注册顺序
        by_id   = {},   -- hash 快查
        seq     = 0 }   -- 单调递增注册序号
```

`clear()`（`15-19`）三样全清 —— `main.lua` 每帧 `render_frame` 开头调用（`1678`），深睡清理时也调（`1791`），**因此命中表是"一次性、每帧重建"的**：视图必须在自己的 `render()` 里重新 `hit:add(...)`，绝不能跨帧持有 region。

### 2. `hit:add(id, x, y, w, h, opts)` → `region`（`21-62`）

| `region` 字段 | 来源 | 说明 |
| :--- | :--- | :--- |
| `id` `x` `y` `w` `h` | 入参 | 矩形为左上角 + 宽高（像素） |
| `z` | `opts.z or 0` | 层级；越大越优先 |
| `seq` | 自增 | 同 `z` 时后注册者胜 |
| `pill` | `opts.pill` | `true` → 自动胶囊 `{x,y,w,h, r = min(w,h)*0.5}`（`24-32`）；传 table → **原样使用**，可自定义 `r` 或比控件更小/更大的"液态胶囊" |
| `cursor` | `opts.cursor or "hand"` | 光标元数据 |
| `tooltip` | `opts.tooltip` | 非空字符串时，`main.lua:1627` 才考虑弹出玻璃 Tooltip |
| `data` | `opts.data` | 任意附加数据；`data.window_drag = true` 是拖窗区标记（`main.lua:1267`，`views/topbar.lua:626/640`） |
| 回调 | `opts.on_click` `on_down` `on_drag` `on_up` `on_wheel` `on_dbl` `on_rclick` | 全部可选，存在才被调用 |

`id ~= nil` 才写入 `by_id`（`58-60`）。重复 `id` 会覆盖 `by_id`，但 `regions` 中两条并存。

### 3. 裁决：`z` 优先，同 `z` 比 `seq`（`64-79` / `81-96`）

```lua
if mx >= r.x and mx <= (r.x + r.w) and my >= r.y and my <= (r.y + r.h) then
    if (not best) or (r.z > best.z) or (r.z == best.z and r.seq > best.seq) then best = r end
```

- `find(mx,my)`（`64-79`）：返回最高优先级的 region 或 `nil`；`mx/my` 为 `nil` 时直接 `nil`。
- `find_matching(mx,my,predicate)`（`81-96`）：同上规则，但只在满足谓词的 region 中裁决 —— `main.lua` 用它实现滚轮穿透（`1376-1400`：跳过没有 `on_wheel` 的上层控件，把滚轮交给下方的可滚动列表）。
- `get(id)`（`98-100`）、`contains_any(mx,my)`（`102-104`）。

**没有裁剪支持**：`hit_test` 不含任何 clip 语义，滚动视口裁剪**只在绘制侧**由 `ass_draw` 的 `\clip(...)` 完成。因此被滚动裁掉的可视列表项，如果仍注册了原始矩形，依然可被命中 —— 抽屉/播放列表必须在注册前把坐标收敛到视口内（必要时干脆不注册）。

### 4. 实际在用的 `z` 分层（对 `views/*.lua` 全量扫描所得）

| `z` | 归属 | 备注 |
| :--- | :--- | :--- |
| `5` | 最底层的全屏/背景级命中 | |
| `10 ~ 13` | 欢迎页卡片与按钮、顶栏拖窗空白区 | `main.lua:1339`：双击时 `z >= 10` 视为控件，不触发窗口行为 |
| `20` | 次级容器 | |
| `30 ~ 34` | 底栏控件、进度条/音量条、抽屉背景 | `dock_seek` / `dock_volume` / `dock_vol_slider` 在 `dock.lua:585/705/757` |
| `40 ~ 46` | 顶栏胶囊按钮、抽屉表头标签、抽屉内列表与滑块 | |
| `100` | 右键菜单卡片 | `views/context_menu.lua:285`：`z = 100 + level*10`（三级级联 `100/110/120`） |

判定阈值：菜单打开时点击 `z < 90` 仅关闭菜单并吞掉本次点击（`main.lua:1251`）。

---

## 三、`core/spring.lua` — 阻尼弹簧物理

### 1. 单条弹簧（`49-103`）

结构 `{ val, target, vel, stiffness, damping, eps }`，默认 `stiffness = 280`、`damping = 26`、`eps = 0.0025`（`17-19`）。

| API | 行 | 语义 |
| :--- | :---: | :--- |
| `M.new(initial, stiffness, damping)` | `49-59` | `val = target = initial`，`vel = 0` |
| `M.set(s, target)` | `61-65` | 仅改目标（带 `tonumber` 校验） |
| `M.snap(s, value)` | `67-73` | 瞬移：`val = target = value`、`vel = 0`（用于首帧/跳变场景） |
| `M.step(s, dt)` | `77-103` | 推进一步，`@return moving` |

积分器（`81-101`）：半隐式欧拉，`dt` 先夹到 **`0.001 .. 0.05`**（`81`，防卡帧炸开）；`dt > 0.02` 时**自动拆 2 个子步**（`88-89`）保持帧率无关；收敛判据：

```lua
if math.abs(s.val - s.target) < eps and math.abs(s.vel) < eps * 10 then
    s.val = s.target; s.vel = 0; return false
end
```

即 `|Δ| < 0.0025` 且 `|v| < 0.025` 时吸附到目标并**报告已静止** —— 这是 `main.lua` 帧循环降频/深睡的唯一"动画是否收敛"信号（`1772`、`1779-1785`）。

### 2. 命名弹簧库 `M.bank()`（`109-192`）

内部 `{ list = 名字→弹簧, order = 顺序数组, n = 计数 }`；`ensure`（`116-125`）在 `set/snap` 遇到未知名时按默认参数自动建弹簧并登记。

| 方法 | 行 | 语义 |
| :--- | :---: | :--- |
| `bank:add(name, init, stiffness, damping)` | `127-136` | 声明/重建；同名先登记者保留 `order` 位置 |
| `bank:set(name, target)` | `138-142` | 设目标 |
| `bank:snap(name, val)` | `144-148` | 瞬移 |
| `bank:get(name)` | `150-154` | 读当前 `val`；**未知名返回 `0`**（不报错，便于视图试读） |
| `bank:target(name)` | `156-160` | 读目标值 |
| `bank:spring(name)` | `162-164` | 取原始弹簧表（改 `stiffness` 等） |
| `bank:step_all(dt)` | `166-175` | 按 `order` 顺序推进全部，任一仍在动 → 返回 `true` |
| `bank:is_moving()` | `177-189` | 只查不改（不推进），判据同收敛函数 |

`main.lua:56-79` 用 `anim:add(...)` 声明 22 条弹簧；视图侧**不直接**调 `state.anim:get`，而是各自定义本地包装 `anim_get(state, name, default)`（`views/dock.lua:107`、`topbar.lua:105`、`drawer.lua:172`、`context_menu.lua:102`、`toast.lua:125`、`welcome.lua:225`，内部 `pcall(state.anim.get, state.anim, name)` + 缺省值），调用点如 `views/dock.lua:357`（`anim_get(state, "dock_y", 1)`）。视图**不得**自己 `step` 弹簧。

---

## 四、`core/theme.lua` — 设计令牌

### 1. 字体（`42-48`）

| 令牌 | 值 | 用途（注释原文） |
| :--- | :--- | :--- |
| `font_title` | `HYQiHeiX1-65W` | 主标题、视频名、区块标题、Toast 标题 |
| `font_editorial` | `HYQiHeiX1-55W` | 副标题、欢迎卡片、抽屉标签、播放列表标题 |
| `font_ui` | `HarmonyOS Sans SC` | 菜单、Tooltip、正文、轨道 |
| `font_medium` | `HarmonyOS Sans SC Medium` | 按钮、胶囊、徽标、快捷键、计时 |
| `font_display` | `HarmonyOS Sans SC Medium` | 数字与遥测 |
| `font_mono` | `HarmonyOS Sans SC Medium` | 技术读数 |
| `font_boost` | `1.20` | 全局字号放大系数（`ass_draw` 的 `effective_fs` 使用，夹到 `0.5..2.5`） |

字体文件实体在 `portable_config/fonts/`（`HYQiHeiX1-55W.otf`、`HYQiHeiX1-65W.otf`、`HarmonyOS_Sans_SC_{Regular,Medium,Bold}.ttf`）。名字必须与 `fontconfig` 解析出的家族名逐字一致，否则 libass 静默回退。

### 2. 颜色：**ASS `BBGGRR` 十六进制**（`102-122`）

```lua
M.text_primary = "FFFFFF"   -- #FFFFFF
M.accent       = "FFA84A"   -- #4AA8FF  ← 字面量是 BGR，注释才是 sRGB
```

| 令牌 | 存储值（BGR） | 实际 sRGB | 语义 |
| :--- | :--- | :--- | :--- |
| `text_primary` | `FFFFFF` | `#FFFFFF` | 纯白 |
| `text_secondary` | `F0E8E2` | `#E2E8F0` | 冷银 |
| `text_muted` | `D5C7BC` | `#BCC7D5` | 浅玻璃灰 |
| `accent` | `FFA84A` | `#4AA8FF` | 蓝宝石天蓝 |
| `accent_soft` | `FFCA7A` | `#7ACAFF` | 浅天蓝（tint/hover） |
| `accent_cyan` | `F0D85E` | `#5ED8F0` | 水色高光 |
| `danger` | `6B6BFF` | `#FF6B6B` | 珊瑚红 |
| `success` | `8AE66E` | `#6EE68A` | 薄荷绿 |
| `warning` | `5CC4FF` | `#FFC45C` | 琥珀 |
| `track_bg` / `track_cache` / `track_fill` | `FFFFFF` / `FFFFFF` / `FFA84A` | 白 / 白 / `#4AA8FF` | 轨道用白叠加（配 alpha `0.18` / `0.34`）+ accent 填充 |
| `glass_fallback_bg` | `1C1410` | `#10141C` | 深板岩，**仅黑边兜底** |
| `glass_rim` | `FFFFFF` | 白 | 1px 高光内缘 |
| `pill_active` `divider` `shadow` | `FFFFFF` `FFFFFF` `080604` | 白 白 `#040608` | 胶囊/haarline/投影墨色 |

相关工具：
- `M.rgb_to_bgr(hex)`（`57-69`）：接受 `#RRGGBB` / `RRGGBB` / `#RGB`，输出 6 位大写 `BBGGRR`；畸形输入 → `"FFFFFF"`。**从设计稿取色必须过这个函数**。
- `M.alpha_hex(0..1)`（`73-76`）：`1.0 → "00"`（不透明），与 `ass_draw` 同语义。

### 3. DPI 与缩放 `M.calc_scale(w, h, hidpi)`（`80-96`）

```
dpi   = clamp(hidpi or 1.0, 0.75, 3.0)
base  = dpi * 1.28
fit   = min(1.0, w / (740*base), h / (430*base));  fit = max(fit, 0.56)
scale = clamp(base * fit, 0.75, 3.4)
```

即：**正常窗口严格跟随 Windows DPI（×1.28 校准），只有窗口小于约 740×430×base 时才温和收缩（不低过 0.56），最终夹在 `0.75..3.4`**。`w/h` 非法时退 `1280×720`。`main.lua` 在 `refresh_dpi_scale()`（`629-637`）与 `display-hidpi-scale`/`osd-dimensions` 观察器中写入 `state.scale`。
> 文档不一致：函数头注释写 "calibrated by 1.22x"，代码实际是 `1.28`（`87`）。以实现为准。

### 4. `METRICS`（`128-159`）与 `metrics_scaled(scale)`（`163-176`）

1x 基准尺寸（视图一律 `metric(theme, "dock_h", 默认)` 之后乘 `state.scale`）：

| 分组 | 键值 |
| :--- | :--- |
| 底栏 | `dock_h 82`、`dock_r 27`、`dock_margin_b 18`、`dock_max_w 820` |
| 顶栏 | `top_h 42`、`top_r 21`、`top_margin_t 14`、`top_margin_x 18` |
| 抽屉 | `drawer_w 356`、`drawer_r 24`、`drawer_margin 14` |
| Toast | `toast_h 46`、`toast_r 23` |
| 菜单 | `menu_w 260`、`menu_r 16`、`menu_item_h 36` |
| 缩略图 | `thumb_w 228`、`thumb_h 128`、`thumb_r 15` |

`metrics_scaled(scale)` 返回副本，每项 `floor(v*s + 0.5)`（`167-174`；`if/else` 两分支算法相同，属冗余但无副作用）。视图若需要未取整的半径请自行处理，或直接用 `theme.metrics.*` 现算。

---

## 五、`core/icons.lua` — 矢量图标库

### 1. 坐标空间与渲染契约

- 每个图标定义在 **`0..24` 归一化 viewbox**（文件头 `1`），全部为闭合填充多边形/圆环（`\p1` 安全）。
- `icons.render(name, cx, cy, size, color_bgr, alpha01, clip)`（`423-455`）：
  - `cx, cy` 是**图标中心**，`size` 是 viewbox 外接方形边长（像素）；
  - 量化：`qx/qy/qs` 全部对齐到 `0.5px`（`429-431`），既省重绘又消除抖动；
  - `scale = qs / 24`、`ox = qx - qs*0.5`、`oy = qy - qs*0.5`（`441-443`），由 `transform_path`（`386-404`）按 `x,y` 交替施加；
  - 输出 `{\an7\pos(0,0)\bord0\shad0[\clip(...)]\1c&H<BGR>&\1a&H<AA>&\p1}<path>{\p0}`（`446`）；
  - 名字不存在 → 返回 `""`（`424-427`，**静默不画**，不报错）。
- 缓存：`get_tokens`（`358-378`）把 DEFS 字符串一次性 token 化（数字转 number）；`RENDER_CACHE`（`420-453`）按 `name|qx|qy|qs|color|alpha|clip` 缓存完整事件串，条目达 **320** 时整体清空（`448-451`）。
- 辅助：`icons.exists(name)`（`406-408`）、`icons.names()`（`410-417`，排序后返回）。
- 唯一调用入口是 `ass_draw` 的 `Builder:icon`（`ass_draw.lua:628-655`），它会把渲染出的多行串拆成多条独立事件；视图不要直接拼 `icons.render` 的返回值到 overlay（除 `raw()` 通道）。

### 2. 图元构造器（内部，`17-139`）

`poly`(17) · `rect`(25) · `rrect`(29，圆角 `k=0.55228475r`) · `rrect_ccw`(50，逆时针镂空，用于非零环绕成环) · `frame`(70，外 rrect + 内 rrect_ccw = 空心框) · `circle`(74，`ccw` 参数反转方向) · `ring`(95) · `bar`(100，端点内缩 `0.35*w` 的胶囊条) · `arc`(118，`steps` 段折线加厚圆弧，`0°=右，90°=下`) · `join`(137)。

### 3. 可用图标名（`DEFS`，共 **54** 个）

| 分类 | 名称 |
| :--- | :--- |
| 播放（`145-152`） | `play` `pause` `prev` `next` `rewind` `forward` `frame_prev` `frame_next` |
| 音量（`156-159`） | `vol_low` `vol_mid` `vol_high` `vol_mute` |
| 窗口（`162-180`） | `fullscreen` `fullscreen_exit` `mini` `pin` `pin_filled` `minimize` `maximize` `restore` `close` |
| 抽屉页签与媒体（`183-259`） | `playlist` `tracks` `video` `tools` `settings`（`203-215`，环形 + 8 齿）`subtitles` `audio` `speed` `camera` `gif` `ab_loop` `info` |
| 文件操作（`262-288`） | `folder` `file` `link` `trash` `refresh` `reset` |
| 循环模式（`291-312`） | `loop_off` `loop_all` `loop_one`（= `loop_all` + 竖线）`shuffle` |
| 几何/效果（`315-342`） | `aspect` `rotate` `flip_h` `wave` `music` |
| 微图标（`345-353`） | `check` `chevron_right` `chevron_down` `plus` `minus` `sparkles` |
| 界面导航（`281-292`，2026-12-12 新增） | `home`（`reset` 之后，屋顶 + 侧墙 + 门洞的单条闭合多边形，供右键菜单「回到主选单」使用） |

新增图标的唯一姿势：在 `DEFS` 里加一条（用上面的图元，坐标保持 `0..24`），不要碰 `render`/缓存逻辑；若图标是环/框，**必须**用 `frame`/`ring`/`rrect_ccw` 保证非零环绕正确镂空。

---

## 六、改动前的自检清单

1. 改了 `theme.metrics` 的任一项 → 必须同步检查 `views/` 里写死的兜底默认值（如 `views/dock.lua:382` 的 `820`、`390` 的 `84`、`398` 的 `20`）。
2. 改了配色 → 只加 `BBGGRR` 字面量并保留 sRGB 注释；任何 `#RRGGBB` 直填进 `\1c&H...&` 都会红蓝互换。
3. 新增面板 → 优先 `glass_fallback`（黑边兜底），**绝不**为了可读性加不透明底；玻璃槽位登记走 `state.slots[i] = {x,y,w,h,r,a}`。
4. 新增控件 → `hit:add` 时 `z` 必须落在第二节表格的区间体系内，并在 `opts` 里给 `pill`/`tooltip`，否则悬浮胶囊与玻璃 Tooltip 不会出现。
5. 新增动画 → 只往 `anim`（`main.lua:56-79`）加弹簧并配 `stiffness/damping`，收敛判据由 `core/spring.lua` 统一给出，不要自建计时器。
6. 新增图标 → 名字进 `DEFS` 后可用 `icons.exists` 自检；`ass_draw:icon` 对缺失名字是静默跳过，容易误判"没画出来"。
