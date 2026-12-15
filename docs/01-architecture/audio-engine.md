# 音频引擎与高保真链路（L1）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[系统总体架构](overview.md) · [液态玻璃渲染管线](rendering-and-shader.md) ｜ 实施契约：[高品质音频迭代冻结契约](../03-operations/audio-design-contract.md) ｜ 模块接口：[核心业务服务](../02-modules/services.md)

本文说明 LiquidGlass-MPV 2026-12-15 音频迭代的实际架构、状态机、DSP 顺序、格式策略、foobar2000 能力边界与排障方法。冻结契约仍是字段与验收的权威来源；本文负责把“谁拥有什么、数据怎样流动、用户能期待什么”讲清楚。

---

## 一、事实基线与边界

- 运行时基线：`mpv v0.42.0`、`FFmpeg 9.1`、定制 `libplacebo v7.416.0`；本机 `--ao=help` 只有 `wasapi`、`null`、`pcm`。
- 便携私有程序集包含 `libsoxr.dll`、`swresample-7.dll`、`avfilter-12.dll`；SoXR 档位通过 `audio-swresample-o` 交给 mpv，不引入系统安装的 foobar2000 或额外音频框架。
- Windows 上默认输出为 WASAPI 共享模式，Bit-Perfect 是每个音频配置显式开启的选项；不把“请求独占”当作“已经独占”，也不把软件旁路宣称为对所有硬件都成立的绝对 bit-perfect。
- 音频引擎不写 `lavfi-complex`。纯音频时舞台真实帧由 `main.lua`（`sync_tracks`/路径观察器）与 `services/media_actions.lua` 管理：无视频轨时挂载极小的 `showwaves=s=64x36` 音频同步帧图（`[lgbg]` 标记，像素被 `u_idle=1` 极光着色器遮蔽），给 OUTPUT 着色器与玻璃折射提供真实帧；开启频谱时由 `media_actions` 换成 `showspectrum`，关闭频谱/切回视频/回空闲时清除或恢复舞台图。引擎只观察 `lavfi-complex` 做遥测快照，不写它。
- 音频状态与界面不修改字幕相关属性，不破坏既有视频渲染、性能降级、字幕玻璃合成与本地文件名不变量。

---

## 二、模块分工与数据流

```mermaid
flowchart LR
    Dec["mpv 解复用 / 解码<br/>FLAC、APE、WAV、WV、M4A、DSF… → PCM"] --> RG["ReplayGain<br/>(mpv)"]
    RG --> EXT["外部既有 AF<br/>(引擎不触碰)"]
    EXT --> EQ["@lg_eq<br/>firequalizer FIR"]
    EQ --> CF["@lg_crossfeed"]
    CF --> LIM["@lg_limiter<br/>alimiter"]
    LIM --> OUT["声道 / SoXR / 采样率 / 格式"]
    OUT --> AO["WASAPI 共享或独占<br/>ao=wasapi"]
    Dec -. "纯音频舞台帧 / 频谱支路" .-> VIZ["lavfi-complex<br/>showwaves[vo] 舞台图 或 showspectrum<br/>（main 同步 + media_actions 管理）"]
    AO -. "WASAPI 日志 Accepted/Failed" .-> ENG["audio_engine<br/>遥测与初始化状态机"]
    ENG --> ST["state.audio / state.audio_status"]
    ST --> UI["顶栏徽章 / 音频舞台 / 第五页签"]
    UI -. "音频页控制/舞台帧" .-> VIZ
    UI -->|"ctx.audio:set_*"| ENG
    ENG -->|"audio-device / exclusive / af / replaygain / swresample…"| OUT
```

| 位置 | 职责 | 关键约束 |
| :--- | :--- | :--- |
| `services/audio_engine.lua` | 音频配置规范化、设备枚举、WASAPI 端点初始化、Bit-Perfect 快照/恢复、RG/SoXR/AF 应用、遥测与日志 | 音频属性和 `@lg_*` 标签的唯一运行时写入者；原地更新 `state.audio_status` |
| `services/audio_presets.lua` | 20 个内置 18 段预设、18 个固定频点、严格 `.feq` 解析 | 频点为 `55,77,110,156,220,311,440,622,880,1200,1800,2500,3500,5000,7000,10000,14000,20000` Hz |
| `services/media_actions.lua` | UI 旧 5 字段偏好读写、Bit-Perfect 音量锁、频谱开关、纯音频舞台帧图 | `save_ui_prefs` 读改写合并，保留 `audio` 与未知字段；`toggle_audio_viz` 管理舞台图 `[lgbg]` 与频谱图的切换/恢复；切音轨前释放绑定 `[aidN]` 的舞台图 |
| `services/dialogs.lua` | 媒体/CUE 选择、`open_eq_preset(cb)` 选择 `.feq` | 复用异步 `run(mode, cb)` 与 JSON 结果管线；`open-feq` 走 PowerShell/WinForms 回退 |
| `services/playlist_manager.lua` | 媒体分类、相似/文件夹自动载入、CUE 去重 | 本地文件始终显示文件名；视频分类不被 CUE 策略影响 |
| `main.lua` + `views/` | 注入 `ctx.audio`、`lg-audio` 脚本入口、F9 第五页签、顶栏规格徽章、音频舞台 | UI 只读 `state.audio` / `state.audio_status`，通过引擎方法写入；状态缺失时安全回落 |
| `mpv.conf` / `input.conf` | 安全默认值、F9 绑定 | `vo=gpu-next`、`video-sync=display-resample` 保留；不在配置里钉死 `audio-format` |

