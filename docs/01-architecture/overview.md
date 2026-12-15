# 系统总体架构与数据流（L1）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[定制引擎 C 补丁](engine-patches.md) · [液态玻璃着色器与渲染管线](rendering-and-shader.md) · [音频引擎与高保真链路](audio-engine.md)

---

## 一、四层系统架构

LiquidGlass-MPV 将「视频解码与色彩管理」「物理光学玻璃渲染」「矢量 UI 与交互状态」「Windows 原生系统能力」清晰解耦为四层：

```mermaid
flowchart TD
    subgraph L4["Layer 4: 原生系统与外部工具层"]
        Win32["Win32 API via LuaJIT FFI<br/>(异步拖窗 SetWindowPos 0x4015 / 光标 / 置顶)"]
        Dialog["lg-dialog.exe + PS 回退<br/>(媒体/字幕/目录/URL/列表/.feq 弹窗)"]
        Settings["lg-settings.exe<br/>(93 项高级设置窗口 via JSON-IPC)"]
        Reg["mpv-register.bat<br/>(完整性修复、解除下载锁 & 文件关联)"]
    end

    subgraph L3["Layer 3: Lua UI 引擎层 (portable_config/scripts/liquid_glass_ui/)"]
        Main["main.lua<br/>(唯一入口 / state / 120Hz↔20Hz 帧循环 / 事件总线)"]
        Core["core/<br/>(ass_draw / hit_test / spring / theme / icons)"]
        Svc["services/<br/>(audio_engine / audio_presets / shader_bridge / playlist_manager / mpv_menu /<br/>media_actions / dialogs / thumbnails / 网页与彩蛋服务)"]
        Views["views/<br/>(topbar / dock / drawer / context_menu / welcome / toast / tooltip)"]
        Main --> Views
        Main --> Svc
        Views --> Core
        Svc --> Core
        Svc -->|"state.audio_status（只读供 UI）"| Views
    end

    subgraph L2["Layer 2: 定制 GPU 渲染管线 (vo=gpu-next / D3D11)"]
        Pass0["Pass 0: //!HOOK OUTPUT<br/>(21:9/4:3 重盒校幅 OR 极光欢迎背景)"]
        Subs["原生字幕叠加 (image->overlays)<br/>OSDTYPE_SUB + OSDTYPE_SUB2 (零改动)"]
        PostSub["Pass 0b~4: //!HOOK POSTSUB<br/>(捕获场景+字幕 → 降采样模糊 → Snell 折射液态玻璃)"]
        OSD["最顶层 UI 叠加 (target->overlays)<br/>ov_base(z=1) < ov_pop(z=2) < ov_menu(z=3) + 缩略图"]
        Pass0 --> Subs --> PostSub --> OSD
    end

    subgraph L1["Layer 1: 定制 mpv v0.42.0 + 静态 libplacebo v7.416.0"]
        MPV["mpv.exe / mpv.com<br/>(Win32 SxS runtime/ 124 DLLs + FFmpeg 9.1 + libass + LuaJIT)"]
    end

    Main <-->|"属性观察 / script-message / glsl-shader-opts"| MPV
    Svc -->|"audio-device / audio-exclusive / af / replaygain / SoXR / lavfi-complex"| MPV
    Main -->|"osd-overlay (ASS)"| OSD
        Svc -->|"92 个 //!PARAM"| PostSub
    Main <--> Win32
    Svc <--> Dialog
    Svc <--> Settings
```

---

## 二、为什么不会出现「字幕压住 UI」或「玻璃变黑盒」

在未修改的开源 `mpv`（`vo=gpu-next`）中，`libplacebo` 会在执行全部 `//!HOOK OUTPUT` 着色器**之后**才绘制字幕，导致传统方案陷入两难：要么在 ASS 层铺实心黑框（彻底毁掉液态玻璃折射），要么挪动/隐藏字幕（破坏特效 ASS 结构）。

本项目通过 **C 源码级 `POSTSUB` 管线改造** 从根上打破这一限制（详见 [定制引擎 C 补丁](engine-patches.md) 与 [渲染管线](rendering-and-shader.md)）：

