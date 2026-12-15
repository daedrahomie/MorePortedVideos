# 验证手册与历史踩坑避雷（L3）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[配置、外部工具与自签名](config-and-tools.md)

---

## 一、交付前必跑的基础验收检查（含音频迭代新增项见第六节）

> **重要**：Windows 下 `mpv.exe` 是 GUI 子系统程序（PowerShell 直接调用不会等待退出且无标准输出），**自动化命令行验收请始终调用 `mpv.com`**，并在纯净系统 `PATH` 下测试以验证 `runtime/` 私有程序集的真正独立便携性！

### 1. 纯净环境独立启动与引擎能力冒烟
```powershell
$ws = 'I:\Games\LiquidGlass-MPV'   # 按实际工作区替换
$smoke = Join-Path $env:TEMP 'lg_smoke.lua'
@'
local mp = require 'mp'
mp.add_timeout(1.4, function()
    local ffi_ok = pcall(require, 'ffi')
    local md = mp.get_property_native('menu-data')
    print(string.format('SMOKE vo=%s ffi=%s menudata=%d blend=%s sub_pos=%s',
        tostring(mp.get_property('current-vo')), tostring(ffi_ok),
        type(md)=='table' and #md or 0,
        tostring(mp.get_property('blend-subtitles')),
        tostring(mp.get_property('sub-pos'))))
    mp.command('quit 0')
end)
'@ | Set-Content -Path $smoke -Encoding UTF8

$env:PATH = 'C:\Windows\System32;C:\Windows'
& "$ws\mpv.com" --version
& "$ws\mpv.com" --mute=yes --geometry=1280x720 --save-position-on-quit=no --script="$smoke"
```
**通过标准**：
- `--version` 显示 `libplacebo version: v7.416.0`（定制版）且无缺 DLL 报错（退出码 `0`）；
- 冒烟输出：`vo=gpu-next`、`ffi=true`、`menudata=23`、`blend=yes`、`sub_pos=100.000000`，无 Lua 报错、无 GLSL 编译错误/警告，退出码 `0`。

### 2. 视觉截屏验证（`POSTSUB` 字幕穿透 + 21:9 黑边 + 极光欢迎页）
用 `av://lavfi:testsrc2=size=1280x720` 与 `1280x540`（21:9）配合包含底栏常规字幕及 `\pos(1060,360)` / `\pos(420,380)` / `\pos(450,48)` 硬编码坐标的 `.ass` 字幕文件，使用 `lg-debug-set` 脚本消息组合截屏（`screenshot-to-file <path> window`）：
- `mp.commandv('script-message', 'lg-debug-set', 'ui', 'on')`
- `mp.commandv('script-message', 'lg-debug-set', 'drawer', 'playlist')`
- `mp.commandv('script-message', 'lg-debug-set', 'submenu', '2')`

**必须人工或视觉模型逐像素核验的 5 点**：
1. 顶栏、底栏、右侧抽屉、右键菜单保持 100% 原始液态玻璃通透折射（绝无实心黑盒）；
2. 重叠区域的全部字幕（含 `\pos` 特效 ASS）均位于玻璃背面呈现磨砂与边缘折射，**零位移、零隐藏**；
3. 界面文字、图标、滑块与菜单项全部锐利悬浮在玻璃正上方（绝不可出现 UI 文字被模糊）；
4. 21:9 场景上下黑边纯净，黑边区字幕无纵向压扁；
5. 空载欢迎页流动极光、MPV 图标与最近播放列表清晰锐利。

### 3. 侧边栏按钮页签记忆验收（需求 4）
加载视频后通过实时 `lg-toggle-drawer` 验证以下状态序列并截屏确认：
1. 首次触发 `lg-toggle-drawer`（无参）→ 必开 **`playlist`（列表）**；
2. 切换至 **`video`（画面）**（抽屉表头点击或 `lg-toggle-drawer video`）→ 关闭（无参 `lg-toggle-drawer` / `lg-escape` / 点空白区）→ 再次无参 `lg-toggle-drawer` → 必恢复 **`video`（画面）**；
3. 触发 `dock_subs`（`tracks`）或 `top_info`（`tools`）→ 关闭 → 再次无参 `lg-toggle-drawer` → 必恢复对应最近标签；
4. 全程验证 `sub-pos == 100`、`sub-visibility == true`、`sub-ass-style-overrides == ""`。

