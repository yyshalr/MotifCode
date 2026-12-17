# Third-party notice for optional FFmpeg and FFprobe builds

The Gen2 source archive and its matching macOS arm64 release archive do not ship FFmpeg or FFprobe executables. The details below describe the optional local build of FFmpeg 9.1 from unmodified sources under LGPL-2.1-or-later with GPL and nonfree components disabled. They do not describe tools installed independently by users.

- **Upstream Source**: https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz
- **Source SHA-256**: `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`
- **License Text**: `COPYING.LGPLv2.1` (in this directory)
- **Exact Configure Flags & Verification**: `BUILD_INFO.json`
- **Relinking / Replacement Notice**: Users may replace these standalone executables or configure a custom external FFmpeg/FFprobe binary path in Motif Code export settings.
