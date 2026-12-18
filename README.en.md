<div align="center">

# Motif Code

**Edit animation on the canvas. See what changed in the source.**

A Web animation editor for macOS. Adjust the scene and timing visually, then keep working in code.

<p>
  <a href="./LICENSE"><img src="https://assets.shalr.asia/badges/mit.svg" alt="MIT" height="44"></a>
  <img src="https://assets.shalr.asia/badges/archived.svg" alt="Archived" height="44">
  <img src="https://assets.shalr.asia/badges/macos.svg" alt="macOS" height="44">
  <img src="https://assets.shalr.asia/badges/swift.svg" alt="Swift" height="44">
</p>

<p><a href="./README.md">简体中文</a> · English</p>
<p>
  <a href="#quick-start">Quick start</a> ·
  <a href="#edit-a-keyframe">Edit a keyframe</a> ·
  <a href="#timeline">Timeline</a> ·
  <a href="#compatibility-and-limits">Compatibility and limits</a> ·
  <a href="#source-and-tests">Source and tests</a>
</p>

</div>

[Website](https://motifc.shalr.asia/) · [Download DMG](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg) · [All release files](https://github.com/yyshalr/MotifCode/releases/tag/v2.0.0-swift.5)

> **Proof of concept (PoC).** This release has known bugs. Try it on a copy of your project. A full version has yet to be developed.
>
> **Gen2 is final and no longer maintained.** The last core version is `2.0.0-swift.5`. The native editor source is available to study, modify, and port.

[![A radio host, a harbor and a postcard in The Tide Letter](./docs/tide-letter.png)](./examples/tide-letter/)

[The Tide Letter](./examples/tide-letter/) is an eight-second SVG animation. [scene.js](./examples/tide-letter/src/scene.js) controls when the postcard appears and how the water shimmers. You can adjust the scene in Motif Code, edit the files directly, or continue working with an AI assistant.

---

## Quick start

You need an Apple Silicon Mac running macOS 26 or later and Node.js 22.13 or later. The prebuilt app also uses a local Node.js installation for source editing.

**Prebuilt app** — Open the DMG or unzip the macOS arm64 archive and drag `MotifCode.app` to Applications. The app carries an ad hoc signature and has not been notarized by Apple. macOS may block it from opening. You can also build it locally.

**Build from source** — Install the full Xcode toolchain with Swift 6.2 or later, Python 3, and npm. Run these commands from the source root. The script installs the locked dependencies, generates the Xcode project, and builds the app.

```bash
bash Tools/build-app.sh
open dist/MotifCode.app
```

## Edit a keyframe

1. Make a copy of the [pulsing dot example](./examples/native-css/index.html) and open the copy in Motif Code. The dot fades out and back in every two seconds.
2. Move the playhead to one second and select the dot. Change the middle opacity keyframe from `0.25` to `0.48`. The dot stays brighter at its dimmest point, and the cycle still lasts two seconds.
3. Review the source diff. Only the middle stop in `@keyframes breathe` should change.

```diff
-    50% { opacity: 0.25; }
+    50% { opacity: 0.48; }
```

Press **⌘S** to write the draft to disk. Open the saved HTML in a browser to see the change. The animation runs from standard source files without the editor’s `.motif` directory.

---

## Timeline

| On an editable clip | Result |
| --- | --- |
| Drag the middle of the bar | Move the clip while preserving its timing |
| Drag either edge | Trim or extend the visible interval at the original speed |
| Hold ⌥ and drag an edge | Stretch or compress time while keeping the opposite edge fixed |
| Press ⌘B at the playhead | Split the clip and continue the animation from its state at the cut |

You can inspect expression curves and edit numeric parameters when the editor can locate them in the source. It preserves the expression and never automatically converts sampled curves into keyframes.

## Compatibility and limits

- Open a local HTML file or a Web project folder. When several objects share a function, the editor may ask you to confirm the scope. You can still edit the source directly when a property cannot be mapped reliably.
- Repeated edits to shared calls can add wrappers. External formatting or changes to instance order may affect subsequent edits. Work on a copy and review the diff before saving.
- The release archives omit FFmpeg and FFprobe. To export video, select a local `ffmpeg` executable in the export settings and keep `ffprobe` in the same directory.
- The app ships for macOS arm64 only. For a port, start with the [Swift core](./Sources/MotifCore/) and [Node.js source bridge](./Tools/source-bridge/). The [workbench](./Sources/MotifCodeApp/) uses SwiftUI, AppKit, and WebKit. Builds and runtime behavior on other platforms are unverified.

---

## Source and tests

[Gen2 architecture diagram in Chinese](./docs/gen2-architecture.svg) · [Mermaid source](./docs/gen2-architecture.mmd)

The [architecture guide in Chinese](./docs/architecture.md) follows a fill color edit from object selection through scope checks to saving the source.

After building from the source release, which includes the standard layer test fixture, run the checks below. The second command skips tests that require local encoders. The third checks the bridge and dependencies actually loaded by the app.

```bash
node --test --test-concurrency=3 Tools/source-bridge/tests/*.test.cjs
swift test --skip FFmpegExportTests
node Tests/Runtime/BundleProbe.cjs dist/MotifCode.app
```

## License

Released under the [MIT License](./LICENSE). See [third-party notices](./THIRD-PARTY-LICENSES.md) for ported algorithms and dependencies.

## About shalr's little laboratory

[Lab home](https://www.shalr.asia/) · [Works](https://opus.shalr.asia/) · [Error archive](https://error.shalr.asia/) · [Cat badges](https://assets.shalr.asia/)
