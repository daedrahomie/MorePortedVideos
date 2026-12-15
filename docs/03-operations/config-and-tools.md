# 配置、外部工具与本地代码签名（L3 运维）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 上游架构：[系统总体架构与数据流](../01-architecture/overview.md) ｜ 同级文档：[验证手册与历史踩坑避雷](verification-and-handoff.md) · [定制引擎 C 补丁](../01-architecture/engine-patches.md)

**本文所有键名、路径、开关、指纹均来自对磁盘文件的实际读取与 `Get-AuthenticodeSignature` 实测**（实测环境：`LiquidGlass-MPV/` 工作区，`mpv v0.42.0` / `libplacebo v7.416.0` / `FFmpeg 9.1`；配置与音频章节已按 2026-12-15 音频迭代更新）。

---

## 一、核心 mpv 配置 `portable_config/mpv.conf`（93 行）

`mpv.conf` 是整条渲染与 UI 管线的**唯一定义源**。以下按文件内分组说明每个关键键的作用，以及**改动它会以何种方式破坏 UI 或管线**。

### 1.1 GPU 渲染与视频管线

| 键 | 实测值 | 作用与不可破坏原因 |
| :--- | :--- | :--- |
| `vo` | `gpu-next` | 唯一支持 `//!HOOK POSTSUB` 与 `glsl-shader` 多 Pass 的输出驱动。**改回 `gpu`/`gpu-next` 以外** → 液态玻璃着色器整段失效，`blend-subtitles` 语义变化，UI 直接消失（只剩黑色视频）。 |
| `gpu-api` / `gpu-context` | `d3d11` / `d3d11` | 与 `hwdec=auto-safe`（D3D11VA）同栈，零拷贝硬解 + 10-bit/HDR。改成 `opengl`/`vulkan` → 失去 D3D11VA 零拷贝，掉帧且 `d3d11-output-csp` 失效，HDR 色调映射错乱。 |
| `hwdec` / `hwdec-codecs` | `auto-safe` / `all` | 硬解回退策略。改成 `auto` 会在部分驱动上触发已知崩溃；关掉硬解 → 4K HEVC 软解吃满 CPU，120Hz UI 定时器被饿死导致动画抖动。 |
| `d3d11-output-csp` | `auto` | 输出色彩空间自动协商（HDR/SDR 切换正确性）。 |
| `glsl-shader` | `~~/shaders/liquid_glass.glsl` | 单一 7 Pass 着色器（27,318 字节）：`//!HOOK OUTPUT` 负责 21:9/4:3 重盒与极光欢迎背景，`//!HOOK POSTSUB` 负责玻璃折射。**删掉该行 = 液态玻璃与极光全灭**；改成绝对路径则破坏绿色便携。 |
| `script-opts` | `ytdl_hook:try_ytdl_first=yes` | 网页源先交给 yt-dlp 解析；不加这行时页面 URL 直连失败会导致打开后什么都不播。本地文件与 av:// 流不受影响。 |

### 1.2 无边框现代窗口与自绘 UI

```ini
border=yes
title-bar=no
osc=no
osd-bar=no
window-dragging=no
keepaspect=no
```

| 键 | 为什么必须是这个值 |
| :--- | :--- |
| `border=yes` + `title-bar=no` | **组合语义**：保留 DWM 原生调整边框与 Win11 亚克力/圆角阴影，但去掉系统标题栏。单独把 `border` 改 `no` → 失去系统 resize 边框与 Win11 圆角，窗口变成硬直角且不能拖动边缘缩放。 |
| `osc=no` | 关闭内置 OSC。**开启会与 Lua ASS 叠加层争夺同一绘制区与鼠标命中**，出现双进度条、点击穿透错乱。 |
| `window-dragging=no` | 关闭 mpv 内建拖动。若改回 `yes`，mpv 原生拖动会**抢走滑块/进度条的按下事件**，滑动条一拖就变拖窗；现行方案由 `main.lua` 经 LuaJIT FFI `SetWindowPos(..., 0x4015)`（含 `SWP_ASYNCWINDOWPOS`）以 120Hz 异步拖窗接管。 |
| `keepaspect=no` | 解除「窗口宽高比必须等于视频宽高比」约束。改回 `yes` → 无边框 UI 外壳被强制拉成视频比例，顶栏/底栏/抽屉布局全部错位。 |
| `hidpi-window-scale=yes` | 允许系统 DPI 缩放；`main.lua` 在启动 0.15s / 0.40s 两次 `refresh_dpi_scale()` 重算命中坐标。 |
| `keep-open=yes` / `idle=yes` / `force-window=yes` | 空载也保留窗口与 UI；无文件启动时 `main.lua` 自动进入极光欢迎页（`av://lavfi:color=c=black:s=64x36:r=60`）。 |
| `autofit-larger=88%x88%` / `autofit-smaller=56%x56%` / `geometry=50%:50%` / `snap-window=yes` | 首帧窗口尺寸与居中策略；改小会让抽屉/播放列表在 1080p 下被裁切。 |
| `cursor-autohide=1800` | 与 `lg_ui_prefs.json` 的 `ui_autohide_sec=1.80` 对齐（Lua 会按该值 `set cursor-autohide`，单位换算 `sec*1000`）。 |

### 1.3 字体目录与便携字体

```ini
osd-fonts-dir=~~/fonts
sub-fonts-dir=~~/fonts
osd-font='HarmonyOS Sans SC'
```

* `osd-fonts-dir` / `sub-fonts-dir` 指向 `portable_config/fonts`，使 OSD 与字幕**只依赖随包字体**，不依赖系统安装 → 纯净 `PATH` 下依然一致。
* `osd-font` / `sub-font` 的家族名必须与 `portable_config/fonts/HarmonyOS_Sans_SC_*.ttf` 内部 family 严格一致（`HarmonyOS Sans SC`），字体名拼错会静默回退到 fontconfig 默认字体，导致中文字形错位与 UI 字宽溢出。
* 删除这两行 → OSD 走系统 fontconfig，笔画与设计稿不符。

### 1.4 播放质量与帧同步

