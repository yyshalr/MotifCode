<div align="center">

# Motif Code

**在画布上改动画，在源码里看结果。**

面向 macOS 的 Web 动画编辑器。用鼠标调整画面和时间，再用代码接着创作。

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

</div>

[官网](https://motifc.shalr.asia/) · [下载 DMG](https://github.com/yyshalr/MotifCode/releases/download/v2.0.0-swift.5/MotifCode-macOS-arm64.dmg) · [全部发行文件](https://github.com/yyshalr/MotifCode/releases/tag/v2.0.0-swift.5)

> **概念验证版（PoC）**，仍有已知缺陷，建议使用工程副本体验。完整版本待开发。
>
> **Gen2 已定稿，停止维护。** 最终核心版本为 `2.0.0-swift.5`。本版保留完整的原生编辑器源码，供学习、修改和自行移植。

[![《潮汐来信》中的电台播音员、海港与明信片](./docs/tide-letter.png)](./examples/tide-letter/)

[《潮汐来信》](./examples/tide-letter/) 是一段 8 秒的 SVG 动画。明信片何时入画、海面如何闪光，都写在 [scene.js](./examples/tide-letter/src/scene.js) 里。你可以在编辑器里调整它，也可以直接修改文件，或交给 AI 继续创作。

---

## 快速开始

使用搭载 Apple Silicon 的 Mac、macOS 26 或更高版本，以及 Node.js 22.13 或更高版本。即使使用预构建应用，源码编辑仍需本机安装 Node.js。

**使用应用包**　打开 DMG 或解压 macOS arm64 压缩包，将 `MotifCode.app` 拖到「应用程序」。应用采用本地 ad hoc 签名，未经 Apple 公证，系统可能阻止启动。也可以从源码构建。

**从源码构建**　另需完整的 Xcode、Swift 6.2 或更高版本、Python 3 和 npm。在源码根目录执行以下命令。脚本会安装锁定的依赖、生成 Xcode 工程并构建应用。

```bash
bash Tools/build-app.sh
open dist/MotifCode.app
```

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

- 可打开本地 HTML 或 Web 工程目录。多个对象共用一个函数时，编辑器可能要求确认修改范围。无法可靠定位的属性仍可通过源码修改。
- 反复编辑共享调用可能增加包装代码。外部格式化或实例重排也可能影响再次识别。建议先操作副本，保存前检查差异。
- 公开发行包未附带 FFmpeg 和 FFprobe。导出视频时，在导出设置中指定本机的 `ffmpeg`，并将 `ffprobe` 放在同一目录。
- 本版只提供 macOS arm64 应用。移植时可从 [Swift 核心](./Sources/MotifCore/) 和 [Node.js 源码桥](./Tools/source-bridge/) 入手。[工作台](./Sources/MotifCodeApp/) 使用 SwiftUI、AppKit 和 WebKit。其他平台的构建与运行未经验证。

---

## 源码与测试

[Gen2 架构图](./docs/gen2-architecture.svg) · [Mermaid 源文件](./docs/gen2-architecture.mmd)

[架构导读](./docs/architecture.md) 以一次填色为例，说明如何从屏幕上的对象定位到源码、检查修改范围并保存。

在随附标准图层测试样例的源码发行包中完成构建后，可运行以下检查。第二条跳过需要本地编码器的测试，第三条核对应用内实际加载的源码桥与依赖。

```bash
node --test --test-concurrency=3 Tools/source-bridge/tests/*.test.cjs
swift test --skip FFmpegExportTests
node Tests/Runtime/BundleProbe.cjs dist/MotifCode.app
```

## 许可

本项目采用 [MIT 许可](./LICENSE)。移植算法与依赖的来源和许可见[第三方声明](./THIRD-PARTY-LICENSES.md)。

## 奇思妙想实验室

[实验室主站](https://www.shalr.asia/) · [作品站](https://opus.shalr.asia/) · [事故站](https://error.shalr.asia/) · [猫猫徽章](https://assets.shalr.asia/)
