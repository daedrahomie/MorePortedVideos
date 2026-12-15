# 定制 `libplacebo` 与 `mpv` C 源码补丁与编译指南（L1）

> 上级入口：[项目文档总索引](../00-INDEX.md) ｜ 同级文档：[系统总体架构](overview.md) · [液态玻璃着色器与渲染管线](rendering-and-shader.md)

---

## 一、为什么必须修改底层 C 源码

实测原版预编译 `mpv`（`vo=gpu-next` + `libplacebo`）的底层渲染顺序如下：
- 无论 `blend-subtitles` 设为 `no`、`yes` 还是 `video`，`libplacebo` 的 `pass_output_target()` 总是先执行全部 `//!HOOK OUTPUT` 着色器，再绘制 `image->overlays`（字幕），最后绘制 `target->overlays`（OSD/UI）。因此液态玻璃着色器**永远位于字幕之下**。
- 实测旧后端 `vo=gpu` + `blend-subtitles=yes` 虽会把字幕先合入 `//!HOOK OUTPUT` 之前，但 `vo=gpu` 将单文件 `//!PARAM` 硬限为 16 个且把参数视为编译期常量，每次推送 `glsl-shader-opts` 都会触发全量 `shaderc` 重编译（12 次微调即耗时 0.63s），完全无法支撑 120Hz 动态玻璃动画。

因此本项目直接基于上游 `libplacebo v7.416.0` 与 `mpv v0.42.0` 实施了 **5 处最小化、零侵入的 C 源码/清单补丁**，通过静态链接定制 `libplacebo.a` 编出当前根目录的 [mpv.exe](../../mpv.exe) 与 [mpv.com](../../mpv.com)。

---

## 二、精确 5 处源码补丁清单

### 补丁 1：`libplacebo/src/include/libplacebo/shaders/custom.h`
新增 `PL_HOOK_POST_SUB` 阶段枚举位（位于 `PL_HOOK_OUTPUT` 之后，且属于不可自由改分辨率的终段）：
- 在 `enum pl_hook_stage` 中新增：`PL_HOOK_POST_SUB = 1 << 16,`
- 在 `pl_hook_stage_is_resizable()` 或不可缩放判断中将 `PL_HOOK_POST_SUB` 归入与 `PL_HOOK_OUTPUT` 相同的非缩放阶段。

### 补丁 2：`libplacebo/src/shaders/custom_mpv.c`
将 mpv 着色器指令 `//!HOOK POSTSUB` 与 `POSTSUB.w` / `POSTSUB.h` RPN 变量映射到 `PL_HOOK_POST_SUB`：
1. `mp_stage_to_pl()`：新增 `if (pl_str_equals0(stage, "POSTSUB")) return PL_HOOK_POST_SUB;`
2. `pl_stage_to_mp()`：新增 `case PL_HOOK_POST_SUB: return pl_str0("POSTSUB");`
3. `get_var_size()`：与 `OUTPUT` 同路径解析窗口输出矩形尺寸：
   ```c
   if (pl_str_equals0(var, "OUTPUT") || pl_str_equals0(var, "POSTSUB")) {
       size[0] = abs(pl_rect_w(params->dst_rect));
       size[1] = abs(pl_rect_h(params->dst_rect));
       return true;
   }
   ```
4. `save_stages` 掩码排除终段缓存：`p->save_stages |= rpn_stages & ~(PL_HOOK_OUTPUT | PL_HOOK_POST_SUB);`

