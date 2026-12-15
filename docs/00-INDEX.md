# LiquidGlass-MPV 项目工程文档总索引（模型接手入口）

> **用途**：面向后续接手开发、调试与迭代的 AI 模型及工程师。建议先通读本页（约 1 分钟），再按任务按需下钻对应层级文档，避免盲扫全库浪费上下文。

---

## 一、项目一句话定位

**LiquidGlass-MPV** 是基于定制修改版开源 **mpv (`v0.42.0`) + 静态链接定制 `libplacebo` (`v7.416.0`) + `FFmpeg 9.1` + `LuaJIT`** 的 Windows 64 位绿色便携播放器，在完整保留 `vo=gpu-next`（D3D11 10-bit/HDR、零拷贝硬解 `hwdec=auto-safe`）的前提下，通过自定义 `//!HOOK POSTSUB` GPU 液态玻璃着色器与 120Hz 弹簧物理 Lua UI 引擎实现 **Apple iOS 26 Liquid Glass** 视觉界面、官方原版三级级联右键菜单、PotPlayer 风格多专辑播放列表，以及 WASAPI / SoXR / ReplayGain / 18 段 EQ / 交叉馈送 / 限幅器组成的音频链路。

---

## 二、分层文档导航地图

按「**全局红线 → 架构与底层引擎 → Lua 模块参考 → 运维配置与验证**」四层组织：

| 层级 | 文档 | 覆盖范围 | 何时必读 |
| :--- | :--- | :--- | :--- |
| **L0 总览** | **本文件** (`docs/00-INDEX.md`) | 项目定位、不可破坏红线、目录地图、任务路由 | **每次接手必先读** |
| **L1 架构** | [系统总体架构与数据流](01-architecture/overview.md) | 4 层架构图、帧循环、3 层 `osd-overlay` 叠加栈、命中裁决、Win32 异步拖窗 | 修改全局交互、排查性能/卡顿 |
| **L1 引擎** | [定制 C 源码补丁与编译指南](01-architecture/engine-patches.md) | `libplacebo` (`POSTSUB`) 与 `mpv`（截屏分流 + SxS 清单）的精确 5 处 C 补丁及 MSYS2 `clang64` 重编步骤 | 需要升级/重编 `mpv.exe` 或排查底层合成顺序 |
| **L1 渲染** | [液态玻璃着色器与渲染管线](01-architecture/rendering-and-shader.md) | 7 Pass 渲染管线、`OUTPUT` 重盒 → 原生字幕 → `POSTSUB` 液态玻璃、92 个 `//!PARAM` 契约、11 个玻璃槽位（`s0..s10`） | 修改玻璃光学效果、新增 UI 面板/弹窗槽位 |
| **L1 音频** | [音频引擎与高保真链路](01-architecture/audio-engine.md) | 音频模块职责、三上下文状态机、DSP 顺序、SoXR/RG/Bit-Perfect、foobar 能力边界、CUE 策略、排障与推荐用法 | 修改音频链路、排障、确认支持范围 |
| **L2 主控** | [主控入口与状态机](02-modules/main-and-state.md) | `main.lua` 完整 `state`/`ctx` 契约、第五页签与标签记忆状态机、事件总线、`lg-audio` 等脚本消息 | 修改快捷键、状态流转、窗口事件或调试钩子 |
| **L2 基础** | [基础绘制与动画原语 (`core/`)](02-modules/core-primitives.md) | `ass_draw`、`hit_test`、`spring`、`theme`、`icons` 底层原语与坐标系约定 | 编写新控件、调整配色/DPI/矢量图标 |
| **L2 服务** | [核心业务服务 (`services/`)](02-modules/services.md) | `audio_engine`/`audio_presets`、`shader_bridge`、`playlist_manager`（含 CUE 去重）、`mpv_menu`、`media_actions`（合并保存/音量锁）、`dialogs`、`thumbnails`、网页与彩蛋服务等 18 个模块 | 修改播放列表、音频、右键菜单、持久化或缩略图 |
| **L2 视图** | [界面视图层 (`views/`)](02-modules/views.md) | `topbar`、`dock`、`drawer`（5 页签含音频）、`context_menu`、`welcome`（含固定可用的音频舞台）、`toast`、`tooltip` 布局、槽位与命中区 | 修改任何界面组件布局、文案或点击逻辑 |
| **L3 运维** | [配置、外部工具与签名/完整性排障](03-operations/config-and-tools.md) | `mpv.conf`（WASAPI 安全默认）、`input.conf`（F9）、`runtime/` 私有程序集（含 SoXR）、内置字体、`lg-dialog`/`lg-settings`、完整性级别与 MOTW 处理、`lg_ui_prefs.json` 合并规则 | 修改默认配置、键位、文件关联或修复启动安全警告 |
| **L3 验收** | [验证手册与历史踩坑避雷](03-operations/verification-and-handoff.md) | 纯净 `PATH` 独立启动校验、音频真实设备/状态机验收方法、实机视觉截屏脚本、全量功能回归清单与高危禁区复盘 | **每次改动交付前必跑** |
| **L3 网页** | [YouTube 与网页直连](03-operations/youtube-streaming.md) | 网页直连当前状态、yt-dlp 启动器与本地中转、已知故障根因与禁忌 | 排查 bilibili / YouTube 播放或改网页链路 |