音频主路径的详细定义见冻结契约 §2；其中 `main.lua` 把 `sfx_dialogs` 注入引擎，开启音频页时刷新设备，并把 `lg-audio <key> <value...>` 原样转发给 `handle_command`。

---

## 三、持久化偏好与状态字段

### 1. 文件与合并规则

- 文件：`portable_config/watch_later/lg_ui_prefs.json`。
- 旧 UI 字段（由 `media_actions.load_ui_prefs` 继续读取）：`blur_str`、`refract_str`、`glass_opacity`、`ui_autohide_sec`、`playlist_auto_load`。
- 音频子对象：`data.audio`，`version = 1`。全部字段与默认值见契约 §2.1；核心默认是 WASAPI 自动设备、共享输出、不启用 Bit-Perfect 与 DSP、无缝开启、原生重采样、ReplayGain 关闭、Flat 0 dB。
- `audio_engine.save_prefs()` 与 `media_actions.save_ui_prefs()` 都做**读改写合并**：引擎保存时把 `data.audio` 重写为规范化后的已知字段，并保留其它顶层字段（含 UI 字段与未知对象）；UI 保存时更新旧 5 字段，并保留整个现有 `audio` 子对象（含其中的未知扩展字段/数组）及其它顶层字段。磁盘 JSON 不可解析时，引擎会拒绝覆盖并记录 `[audio] prefs save skipped...`。
- 极窄竞态窗口仍存在：两套写入者共享同一文件但无文件锁，手工修改或外部工具并发保存时应先退出播放器；不要将“原子合并”误解为跨进程事务。

### 2. 状态与兼容字段

- `state.audio`：规范化后的配置，供 UI 显示并由引擎原地维护；`state.audio_status`：只读遥测/状态快照，字段清单见契约 §4。
- 关键状态位：`bitperfect_requested`（用户意图）、`bitperfect_active`（处于 Bit-Perfect 上下文且请求有效）、`bitperfect_verified`（**严格核验**：WASAPI 确认 `(exclusive)` 且实际输出采样率、声道数、PCM 容器格式均与解码源匹配；任何一项不匹配都为 false）、`bitperfect_degraded`（初始化失败后保留意图并标记降级）、`exclusive_requested`、`exclusive_active`、`pending`、`trial_reason`、`downgrade_reason`（初始化失败原因，或已独占但硬件采样率/格式不匹配的原因）。
- 旧幽灵字段仍被遥测同步：`state.audio_samplerate`、`state.audio_bitdepth`、`state.audio_channels`、`state.codec`。舞台/顶栏优先使用 `audio_status`，这些字段只作旧视图兼容回落。

---

## 四、三种播放上下文与初始化状态机

### 1. 上下文

| 上下文 | 判定 | 行为 |
| :--- | :--- | :--- |
| 普通（视频或空闲） | 非“播放中的纯音频” | 按偏好应用 RG/SoXR/DSP；`bitperfect=true` 处于待命，不动 `video-sync` 快照；独占请求由 `exclusive` 独立保存 |
| 纯音频常规 | `has_media and is_audio_only and not idle` 且非 Bit-Perfect 生效 | 正常重建 DSP/输出属性；舞台、顶栏、频谱可用 |
| Bit-Perfect 已核验（请求态） | `bitperfect && exclusive && has_media && is_audio_only && !idle && !degraded` | 移除全部 `@lg_*`，RG 关闭，SoXR 清空、采样率跟随源、输出为源格式 AO 等价名、声道 `auto-safe`、音量 100、非静音、关闭音高修正，保留 `spdif` 与 `gapless`；`video-sync=audio` 进入时快照并覆盖，退出恢复 |

### 2. 请求、确认与回退