### 补丁 3：`libplacebo/src/renderer.c`（核心合成时机改造）
实现「`OUTPUT` 校幅 → 原生字幕叠加 → `POSTSUB` 液态玻璃 → 顶层 UI 叠加」，并同时兼容单帧路径（`PL_RENDER_STAGE_FRAME`）与帧插值混合路径（`PL_RENDER_STAGE_BLEND`）：
1. 新增辅助函数 `has_hook_stage(params, PL_HOOK_POST_SUB)`。
2. 在 `pass_output_target()` 中，`encode_target(pass, sh, &repr, img)` 之前保留归一化后的 `struct pl_color_repr sub_repr = repr;`（保证 HDR/PQ/有限色域下 FBO 与字幕编码完全一致）。
3. 在 `pass_hook(pass, img, PL_HOOK_OUTPUT);` 之后立即插入：
   ```c
   bool has_post_sub = has_hook_stage(params, PL_HOOK_POST_SUB);
   bool subs_blended_early = false;
   if (has_post_sub) {
       if (image->num_overlays > 0) {
           pl_tex sub_fbo = img_tex(pass, img);
           if (sub_fbo) {
               float sx = (float) img->w / pl_rect_w(pass->dst_rect);
               float sy = (float) img->h / pl_rect_h(pass->dst_rect);
               pl_transform2x2 sub_shift = {
                   .mat.m = {{ sx, 0.0f }, { 0.0f, sy }},
                   .c = { -sx * pass->dst_rect.x0, -sy * pass->dst_rect.y0 },
               };
               if (pass->rotation % PL_ROTATION_180 == PL_ROTATION_90) {
                   PL_SWAP(sub_shift.mat.m[0][0], sub_shift.mat.m[0][1]);
                   PL_SWAP(sub_shift.mat.m[1][0], sub_shift.mat.m[1][1]);
               }
               acquire_overlays(pass, image, &pass->overlays_acquired.image);
               draw_overlays(pass, sub_fbo, img->comps, NULL,
                             image->overlays, image->num_overlays,
                             target->color, sub_repr, &sub_shift);
               subs_blended_early = true;
           }
       }
       pass_hook(pass, img, PL_HOOK_POST_SUB);
       sh = NULL;
   }
   ```
4. 终段补画防重复：原 `if (pass->info.stage != PL_RENDER_STAGE_BLEND)` 改为 `if ((pass->info.stage != PL_RENDER_STAGE_BLEND || has_post_sub) && !subs_blended_early)`；而紧随其后的 `target->overlays`（即 `OSD_DRAW_OSD_ONLY` 的 UI 文字/图标）保持不动，永远绘制在最顶层！
5. 帧插值路径（`pl_render_image_mix()`）：当 `has_hook_stage(pass.params, PL_HOOK_POST_SUB)` 为真时，跳过 `inter_pass` 中提前向 `f->tex` 绘制 `inter_pass.image.overlays`（避免 `Pass 0` 重盒缩放字幕），统一交由 `pass_output_target()` 在 `OUTPUT` 后、`POSTSUB` 前绘制；并在 `render_params_info()` 中将 `PL_HOOK_POST_SUB` 存在状态混入 `info.hash`（且忽略仅作用于 `OUTPUT | POST_SUB` 的 hook 变化以保持帧缓存命中）。

### 补丁 4：`mpv/video/out/gpu_next/video.c`（窗口截屏分流修复）
上游 `mppl_video_screenshot()` 在 `opts->blend_subs` 为真时直接把 `osd_flags`（同时含字幕与 OSD）一股脑塞进 `&image`，导致 `screenshot window`（`Shift+S`）截屏时把 UI 文字也送进 `POSTSUB` 模糊掉。
修复后与实时渲染 `mppl_video_render()` 100% 一致：
- 当 `opts->blend_subs` 为真：
  - 若 `args->osd` 为真：调用 `update_overlays(..., OSD_DRAW_OSD_ONLY, PL_OVERLAY_COORDS_DST_FRAME, &p->osd_state, &target, ...)`；
  - 若 `args->subs` 为真：调用 `update_overlays(..., OSD_DRAW_SUB_ONLY, rel, &fp->subs, &image, ...)`；否则 `image.num_overlays = 0;`。

### 补丁 5：`mpv/osdep/mpv.exe.manifest`（Win32 SxS 私有程序集）
在 `</assembly>` 前声明私有程序集依赖，使 Windows 加载器在 `main()` 运行前直接从 `runtime/` 子目录加载全部 124 个编译依赖 DLL，根目录零污染：
```xml
    <dependency>
        <dependentAssembly>
            <assemblyIdentity
                type="win32"
                name="runtime"
                version="1.0.0.0"
                processorArchitecture="amd64"
            />
        </dependentAssembly>
    </dependency>
```

---

## 三、完整可复现编译步骤（MSYS2 `clang64`）