### 4. PotPlayer 播放列表与内嵌元数据文件名不变验收
1. 构造含 RIFF `INFO/INAM` 内嵌标题（如 `JUNK_TITLE`）的 `Show_02.wav` 及同目录 `Show_01.wav`、`Show_03.wav`、`Unrelated_Clip.wav`；
2. 打开 `Show_02.wav` 后断言：
   - 相似剧集自动加载精确为 3 项（排除 `Unrelated_Clip.wav`），且当前播放不中断；
   - mpv 原生 `playlist` 确实读入了内嵌 `title`，但 `drawer.lua`、`playlist_manager` 专辑/M3U8 导出及 `mpv_menu.build_tree` 的「播放列表」子菜单（`node.children`）**全部始终显示本地文件名 `Show_02.wav`**；
3. **测试收尾必做**：清理 `%TEMP%` 临时音视频/截图，还原 `portable_config/watch_later/lg_ui_prefs.json`、`lg_recent.json`（切勿把测试记录留给用户），并确保测试命令始终加 `--save-position-on-quit=no` 防止污染 `watch_later/`。

### 5. 签名与完整性核验（2026-12-15 更新）
```powershell
$ws = 'D:\LiquidGlass-MPV'
@('mpv.exe','mpv.com','portable_config\tools\lg-dialog.exe','portable_config\tools\lg-settings.exe') |
  ForEach-Object { $s = Get-AuthenticodeSignature "$ws\$_"; "$($_): $($s.Status)" }
icacls "$ws\mpv.exe" | Select-String 'Mandatory Label'
```
预期：四个自制二进制均为 `NotSigned`（不要本地自签名、不要导入旧 `CodeSign.cer`）；`icacls` 显示 `Medium Mandatory Level`。`d3dcompiler_43.dll` 保留微软原签名 `Valid`，切勿重签。

---

## 二、历史踩坑与高危禁区（务必牢记，切勿重蹈覆辙）