1. 打开 `bitperfect=true` 会自动打开 `exclusive=true`，并记录进入前的 `exclusive_before`；单独关闭 `exclusive` 会同时关闭 `bitperfect` 并退出 Bit-Perfect。单独打开 `exclusive` 不自动打开 Bit-Perfect。
2. 每次切换设备/独占/Bit-Perfect 会启动新的 trial（`purpose`、`want_exclusive`、`prev_device`、`prev_exclusive`、`gen`、2.5 s deadline）；连续快速操作以最后一次意图为准，旧日志只更新实际输出遥测，不能误确认新 trial。
3. 引擎监听 `log-message`，只处理与 WASAPI / `Accepted as` / `Failed to find device` / `Failed to initialize audio driver` 有关的行。实际实现使用 `mp.enable_messages("v")`（联调发现本机 mpv v0.42 的 WASAPI `Accepted as ...` 在 verbose 级输出；`info` 级收不到），对无关 verbose 行在第一条前缀/文本过滤即返回。单条 `Accepted` 只是候选：设备被占用时 mpv 会先打印多条 `Accepted ...` 再报 `Bad device retry failed` 并初始化失败，因此引擎要求候选经过约 0.35 s 静默窗口且 `current-ao` 非空、`audio-out-params` 的采样率/格式与候选日志一致才结算成功；失败日志会取消候选。`(shared)` 在请求独占时触发回退。
4. 失败回退分阶段：先将 `audio-exclusive=no`，Bit-Perfect 时置 `degraded=true`，恢复快照并对目标设备执行 `ao-reload` 尝试共享（stage 1）；若仍失败且上一设备不同，恢复 `prev_device`/`prev_exclusive`（至少共享；若原本是独占请求可再试独占，stage 2）；恢复失败或没有不同上一设备时，若当前设备不是 `auto` 则再尝试 `auto` 共享（stage 3）；仍失败则结束重试并明确 Toast “音频输出不可用 / 共享回退未确认，请检查输出设备”。每阶段有 2.5 s 超时、Toast 与 `[audio]` 日志。若 AO 初始化失败已使 mpv 结束当前文件，引擎会在应用回退目标后按 trial 记录的原路径/播放位置重新载入媒体（不会覆盖用户期间手动加载的其它真实文件）；实测可在被占用设备切换失败后恢复上一设备的独占/共享输出并继续播放。回退成功后不循环弹窗，用户再次点击才重试。
5. 端点初始化完成前 UI 只显示“端点初始化中”；`WASAPI EXC` 只在真实遥测确认 `(exclusive)` 时出现；`BIT-PERFECT` 还要求实际输出采样率、声道数与 PCM 容器格式与源一致。部分声卡独占只能协商固定 48 kHz 或 s32，即使独占成功也不会标为 `BIT-PERFECT`；此时 `bitperfect_active=true`（Bit-Perfect 处理/独占仍在运行）但 `bitperfect_verified=false`，舞台/抽屉显示“Bit-Perfect 未满足 · 设备 48 kHz ≠ 源 44.1 kHz；格式 s32 ≠ 源 s16”等实际原因。
6. 进入 Bit-Perfect 时快照 `video-sync`、`audio-pitch-correction`、`volume`、`mute`；退出、切回视频、失败或回空闲时恢复，再应用普通偏好。快照不复用，下次进入重新采样。

`ao-reload` 是 mpv 0.42 的真实命令；不要写成不存在的 `audio-reload`。退出 Bit-Perfect 时移除的只是引擎自有 `@lg_eq/@lg_crossfeed/@lg_limiter`，任何其它 AF 标签保持不动。

---

## 五、属性映射与处理顺序

