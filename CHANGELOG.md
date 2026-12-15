# Changelog

All notable changes to LiquidGlass-MPV are recorded in this file.

The project follows semantic versioning for Git tags (`vMAJOR.MINOR.PATCH`).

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