| # | 踩坑现象 | 根因 | 正确做法 |
| :---: | :--- | :--- | :--- |
| 1 | **给 UI 加了深色半透明 ASS 遮罩导致液态玻璃彻底报废** | 在 ASS 层铺底压暗会把 GPU 折射与色散全部糊成黑灰块 | 严守常规面板 `assVeil = 0.0`；层级问题已由定制 `POSTSUB` 管线从根解决 |
| 2 | **用 `sub-pos` / `MarginR` / `sub-visibility` 让字幕避让 UI** | 会破坏复杂 `\pos`/卡拉 OK ASS 特效结构，且退出时易污染 `watch_later` | 严禁任何自动修改字幕属性的代码；保持 `blend-subtitles=yes` + `POSTSUB` |
| 3 | **尝试退回旧后端 `vo=gpu` 解决字幕顺序** | `vo=gpu` 单文件限 16 个 `//!PARAM` 且每次改参数触发 `shaderc` 全量重编译卡死 | 必须坚守 `vo=gpu-next` + 定制 `libplacebo` |
| 4 | **在 `mpv` 中只改实时渲染漏改截屏函数** | 上游 `mppl_video_screenshot()` 在 `blend_subs` 下把 OSD 和字幕一并塞进 `&image`，导致截屏 UI 变模糊 | 已在 `video/out/gpu_next/video.c` 拆分 `OSD_DRAW_OSD_ONLY`→`&target` 与 `OSD_DRAW_SUB_ONLY`→`&image`，未来升级 mpv 源码必须保留此补丁 |
| 5 | **默认欢迎页拖动窗口严重卡顿** | `SetWindowPos` 缺 `SWP_ASYNCWINDOWPOS` (`0x4015`) 同步阻塞 D3D11 线程 + 60fps 极光流抢占 | 保持异步标志 `0x4015`、坐标去重及拖动期暂停空闲极光流 |
| 6 | **Windows `cmd /c mkdir` 创建播放列表目录静默失败** | mpv `expand-path "~~/"` 返回正斜杠 `/`，被 `cmd` 当成命令开关 | `playlist_manager.lua` 中 `ensure_dir` 必须先将 `/` 转为 `\` |
| 7 | **静态 `libplacebo.a` 链接 `mpv.exe` 报 `std::__1::to_chars` 未定义** | `libplacebo` 内 `convert.cc.obj` 用了 C++ `libc++`，C 链接器默认不带 `-lc++` | 在 `libplacebo.pc` 补 `-lc++` 并在 mpv Meson 传 `-Dc_link_args=-lc++` |
| 8 | **新编 `mpv.exe` 报 `-1073741515` (`0xC0000135`)** | MSYS2 `avformat-63.dll` 依赖 `libcurl-4.dll`（基础包未自动拉取） | 必装 `mingw-w64-clang-x86_64-curl` 并用 `llvm-objdump -p` 递归全量采集 DLL 到 `runtime/` |
| 9 | **`sidebar_opened_once` 开关导致先开轨道/工具后再点侧边栏重置回列表** | 仅在无参调用时置位忽略了其他入口已打开的标签 | 已移除 `sidebar_opened_once`，改以 `last_drawer_tab = "playlist"` 初值统一收敛 |
| 10 | **在 PowerShell 5.1 中用内联双引号传 Python/Bash 单行命令被吃引号** | PS 5.1 会剥离传给原生进程的双引号 | 复杂测试/构建命令一律先写成 `.py` / `.sh` / `.lua` 临时脚本文件再执行 |

---

## 六、音频迭代验收方法与本轮实测记录（2026-12-15）

> **状态说明**：2026-12-15 root 已在完成实现后执行三轮交叉验证，结果补录于本节 §4/§5。测试机系统 DPI 为 150%（144 DPI）；测试用 44.1 kHz/16-bit、96 kHz/24-bit WAV、两轨 CUE 与 21:9 lavfi 视频均为 `%TEMP%` 合成夹具，未改动 foobar2000 目录，最终已清理临时文件并还原 `watch_later` JSON。

### 1. Lua 语法门（全部模块，临时脚本用后删除）

在项目根 PowerShell 中执行；脚本只写 `%TEMP%`，不启动常驻 UI：

```powershell
$ws = (Get-Location).Path
$tmp = Join-Path $env:TEMP ("lg_audio_syntax_{0}.lua" -f [guid]::NewGuid().ToString('N'))
$luaFiles = Get-ChildItem "$ws\portable_config\scripts\liquid_glass_ui" -Recurse -Filter *.lua -File
$lines = @("local mp = require 'mp'", "local bad = 0", "local files = {")
foreach ($f in $luaFiles) {
  $lines += "  [==[" + ($f.FullName -replace '\\','/') + "]==],"
}
$lines += @("}", "for i = 1, #files do",
  "  local fn, err = loadfile(files[i])",
  "  mp.msg.warn((fn and 'SYNTAX_OK ' or 'SYNTAX_FAIL ') .. files[i] .. (err and (' :: ' .. tostring(err)) or ''))",
  "  if not fn then bad = bad + 1 end",
  "end", "mp.msg.warn('SYNTAX_TOTAL=' .. tostring(#files) .. ' FAIL=' .. tostring(bad))",
  "mp.command('quit')")
