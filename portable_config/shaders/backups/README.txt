一键回退与版本存档
=================

本目录是 GPU 液态玻璃着色器的备用副本，**不参与运行**（mpv 只读 `~~/shaders/liquid_glass.glsl`）。

文件
----
  liquid_glass.glsl.bak                                v4（纯磨砂玻璃，无压花）—— 关闭压花用它
  liquid_glass.glsl.v5a-emboss-soft-20261212.bak       **当前定稿**：方格压花·纯折射版
                                                       （cellPx 56/40、amp 0.085、frost ×(1-0.40·embMask)，
                                                        已删除枕形浮雕与格缝高光——只有逐格折射错位）
  liquid_glass.glsl.v5-emboss-20261212.bak             带脊的旧版（cellPx 62/44、amp 0.088、glint 0.030、
                                                       relief 0.075、frost ×(1-0.78·embMask)）—— 仅存档
  liquid_glass.glsl.v5b-groove-rejected-20261212.bak   实验版：格缝 V 形凹槽刻线 + 大格尺寸映射（未采用）
  liquid_glass.glsl.v4-frost-20261212.bak              v4 时间戳存档
  liquid_glass.glsl.v3-original-20261212.bak           最早的原版 v3（5 抽头各向异性磨砂）

三个常用动作
------------
关闭压花（纯磨砂）：
  powershell -Command "Copy-Item 'portable_config\shaders\backups\liquid_glass.glsl.bak' 'portable_config\shaders\liquid_glass.glsl' -Force"

回到当前定稿（纯折射、无脊）：
  powershell -Command "Copy-Item 'portable_config\shaders\backups\liquid_glass.glsl.v5a-emboss-soft-20261212.bak' 'portable_config\shaders\liquid_glass.glsl' -Force"

换成带脊的旧版（格纹有亮边）：
  powershell -Command "Copy-Item 'portable_config\shaders\backups\liquid_glass.glsl.v5-emboss-20261212.bak' 'portable_config\shaders\liquid_glass.glsl' -Force"

回退后下一次播放（或重开 UI）才会重新编译着色器；`portable_config\cache\` 里的 DXBC
按源码哈希区分，旧条目留着无害，可随时整目录清空。

版本演进
--------
v3 → v4（2026-12-12，解决"毛玻璃不自然"）
  1. 新增 Pass 1：`LG_SCENE → LG_BOX`，4 个半像素角点双线性 = 精确 4×4 盒式预滤波。
  2. Pass 2/3 改 7 抽头归一化高斯（σ = 2.2R），水平/垂直同半径。
  3. Pass 4（1/8 深层磨砂）4 角十字 → 3×3 tent。
  4. `sampleClarity()` 增加蚀刻散射：按 frost 去饱和 34% + 轻微提亮。
  5. 面板 `adjustSat` 的增饱和收回到晶体倒角。

v4 → v5（2026-12-12，「毛玻璃模糊」滑块改为「方格压花」）
  1. 磨砂半径改为固定 `R = 1.25 × u_dpi`（磨砂是稳定材质属性）。
  2. `sampleEmbossed()`：`cellPx = mix(56,40,emb01) × u_dpi` 划方格，每格用
     `n = grad[cos(2πfx)cos(2πfy)]` 的枕形法线（脊线落在格缝与格中线 = 双方格），
     `ampPx = cellPx × 0.085 × emb01 × (0.30+0.70·refrK/1.8)` 做逐格位移采样；
     峰值位移必须 < 约 0.1 格，否则采样映射自交、边缘出现锯齿折痕。
  3. **只保留折射**：函数体就是 `return sampleClarity(uv + n × ampPx × invSize, frost)`。
     枕形浮雕（`relief`）、格缝/格中线微高光（`glint`）以及它们的 `dSeam`/`dRib`
     已全部删除 —— 格线上色哪怕只有 2~5%，实机都会读成"一格格小方块"。
     格子的存在感来自逐格位移的画面错位 + 格缝处的连续性断裂。
  4. 面板边缘 10px 用 `rimFade` 把压花淡出，保证面板轮廓干净。
  5. 压花越强柔焦越少，但保留大部分柔焦：`pixelFrost × (1 - 0.40·embMask)`，
     `coreFrost × (1 - 0.18·emb01)`；滑块 0 = 关闭压花（退回纯磨砂），1.8 = 100%。

未采用的两轮实验（存档在 v5b，供日后参考，不要误用）
----------------------------------------------------
  A. 方格尺寸改 `mix(150, 42, sqrt(emb01))`（百分比越低格子越大）。
  B. 格缝改为 V 形凹谷的乘法刻线（`glassCol *= 1 ± shade·0.45`，画在 gpuTint 之后）。

试看开关（当前状态）
--------------------
  liquid_glass.glsl 里 evalAppleLiquidGlass() 有一行
    const float LG_FROST_MUL = 0.0;   // 0 = 停用磨砂扩散，1 = 恢复
  现在置 0：任何滑块值下都不做磨砂模糊，面板直接采样锐利底图，只保留色调/晶体折射/压花。
  想恢复原来的磨砂观感，把 0.0 改回 1.0 即可。
参数契约（`//!PARAM` 86 个）在 v3→v5 全程未变，`shader_bridge.lua` 无需改动。