| 键 | 值 | 说明 |
| :--- | :--- | :--- |
| `video-sync` | `display-resample` | 帧率与刷新率重采样对齐，120/240Hz 下 UI 动画不撕裂。 |
| `tscale` | `oversample` | 配合上者做平滑时基插值。 |
| `save-position-on-quit` | `yes` | 与 `watch-later-directory=~~/watch_later` 联动，生成 `watch_later/` 下的 32 位大写十六进制哈希文件。 |
| `volume=85` / `volume-max=150` | — | 起始音量与上限；Lua 的 `lg-volume 5` 步进配合此上限。 |
| `hr-seek=yes` / `hr-seek-framedrop=yes` | — | 精确定位（配合 A-B 循环与逐帧 `lg-frame-step`）。 |
| `demuxer-max-bytes=150MiB` / `demuxer-max-back-bytes=75MiB` | — | 前向/回退缓存；调低会在长 GOP 4K 源上 seek 卡顿。 |

### 1.4.1 音频安全默认（2026-12-15 新增）

```ini
ao=wasapi
audio-exclusive=no
audio-fallback-to-null=no
gapless-audio=yes
audio-channels=auto-safe
replaygain=no
replaygain-clip=yes
```

- `ao=wasapi` 固定 Windows 输出后端（本机 `mpv.com --no-config --ao=help` 仅列出 `wasapi/null/pcm`）；`audio-exclusive=no` 保证启动默认是稳健的共享模式，需 Bit-Perfect/独占时由音频页或 `lg-audio` 引擎在运行时请求并验证端点初始化。
- `audio-fallback-to-null=no` 避免设备失效时静默到空输出；失败回退由 `audio_engine` 的 trial 状态机显式处理（Toast + 日志）。
- `gapless-audio=yes`、`audio-channels=auto-safe`、`replaygain=no`、`replaygain-clip=yes` 为通用安全默认；可被运行时偏好/高级覆盖修改。
- **刻意不写 `audio-format` 与 `audio-samplerate`**：mpv 运行时把 `audio-format` 设成具体格式后不能再复位到 `no/auto/空串`；普通共享模式的“自动（默认）”保持交给 mpv 原生选择，不在加载/恢复播放期间写入具体格式，否则会拆掉正在初始化的 AO 并卡在首帧。显式 24-bit/32-bit float 与 Bit-Perfect 仍写入目标格式。不要为“省事”在 mpv.conf 钉死采样率或格式。
- `libsoxr.dll`（309,248 字节）、`swresample-7.dll`、`avfilter-12.dll` 位于 `runtime/` 私有程序集，随便携包分发，不依赖系统 soxr/ffmpeg。视频的 `video-sync=display-resample`、`vo=gpu-next`、硬解和性能降级逻辑保持原样；音频默认不改写 `video-sync`（只有纯音频 Bit-Perfect 生效时由引擎快照并覆盖为 `audio`，退出恢复）。

### 1.5 字幕混合

```ini
sub-auto=fuzzy
blend-subtitles=yes
```

* **`blend-subtitles=yes` 是 UI/字幕层级的物理前提**：字幕由 `mpv` 送入 `image->overlays`，经定制 `libplacebo` 在 `OUTPUT` 后混合再进入 `//!HOOK POSTSUB`，因此玻璃会**实时折射模糊字幕**，而 Lua 绘制的 UI 文字（`target->overlays`）锐利浮在最顶层。改成 `no`（mpv 默认值）→ 字幕会与 OSD 一起落到 `target->overlays` 平面，玻璃不再位于字幕之上（这是 `00-INDEX.md` 红线 2 的底层保障，切勿在 Lua 里改用 `sub-pos`/`sub-visibility` 补偿）。
* `slang` / `alang` 的候选串顺序决定多音轨/多字幕首选，改序会改变默认选中项。
* `sub-border-size=2.2` / `sub-shadow-offset=1.5` / `sub-shadow-color='#80000000'` 是玻璃背景下的可读性补偿。

### 1.6 截图

`screenshot-format=png`、`screenshot-high-bit-depth=no`、`screenshot-png-compression=6`、`screenshot-directory=~~/screenshots`、`screenshot-template='%F_%P_%02n'`（文件名_播放位置_序号）。`lg-screenshot` / `lg-screenshot-window` 与 GIF 录制输出均落在此目录（当前为空，0 个文件）。

### 1.7 用户高级设置注入（文件末尾）

```ini
include=~~/advanced_overrides.conf
```

* **必须是文件最后一行**：`include` 后被包含文件的值覆盖先前同名键，因此 `lg-settings.exe` 写入的用户覆盖优先级最高。
* **实测现状：仓库现随附一个仅含两行注释的空 `advanced_overrides.conf`**，因此干净分发的启动日志不再出现 `Cannot open file ... advanced_overrides.conf` 的缺失报错；`lg-settings.exe` 首次保存后按原机制写入/覆盖该文件，音频引擎与 UI 不修改它。
* 若手工清空该文件（保留空文件），等于恢复全部默认值；不要用注释掉的旧键替代。

---

## 二、键位与鼠标映射 `portable_config/input.conf`（约 78 行；以磁盘当前内容为准）

**设计原则**：`input.conf` 只做「按键 → `script-message lg-*`」的薄路由，所有行为实现在 `main.lua`（`mp.register_script_message` 注册多条 `lg-*` 通道，另含网页/音频等新增通道）。因此**新增键位优先改 `input.conf`，而不是在 Lua 里加 `add_key_binding`**。

### 2.1 鼠标

| 绑定 | 消息 | 说明 |
| :--- | :--- | :--- |
| `MBTN_RIGHT` | `lg-context-menu` | 三级级联右键菜单；命中区有 `on_rclick` 时走区自绘菜单，否则 `open_menu()`；菜单已开时再次右键 = 关闭。 |
| `MBTN_MID` | `lg-toggle-fullscreen` | 中键全屏。 |
| `WHEEL_UP` / `WHEEL_DOWN` | `lg-wheel-up` / `lg-wheel-down` | 优先派发给命中区 `on_wheel`（播放列表滚动），否则走音量。 |
| `MBTN_LEFT` / `MBTN_LEFT_DBL` / `MOUSE_MOVE` | — | **不在 `input.conf` 内**：由 `main.lua` 用 `mp.add_forced_key_binding` 强制绑定（见 2.5）。 |

### 2.2 播放控制

| 绑定 | 消息 / 参数 |
| :--- | :--- |
| `SPACE`、`p` | `lg-toggle-pause` |
| `LEFT` / `RIGHT` | `lg-seek -5` / `lg-seek 5` |
| `Shift+LEFT` / `Shift+RIGHT` | `lg-seek -30` / `lg-seek 30` |
| `Ctrl+LEFT` / `Ctrl+RIGHT` | `lg-seek -1` / `lg-seek 1` |
| `.` / `,` | `lg-frame-step` / `lg-frame-back-step` |
| `PGUP` / `PGDWN`、`<` / `>` | `lg-playlist-prev` / `lg-playlist-next` |