---

## 三、不可破坏的核心红线（Hard Invariants）

任何后续迭代**必须**同时守住以下 8 条底线：

1. **绝不破坏原版 Apple iOS 26 纯透液态玻璃质感**
   - 常规面板（顶栏 `s1`/`s2`、底栏 `s0`、抽屉 `s3`、Toast `s4`、缩略图 `s6`、欢迎页 `s7`）**严格 `assVeil = 0.0`**，严禁在 ASS 叠加层叠加半透明黑底/实心压底遮罩（历史教训：会彻底毁掉液态玻璃通透度与折射感）。
   - 仅弹窗/菜单/Tooltip（`s5`/`s9`/`s10`/`s8`）使用原版极轻补偿 `popVeil = 0.04 + 0.28 * opT_g`。
2. **UI 严格浮于所有字幕之上，且绝不移动、隐藏或修改字幕结构**
   - **禁止**在 Lua 中因 UI/抽屉/菜单显隐去自动修改 `sub-pos`、`secondary-sub-pos`、`sub-margin-*`、`sub-ass-style-overrides` 或 `sub-visibility`（会破坏复杂 `\pos`/卡拉 OK 特效 ASS 字幕结构）。
   - 正确机制已由底层定制 `libplacebo`（`//!HOOK POSTSUB`）+ `mpv.conf`（`blend-subtitles=yes`）原生保证：字幕先于玻璃合成，玻璃实时折射模糊字幕，UI 控件文字锐利绘制在最顶层。
3. **播放列表与右键菜单中的本地文件始终显示文件名**
   - 即使音频/视频容器内嵌了 `title` / RIFF `INAM` 元数据，本地文件条目在播放列表抽屉、专辑持久化、M3U8 导出及右键菜单「播放列表」子菜单中也**必须始终显示本地文件名**（仅 `http://` 等网络流允许显示流标题）。
4. **侧边栏按钮页签记忆规则（5 页签：列表 / 轨道 / 画面 / 工具 / 音频）**
   - 点击底栏侧边栏按钮（`dock_playlist`）或按 `Tab`（`lg-toggle-drawer` 无参调用）：**启动后首次打开必显示「播放列表」（`playlist`）标签；此后每次打开均恢复最近一次打开的标签**（包含抽屉顶部切页、`F5`/`F6`/`F7`/`F8`/`F9`、底栏字幕按钮、顶栏工具按钮打开过的标签）。`main.lua` 的 0-based `TAB_INDEX` 与 `drawer.lua` 的 1-based 索引必须同步覆盖 `audio=4`（视图侧为 5），相关循环/夹取值一律由表长度派生。
5. **默认极光欢迎页拖动零卡顿**
   - 保持 `window-dragging=no` + LuaJIT FFI `SetWindowPos(..., 0x4015)`（必带 `SWP_ASYNCWINDOWPOS`）、坐标去重，以及拖动期间暂停空闲 `av://lavfi` 60fps 极光流与跳过 `render_frame`。
6. **保留原版全部基础能力与绿色便携性**
   - 不得退化 `vo=gpu-next` 10-bit/HDR、D3D11VA 硬解、LuaJIT `ffi`、内置 `select.lua` 23 项官方 `menu-data`、PotPlayer 多专辑/相似剧集自动加载/9 种排序/搜索/拖拽重排/导入导出、`lg-dialog.exe`、`lg-settings.exe`、GIF 录制、缩略图预览与音频频谱；音频默认必须保留 WASAPI 安全共享、无缝播放、原生 SoXR 私有运行时与普通视频性能降级路径。
   - 根目录保持整洁（全部 124 个编译依赖 DLL 收归 `runtime/` 私有程序集），且必须在纯净 `PATH=C:\Windows\System32;C:\Windows` 下独立运行。
7. **禁止本地自签名；发布二进制保持未签名（或使用受公共信任的证书）**
   - 自签名证书在其它电脑上默认不受信任，会给 exe 带来“未知发布者 / 打开文件 - 安全警告”；项目二进制（`mpv.exe`、`mpv.com`、`lg-dialog.exe`、`lg-settings.exe`）保持未签名，不再用旧本地证书重签，也不再分发 `LiquidGlassMPV-CodeSign.cer`。`d3dcompiler_43.dll` 保留微软原签名不动。
   - 根目录及子文件必须保持 **Medium** 完整性级别（`icacls <ROOT> /setintegritylevel "(OI)(CI)Medium" /T /C`，管理员）；带 **Low Mandatory Level** 的目录/文件在资源管理器双击会被“打开文件 - 安全警告”拦截。下载锁（`Zone.Identifier`）可用 `mpv-register.bat` 或 `Unblock-File` 递归清除。