### 1. 工具链与依赖准备
在临时目录部署绿色便携 MSYS2（国内建议切换清华 TUNA 镜像 `https://mirrors.tuna.tsinghua.edu.cn/msys2`），在 `MSYSTEM=CLANG64` 下安装：
```bash
pacman -S --noconfirm --needed \
  mingw-w64-clang-x86_64-clang mingw-w64-clang-x86_64-lld \
  mingw-w64-clang-x86_64-meson mingw-w64-clang-x86_64-ninja \
  mingw-w64-clang-x86_64-pkgconf mingw-w64-clang-x86_64-python \
  mingw-w64-clang-x86_64-python-jinja mingw-w64-clang-x86_64-python-glad \
  mingw-w64-clang-x86_64-ffmpeg mingw-w64-clang-x86_64-libass \
  mingw-w64-clang-x86_64-luajit mingw-w64-clang-x86_64-shaderc \
  mingw-w64-clang-x86_64-spirv-cross mingw-w64-clang-x86_64-lcms2 \
  mingw-w64-clang-x86_64-uchardet mingw-w64-clang-x86_64-zimg \
  mingw-w64-clang-x86_64-vulkan-loader mingw-w64-clang-x86_64-vulkan-headers \
  mingw-w64-clang-x86_64-libjpeg-turbo mingw-w64-clang-x86_64-libpng \
  mingw-w64-clang-x86_64-zlib mingw-w64-clang-x86_64-xxhash \
  mingw-w64-clang-x86_64-libdovi mingw-w64-clang-x86_64-curl
```
> **关键提示**：`mingw-w64-clang-x86_64-curl` 不可遗漏，MSYS2 的 `avformat-63.dll` 运行时强依赖 `libcurl-4.dll`（缺失会报 `0xC0000135`）。

### 2. 编译静态定制 `libplacebo`
```bash
meson setup build --prefix="$PREFIX" --default-library=static --buildtype=release \
  -Dd3d11=enabled -Dvulkan=enabled -Dshaderc=enabled -Dlcms=enabled \
  -Ddovi=enabled -Dlibdovi=enabled -Dxxhash=enabled -Dopengl=disabled \
  -Ddemos=false -Dtests=false
ninja -C build install
# 关键：libplacebo.a 中 convert.cc.obj 依赖 libc++（std::to_chars/from_chars），补齐 .pc：
sed -i 's/-lplacebo/-lplacebo -lc++/' "$PREFIX/lib/pkgconfig/libplacebo.pc"
```

### 3. 编译并链接定制 `mpv.exe` 与 `mpv.com`
```bash
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:/clang64/lib/pkgconfig"
meson setup build --buildtype=release \
  -Dcplayer=true -Dlibmpv=false -Dwin32-subsystem=windows \
  -Dc_link_args=-lc++ \
  -Dlua=luajit -Dd3d11=enabled -Dvulkan=enabled -Dshaderc=enabled \
  -Dspirv-cross=enabled -Dd3d-hwaccel=enabled -Dwasapi=enabled \
  -Dlcms2=enabled -Duchardet=enabled -Dzimg=enabled -Dlibarchive=auto \
  -Dwin32-smtc=auto -Dcaca=disabled -Dopenal=disabled \
  -Dsdl2-audio=disabled -Dsdl2-video=disabled -Dsdl2-gamepad=disabled \
  -Djavascript=disabled -Dvapoursynth=disabled -Dlibbluray=disabled \
  -Ddvdnav=disabled -Drubberband=disabled \
  -Dmanpage-build=disabled -Dhtml-build=disabled -Dpdf-build=disabled -Dtests=false
ninja -C build
```
> `-Dwin32-subsystem=windows` 会同时构建 GUI 主程序 `build/mpv.exe`（4.4 MB）与控制台包装器 `build/mpv.com`（13 KB）。

### 4. 收集私有程序集 `runtime/`（发布二进制保持未签名）
1. 使用 `llvm-objdump -p` 递归遍历 `build/mpv.exe` 的全部非系统 DLL 导入表（排除 `C:\Windows\System32`、`SysWOW64` 与 `api-ms-win-*`），复制到工作区 `runtime/`；
2. 生成 `runtime/runtime.manifest`（`<assemblyIdentity type="win32" name="runtime" version="1.0.0.0" processorArchitecture="amd64"/>` + 每行一个 `<file name="xxx.dll"/>`）；
3. 复制 `mpv.exe` / `mpv.com` 到工作区根目录，**不要用本机自签名证书重签**（详见 [配置、外部工具与签名/完整性排障](../03-operations/config-and-tools.md)）；确认文件继承 Medium 完整性级别、无 `Zone.Identifier`，并在纯净 `PATH=C:\Windows\System32;C:\Windows` 下验证。
