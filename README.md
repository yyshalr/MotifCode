<div align="center">

# Motif Code

**在画布上改动画，在源码里看结果。**

一款开源的 macOS 动画编辑器。用画布和时间轴调整 Web 动画，保存后还能接着写代码。

<p>
  <a href="./LICENSE"><img src="https://assets.shalr.asia/badges/mit.svg" alt="MIT" height="44"></a>
  <img src="https://assets.shalr.asia/badges/archived.svg" alt="已归档" height="44">
  <img src="https://assets.shalr.asia/badges/macos.svg" alt="macOS" height="44">
  <img src="https://assets.shalr.asia/badges/swift.svg" alt="Swift" height="44">
</p>

<p>简体中文 · <a href="./README.en.md">English</a></p>
<p>
  <a href="#快速开始">快速开始</a> ·
  <a href="#试着改一帧">试着改一帧</a> ·
  <a href="#时间轴">时间轴</a> ·
  <a href="#兼容性与限制">兼容性与限制</a> ·
  <a href="#源码与测试">源码与测试</a>
</p>

<p>
  <a href="https://motifc.shalr.asia/">官网互动演示</a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg"><strong>下载 Mac 版 DMG</strong></a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-Gen2-source.zip">源码与示例</a> ·
  <a href="https://github.com/yyshalr/MotifCode/releases/tag/v2.0.0-swift.5">全部发行文件</a>
</p>

</div>

> [!IMPORTANT]
> **这是概念验证版（PoC）。** 仍有已知缺陷，请用工程副本体验，保存前检查源码差异。完整版本待开发，暂无发布时间。
>
> 本仓库保留 Gen2 的最终版本 `2.0.0-swift.5`，已停止维护。欢迎按 MIT 许可自行修改和移植。

假如 AI 写的动画已经很接近你想要的效果，只有一个片段早了半秒。只要它在时间轴上可以单独选中并移动，你就能自己把它往后拖半秒。保存后，你和 AI 还能沿着同一份源码继续改。使用编辑器不需要接入 AI 服务。

[![《潮汐来信》中的电台播音员、海港与明信片](./docs/tide-letter.png)](./examples/tide-letter/)

[《潮汐来信》](./examples/tide-letter/) 是一段 8 秒的 SVG 动画。明信片何时入画、海面如何闪光，都写在 [scene.js](./examples/tide-letter/src/scene.js) 里。

---

## 快速开始