| 用户控件 | mpv 属性 | 运行时映射 |
| :--- | :--- | :--- |
| 输出设备 | `audio-device` | `auto` 或 `audio-device-list` 的 name；默认 `ao=wasapi` |
| 独占 | `audio-exclusive` | `yes/no`；默认共享 `no`；配置写 `audio-fallback-to-null=no` |
| 无缝 | `gapless-audio` | `yes/no`，默认开启 |
| S/PDIF | `audio-spdif` | 开：`ac3,eac3,dts,dts-hd,truehd`；关：空串 |
| 声道 | `audio-channels` | auto→`auto-safe`；stereo→`stereo`；native→`auto`；Bit-Perfect→`auto-safe` |
| 重采样 | `audio-swresample-o` | native→`""`；HQ→`precision=20,phase_shift=10,cutoff=0.95`；VHQ LP→`precision=28,phase_shift=10,cutoff=0.97`；VHQ MP→`precision=28,phase_shift=0,cutoff=0.97`，均 `resampler=soxr,cheby=0` |
| 目标采样率 | `audio-samplerate` | `0/44100/48000/88200/96000/192000`；Bit-Perfect 强制 0 |
| 输出格式 | `audio-format` | auto→普通共享模式不写具体格式，由 mpv 原生选择跟随解码源；24bit→`s32`；float32→`float`；Bit-Perfect→源格式 |
| ReplayGain | `replaygain`、`replaygain-preamp`、`replaygain-fallback`、`replaygain-clip` | `no/track/album`、±15 dB 前置与回落、防削波；Bit-Perfect 时关闭 |
| 18 段 EQ | `af` 标签 `@lg_eq` | `firequalizer=gain_entry='entry(55,g1);…entry(20000,g18)'`，0 dB 点也写入 |
| 耳机交叉馈送 | `@lg_crossfeed` | `crossfeed=strength=<0.05..0.80>:range=0.5:slope=0.5:level_in=1:level_out=1` |
| 前瞻限幅 | `@lg_limiter` | `alimiter=limit=<10^(dB/20)>:attack=5:release=50:level=0:latency=1`，自有链末级 |

### DSP 顺序（必须如实理解）

1. **ReplayGain**：由 mpv 在用户滤镜链之前/内部应用；`replaygain-clip` 提供第一级防削波。
2. **外部既有 AF**：引擎不删除、不重排、不覆盖非 `@lg_*` 滤镜。
3. **`@lg_eq` → `@lg_crossfeed` → `@lg_limiter`**：只在自有签名变化时先移除三个自有标签，再按此顺序追加；拖动 EQ 约 70 ms 去抖，避免每帧重建。`@lg_limiter` 是自有链末端第二级防削波，覆盖 EQ/Crossfeed 引入的新峰值。
4. **输出适配**：SoXR/目标采样率/声道/格式写入 mpv 音频输出链，再交给 WASAPI。**WASAPI 共享模式通常只接受系统混音格式（本机测试端点常见 44.1/48 kHz float），会忽略 `audio-samplerate`/`audio-format` 的强制请求；独占模式才按设备可协商的采样率/格式打开，设备不支持时也可能协商到另一档（例如只接受 48 kHz s32）。** 因此 UI 的“输出”始终显示 `audio-out-params` 与 WASAPI 日志的实际结果，`24-bit` 只是向 mpv 请求 `s32` 容器，不等于任意端点都会真实输出 24 bit。Bit-Perfect 模式移除全部自有 AF 并把上述用户处理旁路，不保证仍与外部 AF 无关（外部 AF 本来就不归引擎管）。

### `audio-format` 的运行时限制

mpv 一旦在运行时把 `audio-format` 设为具体格式，不能再通过 `no` / `auto` / 空串复位。普通共享模式的“自动（默认）”因此不再写入具体 `audio-format`，由 mpv 原生选择跟随解码源；显式 24-bit/32-bit float 与 Bit-Perfect 仍写入各自目标格式。尤其不能在恢复播放的初始化窗口内把自动模式改写为源格式：这会拆掉刚启动的 AO，使文件停在首帧、`pause=false`，空格/播放键无效，只有 seek 才重建音频链。`mpv.conf` 继续刻意不写 `audio-format`/`audio-samplerate`，也不要在运行时用 `set_property("audio-format", "no")` 复位已写入的具体格式。

### EQ 与 `.feq`

- 内置 20 个预设，前五个是快速入口 `Flat / Classic V / Clear / Soft Bass / Air`；另有 stepper 循环全部内置与导入预设。预设名不区分大小写；导入 `.feq` 时以去扩展名的文件名为候选名，与已有内置/导入预设重名会自动追加 ` (2)`、` (3)` 等后缀，导入成功后立即选中并保存。
- `parse_feq(text)` 接受 UTF-8 BOM、CRLF/CR/LF、空行与 `;#` 注释行；要求恰好 18 个 dB 数值，范围 `[-20, 20]`，每个值后可接 `;#` 注释，拒绝 preamp 行或多余文本。
- `firequalizer` 是按 18 个频点采样的 FIR 近似，**不是** foobar2000 SuperEQ 的逐样本/相位复刻；导出或听觉比较应以“等效风格”而非“二进制相同”判断。
- 单频段编辑会把当前工作曲线标为 `preset_dirty`（UI 显示 `*`）；复位只把工作曲线归零并切回 Flat，保留 `eq_enabled` 开关状态。

---

## 六、Bit-Perfect 音量锁与频谱所有权