### 2.3 音量、速度、字幕

| 绑定 | 消息 / 参数 |
| :--- | :--- |
| `UP` / `DOWN` | `lg-volume 5` / `lg-volume -5` |
| `m` | `lg-toggle-mute` |
| `#`（**已注释**） | `lg-cycle-audio`（通道在 `main.lua` 已注册，但当前无按键绑定） |
| `Ctrl+a` | `lg-toggle-audio-viz`（音频频谱） |
| `[` / `]` | `lg-speed-step -0.25` / `0.25` |
| `c` / `x` | `lg-speed-step 0.1` / `-0.1` |
| `BS`、`z` | `lg-speed-reset` |
| `v` / `j` | `lg-toggle-sub` / `lg-cycle-sub` |
| `Shift+G` / `Shift+F` | `lg-sub-scale 0.1` / `-0.1` |
| `Ctrl+Shift+LEFT` / `Ctrl+Shift+RIGHT` | `lg-sub-delay -0.1` / `0.1`（Lua 内实际按秒累加） |

### 2.4 视频、窗口与面板

| 绑定 | 消息 / 参数 |
| :--- | :--- |
| `f`、`ENTER` | `lg-toggle-fullscreen` |
| `ESC` | `lg-escape`（优先级链：关闭播放列表搜索 → 关菜单 → 关抽屉 → 退全屏） |
| `t` / `Alt+m` | `lg-toggle-ontop` / `lg-toggle-mini`（迷你模式） |
| `Ctrl+r` / `Alt+a` | `lg-cycle-rotate` / `lg-cycle-aspect` |
| **`TAB`** | **`lg-toggle-drawer`**（**无参调用**） |
| `F6` | `lg-toggle-drawer playlist` |
| `F7` | `lg-toggle-drawer controls` |
| `F5` | `lg-toggle-drawer video` |
| `F8`、`i` | `lg-toggle-drawer tools` |
| `F9` | `lg-toggle-drawer audio`（2026-12-15 新增：打开第五页签“音频”） |
| `l` | `lg-ab-loop` |
| `s` / `Shift+S` | `lg-screenshot` / `lg-screenshot-window` |
| `Ctrl+g` | `lg-toggle-gif-record` |
| `Ctrl+o` / `Ctrl+Shift+O` / `Ctrl+u` | `lg-open-files` / `lg-open-folder` / `lg-open-url` |
| `Ctrl+,` | `lg-open-advanced video`（拉起 `lg-settings.exe`） |
| `Ctrl+q` | `quit`（唯一直接调用 mpv 内建命令的绑定） |

> **`TAB` 与 `F5/F6/F7/F8/F9` 的关键差异**：`TAB` **不携带任何硬编码 tab 名**，`lg-toggle-drawer` 收到 `nil` 后走「恢复上次标签」分支（关闭时先把当前标签记入 `last_drawer_tab`，重开时取 `last_drawer_tab`，非法值回落 `playlist`，首次启动默认 `playlist`）。`F5/F6/F7/F8/F9` 是**显式指定标签**并同时覆盖 `last_drawer_tab`，因此之后按 `TAB` 会继续显示该标签——这正是 `00-INDEX.md` 红线 4 的记忆规则。另注：`F7` 传的 `controls` 在 Lua 内被**重映射为 `tracks`**；当前 `TAB_INDEX = { playlist=0, tracks=1, video=2, tools=3, audio=4 }`（视图侧 1-based 由 `TABS` 表派生为 1…5）。带参分支还有一条隐含语义：**抽屉已开且按下的正是当前标签时，该键变成"关闭"**；打开 `audio` 页会刷新输出设备列表。

### 2.5 `main.lua` 强制绑定（不可改到 `input.conf`）

| 绑定 | 注册语句 | 原因 |
| :--- | :--- | :--- |
| `MOUSE_MOVE` | `mp.add_forced_key_binding("MOUSE_MOVE", "lg-mouse-move", ...)`（main.lua:1219） | 同步捕获指针移动，保证 120/240Hz 滑块拖动与 hover 弹簧跟手；`input.conf` 的异步消息通道会丢帧。另有 `observe_property("mouse-pos")` 负责 `hover` 进出窗状态。 |
| `MBTN_LEFT` | `mp.add_forced_key_binding("MBTN_LEFT", "lg-mbtn-left", on_mbtn_left, { complex = true })`（main.lua:1355） | 需要完整 `down`/`up` 复合事件：命中裁决、滑块 `on_drag`、空白区 4px 阈值后转 FFI 拖窗、单击暂停、双击前的误暂停回滚（`< 0.38s` 内 `cycle pause`）。 |
| `MBTN_LEFT_DBL` | `mp.add_forced_key_binding("MBTN_LEFT_DBL", "lg-mbtn-dbl", on_mbtn_dbl)`（main.lua:1356） | 双击由命中区 `on_dbl` 决定，否则媒体态切全屏、空闲态切最大化。 |

**红线**：这三个绑定**不要**搬到 `input.conf`，也不要加 `script-binding` 别名——`forced` 绑定会覆盖用户配置，是「命中裁决唯一真源」的保证。

---

## 三、便携运行时与字体布局

### 3.1 `runtime/`：Win32 SxS 私有程序集（**124 个 DLL，实测计数**）

* `runtime/runtime.manifest` 是标准 SxS 清单，头部实测为：
  ```xml
  <assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
      <assemblyIdentity type="win32" name="runtime" version="1.0.0.0" processorArchitecture="amd64"/>
  ```
  清单内 `<file name="..."/>` 条目与磁盘 DLL 数量**双向一致：124 = 124**。
* 关键成员（决定能力边界）：`libplacebo-387.dll`（定制 v7.416.0）、`avcodec-63/avformat-63/avutil-61/avfilter-12/swscale-10/swresample-7`（FFmpeg 9.1）、`libass-9.dll`、`lua51.dll`（LuaJIT 宿主）、`libshaderc_shared.dll` + `libspirv-cross-c-shared.dll`（`glsl-shader` 编译）、`dav1d/hevc` 相关、`libplacebo` 依赖链（`libplacebo` 之外还有 `vulkan-1.dll`、`libva*`、`libvpl-2.dll`）、`libwhisper-1.dll`/`ggml-1.dll`、`libx264-165/libx265-217`（GIF 录制与编码）。
* **根目录 `d3dcompiler_43.dll`（2,526,056 字节，v9.29.952.3111，取自 `C:\Windows\System32` 的微软原厂 x64 副本）必须留在根目录**，属于微软原厂签名组件：实测 `Get-AuthenticodeSignature` 为 `Valid`，签发者 `CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US`。**禁止重签、禁止移入 `runtime/`、禁止删除**（`gpu-next` 的 D3D11 后端运行时按搜索路径直接加载它）。
* 便携性验收：`PATH=C:\Windows\System32;C:\Windows` 纯净环境下可独立启动（方法见 [verification-and-handoff.md](verification-and-handoff.md)）。

