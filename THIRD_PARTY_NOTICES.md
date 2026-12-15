# Third-Party Components

LiquidGlass-MPV is an independent project built on top of other software. The
MIT license in [LICENSE](LICENSE) applies to the original LiquidGlass-MPV
source code, scripts, shaders, and documentation authored for this project. It
does not replace or relicense third-party components.

The repository distributes or integrates components including, but not limited
to:

- **mpv** and the customized engine build derived from it, together with its
  public patch notes in `docs/01-architecture/engine-patches.md`.
- **FFmpeg / FFmpeg libraries** and the other runtime libraries in `runtime/`.
- **yt-dlp**, including its bundled Python runtime and components.
- **libplacebo**, **libass**, **Lua / LuaJIT**, **libjxl**, **libwebp**,
  **OpenSSL**, **Vulkan Loader**, and the other libraries listed in
  `runtime/runtime.manifest`.
- **Microsoft Direct3D Compiler** `d3dcompiler_43.dll`, redistributed under
  Microsoft's terms for that component.
- Bundled fonts, sound-effect assets, screenshots, and icons, which remain the
  property of their respective authors and rights holders under their own terms.
- The helper tools under `portable_config/tools/` and their upstream
  dependencies, where applicable.

These components remain subject to their own licenses and notices. The
corresponding upstream projects and authors should be consulted for the exact
terms, source-code availability, and attribution requirements applicable to
each component before redistributing or commercially using the bundled binary
release.

This notice is provided for attribution clarity and is not a complete license
inventory. It should be reviewed and expanded before distributing a public
binary release.