1. `mpv.conf` 开启 `blend-subtitles=yes`，使 `mpv` 在 C 层自动把 **全部字幕**（`OSD_DRAW_SUB_ONLY`：SRT、`\pos` 特效 ASS、PGS、VobSub）放入 `image->overlays`，而把 **全部 Lua UI**（`OSD_DRAW_OSD_ONLY`：`ov_base`/`ov_pop`/`ov_menu`）放入 `target->overlays`。
2. 定制 `libplacebo` 在 `Pass 0 (OUTPUT)` 完成画幅重排后，立刻将 `image->overlays` 原样渲染到中间 FBO，再触发 `PL_HOOK_POST_SUB` 执行液态玻璃模糊与折射。
3. 最后 `libplacebo` 将 `target->overlays` 锐利绘制到最顶层 swapchain。

最终视觉层次严格为：**视频画面（已校幅+黑边） < 100% 未改动字幕 < 纯透折射液态玻璃 < 锐利 UI 文字与图标**。

---

## 三、UI 渲染栈、命中裁决与帧循环

### 1. 三层独立 ASS Overlay 叠加栈
在 `main.lua` 中创建三个独立的 `ass-events` 叠加层，严格按 `z` 值从低到高提交给 `target->overlays`，且各自做字符串去重缓存（`last_base_data` / `last_pop_data` / `last_menu_data`），无变化不重发：

| Overlay 实例 | `z` 值 | 绘制内容 | 对应 GPU 玻璃槽位 |
| :--- | :---: | :--- | :--- |
| `ov_base` | `1` | 欢迎页/音频舞台 (`welcome`)、顶栏 (`topbar`)、底栏 (`dock`) | `s7`、`s1`/`s2`、`s0`/`s6` |
| `ov_pop` | `2` | 右侧液态玻璃抽屉 (`drawer`)、状态提示 (`toast`) | `s3`、`s4` |
| `ov_menu` | `3` | 三层级联右键菜单 (`context_menu`)、悬浮说明 (`tooltip`) | `s5`/`s9`/`s10`、`s8` |

> 缩略图预览位图通过 mpv 原生 `overlay-add` 绘制在 `s6` 玻璃框之内，由 `services/thumbnails.lua` 独立管理生命周期。

### 2. 命中测试（Hit-Test）优先级分层
每帧渲染时各视图向 `core/hit_test.lua` 注册矩形命中区，裁决规则为 **先比 `z`（大者优先），同 `z` 比注册顺序 `seq`（后者优先）**：

| 典型 `z` 区间 | 所属层级 |
| :--- | :--- |
| `10 ~ 25` | 欢迎页卡片与按钮、顶栏拖窗空白区 |
| `30 ~ 35` | 底栏控件、进度条/音量条、抽屉背景 (`drawer_bg z=30`) |
| `40 ~ 46` | 顶栏胶囊按钮 (`z=40`)、抽屉表头标签 (`z=42`)、抽屉内部列表与滑块（受滚动视口裁剪） |
| `95 ~ 120` | 右键菜单遮罩与三级级联条目（菜单打开时点击 `z < 90` 区域仅关闭菜单并吞掉本次点击） |

### 3. 自适应双速帧循环与异步拖窗
- **活跃态（120Hz，`1/120s`）**：弹簧动画未收敛、鼠标交互、抽屉/菜单展开或有 `dirty` 标记时运行；每帧推进弹簧 → 构建 3 层 ASS + 命中表 → 通过 `shader_bridge.push()` 推送 92 个着色器参数。
- **休眠态（20Hz，`0.05s`）**：全动画静止且 UI 稳定/隐藏后自动降频，视频全屏纯播放时 GPU 玻璃 Pass 走 `anyGlass < 0.002` 早退路径，CPU 与 GPU 额外开销接近于零。
- **无卡顿异步拖窗**：`mpv.conf` 设 `window-dragging=no` 防止原生拖窗抢占滑块；空白区或顶栏拖动由 `main.lua` 调用 LuaJIT FFI `SetWindowPos(..., 0x4015)`（`SWP_ASYNCWINDOWPOS`）驱动，避免 Lua 线程同步等待 D3D11 渲染线程，并在极光欢迎页拖动期间自动暂停 60fps `av://lavfi` 虚拟源、松手立即恢复。

---

## 四、空闲极光模式与播放态切换

