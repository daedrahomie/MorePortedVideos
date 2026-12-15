# 高品质音频迭代 — 冻结设计契约（阶段 2）

> 本文件是实施前的冻结接口。后续实现、测试与文档均以本契约为准；如实现中发现 mpv 事实冲突，先更新此文件再改代码。
> 参考实测基线：mpv v0.42.0-UNKNOWN / FFmpeg 9.1 / libplacebo v7.416.0；`--ao=help` 仅有 `wasapi, null, pcm`，无 SDL/ASIO。

## 1. 调研事实摘要

- 本机 foobar2000 为 v1.5.3，`Equalizer Presets` 有 20 个 `.feq`。每个 `.feq` 是 18 行整数 dB（范围 −20…+20，CRLF），没有 preamp 字段。
- 18 个官方频点为：`55, 77, 110, 156, 220, 311, 440, 622, 880, 1200, 1800, 2500, 3500, 5000, 7000, 10000, 14000, 20000` Hz。
- foobar 的 SuperEQ (`foo_dsp_eq`) 与 FFmpeg `superequalizer` 不是同一实现。本机 `superequalizer` 只接受 `[0,20]` 的线性幅度，不能直接表达 `.feq` 的负 dB。选用 `firequalizer` 的 `gain_entry` 逐点采样 18 个 dB 频点，作为兼容近似（FIR；不宣称与 SuperEQ 逐样本或相位一致）。
- mpv 实测可用：`audio-exclusive`、`audio-device`、`audio-device-list`、`gapless-audio`、`audio-spdif`、`audio-channels`、`audio-format`（`u8 s16 s32 s64 float double` 及 planar）、`audio-samplerate`、`audio-swresample-o`（逗号分隔键值，SoXR 由 `resampler=soxr,precision=18..33,phase_shift=0..30,cutoff=0..1,cheby=0|1` 控制）、`audio-pitch-correction`、`replaygain`/`-preamp`/`-fallback`/`-clip`、`video-sync`。
- `audio-format` 一旦在运行时被设成某个具体格式，**不能**用 `no`/`auto`/空串/nil 复位（实测报 `unsupported format for accessing property`）。普通共享模式的“自动（默认）”不写入具体格式，由 mpv 原生选择跟随解码源；显式 24-bit/32-bit float 与 Bit-Perfect 仍显式写入目标格式。恢复播放初始化期间给自动模式补写源格式会拆掉刚启动的 AO，导致画面停在首帧但 `pause=false`、播放键/空格失效，只有 seek 才恢复，因此 auto 路径必须保持原生选择。初始默认由 `mpv.conf` 保持。
- `audio-swresample-o` 可用空串复位；`ao-reload` 是真实可用命令（`audio-reload` 不存在）。`af add @lg_x:lavfi=[...]` / `af remove @lg_x` 可用，且只增删自有标签。
- 本机 WASAPI 日志（`prefix="ao/wasapi"`，Lua `log-message` 事件可收到）明确区分模式，例如：
  - `Accepted as stereo s32 @ 44100hz -> stereo s32 (32/32 bits) @ 44100hz (exclusive)`
  - `Accepted as stereo float @ 44100hz -> stereo float (32/32 bits) @ 44100hz (shared)`
  - `Failed to find device '{GUID}'` + `Failed to initialize audio driver 'wasapi'`
  独占初始化成功后可从日志读取实际容器位深（如 24/24 bits 或 32/32 bits）。
- `crossfeed`、`firequalizer`、`alimiter` 均在 `lavfi` 桥下真实处理音频；`alimiter=...:level=0:latency=1` 可关闭自动增益、保留延时补偿。`volume` 未列为 af；不用它做音频模式。
- `state.audio_samplerate/audio_bitdepth/audio_channels` 与 `state.codec` 是已有但未接线的幽灵字段；`welcome.lua` 音频舞台当前还因为 `welcome_alpha` 目标为 0 而不显示。本次一并修复。

## 2. 状态机与参数联动表

### 2.1 用户偏好（`lg_ui_prefs.json` 的 `audio` 子对象）

所有字段持久化；旧文件没有 `audio` 时取默认值；读写必须保留旧字段（`blur_str/refract_str/glass_opacity/ui_autohide_sec/playlist_auto_load`）和未知顶层字段。`media_actions.save_ui_prefs()` 也必须读改写合并，不能覆盖掉 `audio`。`advanced_overrides.conf` 保持原有独立语义，不改其加载方式。