Set-Content -LiteralPath $tmp -Value ($lines -join "`n") -Encoding UTF8
$oldPath = $env:PATH; $env:PATH = 'C:\Windows\System32;C:\Windows'
try {
  & "$ws\mpv.com" --no-config --ao=null --vo=null --no-video --idle=yes --msg-level=all=warn --script=$tmp 2>&1
} finally {
  $env:PATH = $oldPath
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
```

期望：输出 `SYNTAX_OK` 覆盖所有模块（当前应为 31 个 `.lua`，若新增模块页面计数同步增加），`FAIL=0`；退出码 0。语法门之外仍需红线审计：无新增全局污染、无新增常规面板 `round_rect` 暗底/veil、`TAB_INDEX`/`TABS` 覆盖 5 页签、`SLOT_COUNT=11` 与着色器 `PARAM` 一一对应。

### 2. 配置解析与默认值抽查

```powershell
& .\mpv.com --no-config --ao=help
Select-String -Path .\portable_config\mpv.conf -Pattern '^(vo|video-sync|ao|audio-exclusive|audio-fallback-to-null|gapless-audio|audio-channels|replaygain|replaygain-clip)='
Select-String -Path .\portable_config\input.conf -Pattern '^F9\s'
```

期望：`ao=help` 含 `wasapi`；`mpv.conf` 保持 `vo=gpu-next`、`video-sync=display-resample`、`ao=wasapi`、`audio-exclusive=no`、`gapless-audio=yes`，且**不含** `audio-format=` / `audio-samplerate=` 钉死项；`input.conf` 有 `F9 script-message lg-toggle-drawer audio`。`mpv.com` 正常加载真实配置的冒烟由 root 执行并核对 `lg_last_run.log` 无 option/parse 错误。

### 3. 服务级逻辑抽查（不污染项目 `watch_later`）

在 `%TEMP%` 用 `mpv.com --no-config --ao=null --vo=null --no-video --idle=yes --script=<临时脚本>` 加载 `services.dialogs/playlist_manager/media_actions`，把 `actions.ui_prefs_path` 指向 `%TEMP%` 的夹具 JSON。建议断言：

1. `dialogs.scan_media(tmpdir)`：含 `album.cue`（`FILE "album.flac" WAVE`）、`album.flac`、`video.mp4`、`extra.wav` 时返回 CUE、视频、未引用音频，**不返回**被引用 FLAC；扩展名（flac/ape/wav/wv/alac/m4a/tak/tta/dsf/dff/dts/opus/aiff/aif/mka/cue）都被识别；非媒体过滤保持。
2. `playlist_manager._classify("x.cue"/"x.dsf"/"x.aiff") == "audio"`，视频仍为 `"video"`；对直接被 CUE 引用的音频调用 `on_file_loaded` 不追加；对视频调用 folder 自动载入时不追加被 CUE 引用的音频，保留 CUE。
3. `save_ui_prefs()` 对夹具对象反复读写：旧 5 字段更新/保留正确，`audio` 标量、`eq_bands` 数组、嵌套未知字段和未知顶层字段都保留；`load_ui_prefs()` 仍只读旧 5 字段。
4. 设置 `state.audio_status={bitperfect_active=true}` 后 stub/记录 `mp.set_property_number` 与 `mp.commandv`：`add_volume`、`set_volume(…, true)`、`toggle_mute` 的写入次数为 0、`state.volume` 不变，各产生一次标题 `Bit-Perfect 已锁定音量` 的 Toast；`bitperfect_active=false` 后恢复。
5. 不调用真实文件对话框即可检查 `open_eq_preset` 走 `powershell.exe` 回退且脚本过滤为 `*.feq`；真实对话框交互由 root 手测/自动化补录。

夹具和脚本（含截图/临时日志）放在 `%TEMP%`，用后删除；**不要**为测试改写项目 `watch_later` JSON 或清缓存。子任务已验证上述核心路径（见本节状态说明），集成回归仍待 root 重跑。

### 4. 真实音频功能与状态机

建议 root 在 `%TEMP%\lg_audio_fixtures` 生成 44.1 kHz/16 bit 与 96 kHz/24 bit WAV、带 ReplayGain 标签样本（或 mock 属性）及 18 行合法 `.feq`，通过真实应用脚本启动（`--save-position-on-quit=no`、`--watch-later-directory="$env:TEMP\lg_audio_wl"`、`--log-file="$env:TEMP\lg_audio_test.log"` 隔离项目数据），逐项记录 `[audio]` 日志与 UI：

| 验收项 | 操作/注入 | 期望（本轮已按此核验） |
| :--- | :--- | :--- |
| 启动与设备枚举 | 正常启动无媒体→打开音频页（F9） | 无 Lua 错误；`audio-device-list` 显示且可选，刷新不阻塞帧循环 |
| 设备切换/失败回退 | 切到可用设备；再切到不存在/被占用设备（可临时 mock `audio-device-list` 或拔设备） | 成功切换；失败按 stage 回退并 Toast、写 `[audio] trial fallback`，播放器不静默/卡死 |
| 独占确认与失败 | 独占开/关；使用不支持独占或被占用的设备 | 只有日志 `Accepted ... (exclusive)` 后 `exclusive_active=true`；失败回退共享并标记 `degraded`（Bit-Perfect 意图保留） |
| Bit-Perfect | 纯音频下开 Bit-Perfect；检查 mpv 属性快照与恢复；切回视频/关 Bit-Perfect | 生效态无 `@lg_*`、RG=no、SoXR 空、采样率 0、源格式、音量 100、`video-sync=audio`；退出恢复原 `video-sync`/音量/mute/音高修正与用户 DSP |
| 音量锁定 | Bit-Perfect 生效后按 ↑/↓/M、滚轮、滑块 API | 不写 volume/mute，出现锁定 Toast；退出后恢复并可调 |
| SoXR/采样率/格式 | 四档重采样、六档采样率、三种格式 | 属性与 `/audio dump` 符合映射；普通共享 auto 不写具体 `audio-format`、由 mpv 原生选择；显式格式与 Bit-Perfect 映射正确；无属性错误 |
| ReplayGain | no/track/album、±15 预增益/回落、clip 开关 | 属性正确；纯 Bit-Perfect 时旁路；有/无标签表现符合预期 |
| EQ/.feq/Crossfeed/Limiter | 20 预设、拖动单频段、导入合法/非法 `.feq`、开关 DSP | 标签顺序 `@lg_eq→@lg_crossfeed→@lg_limiter`，外部 AF 不动；非法导入报错且保留旧曲线；JSON 持久化 |
| 频谱共存 | 纯音频/普通模式开 `Ctrl+A`，同时调整 EQ/Bit-Perfect | `lavfi-complex` 仅由 `media_actions` 管理，引擎不清除；关闭频谱后 DSP 仍正常 |
| CUE/格式与文件名 | 打开含 `cue+flac+mp4` 的 TEMP 目录、直接打开被引用 flac、切自动载入三模式 | 文件夹自动载入不重复专辑、视频仍在；CUE/本地条目显示文件名；直接单轨不被自动追加 |
| 音频舞台/顶栏徽章 | 播放纯音频，分别处于普通、待确认、独占确认、Bit-Perfect verified、降级 | 舞台可见且显示源/DSP/输出；徽章仅按真实状态出现/裁掉；`state.audio_status` 缺字段的 fixture 不崩 |

**第 2 轮实测结论（真实 WASAPI + 项目完整脚本；`--save-position-on-quit=no`；主机 `PATH=C:\Windows\System32;C:\Windows`）**

- 基础启动：`vo=gpu-next`、`ffi=true`、`menudata=23`、`blend=yes`、`sub_pos=100.000000`；`audio_engine.start` 成功枚举 10 个设备，启动/正常路径 0 个 Lua 错误、0 个 GLSL 错误、0 个 lavfi 初始化失败。
- 44.1 kHz/16-bit WAV：`audio-params = s16/44100/2ch`。共享模式下各端点实际打开为其混音规格（44.1 kHz float 或 48 kHz float）；独占在 Ethos DAC 上协商为 `s16 @ 44100Hz -> s16 (16/16 bits) (exclusive)`，在 Headphone (Prism Sound) 上只接受 `s32 @ 48000Hz -> s32 (24/24 bits) (exclusive)`。后者 `bitperfect_active=true` 但严格 `bitperfect_verified=false`，`downgrade_reason="设备 48 kHz ≠ 源 44.1 kHz；格式 s32 ≠ 源 s16"`；同端点换成 AKG {0734…} 后接受 44.1k/s16，verified=true，顶栏同时出现 `WASAPI EXC` + `BIT-PERFECT`。
- 96 kHz/24-bit WAV：Ethos DAC 独占实测由 `audio-params = s32/96000` 输出 `audio-out-params = s32/96000/2ch`（日志 `Accepted as stereo s32 @ 96000hz -> stereo s32 (32/32 bits) (exclusive)`），SoXR VHQ LP 属性读回 `resampler=soxr,precision=28,cheby=0,phase_shift=10,cutoff=0.97`；VHQ MP 为 `phase_shift=0`，HQ 为 `precision=20,cutoff=0.95`。请求 `float` 时 Ethos 回落 `s32 @ 48000Hz`，遥测如实记录，不冒充 float 输出。AKG / 其它端点不支持 96k 时同理显示协商到的实际 48k/44.1k。
- Bit-Perfect：在 Ethos（44.1/16 与 96/24）及 AKG（44.1/16）上 `video-sync=display-resample → audio`、`volume=72 → 100`、`audio-pitch-correction=yes → no`、`af` 三个自有标签全部移除、`replaygain=no`、`audio-samplerate=0`、`audio-swresample-o=""`、`audio-exclusive=yes`；退出/切到 21:9 视频/重载纯音频后全部按快照恢复，切回纯音频自动再次进入。Bit-Perfect 中 `lg-volume -13` 与 `lg-toggle-mute` 后仍 `volume=100`、`mute=false` 并 Toast 锁定；`ui_sfx` 彩蛋开启时播放位置继续推进、Bit-Perfect 状态不变。
- 失败回退真实注入：先让测试实例在 Headphone 上独占播放，再让独立 mpv 进程以独占方式占住 Ethos；将项目切到被占用的 Ethos 时 WASAPI 返回 `AUDCLNT_E_DEVICE_IN_USE (0x8889000a)` 并初始化失败。引擎在候选静默窗口内未被多条 `Accepted` 误导，stage 1 共享重试失败后恢复上一设备 Headphone 独占并重新载入原音频（播放位置约 10.47s 继续），最终 `current-ao=wasapi`、`audio-out-params=s32/48000`、config exclusive=true；随后关独占再切被占用 Ethos，stage 2 恢复 Headphone 共享（float/48000）并继续播放；再开 Bit-Perfect 回到 Headphone 独占。该故障注入用例中 WASAPI 的 `Error initializing device` 属预期，非注入场景 0 error。
- 滤镜链与导入：`@lg_eq → @lg_crossfeed → @lg_limiter` 标签顺序实测正确；Classic V 18 点曲线（如 55Hz +5 dB）、单频段 `eqgain 3,4.5`、`eqgain 5,-2.5` 生效且 `preset_dirty=true`；导入含中文/空格路径的 `自定义 预设.feq` 后 18 点值 `[3,-2,0,1,2,0,-3,-4,1,2,3,0,-1,-2,4,5,2,1]` 准确写入 `af` 与持久化；`reset` 归零并保留 EQ 开关；Crossfeed 0.6 / Limiter -1.0 dB 对应 `limit=0.89125094:attack=5:release=50:level=0:latency=1`。ReplayGain 三态、±preamp/fallback、clip 属性读回正确；gapless、S/PDIF、声道三模式读回正确。异步频谱开启时三标签仍保留；关闭时恢复舞台帧图（无 DSP 丢失）。
- 舞台/频谱/音轨：纯音频 `lavfi-complex` 实测为 `[aid1]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]`，OUTPUT 极光着色器在真实帧上运行，`screenshot-to-file ... window` 对纯音频也能成功；用第二外部音轨构成的纯音频两轨场景验证 `cycle_audio` 从 aid2→aid1→aid2 正确、舞台图随选中轨重建、频谱开/关后恢复舞台图且输入采样率随轨变化。
- 格式/红线回归：两轨 CUE 实测 `playlist=1, chapters=2, duration=3`，同目录被引用 WAV 未重复入列；含中文/空格/`#`/`&` 的 48 kHz WAV 可播放；音频↔21:9 视频↔空闲极光反复切换全程 `sub-pos=100`、`sub-visibility=true`、`sub-ass-style-overrides` 为空，`video-sync=display-resample`、`vo=gpu-next`、`blend-subtitles=yes` 保持；快速连点（DSP 12 连发 + 独占/Bit-Perfect/设备热切序列）结束后 `pending=false`、`current-ao=wasapi`、配置为最后意图且 0 Lua 错误。

