# 第三方组件与许可（THIRD-PARTY LICENSES）

`Motif Code` 自身源码、图标与独立示例适用根目录的 [MIT 许可](LICENSE)。原生构建的依赖版本见 [锁文件](Tools/source-bridge/runtime/package-lock.json)。随附各包的 [许可文本](third_party/node/)，saxes 原文见本文末尾。

---

## 一、原生应用依赖和可选组件

Swift 核心与界面层（`Sources/MotifCore`、`Sources/MotifCodeApp`）**零外部 SwiftPM 依赖**，仅链接 macOS 系统框架（SwiftUI、AppKit、WebKit、CryptoKit、AVFoundation、Accelerate、Network）。默认从此源码包构建时不含 FFmpeg 和 FFprobe。下表保留可选构建配置的来源。

| 组件 | 固定版本 | 许可 | 随包路径与用途 |
| --- | --- | --- | --- |
| FFmpeg / FFprobe（可选，未随此发行候选提供） | 9.1 | LGPL-2.1-or-later（禁用 GPL 与 nonfree） | `Contents/Resources/ffmpeg/bin/{ffmpeg,ffprobe}`；专业视频编码与输出校验；完整许可、源码指引与构建参数位于 `third_party/ffmpeg/` 与 `Contents/Resources/licenses/FFmpeg/` |
| motion-review 审片台模板 | 2026 | MIT（Copyright © 2026 shalr） | `Contents/Resources/source-bridge/runtime/engine/templates/motion-review.html`；独立离线 HTML 审片台基础模板 |
| acorn | 8.19.0 | MIT | `Contents/Resources/source-bridge/runtime/node_modules/acorn`；JS/ESM AST 解析与语法校验 |
| parse5 | 7.3.0 | MIT | `Contents/Resources/source-bridge/runtime/node_modules/parse5`；HTML 解析 |
| entities | 6.0.1 | BSD-2-Clause | parse5 字符引用解码依赖。源码桥复用同一份解码器映射 `srcdoc` 内链接的原文位置 |
| postcss | 8.5.33 | MIT | `Contents/Resources/source-bridge/runtime/node_modules/postcss`；CSS 与 `@keyframes` 解析 |
| nanoid | 3.3.20 | MIT | postcss 传递依赖 |
| picocolors | 1.1.1 | ISC | postcss 传递依赖 |
| source-map-js | 1.2.4 | BSD-3-Clause | postcss 传递依赖 |
| saxes | 6.0.0 | ISC（保留继承代码声明） | SVG/XML 结构解析，完整上游原文见本页末尾 |
| xmlchars | 2.2.0 | MIT | saxes XML 字符规则依赖 |

---

## 二、开源算法参考与纯 Swift 移植声明（Craft 系列）

Motif Code 仅按 MIT 条款参考并纯 Swift 移植下述经源码与许可审查的独立数据结构与算法，**未引入**三套项目的 GUI 运行时、专属工程容器或高风险许可依赖。