```lua
audio = {
  version = 1,
  device = "auto",                 -- "auto" 或 audio-device-list 的 name
  exclusive = false,
  bitperfect = false,
  spdif = false,
  gapless = true,
  channel_mode = "auto",           -- auto | stereo | native
  resample_mode = "native",        -- native | soxr_hq | soxr_vhq_lp | soxr_vhq_mp
  target_rate = 0,                 -- 0(跟随) | 44100 | 48000 | 88200 | 96000 | 192000
  output_format = "auto",          -- auto(mpv 原生跟随源) | 24bit(s32) | float32(float)
  replaygain = "no",               -- no | track | album
  replaygain_preamp = 0,           -- dB, -15..15
  replaygain_fallback = 0,         -- dB, -15..15
  replaygain_clip = true,
  eq_enabled = false,
  eq_preset = "Flat",              -- 当前选中的内置/导入预设名
  eq_bands = { 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0 }, -- 当前工作曲线，dB，-20..20
  eq_band = 1,                     -- 当前选中频段 1..18
  crossfeed_enabled = false,
  crossfeed_strength = 0.4,        -- 0.05..0.80
  limiter_enabled = false,
  limiter_ceiling_db = -0.5,       -- dBFS, -6..0
  imported_presets = {},           -- { { name="xxx", gains={18 numbers} }, ... }
}
```

### 2.2 三种播放上下文

| 上下文 | 判定 | 音频链路 | `video-sync` | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| 普通（视频/空闲） | `not (has_media and is_audio_only and not idle)` | 按用户偏好应用：RG → EQ → Crossfeed → Limiter；SoXR/采样率/格式/声道 | 不修改（保留当前/保存值，默认 `display-resample`） | `bitperfect=true` 可处于待命态，显示“纯音频时生效”；独占请求由 `cfg.exclusive` 独立控制 |
| 纯音频常规 | `has_media and is_audio_only and not idle and not bitperfect_active` | 同上 | 不修改（保留/恢复保存值） | 音频舞台、顶栏规格徽章、`audio_viz` 均可工作 |
| Bit-Perfect 已核验（请求态） | `cfg.bitperfect and cfg.exclusive and has_media and is_audio_only and not idle and not bitperfect_degraded` | **旁路**：无 `@lg_*` AF、`replaygain=no`、`audio-swresample-o=""`、`audio-samplerate=0`、`audio-format=源格式`、`audio-channels=auto-safe`、`volume=100`、`mute=no`、`audio-pitch-correction=no`；保留 `cfg.spdif` 与 `cfg.gapless`；`audio-exclusive=yes` | **`audio`**（进入时快照并覆盖，退出/失败时恢复） | `bitperfect_verified` 仅在 WASAPI 日志确认 `(exclusive)` 后为真；之前为“端点初始化中”。失败/回退时立即退出 Bit-Perfect 状态并恢复所有快照。 |

- `cfg.bitperfect=true` 开启时自动把 `cfg.exclusive=true`；记录进入前的 `exclusive_before`。关闭 Bit-Perfect 时若 `exclusive_before==false` 则恢复 `exclusive=false`，否则保持 `true`。
- 单独关闭 `exclusive` 时，也会关闭 `bitperfect` 并退出 Bit-Perfect。单独打开 `exclusive` 只影响独占，不自动开启 Bit-Perfect。
- 进入 Bit-Perfect 生效态时快照：`video-sync`、`audio-pitch-correction`、`volume`、`mute`。退出（切到视频、回空闲、关闭 Bit-Perfect、关闭独占、端点初始化回退）恢复这四个值；然后再应用普通用户偏好（RG/SoXR/EQ 等）。快照不复用、不覆盖；用后清空，下一次进入重新采样。
- Bit-Perfect 请求但当前是视频/空闲：只设置 `cfg.exclusive=true`（以及用户可继续改偏好）；不改 `video-sync`，不强制旁路。一旦进入纯音频，按上表激活。切回视频时立刻退出并恢复。
- 初始化失败（独占请求期间收到 `(shared)`、初始化错误或约 2.5 s 超时）：`cfg.exclusive=false`，若 `cfg.bitperfect` 为真则置 `degraded=true` 且保持 `cfg.bitperfect=true`（UI 开关仍显示用户意图但带警告），立即退出 Bit-Perfect、恢复快照、共享模式 `ao-reload`；弹 Toast。`bitperfect=true` 的再次点击/再设置会清 `degraded` 并重试。切换设备成功时也清 `degraded` 并按 Bit-Perfect 意图重新尝试。

### 2.3 偏好到 mpv 的真实映射（普通/非旁路）