8. **音频引擎所有权与偏好合并不可破坏**
   - `state.audio` / `state.audio_status` 的运行时写入归 `services/audio_engine.lua`；`@lg_eq/@lg_crossfeed/@lg_limiter` 只由引擎重建。`lavfi-complex` 不走引擎：纯音频舞台帧图（`showwaves[vo]`，`[lgbg]` 标记）由 `main.lua` 的 `sync_tracks()`/路径观察器挂载与清理，`media_actions.toggle_audio_viz()` 负责换成 `showspectrum` 并在关闭时恢复舞台图或清空；两者不能破坏对方状态。
   - `lg_ui_prefs.json` 必须读改写合并，同时保留旧 5 个 UI 字段、`audio` 子对象及未知顶层字段；Bit-Perfect 生效时 `add_volume/set_volume/toggle_mute` 不得写实际音量/静音并须提示。
   - 不在 `mpv.conf` 钉死 `audio-format` / `audio-samplerate`，不在运行时把具体 `audio-format` 复位成 `no/auto`；`BIT-PERFECT` 徽章必须同时满足真实独占且实际输出采样率/声道数/PCM 容器格式与源一致。本地文件名始终显示文件名，CUE 去重不得删除视频或在文件夹自动载入中叠出重复曲目。

---

## 四、工作区目录总览

```text
LiquidGlass-MPV/
├── yt-dlp.exe / yt-dlp-core.exe     # 网页直连解析启动器与核心（两者必须同级）
├── mpv.exe / mpv.com                # 定制重编的主程序（未签名；内嵌定制 libplacebo v7.416.0 + SxS 清单）
├── d3dcompiler_43.dll               # 微软原签名 D3D 编译器（勿重签/勿移动/勿删除，见 config-and-tools.md）
├── runtime/                         # Win32 SxS 私有程序集（runtime.manifest + 124 个 clang64 运行时 DLL）
├── mpv-register.bat                 # 完整性修复 + 解除下载锁定 + 可选文件关联注册脚本
├── mpv-unregister.bat               # 注销与清理脚本
├── README.md                        # 面向最终用户的使用说明
├── AGENTS.md                        # 项目专属开发与排查约定
├── docs/                            # 本工程分层交接文档（L0–L3）、音频架构、快速上手与 YouTube 记录
├── installer/                       # 上游安装/更新脚本、build-portable.ps1（生成绿色压缩包）及图标
├── mpv/fonts.conf                   # Fontconfig 便携字体配置
└── portable_config/
    ├── mpv.conf                     # 渲染管线、WASAPI 安全默认、无边框、字幕混合与截图核心配置
    ├── input.conf                   # 键位与鼠标映射（F9 音频页签；绑定至 lg-* script-message）
    ├── shaders/liquid_glass.glsl    # 7 Pass 液态玻璃着色器（OUTPUT 重盒/极光 + POSTSUB 磨砂玻璃）
    ├── fonts/                       # 内置 5 个中英文字体（HYQiHeiX1 + HarmonyOS Sans SC）
    ├── assets/                      # 内置矢量素材：nwn_eye_ass.lua（Neverwinter「眼」徽记纯 ASS 模块，欢迎页左下隐藏按钮）+ nwn_eye_liquid_glass.svg
    ├── sfx/                         # 彩蛋音效素材：15 个 NWN1 原版 WAV（MCI 复音播放，见 sfx/README.txt）
    ├── tools/                       # lg-dialog / lg-settings / 网页中转与解析启动器
    ├── watch_later/                 # 播放进度、lg_ui_prefs.json、lg_recent.json、lg_playlists.json
    ├── cache/                       # mpv/libplacebo 的 DXBC 着色器缓存（可安全清空，首次播放自动重建）
    ├── screenshots/                 # 截图与 GIF 导出目录
    └── scripts/liquid_glass_ui/     # 自研液态玻璃 Lua UI 引擎（31 个 .lua：main + core 5 + services 18 + views 7）
        ├── main.lua                 # 唯一入口、状态机、事件分发、帧循环、FFI 异步拖窗
        ├── core/                    # ass_draw / hit_test / spring / theme / icons
        ├── services/                # audio_engine / audio_presets / shader_bridge / playlist_manager / mpv_menu / media_actions / dialogs / thumbnails / ui_sfx / 网页与 B 站服务
        └── views/                   # topbar / dock / drawer / context_menu / welcome / toast / tooltip
```