三项移植的[版权声明与 MIT 许可全文](third_party/craft/MIT.txt)随包提供。对应版本的上游许可见 [PhotoCraft dd5bf443](https://github.com/storytold/photocraft/blob/dd5bf443/LICENSE-MIT) · [VectorCraft 26330f3f](https://github.com/storytold/vectorcraft/blob/26330f3f/LICENSE-MIT) · [EffectCraft 92b60146](https://github.com/storytold/effectcraft/blob/92b60146a0c2fc2cf2110975a1e831242121f78f/LICENSE-MIT)。

### 1. PhotoCraft (`https://github.com/storytold/photocraft`, commit `dd5bf443`)
- **许可证**：`MIT OR Apache-2.0`（按 MIT 条款参考并移植纯图层数据结构与操作算法，未引入光栅/PSD/GUI 运行时）。
- **移植映射**：
  - `crates/doc/src/layer_tree.rs`：`LayerTreeIndex` 惰性索引与 `roots(of:)` 多选祖先去重算法（`Sources/MotifCore/LayerTreeOperations.swift`）。
  - `crates/engine-core/src/cmd/layer_multi_cmds/structure.rs`：`MAX_GROUP_DEPTH = 100` 守卫、保序编组/解组、同父级重排索引修正、防环检查与反转槽位逻辑（`Sources/MotifCore/LayerTreeOperations.swift`）。
  - `crates/doc/src/lib.rs` & `crates/color/src/blend.rs`：`LayerLocks`、`LayerLabelColor` 12 色语义及 W3C/SVG 标准 `LayerBlendMode`（含编组 `PassThrough` 与隔离语义，`Sources/MotifCore/Models.swift`）。

### 2. VectorCraft (`https://github.com/storytold/vectorcraft`, commit `26330f3f`, v`0.25.3`)
- **版权与许可证**：`Copyright (c) 2026 ArtCraft Team and the VectorCraft contributors`，采用 `MIT OR Apache-2.0`（按 MIT 条款移植；**明确排除** MPL-2.0 的 `acadrust` DWG 读取器、Rust `egui` 界面宿主、`.vectorcraft` 专属容器及 `affinity`/`pdf`/`eps`/`cad`/`three-d` 模块）。
- **移植映射**：
  - `crates/tools/src/pen.rs`：钢笔工具状态机（`DRAG_THRESHOLD = 3.0`、点击放尖角/拖拽拉对称控制柄、Option 折断手柄、Shift 45° 约束、首点闭合与开放路径收尾，`Sources/MotifCore/VectorPathEditing.swift`）。
  - `crates/tools/src/direct.rs` & `crates/tools/src/cut.rs`：直接选择锚点与控制柄联动规则、de Casteljau 细分插点、闭合/断开、按锚点与按分段拆分及端点连接（`Sources/MotifCore/VectorPathEditing.swift`）。
  - `crates/doc/src/node/live_shape.rs` & `crates/tools/src/shape.rs`：圆角矩形（`KAPPA = 4*(sqrt(2)-1)/3` 与半径钳位）、四锚点贝塞尔椭圆、正多边形与星形参数化生成（`Sources/MotifCore/VectorPathEngine.swift`）。
  - `crates/engine/src/cmd/pathops.rs` & `crates/doc/src/compound_shape.rs`：2D 布尔路径运算（`Unite`/`Subtract`/`Intersect`/`Exclude`）语义与多子路径空洞边界提取（`Sources/MotifCore/VectorBooleanEngine.swift`）。
  - `crates/svg/src/import/{layers,convert,css_transform}.rs`：保留 `<g>` 层级、样式与 `transform` 解析、`unique_name` 去重及安全净化的 SVG 导入架构（`Sources/MotifCore/SVGImportEngine.swift`）。

### 3. EffectCraft (`https://github.com/storytold/effectcraft`, commit `92b60146a0c2fc2cf2110975a1e831242121f78f`, v`0.26.0`)
- **版权与许可证**：`Copyright (c) 2026 ArtCraft Team and the EffectCraft contributors`，采用 `MIT OR Apache-2.0`（按 MIT 条款移植；**明确排除** `aep`/`lottie`/`psd`/`pdf`/`sam2`/`track`/`ui-egui` 与 `.ecproj` 专属容器）。
- **移植映射**：
  - `crates/time/src/lib.rs`：整数 `Tick` 媒体时钟（`TICKS_PER_SECOND = 254_016_000_000`，整除 23.976–120fps 与 8k–192kHz 音频采样率）、`Int128` 饱和防溢出转换、`MediaTimeRange` 与 `RationalFPS` 帧对齐/掉帧时间码（`Sources/MotifCore/MediaTime.swift`）。
  - `crates/keyframe/src/{lib.rs,value.rs}`：时域 `Linear`/`Bezier(speed + influence)`/`Hold` 插值与 `(time, value)` 三次贝塞尔求解（Newton-Raphson + 二分保底）、空间贝塞尔运动路径弧长表与 `retimeRoving`、`Auto-Bezier`/`Continuous` 切线、`timeReverse`、`velocity`/`speed` 数值微分求值及渐变色标插值（`Sources/MotifCore/KeyframeEngine.swift`）。

---

## 三、saxes 6.0.0 原始版权与许可

npm 发布文件的 `package.json` 声明 ISC，发行压缩包缺少 LICENSE 文件。以下完整保留对应版本上游声明（[上游 v6.0.0 LICENSE](https://github.com/lddubeau/saxes/blob/v6.0.0/LICENSE)）：

```text
The ISC License

Copyright (c) Contributors

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR
IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

====

The following license is the one that governed sax, from which saxes
was forked. Isaac Schlueter is not *directly* involved with saxes so
don't go bugging him for saxes issues.

The ISC License

Copyright (c) Isaac Z. Schlueter and Contributors

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR
IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

====

`String.fromCodePoint` by Mathias Bynens is no longer used, but it can
still be found in old commits. It was once used according to terms of
MIT License, as follows:

    Copyright Mathias Bynens <https://mathiasbynens.be/>

    Permission is hereby granted, free of charge, to any person obtaining
    a copy of this software and associated documentation files (the
    "Software"), to deal in the Software without restriction, including
    without limitation the rights to use, copy, modify, merge, publish,
    distribute, sublicense, and/or sell copies of the Software, and to
    permit persons to whom the Software is furnished to do so, subject to
    the following conditions:

    The above copyright notice and this permission notice shall be
    included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
    EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
    MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
    NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
    LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
    OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
    WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```