| 控件 | mpv 属性 | 映射/说明 |
| :--- | :--- | :--- |
| 设备 | `audio-device` | `cfg.device`；`audio-device-list` 动态枚举，`auto` 为系统默认 |
| 独占 | `audio-exclusive` | `yes/no`；`ao=wasapi` 由默认/配置保证；`audio-fallback-to-null=no` |
| 无缝 | `gapless-audio` | `yes/no` |
| S/PDIF | `audio-spdif` | 开：`ac3,eac3,dts,dts-hd,truehd`；关：`""` |
| 声道 | `audio-channels` | auto→`auto-safe`，stereo→`stereo`，native→`auto`（AO 能容纳的原生声道） |
| 重采样档 | `audio-swresample-o` | native→`""`；hq→`resampler=soxr,precision=20,cheby=0,phase_shift=10,cutoff=0.95`；vhq_lp→`resampler=soxr,precision=28,cheby=0,phase_shift=10,cutoff=0.97`；vhq_mp→`resampler=soxr,precision=28,cheby=0,phase_shift=0,cutoff=0.97` |
| 目标采样率 | `audio-samplerate` | `0` 或 44100/48000/88200/96000/192000；Bit-Perfect 时 `0` |
| 输出格式 | `audio-format` | auto→普通共享模式不写具体格式，由 mpv 原生选择跟随源；24bit→`s32`；float32→`float`；Bit-Perfect→源格式 |
| ReplayGain | `replaygain`, `replaygain-preamp`, `replaygain-fallback`, `replaygain-clip` | `no/track/album`、数值、`yes/no`；Bit-Perfect 时 `replaygain=no` |
| EQ | `af` 标签 `@lg_eq` | `lavfi=[firequalizer=gain_entry='entry(55,g1);...entry(20000,g18)']`；0 dB 仍写入，保证精确 18 点；关闭时移除标签 |
| Crossfeed | `af` 标签 `@lg_crossfeed` | `lavfi=[crossfeed=strength=<0.05..0.80>:range=0.5:slope=0.5:level_in=1:level_out=1]` |
| Limiter | `af` 标签 `@lg_limiter` | `lavfi=[alimiter=limit=<10^(dB/20)>:attack=5:release=50:level=0:latency=1]`，链最后一级 |
| 旁路 | 以上 | 删除全部 `@lg_eq/@lg_crossfeed/@lg_limiter`；不改动任何不带这三个标签的外部 AF；不写 `lavfi-complex` |

- AF 顺序固定为 `外部既有滤镜（不触碰） → @lg_eq → @lg_crossfeed → @lg_limiter`。仅当自有链签名变化才重建自有标签：先移除三个自有标签，再按顺序添加。EQ 拖动做约 60–80 ms 去抖，保持外部滤镜与频谱不变。
- RG 由 mpv 在用户滤镜链之前/内部应用，并由 `replaygain-clip` 做一级防削波；`@lg_limiter` 作为用户 AF 链末端第二级防削波，覆盖 EQ/Crossfeed 的峰值。文档必须如实说明该顺序。
- 频谱：`media_actions.toggle_audio_viz()` 只管理 `lavfi-complex`，audio_engine 只管理上述 `af` 标签与音频属性；两者互不清除、不重写对方。Bit-Perfect 开启仍允许频率谱（不修改音频路径）。
- `volume=100` 在 Bit-Perfect 生效态锁定，退出恢复快照。`media_actions.add_volume/set_volume/toggle_mute` 在 Bit-Perfect 生效时不做实际音量修改，并提示“Bit-Perfect 已锁定音量”；UI 也能从 `state.audio_status.bitperfect_active` 读取。

### 2.4 设备/独占初始化状态机

- 引擎启用 `mp.enable_messages("info")`，监听 `log-message`，仅处理 `prefix` 含 `wasapi` 或文本以 `Accepted as` / `Failed to find device` / `Failed to initialize audio driver` 开头的记录，不向日志洪泛其它消息。
- 每次用户切换设备/打开独占/开启 Bit-Perfect：设置 `_trial={purpose="device"|"exclusive"|"bitperfect", started=now, deadline=now+2.5, device=..., want_exclusive=bool, prev_device=..., prev_exclusive=..., shared_retry=false}`，再写属性；属性同步失败直接回滚并 Toast。
- 收到 `Accepted ... (exclusive)`：记录 `source=_ao` 模式=exclusive、rate、format、bits、layout、解析文本；若 trial 为请求独占则成功清 trial、更新状态。若 trial 是意外共享请求则按失败处理。
- 收到 `Accepted ... (shared)` 且 `trial.want_exclusive` 或 `cfg.exclusive==true` 且非回退重试：走失败回退。
- **失败回退顺序**：① 切设备失败/独占失败：先设 `audio-exclusive=no`，更新对应的回退标志（Bit-Perfect/独占失败则 `degraded`），对目标设备发 `ao-reload` 尝试共享；② 若共享仍失败（通常目标设备不存在/被拔掉），恢复 `prev_device` 与 `prev_exclusive`（至少共享），发 `ao-reload`；③ 发清晰 Toast 并写 `[audio]` 日志。任何失败都不得让播放器静默或卡死。
- 超时用单个 `mp.add_timeout(0.25, tick)` 轮询 `_trial.deadline`；无媒体/空闲时 write 配置但不强制要求立即出现WASAPI 日志，等首次 ACCEPT 时按同样规则判定。
- 自动回退成功后停止重试，不循环弹窗；用户再次点击才是新的重试。若在 pending 期间用户连续操作（快速连点），**每次都启动新 trial、清旧 trial、属性按最后一次意图应用**；旧日志只更新“实际状态”，不可把新 trial 误判为旧结果（用 `_trial.gen`/开始时间保护）。
- 真实 `audio-device` / `audio-out-params` / `current-ao` 仍作为遥测主源；日志用于独占/共享/位深等 mpv 属性未直接暴露的事实。

