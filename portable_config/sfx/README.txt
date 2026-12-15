LiquidGlass-MPV — 彩蛋音效素材包
================================

用途
----
仅供 `services/ui_sfx.lua` 使用：空载欢迎页左下角那枚「眼之徽记」隐藏按钮（以及触发
后在右侧栏右下角出现的同款按钮）点一下会播放 sdr_bardsong 并开启全局 UI 音效主题，
再点一下播放同一个音并关闭。未开启时本目录所有文件都不会被播放。

来源
----
无冬之夜 1（Neverwinter Nights: Enhanced Edition）原版资源，resref 名称未改动。
素材来自本地已提取的音效库（nwn1_sfx 工程），原链路：
  E:\SteamLibrary\...\Neverwinter Nights\data\*.bif
  → BMU V1.0 头剥离 → MP3 → ffmpeg 解码为 44.1 kHz / 单声道 / 16-bit PCM WAV

文件与用途
----------
  sdr_bardsong.wav      4.258s  彩蛋开关（sdr_ 前缀 = 持续型法术效果，吟游诗人乐章）
  gui_radial_slect.wav  0.044s  指针进入任意可点击按钮
  gui_radial_open.wav   0.055s  窗口置顶
  gui_prompt.wav        0.727s  迷你悬浮窗
  gui_button.wav        0.069s  底栏 / 右侧栏的通用按钮点击
  gui_picklockopen.wav  0.865s  高级选项窗口
  gui_trapdisarm.wav    1.990s  退出播放器（播完才真正退出）
  as_sw_drawerop1.wav   1.064s  右侧抽屉展开
  as_sw_drawercl1.wav   1.018s  右侧抽屉收起
  as_sw_crateop1.wav    0.879s  打开文件…（开箱）
  as_sw_cratecl1.wav    0.879s  文件选中并开始载入（合箱）
  as_sw_chestop1.wav    1.064s  打开文件夹…（开箱）
  as_sw_chestcl1.wav    1.111s  文件夹载入（合箱）
  as_sw_stonelk1.wav    0.370s  打开网络流…（石锁）
  as_sw_stonecl1.wav    0.740s  网络流开始载入（石盖合上）

播放与音量（重要）
------------------
1. 播放走 Win32 MCI（`mciSendStringW`），每个音效一个常驻 `waveaudio` 别名：
   **不同音效可以同时发声**，不会互相打断；只有同一个音效被再次触发时才从头重播。
2. 音量不用 `setaudio volume`（当前 Windows 的 waveaudio 设备会返回 261 拒绝该属性），
   而是在 `%TEMP%`（不可写时回落 `portable_config\cache\`）按 **5% 一档** 生成缩放后的
   PCM 副本 `lgvol<NN>_<名字>.wav`，切换档位时重绑别名。因此音量档位与右侧栏
   「音效大小」滑块的步进一致（显示值 == 实际增益），且只作用于本进程、不影响系统
   混音器与视频声音。播放器退出时会删掉这些副本。
3. 音效与 mpv 音频管线完全隔离：不进播放列表、不占渲染线程、不受播放器音量/静音影响。

工程说明
--------
1. 与原库里 7 个峰值接近满刻度的文件统一降到 -6 dBFS 峰值（只衰减、不提升），
   避免 0.07 秒的点击音比 4 秒的法术音还炸；其余文件字节原样保留。
2. 游戏内真实 resref 是 as_sw_stonecl1（"stone" + "cl"），不是 as_sw_stoncl1。
3. 新增音效只需：把 WAV 丢进本目录 → 在 services/ui_sfx.lua 的 FILE 表加一行。
