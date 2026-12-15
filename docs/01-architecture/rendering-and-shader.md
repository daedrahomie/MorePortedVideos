# 液态玻璃着色器与渲染管线（L1）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[系统总体架构](overview.md) · [定制引擎 C 补丁](engine-patches.md) ｜ 相关实现：[services.md](../02-modules/services.md)

---

## 一、7 Pass 完整 GPU 渲染管线（v4）

着色器源文件位于 [portable_config/shaders/liquid_glass.glsl](../../portable_config/shaders/liquid_glass.glsl)（共 781 行，7 个 Pass，0 错误 0 警告）。配合 `mpv.conf` 的 `vo=gpu-next`、`gpu-api=d3d11`、`keepaspect=no`、`blend-subtitles=yes` 与定制 `libplacebo`，每帧严格按以下顺序执行：

| 顺序 | 阶段 / Pass | Hook 声明 | 输入 / 输出 | 职责说明 |
| :---: | :--- | :--- | :--- | :--- |
| 1 | **Pass 0** | `//!HOOK OUTPUT` | `HOOKED` → 直接写回 `OUTPUT` | ① 播放模式（`u_idle < 0.005`）：当窗口与视频宽高比不一致（`u_vid_w/h != 1`）时，在全窗口 `keepaspect=no` 画布上用 4-tap 抗锯齿把视频重盒至精确比例并填充纯黑边；② 空闲模式（`u_idle >= 0.005`）：渲染随鼠标与音频脉动响应的 Spatial Fluid Aurora 流动极光。 |
| 2 | **原生字幕层** | *(C 层 `renderer.c`)* | `image->overlays` → `sub_fbo` | 将全部 `OSDTYPE_SUB` + `OSDTYPE_SUB2`（SRT、`\pos`/卡拉 OK ASS、PGS、VobSub）按全窗口无畸变坐标原样叠加在已校幅画面及黑边区之上。 |
| 3 | **Pass 0b** | `//!HOOK POSTSUB` | `HOOKED` → `//!SAVE LG_SCENE` | 捕获「校幅视频/黑边/极光 + 100% 未改动字幕」作为液态玻璃采样底图 `LG_SCENE`。 |
| 4 | **Pass 1** | `//!HOOK POSTSUB` | `LG_SCENE` → `LG_BOX` (`1/4` 分辨率) | **磨砂预滤波**：每个 1/4 输出纹素覆盖 4×4 场景纹素，用 **4 个半像素角点的双线性采样做精确盒式平均**，把高频细节在降采样前抹掉（消除 v3 单点下采样造成的砂砾感）。 |
| 5 | **Pass 2** | `//!HOOK POSTSUB` | `LG_BOX` → `LG_FINE_H` (`1/4` 分辨率) | **水平 7 抽头归一化高斯**（σ = 2.2R，**半径固定** `R = 1.25 × u_dpi`——`u_blur_str` 已改作压花强度，磨砂本身是稳定材质属性）；`anyGlass < 0.002` 早退。 |
| 6 | **Pass 3** | `//!HOOK POSTSUB` | `LG_FINE_H` → `LG_BLUR_FINE` (`1/4` 分辨率) | **垂直 7 抽头高斯**，半径与 Pass 2 **完全相同**（v3 用 1.8 : 1.15 的各向异性半径，会把磨砂抹出方向性拖影）；`anyGlass < 0.002` 早退。 |
| 7 | **Pass 4** | `//!HOOK POSTSUB` | `LG_BLUR_FINE` → `LG_BLUR_SOFT` (`1/8` 分辨率) | 深层磨砂：2× 下采样落在精确 2×2 盒上（单个居中双线性），再做 **3×3 tent**（中心 0.25 / 边 0.125 / 角 0.0625，v3 是 4 角十字，留对角条纹）；`anyGlass < 0.002` 早退。 |
| 8 | **Pass 5** | `//!HOOK POSTSUB` | `LG_SCENE` + `LG_BLUR_FINE` + `LG_BLUR_SOFT` → 终输出 | 对 11 个玻璃槽位执行 AABB 剔除、解析圆角矩形 SDF 与精确单位梯度、Apple iOS 26 凸面超椭圆厚晶折射（Snell 定律 + RGB 色散 + 内部焦散 + 对角双高光边 + 光标流光 + 悬浮液滴 `hv_*`）；`sampleClarity()` 里叠加**蚀刻散射**（见 §三.2）。 |
| 9 | **顶层 UI** | *(C 层 `renderer.c`)* | `target->overlays` → swapchain | 将 `ov_base (z=1)`、`ov_pop (z=2)`、`ov_menu (z=3)` 及 `overlay-add` 缩略图锐利绘制在最顶层。 |