## 3. 右侧栏 UI 信息架构

抽屉新增第五个页签，追加在末尾以保持现有索引稳定：`TABS = 列表(playlist) / 轨道(tracks) / 画面(video) / 工具(tools) / 音频(audio)`。
- `main.lua` 0-based：`TAB_INDEX={playlist=0,tracks=1,video=2,tools=3,audio=4}`；`drawer.lua` 1-based：`{playlist=1,tracks=2,video=3,tools=4,audio=5}`。所有 `tab_w`、`clamp(tab_f,0,#TABS-1)`、循环、分发均由表长度派生；F9 绑定 `script-message lg-toggle-drawer audio`。Tab 条不可裁字/重叠；在窄宽度下按 `tab_w` 预算收紧 icon/gap/font，5 个标签仍可读。
- `tab_audio(L)` 使用 local `W_section/W_btn/W_tile/W_slider/W_stepper/W_hit/W_vis` 与 `theme` 令牌，禁止新增 ASS 暗底/veil；卡片底仅用白色低 alpha（≤0.10）与 hairline（同现有控件），整页仍由 `s3` 纯 GPU 玻璃承载。全部交互控件走 `W_hit` + `L.clip_hits=true`，滚动外不偷点击。

自上而下布局（设计单位，最终随 `s` 缩放并支持滚动）：
1. **音频信号链卡**（`W_rr` 白 0.07 底 + 描边；约 136–150s 高）：标题“音频信号链” + 绿点；三行：`解码` / `DSP` / `输出`，每行有标签与 `max_w` 裁剪；状态徽标使用“WASAPI · 端点初始化中…”、“Bit-Perfect 不可用 · 共享输出”、“Bit-Perfect · 按源规格输出”、“Bit-Perfect 未满足 · 规格不匹配”、“Bit-Perfect 待机 · 仅纯音频”。
2. **WASAPI 输出端点**：
   - 设备列表：最多展示 `audio-device-list` 全部条目（若超过 10 条也只显示前 10 + 提示“其余请刷新/……”或截断列表但需可操作；本机 10 条）；每行高约 30s、`W_btn` 或自绘白 0.06 圆角行 + `W_hit`；显示友好 description（auto→“自动选择（系统默认端点）”）和 active 高亮/check；点击 `ctx.audio:set_device(name)`。区头右侧“刷新”小按钮调 `ctx.audio:refresh_devices(true)`；在音频页首次进入/顶部 `toggle_drawer` 时刷新设备。
   - 模式开关：`WASAPI 独占` / `Bit-Perfect`（两个并排 `W_btn`，active 对应 `status.exclusive_requested` / `cfg.bitperfect`）；状态行使用“WASAPI 共享 · 按音频设置处理”、“WASAPI 端点初始化中…”、“Bit-Perfect 已核验 · 输出规格与源一致”、“Bit-Perfect 未满足 · <差异原因>”、“Bit-Perfect 不可用 · 初始化失败已回退共享”、“Bit-Perfect 待机 · 仅纯音频播放时生效”。无缝播放 / `S/PDIF 比特流透传` 两个并排开关。
   - 声道模式三 chips：`自动（安全）` / `立体声缩混` / `不限制布局`（tooltip 标明对应 `audio-channels=auto-safe / stereo / auto`）。
3. **SoXR 重采样与输出格式**：
   - 档位 2×2 chips：`自动（默认）` / `SoXR HQ` / `SoXR VHQ·LP` / `SoXR VHQ·MP`；调用 `set_resample_mode`。
   - 目标采样率 3×2 chips：`不指定` / `44.1k` / `48k` / `88.2k` / `96k` / `192k`。
   - 输出格式 3 chips：`跟随源格式` / `24-bit` / `32-bit float`。文案附注“‘24-bit’写入 s32 容器；实际位深由端点协商（见输出遥测）”。