- `state.audio_status.bitperfect_active == true` 时，`media_actions.add_volume()`、`set_volume()`、`toggle_mute()` 不调用音量/静音写入，返回当前实际值并 Toast：`Bit-Perfect 已锁定音量`（副标题：`关闭 Bit-Perfect 或切回视频后恢复调节`）。视图可从状态读取该位提示锁定；实际写入拦截由 `media_actions` 三层入口强制完成。若 `audio_status` 缺失则按未锁处理，保证旧视图调用不崩。
- 进入 Bit-Perfect 时引擎自己把音量设 100 并保存原值，退出恢复；此时外部动作不能污染快照。
- `lavfi-complex` 的 UI 侧由两部分协作：`main.lua` 的 `sync_tracks()` 在纯音频且未开频谱时挂载 `[aidN]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]`（舞台帧图，`@lg_*` 与 `af` 无关；`[ao]` 只是 asplit Bit-Perfect，像素被 `u_idle=1` 极光着色器遮蔽）；`media_actions.toggle_audio_viz()` 在开频谱时换成 `showspectrum` 图，关频谱时若仍是“纯音频播放中”则恢复舞台帧图，否则置空。`audio_engine` 只**观察**该属性做遥测/快照（observers 与 `get_dump`），从不写它。
- 切音轨（`actions.cycle_audio()`/`set_audio()`）会先释放绑定旧 `[aidN]` 的舞台帧图，mpv 完成选择后由 `track-list` 观察器重新挂到新音轨；直接在 mpv 原生菜单里用未经过 actions 的命令切换轨道时，舞台图可能在下次 `sync_tracks()` 前短暂失效，优先用抽屉“轨道”页或自定义动作切换。
- 启动顺序、切歌、退出由各自所有者清理自己的状态；退出进程时 `media_actions.quit()` 仍会清空 `lavfi-complex`（含舞台图）。

---

## 七、格式与 CUE 策略

### 1. 可选扩展名

`dialogs.lua` 的 `MEDIA_EXT_ORDER` 同时生成扫描表和 PowerShell `OpenFileDialog.Filter`，避免两处漂移。覆盖常见视频容器，以及：

`flac, ape, wav, wv, alac, m4a, m4b, tak, tta, dsf, dff, dts, dtshd, opus, aiff, aif, cue, mka, aac, ogg, oga, wma, ac3, eac3, amr, midi, mid, ra, mpc, adts` 等。

`playlist_manager.lua` 的 `AUDIO_EXT` 同步包含上述音频/CUE 家族；`.mka` 归音频，视频扩展名仍走 `VIDEO_EXT`（仅影响相似文件分族，不改变 mpv 的实际解码能力）。文件能否解码仍取决于当前 mpv/FFmpeg 构建，选择器“列出”不等于每个容器都做过实际播放验收。

### 2. CUE 去重规则

- `.cue` 被当作可选的音频容器：选中后由 mpv/FFmpeg 的 CUE demuxer 解析其引用的音频文件。实测本机 mpv 将整张专辑作为一个播放列表条目打开（列表仍显示 CUE 文件名），CUE 的 `TRACK` 成为 mpv chapters（测试两轨 CUE 得到 `playlist=1, chapters=2`）；项目不自行拆成多个播放列表条目，也不改写 CUE。
- `dialogs.scan_media(dir)`、`open_folder()` 和文件夹自动载入会解析同目录 CUE 的 `FILE "..."` / `FILE ...` 指令，把被 CUE 引用的底层音频文件从**便利扫描结果**中隐藏，CUE 本身保留。视频文件从不因该策略被删除。
- `playlist_manager.on_file_loaded` 另有两层保护：直接播放被同目录 CUE 引用的音频时不自动载入目录，避免把整张专辑的 CUE 展开又叠在当前单轨后面；扫描列表进入 `folder/similar` 前再过滤一次 CUE 引用的底层音频，当前正在播放项永远保留。`single` 模式本来就不自动载入。
- 用户显式在“打开文件”中同时选择 CUE 与底层音频时尊重选择，不做隐式改写；需要无重复队列时用“打开文件夹”或让自动载入处理。
- CUE 的曲目级标题、封面与歌词不进入本项目自绘播放列表；本地文件条目仍显示 `basename(path)`，容器内嵌 `title`/`INAM` 不能顶替文件名（`mpv_menu`、抽屉、专辑持久化、M3U8 导出同口径）。

---

## 八、foobar2000 能力对照

> 对照基准是契约记录的 foobar2000 v1.5.3 常见能力；不包含 foobar 的全部界面、组件生态或离线音乐库功能。