### 5. 视觉与回归

- 以 1280×720 与 1920×1080（可行时 100%/125%/150% DPI）打开 `lg-debug-set drawer audio`，截取音频页顶部/设备与模式/重采样与 RG/DSP 与 EQ 底部，确认 5 页签不裁字不重叠、无 ASS 暗底、文字不溢出、滚动命中裁剪正确、无引擎/GLSL/lavfi 错误。
- 回归视频：普通视频下 `vo=gpu-next`、`video-sync=display-resample`（或性能看门狗降级）保持；全屏玻璃、字幕 `\pos`、右键菜单、`sub-pos/sub-visibility/sub-ass-style-overrides` 不被触碰；TAB 记住 F9 音频页。
- 回归既有格式/自动加载：视频分类与文件名不变量、`mpv_menu`、M3U8 导出；`lg_ui_prefs.json` 同时保留 `audio`、旧 5 字段及未知字段。
- 收尾：按冻结契约由 root 清理 `%TEMP%` 夹具、测试日志/临时 watch-later、`cache/*`、`screenshots/*` 与自启进程；核对三个 watch-later JSON 仍可解析。

**第 3 轮实测结论**

- 实机预览（Windows 150% DPI）：1280×720 与 1920×1080 均截取并人工检查了纯音频舞台（常规共享状态与真实独占 `BIT-PERFECT` 状态）、音频抽屉顶部/设备与模式/重采样与 RG/DSP/EQ 底部、21:9 ASS 字幕常规与抽屉玻璃叠加、右键三级菜单叠加；另在 800×500 极窄窗口实机复查舞台、抽屉顶部与底部。关键预览保存在 `docs/assets/audio-verification/`：`720_stage_regular.png`、`720_stage_bitperfect.png`、`720_drawer_dsp.png`、`720_drawer_bottom.png`、`1080_stage_regular.png`、`1080_drawer_top.png`、`1080_drawer_dsp.png`、`720_video_glass_sub.png`、`720_video_menu.png`。
- 视觉结论：纯音频舞台背景为真实动态极光，卡面/顶栏/底栏/抽屉有折射与高光边缘，`s5` 菜单/字幕穿透仍保持 POSTSUB 合成顺序；21:9 上下黑边纯净，底部字幕可在底栏玻璃后辨认且 UI 文字在其上锐利；五页签在 720p/1080p（150%）与 800×500 实机均可读、无重叠、不裁字；新音频控件全部使用白/强调色低 alpha 与细描边，无新增 ASS 暗底。发现并修复的视觉问题：纯音频无视频轨导致舞台/抽屉背景纯黑且 `screenshot-to-file window` 失败（改为 `[lgbg]` 舞台帧图）；底部提示文字对比度低（改 `text_secondary`/0.92 alpha/17s 行距）；顶栏短文件名被取整误截成 `probe.w...`（标题预算 ceil+2s 修复）。
- 无头 DPI/窄窗响应式审计（真实 `views/drawer.lua` + `ass_draw`，遍历 9 组 `w×h×DPI`：1280×720、1920×1080 各 100%/125%/150%，再加 800×500@100%/150%、640×420@150%）：每组滚动遍历全部音频控制并检查 `W_hit` 裁剪边界，所有控件均可达、0 个越界命中、五页签自适应 icon/gap/font 总宽均不超过 `tab_w` 预算且无重叠；结果 JSON 与审计脚本已在最终清理中删除。
- 对抗边界：无元数据/中文特殊字符路径、CUE、两音轨切换、DSP/独占快速连点、纯音频双音轨 `audio_viz` 开关、`ui_sfx` 彩蛋与 Bit-Perfect 共存通过；未进行实际真实 DSF/DFF/APE/TAK/TTA/ALAC/FLAC 文件听测、SACD ISO、外置 S/PDIF 接收机比特流、原生 `.feq` 文件对话框的自动点选（选择器过滤/路由与服务级导入已测）及 100%/125% 系统 DPI 的实机截屏（后三者以兼容边界/无头布局覆盖如实记录，不冒充通过）。
- 术语修订复验（2026-12-15）：移除 UI 中的“Hi-Fi 直通”“握手”“源码 PCM”“自动原生”“无标签回落”“前置增益”“频谱可视化”等不准确/口语化文案，统一为 `Bit-Perfect`、`WASAPI 独占/共享`、`WASAPI 端点初始化`、`DSP 全旁路/无 DSP 处理`、`自动（默认）`、`不指定`、`跟随源格式`、`预放大（Preamp）`、`Fallback 增益`、`Crossfeed 交叉馈送`、`alimiter 前视限幅器`、`S/PDIF 比特流透传`、`频谱分析（showspectrum）` 等准确术语；1280×720、1920×1080 与 800×500 全部重截确认长标签不截断，31 个 Lua 模块 `loadfile` 通过，`docs/assets/audio-verification/` 的预览图已同步更新。