4. **ReplayGain**：三 chips `关闭/音轨/专辑`；`预放大（Preamp）`、`Fallback 增益` 两条 `W_slider`（−15…+15 dB，step 0.5，`value_text="%+.1f dB"`）；`ReplayGain 防削波` 开关按钮。
5. **DSP 与电平保护**：
   - `Crossfeed 交叉馈送` toggle；`Crossfeed 强度` slider（5%–80%，`step=0.05`，显示 `%`），关闭时仍可调并实时保存。
   - `alimiter 前视限幅器` toggle；`限幅阈值` slider（−6.0…0.0 dBFS，step 0.1，显示 `%.1f dBFS`）。
6. **18 段均衡器**：
   - 区头右侧/其下 `W_btn` 开关（开/关），快速预设 chips：`Flat / Classic V / Clear / Soft Bass / Air`（2 行或自动换行）；另保留 `W_stepper` 循环全部 20 个内置+已导入预设（`[-] 当前预设名 [+]`，`value_text` 按宽度截断，点击值不一定要额外动作）。`导入 .feq` 与 `复位 0 dB` 两个按钮并排；`导入` 调 `ctx.audio:open_feq_dialog()`，`复位` 调 `ctx.audio:reset_eq()`（工作曲线归零、名称 Flat、保留开/关状态）。
   - 18 段迷你柱状图：高约 72–84s，中心 0 dB 水平线，每频段细柱由中心向上/下展开（正=accent，负=warning 或 text_secondary，选中频段高亮并有白色圆点/描边）；柱本身注册 `W_hit`（id `drawer_audio_eq_band_<i>`，z 43，pill=false），点击调用 `ctx.audio:select_eq_band(i)`；显示频率刻度仅少量如 `55 / 1.2k / 20k` 或选中频段信息即可，保证不溢出。
   - 选中频段 `W_slider`：label `频段 03 · 110 Hz`（选中索引+频率），值 `%+.1f dB`，min −20 max 20 center 0 step 0.5，`on_change` 调 `ctx.audio:set_eq_band(idx, v)`（silent 自动）。EQ 关闭时仍可改曲线，下次开启生效。
7. 尾部提示（现为三行 `text_secondary`）：说明 Bit-Perfect 生效时旁路 SoXR、ReplayGain、EQ、Crossfeed、Limiter，并把软件音量固定为 unity gain；退出或切回视频时恢复 DSP 与 `video-sync`，需换行/裁剪。
8. 页脚：音频页无额外 footer，沿用非播放列表 `14s + eye_reserve`；滚动条由原抽屉逻辑计算，内容高度较大可正常滚动。

### 3.1 顶栏与音频舞台

- 顶栏左侧徽章（`w_win >= 920` 仍保留空间门控）：纯音频/有音频时优先显示规格短徽章：
  - 源规格：如 `FLAC 24/96`（codec + 源位深/源 kHz；位深未知时省略），DSD 源显示 `DSD`（可带 `/64`? 不臆造；只写 DSD）；无源数据时保留 `AUDIO`。
  - 独占：实际 `status.exclusive_active==true` 时显示 `WASAPI EXC`；实际共享但请求独占时不写 EXC。
  - Bit-Perfect：`status.bitperfect_verified` 时显示 `BIT-PERFECT`（或 `Bit-Perfect`），宽度不足时按现有徽章裁剪规则整体/末尾丢弃，不挤掉标题和窗口按钮；不新增槽位。
- 音频舞台 `views/welcome.lua`：
  - 修复显隐：`welcome_alpha` 目标在 `stage` 模式下也为 1（main.lua 的 `update_animation_targets` 用 `(state.idle and not state.has_media) or (has_media and is_audio_only and not audio_viz)`），进入舞台即可见；`s7` 唯一槽位、`assVeil=0` 不变。
  - 舞台卡可略增高（如 460s→480s 宽、210s→232s 高，需保持安全盒/抽屉让位），或在原 210s 内重排：发光音乐章 + 标题 + 规格胶囊（优先 status.source 完整规格，不再依赖幽灵字段）+ 1–2 行信号路径摘要（`status.path.dsp_text` / `status.path.output_text`，带状态颜色：Bit-Perfect=success/accent，降级=warning）+ 频谱按钮。文字必须 max_w/clip，不溢出玻璃。
  - 不强制做内嵌封面/本地 LRC；如时间允许可作为可选，但不影响核心交付，未做则在汇报中明确列为可选未实现。