| 能力 | 状态 | 本项目实现与边界 |
| :--- | :--- | :--- |
| WASAPI 共享 / 独占输出 | 已实现（等效） | `ao=wasapi`；独占需请求并由 WASAPI 日志确认；失败自动共享回退并标 `degraded` |
| 输出设备选择、自动设备 | 已实现（等效） | `audio-device-list` 动态枚举，最多展示前 10 个并提供刷新；`audio-device-list` 变化观察器自动刷新，设备断电/Busy 时按 §四回退并恢复播放；仍建议切设备前查看音频页列表 |
| ASIO 输出 | 架构限制，未实现 | 当前构建 `--ao=help` 无 ASIO；不引入第三方后端 |
| 无缝播放 | 已实现（等效） | `gapless-audio=yes`，默认偏好开启 |
| SoXR 高品质重采样 | 已实现（等效档位） | 三档 + 自动（默认），参数由冻结契约映射；不同实现不宣称与 foobar 的 resampler 逐样本一致 |
| 目标采样率 / 输出格式强制 | 已实现（受端点能力约束） | `audio-samplerate` 与显式 `audio-format`（24-bit/32-bit float）映射；普通共享 auto 留给 mpv 原生选择，避免恢复播放时拆掉刚启动的 AO。共享模式跟随系统混音格式；独占仍需端点支持该采样率/格式，UI 始终显示实际 `audio-out-params` 与协商位深 |
| ReplayGain 音轨/专辑、前置/回落、防削波 | 已实现（等效） | 交给 mpv 的 `replaygain*` 属性；Bit-Perfect 旁路时关闭 |
| 18 段图形均衡器 + `.feq` 导入 | 已实现（兼容近似） | `firequalizer` FIR 近似 SuperEQ；20 个内置预设，严格 18 值解析，无 preamp 字段；不保证相位/逐样本一致 |
| 交叉馈送 / 限幅器防削波 | 已实现（等效风格） | `crossfeed` 与 `alimiter` 参数来自契约；非 foobar 插件 DSP 的器件级复刻 |
| S/PDIF 比特流透传 | 已实现（按 mpv 能力） | 可选 `ac3,eac3,dts,dts-hd,truehd`；实际是否可 Bit-Perfect 取决于源、设备与 mpv 音频链 |
| `.cue` 专辑分轨 | 已实现（容器级，非自研解析） | mpv/FFmpeg 解析；文件夹自动扫描按 §七策略去重；列表条目仍显示 CUE 文件名，不列出单独曲目 |
| 常见无损/高解析容器选择 | 已实现（选择器与分类；解码由 FFmpeg 构建决定） | 包含 FLAC/APE/WAV/WV/ALAC/M4A/TAK/TTA/AIFF/AIF/MKA/DSF/DFF/OPUS 等；本机 `--ad=help` 枚举含 FLAC/APE/TAK/TTA/ALAC/DTS/DSD 解码器。本轮实际播放样本为 44.1 kHz/16-bit、96 kHz/24-bit WAV 与 CUE，其余容器未逐一手工听测 |
| DSF/DFF 播放、DSD 源标识 | 解码器与 PCM 输出路径就绪；本轮未用 DSF/DFF 样本实测 | FFmpeg 9.1 构建含 `dsd_lsbf/dsd_msbf/dsd_*_planar` 解码器；源规格会识别 DSD；mpv 解码后经 PCM/WASAPI 输出，UI 不杜撰 DSD64 等未见事实 |
| 原生 DSD / DoP 输出 | 架构限制，未实现 | 不提供 DSD Bit-Perfect 或 DoP 封装；DSP 也不在 DSD 域内处理 |
| 加密 SACD ISO | 未实现（架构限制） | 不提供解密；未加密 ISO 的播放能力取决于 mpv/FFmpeg 构建，本项目未作保证 |
| 频谱分析 | 已实现（独立支路） | `lavfi-complex`：纯音频默认挂舞台帧图 `showwaves[vo]`，开频谱换成 `showspectrum`，关频谱恢复舞台帧图；与 `@lg_*` 音频滤镜所有权分离，工具页/音频舞台可开关 |
| ESLyric 歌词引擎 / 本地 LRC、内嵌封面显示 | 可选，未实现 | 本次不引入歌词解析、封面提取或封面舞台；后续接入不得破坏 `lavfi-complex` 与音频状态所有权 |
| 媒体库、标签编辑、CD 抓轨、转换器 | 不在范围 | 本播放器只负责播放与上述 DSP/输出设置，目录内文件仍按原文件名呈现 |

---

## 九、配置默认与推荐用法

`portable_config/mpv.conf` 的音频段提供安全起点：

```ini
ao=wasapi
audio-exclusive=no
audio-fallback-to-null=no
gapless-audio=yes
audio-channels=auto-safe
replaygain=no
replaygain-clip=yes
```