> **关键设计意义**：因为 `Pass 0` 在字幕之前完成 21:9/4:3 黑边重排，字幕不仅**不会被压扁变形**，还能自然显示在上下黑边区域中，同时被 `POSTSUB` 阶段的底栏/抽屉/菜单液态玻璃真实折射与霜化！

> **v4 → v5 方格压花（2026-12-12，原「毛玻璃模糊」滑块改造）**：磨砂半径改为固定值，滑块的 `u_blur_str` 改控 `sampleEmbossed()` 的双方格压花；当前参数契约共 92 个（2026-12-15 音频迭代未改动着色器）。

> **v3 → v4 磨砂重做（2026-12-12，实机反馈“毛玻璃不自然”）**：新增预滤波 Pass、高斯改 7 抽头且各向同性、深层磨砂改 tent、`sampleClarity()` 增加散射去饱和。原始 v3 与当前 v4 均存档在 `portable_config/shaders/backups/`，回退命令见该目录 `README.txt`。当前参数契约共 92 个 `//!PARAM`（音频迭代未改动着色器）。

---

## 二、92 个 `//!PARAM` 参数契约（与 `shader_bridge.lua` 严格 1:1 对齐）

[services/shader_bridge.lua](../../portable_config/scripts/liquid_glass_ui/services/shader_bridge.lua) 通过 `glsl-shader-opts` 推送精确 92 个浮点参数。**注意：`libplacebo` 会静默忽略未知参数名，修改任何参数名必须同步改动 `.glsl` 与 `shader_bridge.lua` 两端！**

### 1. 全局参数（14 个）
| 参数名 | 默认值 | 语义与范围 |
| :--- | :---: | :--- |
| `u_time` | `0.0` | 连续时钟（驱动空闲极光流动） |
| `u_idle` | `0.0` | 空闲极光混合权重（`0.0` 播放视频 ~ `1.0` 极光欢迎页） |
| `u_audio` | `0.0` | 音频能量脉动系数 |
| `u_blur_str` | `1.0` | **方格压花强度**（0 = 关闭压花=纯磨砂；UI `[0, 1.8]` → `emb01 = v/1.8`） |
| `u_refract_str` | `1.0` | iOS 26 光学折射与色散强度（着色器内 clamp `[0.0, 2.0]`） |
| `u_glass_opacity` | `0.85` | 全局统一玻璃不透明度（着色器内 clamp `[0.15, 1.0]`） |
| `u_mx`, `u_my` | `-1000.0` | 光标窗口像素坐标（驱动光标高光与极光视差；`<-500` 表示无效） |
| `u_smin_k` | `16.0` | 顶栏双胶囊（`s1`/`s2`）平滑融合半径（`sminPoly`） |
| `u_dpi` | `1.0` | DPI 缩放系数（着色器内 clamp `[0.75, 2.5]`） |
| `u_vid_x`, `u_vid_y`, `u_vid_w`, `u_vid_h` | `0,0,1,1` | 归一化视频内容矩形（供 Pass 0 在 `keepaspect=no` 下无畸变重盒） |

### 2. 交互液滴悬浮胶囊（6 个）
`hv_x`, `hv_y`, `hv_w`, `hv_h`, `hv_r`, `hv_a`：在 `allowHoverPill=true` 的面板上叠加随光标丝滑跟踪的液态高亮水滴胶囊。