- `views/topbar.lua` / `welcome.lua` 必须对 `state.audio_status` 缺失做防御式回落（旧状态/测试直接调用视图不崩）。

## 4. 新模块接口契约（`services/audio_engine.lua`）

`local audio_engine = require("services.audio_engine")`。配套 `services/audio_presets.lua`（内置 20 个 `.feq` 数值表、`FREQ_HZ`、`parse_feq(text)`、按名查表）。

```lua
local engine = audio_engine.new(state, opts)
-- opts: { notify = function(icon,title,subtitle,progress,sec) end,
--         dialogs = table (含 open_eq_preset(cb)), request_redraw = function(), }
engine:start()                  -- 幂等：加载 audio 偏好、注册观察器/log-message、刷新设备、应用配置
engine:load_prefs() -> bool     -- 读取并校验 lg_ui_prefs.json 的 audio 字段
engine:save_prefs() -> bool     -- 读改写合并：保留 UI 顶层字段 + 未知字段，写回可解析 JSON
engine:refresh_devices(silent) -> devices
engine:set_device(name) -> ok, err
engine:set_exclusive(on) -> ok, err
engine:set_bitperfect(on) -> ok, err
engine:set_gapless(on)
engine:set_spdif(on)
engine:set_channel_mode(mode)    -- auto|stereo|native
engine:set_resample_mode(mode)   -- native|soxr_hq|soxr_vhq_lp|soxr_vhq_mp
engine:set_target_rate(rate)     -- 0|44100|48000|88200|96000|192000
engine:set_output_format(mode)   -- auto|24bit|float32
engine:set_replaygain(mode)      -- no|track|album
engine:set_replaygain_preamp(db) -- -15..15
engine:set_replaygain_fallback(db) -- -15..15
engine:set_replaygain_clip(on)
engine:set_eq_enabled(on)
engine:set_eq_preset(name) -> ok, err   -- 内置/导入；切换即覆盖工作曲线并保存
engine:select_eq_band(idx)              -- 1..18
engine:set_eq_band(idx, db)             -- -20..20, step 0.5；silent；去抖重建 @lg_eq
engine:reset_eq()                       -- 工作曲线归 0，Flat，保留 eq_enabled
engine:import_feq_file(path) -> ok, name_or_err
engine:open_feq_dialog()                -- 调 opts.dialogs.open_eq_preset(cb) 后 import
engine:set_crossfeed(on)
engine:set_crossfeed_strength(v)        -- 0.05..0.80
engine:set_limiter(on)
engine:set_limiter_ceiling(db)          -- -6..0
engine:sync_context()                   -- 依据 state.has_media/is_audio_only/idle 同步状态机与全链路
engine:handle_command(key, value)       -- 脚本/测试入口；至少支持上述键的短名与 dump
engine:get_dump() -> table              -- 汇总 cfg/status/mpv 读回，不打印
```

- 所有 set 方法：校验→写 `state.audio`/配置→应用真实 mpv 属性或滤镜→更新状态→`save_prefs()`→`request_redraw()`（每帧拖动的 slider 可只在值变化时写；持久化可同步写但文件很小）。
- `start()` 注册原生 `mp.observe_property`（`audio-params`、`audio-out-params`、`audio-device`、`audio-device-list`、`current-ao`、`af`、`lavfi-complex`、`replaygain`、`audio-samplerate` 等）并调用 `sync_telemetry()`；`state.audio_status` 由引擎原地更新，不整体替换。
- `handle_command(key, value)` 支持（不区分大小写）：`device, exclusive, bitperfect, gapless, spdif, channel/channel_mode, resample/resample_mode, rate/target_rate, format/output_format, replaygain, preamp/replaygain_preamp, fallback/replaygain_fallback, rgclip/replaygain_clip, eq/eq_enabled, preset/eq_preset, band/eq_band, eqgain/set_eq_band, reset/eq_reset, import/import_feq, crossfeed, crossfeed_strength, limiter, limiter_ceiling, refresh, retry, dump`。布尔值接受 `on/yes/true/1` 与 `off/no/false/0`（大小写不敏感）。`dump` 用 `mp.msg.warn("[audio] dump " .. utils.format_json(d))` 写一行可被日志解析。
- `state.audio_status` 固定字段（UI 只读此表与 `state.audio`）：