重核命令：

```powershell
(Get-ChildItem runtime -Filter *.dll -File).Count                                   # 期望 124
(Select-String -Path runtime\runtime.manifest -Pattern '<file name=' ).Count        # 期望 124
```

### 3.2 `portable_config/fonts/`：**精确 5 个字体文件**

| 文件 | 字节 |
| :--- | ---: |
| `HarmonyOS_Sans_SC_Regular.ttf` | 8,261,128 |
| `HarmonyOS_Sans_SC_Medium.ttf` | 8,227,312 |
| `HarmonyOS_Sans_SC_Bold.ttf` | 8,158,996 |
| `HYQiHeiX1-55W.otf` | 2,390,384 |
| `HYQiHeiX1-65W.otf` | 2,359,872 |

* 通过 `mpv.conf` 的 `osd-fonts-dir` / `sub-fonts-dir` 与 `mpv/fonts.conf` 的 `<dir prefix="relative">../portable_config/fonts</dir>` **双路径**注入，二者缺一都会导致 ASS 字幕字体回退。
* 新增字重只需放入同名族字体文件，无需改配置；改文件名不影响（fontconfig 按内部 family 索引）。

### 3.3 `mpv/fonts.conf`（100 行，便携 fontconfig）

实测要点：

* 字体搜索目录：`WINDOWSFONTDIR`、`WINDOWSUSERFONTDIR`、`../portable_config/fonts`（相对 `mpv/`，即随包字体）、`prefix="xdg"` 的 `fonts`。
* 缓存目录：`LOCAL_APPDATA_FONTCONFIG_CACHE` 与 `prefix="xdg"` 的 `fontconfig` —— **不写工作区**，符合绿色便携。
* `<include ignore_missing="yes">conf.d</include>`：缺失 `conf.d` 不报错。
* `<rescan><int>30</int></rescan>`：每 30s 重扫字体。**运行中新增字体最多 30s 后生效**，勿误判为"字体未加载"。
* 文件头明确写着 `DO NOT EDIT THIS FILE ... LOCAL CHANGES BELONG IN 'local.conf'`：自定义请放 `local.conf`（该文件当前**不存在**，需要时新建）。

### 3.4 持久化与运行期目录

`portable_config/watch_later/` 是运行期数据目录，**文件数量不固定**（每次播放/退出可能新增 mpv 进度哈希，测试与网页登录也会生成数据，不要写死为 10 或手工清理用户文件）：

| 文件/族 | 类型 | 说明 |
| :--- | :--- | :--- |
| `lg_ui_prefs.json` | UI + 音频偏好 | UTF-8 JSON 对象；旧 5 个 UI 字段与 `audio` 子对象并存；两套保存者都读改写合并。内容随运行期变化，不以本文历史快照为准 |
| `lg_recent.json` | 最近播放 | UTF-8 JSON 数组，最多 12 条，字段 `path` / `title` / `pos` / `dur` / `ts` |
| `lg_playlists.json` | 多专辑播放列表 | 结构 `{"version":1,"active":"…","auto_load":"…","albums":[...]}`；专辑数与内容随用户操作变化 |
| `lg_bili_auth.dat` | B 站登录态 | DPAPI 密文（若登录过才存在） |
| 32 位大写十六进制哈希（部分带后缀） | mpv watch-later | 由 `save-position-on-quit=yes` 等生成；测试请加 `--save-position-on-quit=no` 并避免写项目目录 |

* `lg_ui_prefs.json` 的旧 5 键由 `services/media_actions.lua` 读取/合并保存，音频字段由 `services/audio_engine.lua` 读取/合并保存。旧 5 键与**硬性夹取范围**如下；手改越界值会在下次加载/保存时被夹回，不要据此排查"设置不生效"：

| 键 | 类型 | 夹取区间（`load`/`save` 双向钳制） | 语义 |
| :--- | :--- | :--- | :--- |
| `blur_str` | number | 0.00 – 1.80 | **方格压花强度**（0 = 关闭压花，退回纯磨砂玻璃；旧版语义是磨砂模糊强度，键名未改） |
| `refract_str` | number | 0.00 – 1.80 | 光学折射强度 |
| `glass_opacity` | number | 0.15 – 1.00 | 玻璃不透明度（UI 以百分比显示） |
| `ui_autohide_sec` | number | 0.50 – 10.0 | UI 自动隐藏秒数，加载即换算写回 `cursor-autohide = sec*1000` |
| `playlist_auto_load` | string | `similar` / `folder` / `single` | 相似剧集自动加载策略（非法值回落 `similar`） |

* **读改写合并不再整文件重写成 5 键**：`media_actions.save_ui_prefs()` 先解析现有对象，再更新 5 个 UI 字段并保留 `audio`/未知字段；`audio_engine.save_prefs()` 只替换 `data.audio`。两者都不应丢掉对方的成员。`lg-settings.exe` 管道的 `lg-sync-ui-pref` 只触发 `main.lua` 的 UI 字段同步（`blur_str`/`refract_str`/`glass_opacity`/`ui_autohide_sec`/`reload_prefs`），随后保存时同样走合并。排障以当前磁盘内容为准，不引用文档里的历史值。
* 新增 `audio` 子对象（详见 [音频架构](../01-architecture/audio-engine.md) §三与冻结契约）：`version/device/exclusive/bitperfect/spdif/gapless/channel_mode/resample_mode/target_rate/output_format/replaygain*/eq_*/crossfeed_*/limiter_*/imported_presets`。UI 偏好保存会完整保留现有 `audio`（含其中的未知嵌套字段）；音频引擎保存时以规范化字段重写该子对象并保留其它顶层字段。该文件属运行期热数据，外部编辑前请先退出播放器。
* `lg_playlists.json` 的 `auto_load` 值必须与 `lg_ui_prefs.json` 的 `playlist_auto_load` 语义一致，否则首次启动的自动加载行为会与设置页显示不符。
* **两个 JSON 中都保存了绝对路径**（实测为 `H:\bulk\...` 外置盘），迁移机器后会失效；`lg_recent` 条目会静默失效但不会崩溃。