`audio-format` 与 `audio-samplerate` 刻意不写进 `mpv.conf`；`vo=gpu-next`、`video-sync=display-resample`、视频性能看门狗与硬件解码配置保持原样。`input.conf` 的 `F9` 绑定 `lg-toggle-drawer audio`，其它键位与鼠标语义不变。
`portable_config/advanced_overrides.conf` 是 `lg-settings.exe` 的覆盖层；仓库随附一个空注释文件，使 `mpv.conf` 的 `include` 在干净分发中不再出现“文件不存在”日志错误。运行 `lg-settings.exe` 后仍按原机制读写该文件，音频引擎不碰它。

推荐：

1. **日常音乐/观影**：保持自动设备、共享 WASAPI、原生重采样、EQ/Crossfeed/Limiter 关闭；需要时再开 ReplayGain 或 EQ。共享 WASAPI 会跟随系统混音格式（采样率/格式可能不是源规格），这是端点混音器的行为，不是引擎没生效。
2. **强制输出采样率/SoXR 档位的外置 DAC**：先确认目标端点支持独占的所需采样率（可用 `mpv.com --no-config --audio-device=help` 枚举，或开启独占后看音频页“输出”与 `[audio] ao accepted` 日志）；再选 SoXR HQ/VHQ 与目标采样率。选 96k 但端点只接受 48k 时，遥测会如实显示 48000 Hz 并提示设备输出；不要把“24-bit 写入 s32 容器”理解成设备真实输出 24 bit。
3. **纯音频 Bit-Perfect**：在音频页启用“Bit-Perfect”（会同时请求 WASAPI 独占）；等状态从“WASAPI 端点初始化中”变成已核验，并从日志确认 `(exclusive)`。只有设备接受与源相同的采样率、声道数与 PCM 容器格式时才会显示 `BIT-PERFECT`；若显示“Bit-Perfect 未满足”，独占与 DSP 旁路仍在运行，但端点协商到了别的规格，不构成源码规格一致的 Bit-Perfect 输出。此模式旁路 EQ、Crossfeed、Limiter、ReplayGain、重采样与软件音量；切回视频或关闭 Bit-Perfect 会恢复先前 `video-sync`/音量/DSP 设置。
4. **均衡器调音**：先用快速预设，再选频段微调；导入 `.feq` 只接受 18 个数，不迁移 foobar 的其它设置。需要听出修改时保持 EQ 开关开启并处于普通纯音频上下文（Bit-Perfect 会旁路 DSP）。
5. **DSD 收藏**：DSF/DFF 可用于试听并由引擎显示 DSD 源；要原生 DSD/DoP 或加密 SACD ISO 时，本项目当前架构不提供。

---

## 十、日志与故障排查

日志文件固定为 `portable_config/cache/lg_last_run.log`。音频关键行：

- `[audio] start ...`：引擎启动与配置加载；
- `[audio] cmd ...`：脚本测试入口 `lg-audio` 的命令轨迹；
- `[audio] ao accepted mode=exclusive|shared rate=... format=... bits=...`：WASAPI 日志解析结果；
- `[audio] trial success/fallback/degraded ...`：初始化成功、超时/失败回退或降级；
- `[audio] filters sig=... labels=@lg_eq,...`：自有 AF 重建签名；
- `[audio] dump {...}`：`lg-audio dump` 输出的可解析单行快照。