```lua
audio_status = {
  source = { codec="", codec_name="", samplerate=0, bitdepth=0, bits_known=false, channels=0,
             layout="", format="", bitrate=0, is_dsd=false, spec_text="", badge_spec="FLAC 24/96 或 DSD 或 AUDIO" },
  output = { ao="", device="", device_desc="", samplerate=0, format="", bits=0,
             channel_count=0, layout="", exclusive=false, exclusive_known=false, desc="WASAPI EXC · ..." },
  devices = { {name="auto", description="...", label="自动选择（系统默认端点）", active=true}, ... },
  presets = { {name="Flat", builtin=true}, ... }, -- 内置 20 个 + 导入
  preset = "Flat", preset_index=1, preset_dirty=false,
  quick_presets = { "Flat", "Classic V", "Clear", "Soft Bass", "Air" },
  imported_count = 0,
  eq_enabled=false, eq_band=1, eq_freq_hz=55,
  resample_label="自动（默认）", rate_label="原生", format_label="原生",
  rg_label="关闭", channel_label="自动", crossfeed_label="关", limiter_label="关",
  dsp_text="无 DSP 处理",
  path = { source_text="...", dsp_text="...", output_text="..." },
  bitperfect_requested=false, bitperfect_active=false, bitperfect_verified=false, bitperfect_degraded=false,
  exclusive_requested=false, exclusive_active=false,
  pending=false, trial_reason="", downgrade_reason="",
  updated_at=0,
}
```

- `state.audio` 指向规范化后的配置；旧 `state.audio_samplerate/audio_bitdepth/audio_channels/codec` 仍由遥测同步（供已有舞台/信息卡回落）。
- 引擎输出日志关键行（测试 grep）：`[audio] start ...`、`[audio] cmd ...`、`[audio] ao accepted mode=... rate=... format=... bits=...`、`[audio] trial success/fallback/ degraded ...`、`[audio] filters sig=... labels=@lg_eq,...`、`[audio] dump {...}`。日志不得用 error 级别打印正常回退。

## 5. 文件边界与并行分工

| 执行者 | 独占写入文件 | 职责 |
| :--- | :--- | :--- |
| **root** | `docs/03-operations/audio-design-contract.md`、测试脚本（`%TEMP%`）、最终集成修复 | 冻结契约、集成、独立验证与清理 |
| **音频核（子智能体 1）** | `portable_config/scripts/liquid_glass_ui/services/audio_engine.lua`（新建）、`.../services/audio_presets.lua`（新建） | 状态机、设备/独占端点初始化回退、SoXR/RG/DSP/EQ/导入/遥测/持久化 |
| **UI 接入（子智能体 2）** | `.../main.lua`、`.../views/drawer.lua`、`.../views/welcome.lua`、`.../views/topbar.lua`、`.../core/icons.lua`（必要时 `core/theme.lua`） | 新音频页签及控件、双 TAB_INDEX、ctx.audio、脚本消息、舞台/徽章、音量锁定接入、视觉规范 |
| **配置文档（子智能体 3）** | `portable_config/mpv.conf`、`portable_config/input.conf`、`.../services/dialogs.lua`、`.../services/playlist_manager.lua`、`.../services/media_actions.lua`、`docs/` 其余文件、`README.md` | 稳健默认配置、F9、.feq 文件选择、无损扩展名+CUE 策略、prefs 合并、音量锁定、文档同步 |

- 严禁修改 `mpv.exe`/`mpv.com`/`settings/dialog exe`/着色器/`shader_bridge.lua`/`context_menu.lua`/`dock.lua`/`toast.lua`/`tooltip.lua`；不引入任何二进制依赖；不写 foobar 目录。
- 所有新 Lua 必须 Lua 5.1/LuaJIT 兼容：无 `//`、无按位运算符、无 `goto`、无 `continue`；全局变量必须 `local`。
- 三写入者互不重叠；root 在合并后统一 `loadfile` 语法门、红线审计、实测与修复。

## 6. 验收主线（至少三轮独立交叉验证）

1. **静态红线/只读边界**：所有 `liquid_glass_ui/**/*.lua` loadfile 零错；无新全局污染；无新增 `round_rect` 暗底/veil；`assVeil=0`；`TAB_INDEX` 两处 0-based/1-based 一致，TABS 数=5；`SLOT_COUNT=11` 与着色器 PARAM 仍 1:1；无自动写 `sub-pos`/`sub-visibility`/`sub-ass-style-overrides`；本地文件名不变量；foobar 目录零修改（基线 manifest 对比）。
2. **纯净 PATH 功能实测**：临时生成 44.1k/16bit 与 96k/24bit WAV 等；通过真实项目脚本测试启动冒烟、设备枚举/切换、独占/失败回退、Bit-Perfect/退出还原、SoXR 档位/目标采样率/格式、ReplayGain 三态、EQ 预设/单频段/FEQ 导入、Crossfeed→Limiter 链、与 audio_viz 共存、音量锁定、舞台/徽章；读取 `lg_last_run.log` 断言零 Lua/GLSL/lavfi 错误。
3. **视觉与对抗**：1280×720/1920×1080 及 100%/125%/150% DPI（若环境允许）截屏核对音频页顶部/中段/底部、舞台、徽章、视频字幕玻璃态、右键菜单；快速连点、极窄窗口、中文/特殊字符路径、无元数据、ui_sfx 共存。