`portable_config/cache/`：LIBPLACEBO/mpv 编译后的 DXBC 着色器缓存（`shader_*` 为主），**体积随播放内容变化（常见 1–3 MB）**，可安全整目录清空，首次播放后自动再生（代价是首次加载慢 1–2 秒）。

`portable_config/shaders/`：仅 `liquid_glass.glsl`（27,318 字节）+ `backups/`（v3 原始版与 v4 存档 + 回退说明）。**改它必须同步核对 `//!PARAM` 数量契约**，否则 `shader_bridge.lua` 写入自定义纹理/参数失败（详见 [rendering-and-shader.md](../01-architecture/rendering-and-shader.md)）。

`portable_config/assets/`：**静态矢量素材目录，只读、随包发布、运行期不写盘**，共 2 个文件——`nwn_eye_ass.lua`（20,118 字节，Neverwinter「眼」徽记纯 ASS 模块，供空载欢迎页左下角隐藏按钮调用）与 `nwn_eye_liquid_glass.svg`（18,916 字节，同源 SVG 母版）。`main.lua:16-25` 用 `expand-path "~~/assets/"` 把它注入 `package.path`（`~~` 别名 Lua 的 loader 不认，必须先展开），因此新增素材模块**只需丢进本目录**即可被 `require`；模块缺失时调用方 `load_mod` 返回 `nil`、静默跳过，不影响启动。

`portable_config/sfx/`：**彩蛋音效素材目录，只读、随包发布、运行期不写盘**，15 个 `44.1 kHz / 单声道 / 16-bit PCM` WAV（合计约 1.33 MB）+ `README.txt`（逐文件用途与来源）。全部是 NWN1 原版 resref，其中 7 个峰值接近满刻度的已统一衰减到 −6 dBFS；开关音是 `sdr_bardsong`（4.26 s）。由 `services/ui_sfx.lua` 经 `~~/sfx/` 解析后交给 Win32 **MCI**（`mciSendStringW`，每音效一个常驻 `waveaudio` 别名）播放——**与 mpv 音频管线完全隔离**：不同音效可同时发声、不受 `volume`/`mute` 影响、不进播放列表、不占渲染线程。音量档位的 PCM 缩放副本写在 `%TEMP%`（不可写时回落本目录的 `cache\`），命名 `lgvol<NN>_<名字>.wav`，退出时自动删除。目录缺失或 winmm 不可用时 `M.ready()` 为 `false`，彩蛋静默但功能不崩。

`portable_config/screenshots/`：当前 0 个文件，截图与 GIF 导出目录。

---

## 四、原生辅助二进制与系统注册脚本

### 4.1 `portable_config/tools/lg-dialog.exe`（162,440 字节）

**定位**：WinExe（无控制台闪窗）原生弹窗宿主；Lua 侧封装在 `services/dialogs.lua`。

**路径解析**（`M.locate()`，先 `expand-path "~~/tools/lg-dialog.exe"`，失败再 `mp.find_config_file(".") + "tools\\lg-dialog.exe"`，结果缓存）。

**调用契约（实测自 Lua 侧）**：

```text
lg-dialog.exe <mode> --out <TEMP>\lg_dlg_<os.time()>_<seq>.json
```

* 已签名 `lg-dialog.exe` 实际支持 `mode` ∈ `open-files`（多选媒体）、`open-folder`（目录 + 1 层媒体扫描）、`open-sub`（字幕）、`open-url`（网络流输入框）。`open-playlist`（播放列表）与新增 `open-feq`（`*.feq` 单选；标题“导入 foobar2000 均衡器预设”）只在 `PS_ONLY_MODES` 中登记，由 `dialogs.lua` 的 `run()` 直接走 PowerShell/WinForms 回退，不把未知 mode 传给已签名 exe。
* 返回通过**磁盘 JSON 文件**而非 stdout：UTF-8 **无 BOM** 的字符串数组（取消为 `[]`）。Lua 用 `read_result_file()` 读取 → `strip_bom()` → `utils.parse_json()` → `os.remove()` 清理。
* 通过 `mp.command_native_async{ name="subprocess", playback_only=false, capture_stdout/stderr=true }` 异步执行，**不阻塞 UI 帧循环**。
* **三级回退链（重要，排查弹窗失灵时按此顺序看）**：`lg-dialog.exe` → `dotnet <tools>\lg-dialog\bin\Release\net8.0-windows\win-x64\lg-dialog.dll` → `powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -STA -ExecutionPolicy Bypass -Command <WinForms 脚本>`。回退触发条件是子进程 `status ~= 0` 或启动 `pcall` 失败。
* **实现细节**：`PS_ONLY_MODES = { ["open-playlist"]=true, ["open-feq"]=true }` 跳过 exe/dll 尝试，走同一异步 `subprocess` + 临时 JSON 结果管线；原生 exe 支持的模式仍是三级回退链（exe → dotnet dll → PS）。
* **媒体扩展名单一来源**：`dialogs.lua` 的 `MEDIA_EXT_ORDER` 同时生成 `MEDIA_EXT` 和 PowerShell `open-files` 的 `$d.Filter`，覆盖常见视频容器及 FLAC/APE/WAV/WV/ALAC/M4A/M4B/TAK/TTA/DSF/DFF/DTS/OPUS/AIFF/AIF/MKA/CUE 等无损/高解析扩展名（并含 MP3/AAC/OGG 等）。新增容器只改 `MEDIA_EXT_ORDER` 一处，扫描表与回退过滤器自然同步。`playlist_manager.lua` 的 `AUDIO_EXT/VIDEO_EXT` 为分类单独维护，新增格式时也要同步。
* **CUE 策略**：`open-files` 过滤器含 `*.cue`；`scan_media()` 会解析同目录 CUE 的 `FILE` 行并隐藏被引用的底层音频（保留 CUE、视频与未被引用的音频），避免文件夹导览/自动载入把整张专辑又按 CUE 又按单轨重复入列。`M.open_eq_preset(cb)` 经 `open-feq` 返回路径或 `nil`，供 `audio_engine:open_feq_dialog()` 导入。细节见 [音频架构](../01-architecture/audio-engine.md) §七。

### 4.2 `portable_config/tools/lg-settings.exe`（356,800 字节）

**定位**：独立的高级设置窗口（.NET），与运行中的 mpv 通过**命名管道 JSON IPC** 双向通信。

**调用契约（实测自 `media_actions.lua:745 open_advanced_settings`）**：

```text
lg-settings.exe --config-dir <...\portable_config> --tab <tab>
                [--pipe \\.\pipe\lg_mpv_<pid>] [--icon ...\installer\mpv-icon.ico]