### 2b. 主播放凸透镜按钮（6 个）
`pb_x`, `pb_y`, `pb_r`, `pb_a`, `pb_hov`, `pb_press`：底栏主播放/暂停按钮的玻璃凸透镜位置、尺寸、显隐与悬停/按下弹簧；不计入 11 个槽位。14 全局 + 6 悬停 + 6 主播放 + 66 槽位 = 92 个 `//!PARAM`。

### 3. 11 个玻璃槽位（`s0`–`s10`，每槽 6 参数 `x, y, w, h, r, a`，共 66 个）
渲染按 Layer A → G 顺序由下而上叠加：

| 槽位 | 渲染层 | 归属视图 | `allowHoverPill` | `assVeil` 光学参数 | 说明 |
| :---: | :---: | :--- | :---: | :---: | :--- |
| `s1`, `s2` | Layer A | `views/topbar.lua` | `true` | **`0.0`** | 顶栏左标题胶囊与右控窗胶囊（靠近时 `sminPoly` 液态融合） |
| `s0` | Layer B | `views/dock.lua` | `true` | **`0.0`** | 底部悬浮主控岛 |
| `s7` | Layer B | `views/welcome.lua` | `true` | **`0.0`** | 极光欢迎卡片 / 纯音频舞台卡 |
| `s3` | Layer C | `views/drawer.lua` | `true` | **`0.0`** | 右侧液态玻璃抽屉（5 标签：列表/轨道/画面/工具/音频） |
| `s6` | Layer D | `views/dock.lua` | `false` | **`0.0`** | 进度条悬停缩略图预览玻璃框 |
| `s4` | Layer E | `views/toast.lua` | `false` | **`0.0`** | 顶部状态提示 HUD 胶囊 |
| `s5` | Layer F | `views/context_menu.lua` | `true` | `popVeil * s5_a` | 右键一级主菜单 |
| `s9` | Layer F | `views/context_menu.lua` | `true` | `popVeil * s9_a` | 右键二级级联子菜单 |
| `s10` | Layer F | `views/context_menu.lua` | `true` | `popVeil * s10_a` | 右键三级级联子菜单 |
| `s8` | Layer G | `views/tooltip.lua` | `false` | `popVeil * s8_a` | 最顶层悬浮说明胶囊 |

---

## 三、光学质感红线（修改着色器时必守）

1. **统一透光代数恒等式**（`liquid_glass.glsl` 第 548–554 行）：
   - `opT = clamp((clamp(u_glass_opacity, 0.15, 1.0) - 0.15) / 0.85, 0.0, 1.0)`
   - `popVeil = 0.04 + 0.28 * opT`（仅用于 `s5`/`s9`/`s10`/`s8`，与对应视图 ASS 轻补偿精确抵消，保证菜单与普通面板在任意滑块值下具有一致的透光度）。
   - `gpuTint = clamp((targetTint - veil) / max(1.0 - veil, 0.20), 0.0, 0.86)`，着色底色为午夜蓝灰 `vec3(0.055, 0.078, 0.135)`。
2. **厚晶凸面边缘光学**：采用四次超椭圆高度函数 $h(x) = (1 - (1 - x)^4)^{1/4}$、双对角高光边（`lightTL` / `lightBR`）、边缘晶莹度渐进窗口（`bevelClarity`）和 RGB 三通道 Snell 折射色散。**切勿随意削平边缘梯度或用实心深色盖住玻璃体**。
3. **磨砂体只做散射，不做增饱和**（v4 起）：
   - `sampleClarity()` 在取到 blur 结果后按 frost 量做 `mix(c, vec3(luma), 0.34 * f)` 去饱和 + `+vec3(0.012, 0.013, 0.016) * f` 极轻微提亮 —— 这是真实蚀刻玻璃的“发雾”来源。
   - 面板本体的 `adjustSat()` 系数改为 `1.0 + 0.22 * refrK * bevelClarity`，**只在晶体倒角（`bevelClarity → 1`）加饱和**。曾经是全屏恒定 `1.15 + 0.20refrK`，把上一步的去饱和又拉回来，面板遂读作“高清糊片”。
   - 磨砂半径必须**水平/垂直同值**（固定 `R = 1.25 × u_dpi`）；不同值会让磨砂出现方向性拖影。