收尾：清 `portable_config/cache/*`、`portable_config/screenshots/*`、`%TEMP%` 测试文件与自启 mpv 进程；恢复三个 `watch_later` JSON 为干净基线并重新解析校验；不杀不属于本次测试的既有用户进程。

## 7. 实施后修订记录（实测事实优先）

以下条目是在实现与交叉验证中由 mpv v0.42 的真实行为修正/补充的契约细节，优先级高于上文早期假设：

1. **WASAPI `Accepted as` 是 verbose 级日志**：`mp.enable_messages("info")` 收不到；引擎启用 `"v"` 并在事件回调首行过滤非 WASAPI 消息。`Accepted` 行可能只是试探候选（设备被占用时 mpv 可连续打印多条再报 `Bad device retry failed`），必须以约 0.35 s 静默窗口 + `current-ao`/`audio-out-params` 存活匹配才结算 trial；失败日志取消候选。
2. **失败回退需恢复媒体**：AO 初始化失败会让 mpv 结束当前文件并回到 idle；引擎记录 trial 起始路径/位置，在应用共享回退/上一设备/auto 后重新载入该媒体并继续等待端点初始化，绝不覆盖用户期间切换的其它真实文件。
3. **`bitperfect_verified` 采用严格定义**：除真实独占外，还要求实际输出采样率、声道数、PCM 容器格式与解码源一致。设备仅接受 48 kHz 或强制 s32 时会保持 `bitperfect_active`（独占 + DSP 旁路仍执行）但 `verified=false`，`downgrade_reason` 记录“设备 48 kHz ≠ 源 44.1 kHz；格式 s32 ≠ 源 s16”等事实；UI 显示“Bit-Perfect 未满足”，顶栏不出现 `BIT-PERFECT`。真实独占仍按 `(exclusive)` 日志确认，`WASAPI EXC` 只在确认后显示。
4. **共享 WASAPI 不保证强制输出规格**：共享端点通常按系统混音格式打开（本机部分端点为 48 kHz float、部分为 44.1 kHz float），会忽略 `audio-samplerate`/`audio-format` 的强制值并可能自行重采样；SoXR/目标采样率/格式的真实体现以独占协商或端点支持为前提。所有 “输出” 显示必须来自 `audio-out-params` + 日志实际值，不能把偏好值冒充输出值。
5. **`open_eq_preset(cb)` 回调形态**：`dialogs.open_eq_preset` 走 `open-feq` PowerShell/WinForms 选择器，回调为单个路径字符串或 nil；`audio_engine.open_feq_dialog` 同时兼容字符串与数组/对象形态。
6. **纯音频舞台必须自驱真实帧**：没有视频轨时 mpv 只在黑色背景上绘 OSD，OUTPUT 着色器不执行，`screenshot-to-file window` 也报 `No frames available`。实现改为纯音频时由 `main.lua` 挂载 `[aidN]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]`，由 `media_actions` 在频谱开/关时替换并恢复；着色器 `u_idle=1` 用极光覆盖这些微小波形帧，使舞台/抽屉重新获得真实 GPU 折射与可截屏帧。`[ao]` 为 asplit Bit-Perfect，不引入 DSP；Engine 仍不写 `lavfi-complex`。
7. **音轨切换**：`actions.cycle_audio()` 在 `aid` 属性为 `no`（自动选择/处于 `lavfi-complex`）时以 `track-list.selected` 定位当前轨；切轨前释放绑定旧 `[aidN]` 的舞台帧图，`sync_tracks()` 观察器再绑定新轨。原生 mpv 菜单绕过 actions 直接切轨时舞台图可能失配，使用抽屉音轨或 `#` 动作更可靠（`#` 仍在 `input.conf` 中注释，需用户自行启用或使用抽屉）。
8. **顶栏短标题防误截断**：标题自然宽度向上取整并预留 `2*s` 像素，避免 `floor` 胶囊宽度后短文件名（如 `probe.wav`）被截成 `probe.w...`。这只修正宽度预算，不改变本地文件名不变量。
9. **实际 DPI**：测试机 Windows DPI 为 150%（144 DPI）。1280x720 与 1920x1080 实机截图均处于 150%；100%/125%/150% × 720p/1080p 以及 800x500/640x420 窄窗通过真实 `drawer.render` 无头滚动审计（全部音频控件可达、0 越界 hit、五页签自适应字宽不重叠）。