```

* `--tab` 由调用方透传：`input.conf` 的 `Ctrl+,` → `lg-open-advanced video`（缺省 `video`）；音频/字幕/播放页入口分别传 `audio`/`subtitles`/`playback`，工具/轨道入口传对应键。是否支持某分类由 `lg-settings.exe` 自身决定。
* `--pipe` 仅在 `input-ipc-server` 非空时附加；该管道名由 `main.lua:1848-1858` 在启动末尾创建：`\\\\.\\pipe\\lg_mpv_<pid>`（`pid` 取 `mp.get_property_number("pid")`），若已有外部 `input-ipc-server` 则复用之。
* `--icon` 仅在 `installer/mpv-icon.ico` 存在时附加。
* 以 `detach = true` 启动（fire-and-forget，不等待退出码）；exe 缺失时向 UI 抛通知 `未找到高级设置工具 / 缺少 tools\lg-settings.exe` 并返回 `false`。
* **反向通道**（设置窗口 → 播放器）：通过管道向 mpv 发 script-message `lg-sync-ui-pref <key> <val>`，`main.lua:1474` 支持的 key 为 `blur_str`、`refract_str`、`glass_opacity`、`ui_autohide_sec`（同步夹取并立即 `set cursor-autohide`）、`reload_prefs`（重新读 `lg_ui_prefs.json`）。**新增设置项必须同时登记到这里，否则窗口内改动不会即时生效**（只写入 conf 文件的话，重启才生效）。
* 用户可见设置在磁盘上的落点：`portable_config/advanced_overrides.conf`（mpv 侧覆盖）与 `watch_later/lg_ui_prefs.json`（UI 侧偏好）。

### 4.3 `mpv-register.bat`（4,692 字节，幂等，需管理员）

`chcp 65001` + `setlocal enableextensions`。**参数（全部大小写不敏感，`/x` 与 `--x` 等价）**：

| 参数 | 作用 |
| :--- | :--- |
| `/silent`、`--silent`、`/s`、`/u` | 静默模式（不 `pause`）。**静默模式必须已是管理员**，否则打印 `[错误] 静默注册模式需要管理员权限。` 并 `exit /b 1`。 |
| `/no-startmenu`、`--no-startmenu` | 关联注册完成后删除 `%ProgramData%\Microsoft\Windows\Start Menu\Programs\mpv.lnk` |
| `/no-cert`、`--no-cert` | 跳过下载锁定清理（保留旧参数名兼容；当前不再导入任何证书） |
| `/no-assoc`、`--no-assoc` | 跳过 `installer\mpv-install.bat` 文件关联 |
| `/no-mpvreg`、`--no-mpvreg` | 跳过 `mpv.exe --register` |

**提权方式**：`net session` 失败时用 `powershell -Command "Start-Process -FilePath $env:SELF -Verb RunAs"` 自举二次启动，原进程 `exit /b 0`。

**四步执行（顺序固定）**：

1. **完整性级别修复** —— `icacls "<ROOT>." /setintegritylevel "(OI)(CI)Medium" /T /C /Q` 递归修复根目录和所有子文件，并对 `mpv.exe`、`mpv.com`、`tools\lg-dialog.exe`、`tools\lg-settings.exe` 逐个补设 `/setintegritylevel Medium`（Low 完整性级别会被资源管理器“打开文件 - 安全警告”拦截）。
2. **解除下载锁定** —— 递归 `Unblock-File` 清除 `Zone.Identifier`（MOTW）；`/no-cert` 可跳过此步。当前脚本不再导入任何证书、不再打印签名状态。
3. **文件关联与光盘自动播放** —— `cmd /c ""%INSTALLER%" /u"`，即 `installer\mpv-install.bat /u`（`/u` = unattended 免交互）。上游脚本写入：`App Paths\mpv.exe`（含 `UseUrl=1`）、`Classes\Applications\mpv.exe` 动词与 `SupportedTypes`、`SystemFileAssociations\video|audio\OpenWithList\mpv.exe`、DVD/Blu-ray 自动播放处理器（`io.mpv.dvd` / `io.mpv.bluray`）、`Clients\Media\mpv\Capabilities`（供"默认应用"面板）、批量 `add_type` 扩展名映射，以及 `%ProgramData%\...\Start Menu\Programs\mpv.lnk`。失败仅告警并继续。
4. **mpv 原生注册** —— `"%ROOT%mpv.exe" --register`（实测该选项在 v0.42.0 中存在：`--register  Flag (default: no)`）。`mpv.exe` 缺失则 `[错误] 未找到 mpv.exe...` 且 `exit /b 1`。

### 4.4 `mpv-unregister.bat`（2,031 字节）

参数：`/silent`、`--silent`、`/s`、`/u`（同样要求管理员，否则 `exit /b 1`；非静默则 RunAs 自举）。三步：

1. `"%ROOT%mpv.exe" --unregister`
2. `cmd /c ""%ROOT%installer\mpv-uninstall.bat" /u"` —— 删除 App Paths、`Applications\mpv.exe`、OpenWithList 两项、DVD/Blu-ray Autoplay 处理器与事件、`RegisteredApplications\mpv`、`Clients\Media\mpv\Capabilities`、各 ProgID 与扩展名键，并 `del` 开始菜单 `mpv.lnk`
3. 按 **Subject 精确匹配** `CN=LiquidGlass-MPV Local Code Signing` 从 `Cert:\LocalMachine\Root` 与 `Cert:\LocalMachine\TrustedPublisher` 删除本机证书（`-ErrorAction SilentlyContinue`）

> **不对称性提醒**：注销**不会**回滚第 1 步的 `icacls` 完整性级别（目录仍为 Medium，通常无害）；也**不会**删除 `watch_later/`、`cache/`、`screenshots/` 或任何本地文件——脚本结尾明确"本地文件保留，可随时删除文件夹"。

### 4.5 `installer/` 辅助文件清单（上游原件 + 本地包装/打包脚本）

| 文件 | 字节 | 角色 |
| :--- | ---: | :--- |
| `mpv-install.bat` | 16,984 | 文件关联/右键动词/自动播放/默认应用注册；`/u` 免交互；`ensure_admin` + `ensure_vista` 前置校验；第 181 行用 `WScript.Shell` 建开始菜单快捷方式；`mpv_args` 为空（关联启动不带额外参数） |
| `mpv-uninstall.bat` | 3,095 | 上述注册的对称删除，同样是 `/u` 免交互 |
| `mpv-icon.ico` | 270,345 | 关联图标；同时被 `lg-settings.exe --icon` 复用 |
| `updater.ps1` | 19,608 | 上游自动更新脚本，由 `installer\updater.bat` 调起（包装脚本会先切回项目根目录），优先 `pwsh`、否则 `powershell -NoProfile -NoLogo -ExecutionPolicy Bypass -File`。**注意：上游更新会覆盖定制 `mpv.exe`，本定制版不应执行 `updater.bat`**（重编流程见 [engine-patches.md](../01-architecture/engine-patches.md)） |
| `updater.bat` | 上层包装脚本 | 上游更新脚本的启动入口，已随整理移入 `installer/`，负责切回项目根目录后调用同目录 `updater.ps1` |
| `build-portable.ps1` | 本地打包脚本 | 复制运行必需文件，排除用户状态/缓存/截图/个人设置，生成项目根目录 `MorePortedVideos-Portable.zip` |

根目录 `mpv-unregister.bat` / `mpv-register.bat` 是**本定制版包装层**，`installer/` 才是上游原件；修改注册行为时优先改包装层，保持 `installer/` 可随时用上游新版替换。

---

## 五、签名与“打开文件 - 安全警告”处理（2026-12-15 更新）

> 本节替代此前“本地自签名重签四件套”的旧流程：旧流程已废弃。自签名根在其它电脑默认不受信任；带自签名/不受信任签名的 exe 在双击时反而会提示“无法验证发布者”。发布二进制保持未签名（或改用受公共信任的证书）。

### 5.1 当前发布二进制签名（实测）

| 文件 | Authenticode 状态 | 说明 |
| :--- | :--- | :--- |
| `mpv.exe` / `mpv.com` | `NotSigned` | 已用 `signtool remove /s` 移除旧本地证书（Thumbprint `631135A9…C466B650`）的签名；程序功能不受影响 |
| `portable_config\tools\lg-dialog.exe` | `NotSigned` | 同上，旧签名已移除 |
| `lg-settings.exe` / `lg-bili-login.exe` / `lg-http-relay.exe` / `yt-dlp*.exe` | `NotSigned` | 原本未签 |
| `d3dcompiler_43.dll` | `Valid`（Microsoft） | 微软原签名，禁止改动 |

* 旧的自签名公钥文件 `portable_config\tools\LiquidGlassMPV-CodeSign.cer` 已删除；`mpv-register.bat` 不再导入该证书。本机证书存储里可能残留 `CN=LiquidGlass-MPV Local Code Signing`（旧/新两张证书），不再用于发布，不影响启动；`mpv-unregister.bat` 仍可按 Subject 清理。
* 如需让任意电脑对网络下载的 exe 原生信任，只能使用受公共信任的 Authenticode 证书（受信 CA 或可信云签名服务）；不要在发布物上使用自签名证书。没有公共受信证书时保持未签名，并在分发/解压后清除 MOTW，Windows 对本地无锁 exe 不会提示未知发布者。

### 5.2 “打开文件 - 安全警告”的真正原因与处置

* 本项目 2026-12-15 实测：`D:\LiquidGlass-MPV` 根目录带 `Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)`，全部子文件继承 Low；Explorer 对 Low 完整性级别的 exe 双击会弹“打开文件 - 安全警告”（即使文件没有 `Zone.Identifier`、甚至已移除签名，仍会被拦截）。这不是签名损坏、GPU 或播放器问题。
* 处置（管理员 PowerShell / cmd）：

```powershell
icacls "D:\LiquidGlass-MPV" /setintegritylevel "(OI)(CI)Medium" /T /C /Q
# 下载锁清理（可选，等价于新版 mpv-register.bat 第 2 步）
Get-ChildItem "D:\LiquidGlass-MPV" -Recurse -Force -File | Unblock-File
```

* 验证：`icacls "D:\LiquidGlass-MPV"` 及 `mpv.exe`/`lg-settings.exe` 应显示 `Medium Mandatory Level`；用 Explorer 启动 `mpv.exe` 应直接出现播放器窗口且无警告。`mpv-register.bat` 已内置上述两步（第 1 步递归 Medium，第 2 步递归 `Unblock-File`，`/no-cert` 可跳过第 2 步）；新机器/从网络下载后先以管理员运行一次，可避免 Low 完整性与 MOTW 导致的警告。
* `installer/build-portable.ps1` 打包前会 `Unblock-File` 暂存目录，并拒绝携带 `LiquidGlass-MPV` 自签名或非法状态的 exe/com（未签名与 `Valid` 微软签名允许），避免旧证书签名再次流入发布包。
* 不要重签：这些文件 `Get-AuthenticodeSignature` 返回 `NotSigned` 是当前预期状态；不要将 `UnknownError` 误判为“签名损坏”再改回自签名。

---

## 六、交接速查：常见"配置看起来没生效"的真因

| 现象 | 真因（已实测确认） |
| :--- | :--- |
| 启动日志报 `Cannot open file ...advanced_overrides.conf` | 当前仓库已随附空的该文件；若仍报缺失，检查文件是否被误删或 `mpv.conf` 的 `include` 路径被改写 |
| 双击 exe 弹“打开文件 - 安全警告” | 先看 `icacls <文件>`：根目录/文件若为 **Low Mandatory Level**，资源管理器会拦截；管理员执行 `icacls <ROOT> /setintegritylevel "(OI)(CI)Medium" /T /C`。再看 `Get-Item <文件> -Stream Zone.Identifier`，有下载锁则 `Unblock-File`。不要用本地自签名证书重签 |
| 改了字体但不生效 | `mpv/fonts.conf` 的 `<rescan>30</rescan>`，最多等 30s；或字体内部 family 名与 `osd-font`/`sub-font` 不一致 |
| 设置页改了数值，播放器不跟 | 忘记在 `main.lua:1474 lg-sync-ui-pref` 分支登记新 key（只写了文件不会即时生效） |
| 手改 `lg_ui_prefs.json` 越界值无效 | `load_ui_prefs` 有硬夹取区间（如 `glass_opacity` 0.15–1.0） |
| 弹窗出不来 | 按 `lg-dialog.exe` → `dotnet lg-dialog.dll` → PowerShell 三级回退链逐级排查；`open-playlist` 恒定走 PowerShell |
| `.feq` 对话框打不开或选了没反应 | `open-feq` 走 PowerShell/WinForms 回退（本机 PowerShell 不可用或脚本执行被拦截时失败）；检查 `dialogs.open_eq_preset` 是否被正确注入引擎；文件需是 18 个 −20…20 dB 数值的 `.feq`（不含 preamp） |
| 音频设置保存后丢失其它 UI 字段/丢 `audio` | 确认没有旧版程序或手工脚本整文件覆盖 `lg_ui_prefs.json`；当前两套保存均合并；用 JSON 解析工具验证文件仍为对象，外部编辑前先退出播放器 |
| 独占/Bit-Perfect 总是回退或没声音 | `ao=wasapi` 与 `audio-exclusive=no` 默认在；查看 `lg_last_run.log` 的 `[audio] trial`/`Accepted ... (exclusive|shared)`/`Failed to find device`；检查设备被占用、被拔出或驱动不支持独占。回退共享后再次点击才重试 |
| Bit-Perfect 时音量快捷键/按钮只弹提示 | 这是 `bitperfect_active=true` 的预期锁定：`add_volume/set_volume/toggle_mute` 不改实际属性；关闭 Bit-Perfect/独占或切回视频恢复 |
| 改 `mpv.conf` 加 `audio-format=auto` 或运行时复位报错 | 不要设运行时无法复位的 `audio-format=no/auto`；默认不写 `audio-format`/`audio-samplerate`。普通共享 auto 由 mpv 原生选择跟随源；显式格式与 Bit-Perfect 才写入具体目标格式 |
| 音频页显示“端点初始化中”一直不变化 | 独占/Bit-Perfect 在非纯音频（视频/空闲）状态只待命；进入播放中的纯音频后才会判定，2.5 s 超时回退；查看 `pending`/`trial_reason` 与 WASAPI 日志 |
| 拖动条一拖就变成拖窗口 | `mpv.conf` 的 `window-dragging` 被改回 `yes`，覆盖了 Lua FFI 拖窗 |
| 玻璃/极光整段消失 | `vo` 不是 `gpu-next`、`glsl-shader` 行被删/路径错误、或 `liquid_glass.glsl` 的 `//!PARAM` 契约被破坏 |
| 字幕不再被玻璃折射 | `blend-subtitles` 被改成 `no` |
| 窗口变成直角、不能拖边缩放 | `border` 被改成 `no`（应保持 `border=yes` + `title-bar=no`） |