5. **方格压花（双方格压花玻璃）**：`sampleEmbossed()` 把背景按 `cellPx = mix(56,40,emb01) × u_dpi` 划成方格，每格用
   `n = grad[cos(2πfx)cos(2πfy)]` 的枕形法线（脊线落在格缝与格中线 → 双方格），法线同时做两件事：
   ① **位移采样** `uv + n × ampPx × invSize`，`ampPx = cellPx × 0.085 × embEff × (0.30+0.70·refrK/1.8)`——**峰值位移必须 < 约 0.1 格**，否则采样映射自交，边缘出现锯齿折痕（实测 0.15 格就会翻折）；
   ② **不叠加任何浮雕/格缝高光**（2026-12-12 定稿）：`sampleEmbossed()` 只剩一句 `return sampleClarity(uv + n × ampPx × invSize, frost)`，函数里已无 `relief` / `glint` / `dSeam` / `dRib`。格线哪怕只加 2~5% 亮度，实机都会读成一格格“小方块”，所以格子的存在感只由**逐格位移造成的画面错位**与**格缝处的连续性断裂**表达。
   ③ **强度包络（0–50% 整体淡出，0% = 彻底关闭）**：`embMix = smoothstep(0, 0.5, emb01)`、`embEff = emb01 × embMix`；位移幅度、柔焦削减（`pixelFrost` 与 `coreFrost` 的削减项）统一改用 `embEff`，并且 **`pixelFrost` 最后再整体乘 `embMix`** —— 磨砂扩散半径是固定材质属性，不乘这一步的话滑块到 0% 会"格子没了但画面照样糊"。于是滑块 0–50% 的效果整体淡出，到 0% 时与纯磨砂玻璃逐像素一致（不会出现"只是变清楚却没有格子"的中间态）；50–100% 因 `embMix ≡ 1`，表现与之前完全相同。包络只乘在压花自己的项上，玻璃不透明度（`opT`）与光学折射强度（`refrK`）的曲线不受影响。
   面板边缘最后 10px 用 `rimFade` 把压花淡出（否则面板轮廓会被位移啃出波浪）。压花越强柔焦越少（`pixelFrost = coreFrost × (1-sharpFactor) × (1 - 0.40·embMask) × embMix`，`coreFrost` 另乘 `1 - 0.18·embEff`）——**压花玻璃是通透+局部扭曲，不是磨砂**。滑块 0% 时 `embMix = 0` ⇒ `pixelFrost = 0` ⇒ `sampleClarity(uv, 0)` 直接取锐利底图 `LG_SCENE`（不再混入 1/4 分辨率模糊层），同时 `embMask ≤ 0.002` 让 `sampleGlass()` 退回 `sampleClarity()`，所以 0% 是"这个效果完全停止工作"：既不压花、也不磨砂，画面与面板外一样锐利。
   **磨砂扩散总开关**：`pixelFrost` 表达式末尾的 `LG_FROST_MUL`（函数内 `const float`）。2026-12-12 试看时置 `0.0` —— 任何滑块值下都不再混入模糊层，面板直接采样 `LG_SCENE`，只保留色调/晶体折射/压花；改回 `1.0` 即恢复原磨砂观感，其余逻辑无需改动。
4. **新增槽位流程**：如需扩展至 `s11+`，必须同步更新：① `liquid_glass.glsl` 顶部 `//!PARAM`、Passes 1–4 的 `anyGlass`、Pass 5 `totalA` 及叠加层；② `services/shader_bridge.lua` 的 `SLOT_COUNT`。