| 现象 | 优先检查 | 处理 |
| :--- | :--- | :--- |
| 打开纯音频没有舞台/徽章不动 | `state.has_media`、`is_audio_only`、`audio_viz`、`welcome_alpha` 与 `audio_status.source`；旧状态是否缺字段 | 确认 current UI 已加载；检查日志是否有引擎初始化失败；视图对缺失状态应回落，不应崩 |
| 纯音频舞台背景纯黑/无折射 | 日志是否有 `lavfi-complex="[aidN]asplit[ao][lgbg];[lgbg]showwaves..."`；`lavfi-complex` 是否被外部清空；`audio_viz` 是否卡在 true | 新版由 `sync_tracks()` 自动挂舞台帧图；切一下音轨或重新加载文件可触发重建；若在原生 mpv 菜单切换音轨导致 `[aidN]` 失配，重新打开该文件或使用抽屉音轨切换即可恢复 |
| 独占生效但显示“Bit-Perfect 未满足” | `status.downgrade_reason` 与 `输出` 遥测；设备是否只支持固定 48 kHz 或 s32 容器 | 换支持源采样率/源 PCM 容器的端点，或将系统/端点配置为源规格；此时不应期待 `BIT-PERFECT` 徽章。可另测 44.1/16 与 96/24 源核对协商结果 |
| 点名设备后无声 | `[audio]` 的 `Accepted`/`Failed`、`audio-device-list`、设备是否被拔掉/被其它独占程序占用 | 音频页点“刷新”，切回自动设备或可用设备；引擎失败应回退上一设备并 Toast |
| 勾选 Bit-Perfect 但显示降级/共享 | `bitperfect_degraded`、`downgrade_reason`、WASAPI 日志是否有 `(shared)` 或初始化错误 | 关闭 Bit-Perfect 后重新打开，或先选能被独占的设备；降级后用户再次点击才重试 |
| 已请求 Bit-Perfect 但一直“端点初始化中” | 当前是否纯音频且播放中；独占请求在视频/空闲状态只待命，首次纯音频播放才判定；2.5 s 超时 | 切到纯音频并确认音频设备可用；查看 `[audio] trial` 日志 |
| 音量条/`M`/↑↓ 无效并出现锁定 Toast | `state.audio_status.bitperfect_active == true` | 关闭 Bit-Perfect、关闭独占或切回视频；退出 Bit-Perfect 会恢复快照音量 |
| EQ 调节无感 | 是否处于 Bit-Perfect 生效态；`eq_enabled` 是否为真；日志 `filters` 标签；`@lg_eq` 是否被外部 AF 覆盖 | 退出 Bit-Perfect，确认 EQ 开启，检查 18 段曲线与预设名；外部 AF 保留且可能改变最终听觉结果 |
| 导入 `.feq` 失败 | 是否恰好 18 行数值、范围 -20…20、是否含 foobar preamp 行/多余文本 | 用纯 18 个 dB 值的 `.feq`；错误由导入 Toast/日志提示，不破坏现有曲线 |
| CUE 播放出现重复曲目 | 是否手动同时选了 CUE 与底层音频；是否直接把底层音频拖入自动载入目录策略 | 使用“打开文件夹”（CUE 策略会隐藏被引用音频）或只选 CUE；直接选单轨时自动载入会跳过 |
| DSF/DFF 显示 DSD 但设备没显示 DSD | 当前仅 PCM→WASAPI 路径，不提供原生 DSD/DoP | 属架构限制，不是设备故障；查看输出格式/采样率遥测即可 |
| UI 偏好保存后音频设置丢了/丢失扩展字段 | `lg_ui_prefs.json` 是否被外部替换成非法 JSON，是否有外部进程并发覆盖 | 用 JSON 校验工具检查；UI 保存应保留整个 `audio` 对象与其它未知顶层字段，引擎保存应保留其它顶层字段，排除旧二进制或手工覆盖 |

静态与接口级检查方法、实际验证命令与结果见 [验证手册](../03-operations/verification-and-handoff.md)。

---

## 十一、当前验证状态与接手提示

- 2026-12-15 root 三轮交叉验证结果（详见验证手册 §六）：31 个 Lua 模块 `loadfile` 全通过、31 个文件语法门零错、着色器/签名二进制哈希未变、foobar2000 目录只读无改动；真实 WASAPI 上验证了独占/共享切换、44.1/16 与 96/24 源、AKG 44.1/16 `BIT-PERFECT` verified、Headphone 固定 48k 时拒绝虚标、Ethos DAC 96k 采样率协商、被占用设备的真实失败回退与媒体恢复、BP 快照/恢复、音量锁、EQ/Crossfeed/Limiter/FEQ 导入/频谱共存、CUE 与两音轨切换；1280x720 与 1920x1080（实机 150% DPI）以及 800x500 实机截屏审查完成，100%/125%/150% DPI 布局由真实 `drawer.render` 无头审计覆盖。
- **未在本轮实机听测/实测**：真实 DSF/DFF/APE/TAK/TTA/ALAC/FLAC 等样本的逐格式解码与听感、SACD ISO、真实 S/PDIF 比特流外设、外部 DAC 的 32-bit float 独占接受度（本机 Ethos 对 float 独占回落到 s32 48k）、原生 `.feq` 选择框的交互式点选（`open-feq` 过滤/路由已通过服务级检查，文件导入用真实路径经引擎完成）。这些边界不影响已验证路径的交付，但不应被表述为已通过。
- 修改音频时必须同步维护：`audio_engine.lua`（状态机与 AF 所有权）、`audio_presets.lua`（频点/.feq）、`dialogs.lua`（文件过滤与 `open-feq` 路由）、`playlist_manager.lua`（CUE/分类）、`media_actions.lua`（prefs 合并/音量锁）、`views/*`（只读字段）、本文件与冻结契约。