---

> 下一步：按 [verification-and-handoff.md](verification-and-handoff.md) 跑纯净 `PATH` 启动校验、实机视觉截屏与全量功能回归；如需重编 `mpv.exe`/`libplacebo` 并处理 SxS 清单，见 [engine-patches.md](../01-architecture/engine-patches.md)。

---

## 性能：低配适配与实测数据（2026-12-12）

### 1. 瓶颈定位

实验片：`Hannibal.S02E01`（1080p / x265 10bit / AC3，951 MB），窗口 1280×720，
`hwdec=d3d11va`（核显硬解），窗口 20 s 采样。

| 变体（同一段素材） | CPU 单核占用 |
| :--- | ---: |
| 默认配置（`video-sync=display-resample`） | **33.7% ~ 46.9%，中位 44.7%** |
| 改 `video-sync=audio` | **11.3% ~ 26.2%，中位 13.2%** |
| 关 UI 脚本 / 关玻璃着色器 | 与开 UI 的差异落在噪声内（≈0） |

`--dump-stats` 的逐阶段计时说明了原因：`display-resample` 会把 24 fps 的内容**补到显示刷新率**，
于是 `render`（整条 POSTSUB 液态玻璃管线）每秒被调用 **142 次**而不是 24 次 —— 玻璃着色器被多跑了约 6 倍。
144 Hz 屏幕上 23.976 fps 正好 6.0 倍，所以本机补帧无收益、纯亏；60 Hz 屏幕上它是 3:2 抖动抑制手段，
属于"画质换功耗"的取舍。