想先试试手感？打开[官网](https://motifc.shalr.asia/)，滚动页面，再拖动播放头，看 Fold 如何展开。官网提供交互演示，编辑自己的文件需要安装 Mac 应用。

1. 准备一台运行 **macOS 26 或更高版本**的 **Apple Silicon** Mac。即使使用预构建应用，编辑源码也需要本机安装 **Node.js 22.13 或更高版本**。
2. 打开 [DMG](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg)，将 `MotifCode.app` 拖入「应用程序」。也可以解压[应用 ZIP](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.zip)。两者核心功能一致，DMG 使用新版图标。
3. 打开本地 HTML 文件或 Web 工程目录。第一次体验可从[源码包](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-Gen2-source.zip)的 `examples/` 目录选一个示例。

应用采用本地 ad hoc 签名，未经 Apple 公证，macOS 可能阻止启动。也可以[从源码构建](#源码与测试)。

<details>
<summary>校验下载文件</summary>

把 [DMG 校验文件](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg.sha256) 和 DMG 放在同一目录，在该目录运行以下命令。

```bash
shasum -a 256 -c MotifCode-macOS-arm64.dmg.sha256
```

[SHA256SUMS](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/SHA256SUMS) 只对应上述两份 ZIP。将它和两份 ZIP 放在一起，运行 `shasum -a 256 -c SHA256SUMS`。

</details>

---

## 试着改一帧

1. 复制 [呼吸圆点示例](./examples/native-css/index.html)，在 Motif Code 中打开副本。圆点每两秒完成一次明暗变化。
2. 将播放头移到第 1 秒，选中圆点，把透明度轨道中间的关键帧从 `0.25` 调到 `0.48`。圆点最暗时会亮一些，周期保持不变。
3. 查看源码差异。预期只有 `@keyframes breathe` 中间那一行发生变化。

```diff
-    50% { opacity: 0.25; }
+    50% { opacity: 0.48; }
```

按 **⌘S** 才会把草稿写回文件。用浏览器打开保存后的 HTML，就能看到修改后的动画。作品的播放逻辑保留在标准源码中，浏览器无需读取编辑器的 `.motif` 目录。

---

## 时间轴

| 在可编辑片段上操作 | 结果 |
| --- | --- |
| 拖动色条中部 | 移动片段，保持动画节奏 |
| 拖动左边缘或右边缘 | 裁切或延长可见区间，保持播放速度 |
| 按住 ⌥ 拖动边缘 | 固定另一端，拉伸或压缩动画时间 |
| 在播放头处按 ⌘B | 分割片段，右段从切点处的动画状态继续播放 |

表达式曲线可供查看。修改可定位的数值参数时，编辑器保留原式。采样曲线不会自动转成关键帧。

## 兼容性与限制

- **可编辑范围**取决于能否从画面定位到源码。上面的圆点有明确的 CSS 关键帧。[Canvas 轨道示例](./examples/canvas-orbit/scene.js)则用 `orbitRadius` 暴露半径。能预览一段绘制代码，不代表每个图形都有独立的可编辑图层。
- **共享与外部修改**。多个对象共用一个函数时，先确认要改一个实例还是所有调用。反复编辑可能增加包装代码。用其他编辑器或 AI 格式化源码、重排数组后，重新打开工程，核对选中的对象和修改范围。定位不准时可以直接改源码。
- **保存与导出**。保存会更新工程源码，导出会从草稿生成 HTML 审片台、PNG 序列或视频。导出后仍需单独保存工程。发行包未内置 FFmpeg 和 FFprobe。导出视频时，在设置中指定本机的 `ffmpeg`，并将 `ffprobe` 放在同一目录。

### 关于 Windows 和移植

目前只提供 macOS arm64 应用。[工作台](./Sources/MotifCodeApp/) 使用 SwiftUI、AppKit 和 WebKit。实验室目前没有 Windows 设备可做实机验证，也没有确定的 Windows 版发布计划。

想做移植，可以先看 [Swift 核心](./Sources/MotifCore/) 和 [Node.js 源码桥](./Tools/source-bridge/)，评估哪些部分能复用，再为目标平台实现界面与预览。其他平台尚未验证，第三方版本由各自的维护者提供支持。

---

## 源码与测试

[Gen2 架构图](./docs/gen2-architecture.svg) · [Mermaid 源文件](./docs/gen2-architecture.mmd)

[架构导读](./docs/architecture.md) 以一次填色为例，说明如何从屏幕上的对象定位到源码、检查修改范围并保存。

**从源码构建**　除上述运行环境外，还需完整的 Xcode、Swift 6.2 或更高版本、Python 3 和 npm。在源码根目录执行以下命令。脚本会安装锁定的依赖、生成 Xcode 工程并构建应用。

```bash
bash Tools/build-app.sh
open dist/MotifCode.app
```

源码包包含标准图层测试样例。构建后可运行以下检查。第二条跳过需要本地编码器的测试，第三条核对应用内实际加载的源码桥与依赖。

```bash
node --test --test-concurrency=3 Tools/source-bridge/tests/*.test.cjs
swift test --skip FFmpegExportTests
node Tests/Runtime/BundleProbe.cjs dist/MotifCode.app
```

## 许可

本项目采用 [MIT 许可](./LICENSE)。移植算法与依赖的来源和许可见[第三方声明](./THIRD-PARTY-LICENSES.md)。

## 奇思妙想实验室

[实验室主站](https://www.shalr.asia/) · [作品站](https://opus.shalr.asia/) · [事故站](https://error.shalr.asia/) · [猫猫徽章](https://assets.shalr.asia/)
