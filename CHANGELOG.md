# Changelog

All notable changes to LiquidGlass-MPV are recorded in this file.

The project follows semantic versioning for Git tags (`vMAJOR.MINOR.PATCH`).

## [1.0.4] - 2026-12-18

### Changed

- Playback UI now automatically hides after `ui_autohide_sec` seconds of mouse
  stillness while a video is paused (matching active playback behavior);
  pausing still surfaces the UI briefly for feedback, and moving the mouse
  immediately restores it.

## [1.0.3] - 2026-12-17

### Added

- Startup Liquid Glass loading screen (`views/loading.lua`) with Gaussian-blurred
  aurora glow, orbiting ring indicator, staged progress bar, and smooth
  cross-layer fade-out into the welcome view or directly launched media.
- Staged non-blocking startup initialization (`boot` slices) to reduce initial
  UI stall and avoid redundant `libass` font reloads and boot-time shader cache
  flushes.
- Bilibili Desktop Web Protobuf segmented danmaku loader
  (`x/v2/dm/web/seg.so`) with automatic XML fallback.

### Changed

- Calibrated Bilibili danmaku rendering for desktop viewing: font-scaled thin
  outline with subtle drop shadow, relaxed 12s scroll baseline, 85% screen area
  with tighter lane spacing, and density-driven controlled multi-layer overflow.
- Upgraded Bilibili PGC playback resolution to prefer `/pgc/player/web/v2/playurl`
  (with `buvid3`/`b_nut` and `Origin` headers and v1 fallback), avoided `mcdn`
  nodes when cleaner CDN URLs are available, and taught `yt-dlp` fallback format
  selection to respect Bilibili `qn`.

### Fixed

- Fixed Bilibili authentication and VIP quality switching failures on Windows
  caused by `mpv` subprocess `stdin_data` not reaching `curl -K -`: all 6
  Bilibili service modules now pass cookies via immediately-cleaned temporary
  `-K` config files (also preventing raw cookie logging in `lg_last_run.log`).
- Fixed Bilibili login state handling (`code=-101` invalidation, VIP detection,
  pending VIP quality preservation across login, actual `qn` write-back, and
  honest downgrade notices) and omitted `try_look=1` on authenticated requests.
- Fixed LuaJIT scientific notation formatting for 15-digit Bilibili `aid` IDs
  when querying `seg.so` danmaku and VOD endpoints.

## [1.0.0] - 2026-12-15

### Added

- Initial public release of the LiquidGlass-MPV Windows portable project.
- Liquid Glass-styled interface on a customized mpv 0.42 / libplacebo engine.
- Hardware-accelerated video playback, HDR and 10-bit output support.
- WASAPI audio output with SoXR options, ReplayGain, 18-band equalizer,
  crossfeed, and limiter controls.
- Local media playback and direct web playback for supported Bilibili and
  YouTube links.
- Portable fonts, shaders, helper tools, and engineering documentation.

### Fixed

- Nested scrolling panels now intersect the card clip with the host viewport,
  so live media information rows no longer draw below the drawer or floating
  panel boundary.
- Resumed playback with the default shared automatic output format no longer
  stalls on its first frame. The engine now lets mpv keep native format
  selection instead of rewriting `audio-format` while the AO is starting.

### Documentation

- Documented the audio-format behavior and release/versioning workflow.