### 2. 自适应降级（默认开启）

`main.lua` 的性能看门狗每 2 s 检查一次 `frame-drop-count` 与 `mistimed-frame-count`，
**连续两轮**出现「丢帧 ≥2 或失步 ≥12」就自动降级（只降不升）：

```lua
mp.set_property("video-sync", "audio")          -- 渲染帧数 142/s → 24/s
mp.set_property("demuxer-max-bytes", "96MiB")   -- 缓存 150/75 → 96/32 MiB
mp.set_property("demuxer-max-back-bytes", "32MiB")
anim_timer.timeout = 1 / 60                     -- 动画时钟上限 120 → 60 Hz
```

日志里会出现 `[perf] 已切到省电同步配置（原因）：video-sync=audio ...`。

### 3. 强制模式

| 方式 | 效果 |
| :--- | :--- |
| 默认（不设置） | `auto`：只在真的跟不上时降级 |
| 环境变量 `LG_PERF=lite` | 启动即降级（老机器/核显可常开） |
| 环境变量 `LG_PERF=quality` | 关闭看门狗，永远保持 `display-resample` |
| `--script-opts=liquid_glass_ui:perf=lite` | 同上（注意：目录脚本的 opts 名在某些启动方式下可能取不到，环境变量更稳） |
| `advanced_overrides.conf` 写 `video-sync=audio` | 永久生效，且不受看门狗影响 |

> 取舍：`video-sync=audio` 在 60 Hz 屏上放 23.976 fps 会有轻微 3:2 抖动；144 Hz 屏几乎无感。
> 画质优先就用 `LG_PERF=quality`，帧率优先就用 `LG_PERF=lite`。

### 4. 复测方法（不依赖第三方工具）

```powershell
# mpv 自计逐阶段耗时：render / osd-render / video-draw / video-flip
mpv.com --geometry=1280x720 --dump-stats=.prof\stats.log "影片.mkv"
# 外部 CPU：TotalProcessorTime 差值 / 采样窗口 / 逻辑核数
```

外部 `TotalProcessorTime` 采样噪声很大（同配置三次可差 3 倍），必须**多次取中位**；
mpv 的 `--dump-stats` 更稳，适合看"渲染了多少帧、每阶段多少 µs"。