- 无媒体启动或播放列表清空时，`main.lua` 调用 `enter_idle_aurora()` 加载 `av://lavfi:color=c=black:s=64x36:r=60` 轻量虚拟视频流（仅 64×36，供 `vo=gpu-next` 持续产出 60fps 帧以驱动 GPU 极光着色器与欢迎页玻璃折射）。
- 一旦加载真实媒体，`strip_aurora_from_playlist()` 自动从队列中剔除虚拟极光 URI；右键菜单 `mpv_menu.lua` 与播放列表管理器 `playlist_manager.lua` 均对极光 URI 做过滤，确保绝不暴露给用户。

---

## 五、音频子系统与 UI 入口（2026-12-15 音频迭代）

音频链路与视频渲染解耦，但共享同一条 mpv 播放时钟和 Lua 状态：

1. **解码与输入**：mpv/FFmpeg 解复用并解码媒体（含 `.flac/.ape/.wav/.wv/.m4a/.aiff/.tak/.tta/.dsf/.dff/.mka` 等），解码后的源参数经 `audio-params` / `track-list` 进入引擎遥测；`.cue` 作为容器由 mpv 解析为单个播放列表条目，`TRACK` 显示为 chapters，目录便利扫描隐藏其引用的底层音频以避免重复入列。
2. **DSP**：按冻结顺序 `ReplayGain（mpv） → 外部既有 AF（不触碰） → @lg_eq → @lg_crossfeed → @lg_limiter`；引擎只按自有标签签名重建三个 `@lg_*` 标签。`audio_presets.lua` 提供 20 个预设和 18 点 `.feq` 解析，`firequalizer` 是 FIR 近似，不是 foobar SuperEQ 的逐样本复刻。
3. **输出与状态机**：`services/audio_engine.lua` 通过 `audio-device` / `audio-exclusive` / `audio-swresample-o` / `audio-samplerate` / `audio-format` 等属性驱动 WASAPI。普通视频/空闲只保存偏好；纯音频常规模式应用 EQ 等 DSP；Bit-Perfect 仅在纯音频且独占初始化完成时生效，进入时快照 `video-sync`/音量等并旁路自有 DSP，失败则恢复并降级为共享输出。`Accepted` 候选需经过约 0.35 s 静默窗口并以真实 `current-ao`/`audio-out-params` 存活确认；AO 初始化失败导致文件被结束时，引擎恢复目标后按原位置重新载入媒体。共享 WASAPI 通常跟随端点混音格式，目标采样率/格式的强制只在端点支持时如实生效；`BIT-PERFECT` 还要求实际输出采样率、声道数与 PCM 容器格式与源一致，否则显示“Bit-Perfect 未满足”。
4. **UI 与舞台帧**：右侧抽屉追加第 5 个页签“音频”（0-based `audio=4`），`F9` 直达；顶栏和音频舞台只读 `state.audio_status`，只有独占确认后才显示 `WASAPI EXC`，只有严格 `bitperfect_verified` 后才显示 `BIT-PERFECT`。纯音频且未开频谱时，`main.lua` 通过 `lavfi-complex` 挂载 64×36 的音频同步 `showwaves` 舞台帧图（`[lgbg]` 标记，`[ao]` 为 asplit Bit-Perfect），让 OUTPUT 着色器在真实帧上绘制极光、玻璃获得可折射的场景；`welcome_alpha=1` 使舞台稳态可见。
5. **频谱与所有权隔离**：`lavfi-complex` 的 UI 侧由 `main.sync_tracks()`/路径观察器（舞台帧图挂载与清理）和 `media_actions`（`toggle_audio_viz` 换成 `showspectrum`，关闭时恢复舞台帧图或清空）管理；切音轨前先释放绑定旧 `[aidN]` 的舞台图。`audio_engine` 仅观察该属性用于遥测/快照，不清除、不重写、不重建。Bit-Perfect 生效时音量/静音动作由 `media_actions` 锁定并 Toast，不改实际属性。
6. **持久化**：`lg_ui_prefs.json` 的旧 5 个 UI 字段与 `audio` 子对象并存；两套保存均按读改写合并，不丢对方的顶层成员与其它顶层未知字段。详见 [音频引擎与高保真链路](audio-engine.md)、[冻结契约](../03-operations/audio-design-contract.md) 与 [核心业务服务](../02-modules/services.md)。

完整状态机、foobar2000 能力对照（含 ASIO、原生 DSD/DoP、加密 SACD ISO、ESLyric、封面/LRC 等边界）、故障排查与推荐用法见 [音频引擎与高保真链路](audio-engine.md)。
