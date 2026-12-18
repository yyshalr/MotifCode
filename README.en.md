<div align="center">

# Motif Code

**Edit on the canvas. See the changes in code.**

An open-source animation editor for macOS. Adjust web animations on the canvas and timeline, then keep working in the same source files.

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

<p>
  <a href="https://motifc.shalr.asia/">Interactive demo</a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg"><strong>Download for Mac (DMG)</strong></a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-Gen2-source.zip">Source and examples</a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/tag/v2.0.0-swift.5">All release files</a>
</p>

</div>

> [!IMPORTANT]
> **This is a proof of concept.** It has known bugs. Work on a copy and review the diff before saving. A full version has yet to be developed and has no release date.
>
> This repository preserves the final Gen2 release, `2.0.0-swift.5`. Maintenance has ended. You’re welcome to modify or port it under the MIT License.

Suppose an AI assistant gets your animation almost right, but one clip starts half a second early. If the clip is independently editable, drag it half a second to the right on the timeline. Once you save, you and your assistant can keep editing the same source files. Motif Code works without an AI service.

[![A radio host, a harbor and a postcard in The Tide Letter](./docs/tide-letter.png)](./examples/tide-letter/)

[The Tide Letter](./examples/tide-letter/) is an eight-second SVG animation. [scene.js](./examples/tide-letter/src/scene.js) controls when the postcard appears and how the water shimmers.

---

## Quick start

Try the [interactive demo](https://motifc.shalr.asia/). Scroll through the page, then drag the playhead to explore Fold frame by frame. Install the Mac app to edit your own files.

1. Use an **Apple Silicon** Mac running **macOS 26 or later**. Source editing requires **Node.js 22.13 or later** on your Mac, even with the prebuilt app.
2. Open the [DMG](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg) and drag `MotifCode.app` to Applications. You can also unzip the [app archive](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.zip). Both contain the same editor. The DMG includes the updated icon.
3. Open a local HTML file or web project folder. You can start with any project in the `examples/` folder of the [source archive](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-Gen2-source.zip).

The app is ad hoc signed and has not been notarized by Apple. macOS may block it from opening. You can also [build from source](#source-and-tests).

<details>
<summary>Verify your download</summary>

Save the [DMG checksum](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg.sha256) next to the DMG and run this command from that directory.

```bash
shasum -a 256 -c MotifCode-macOS-arm64.dmg.sha256
```

[SHA256SUMS](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/SHA256SUMS) covers only the two ZIP archives linked above. Place both ZIPs and the checksum file in the same directory and run `shasum -a 256 -c SHA256SUMS`.

</details>

---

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

- **Editable scope** depends on whether the editor can trace a visual element to its source. The dot above has explicit CSS keyframes. The [Canvas orbit example](./examples/canvas-orbit/scene.js) exposes its radius as `orbitRadius`. A scene may preview correctly even when individual shapes have no editable layer.
- **Shared code and external edits.** When objects share a function, check whether you intend to change one instance or every call. Repeated edits can add wrappers. If you or an AI assistant reformat the code or reorder an array, reopen the project and check the target and scope again. Edit the source directly if the mapping is unclear.
- **Saving and exporting.** Saving updates the project files. Exporting creates an HTML review page, PNG sequence, or video from the draft. Save the project separately. The release omits FFmpeg and FFprobe. For video export, select a local `ffmpeg` in the export settings and keep `ffprobe` in the same directory.

### Windows and other ports

The app ships for macOS arm64 only. The [workbench](./Sources/MotifCodeApp/) uses SwiftUI, AppKit, and WebKit. The lab has no Windows hardware for testing and no confirmed plans for a Windows release.

For a port, start with the [Swift core](./Sources/MotifCore/) and [Node.js source bridge](./Tools/source-bridge/). Assess what you can reuse before building a native interface and preview for your platform. Other platforms are untested. Third-party maintainers provide support for their own builds.

---

## Source and tests

[Gen2 architecture diagram in Chinese](./docs/gen2-architecture.svg) · [Mermaid source](./docs/gen2-architecture.mmd)

The [architecture guide in Chinese](./docs/architecture.md) follows a fill color edit from object selection through scope checks to saving the source.

**Build from source** — Install the full Xcode toolchain with Swift 6.2 or later, Python 3, and npm. Run these commands from the source root. The script installs the locked dependencies, generates the Xcode project, and builds the app.

```bash
bash Tools/build-app.sh
open dist/MotifCode.app
```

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
