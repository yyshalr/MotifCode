import MotifCore
import SwiftUI

public struct ExportWorkspaceView: View {
    @Bindable var store: WorkbenchStore

    public init(store: WorkbenchStore) {
        self.store = store
    }

    private let allFormats: [ExportFormat] = [
        .mp4H264, .mp4H265,
        .movProRes422, .movProRes422HQ, .movProRes4444, .movProRes4444XQ,
        .pngSequence, .htmlReviewSingle, .htmlReviewDir
    ]

    private let resolutionPresets: [(String, Int, Int)] = [
        ("1080p HD", 1920, 1080),
        ("4K UHD", 3840, 2160),
        ("8K UHD", 7680, 4320)
    ]

    public var body: some View {
        HStack(spacing: 16) {
            // Left dynamic export settings column (high-clarity solid white card)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("导出配置")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)

                    // Format picker
                    VStack(alignment: .leading, spacing: 6) {
                        Text("目标格式")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Picker("格式", selection: $store.exportFormat) {
                            ForEach(allFormats, id: \.self) { fmt in
                                Text(fmt.displayName).tag(fmt)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: store.exportFormat) { _, _ in store.refreshExportPreflight() }
                    }

                    // Resolution & Rational FPS
                    if !store.exportFormat.isHTML {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("分辨率与帧率")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MotifTheme.inkSecondary)
                            HStack(spacing: 6) {
                                ForEach(resolutionPresets, id: \.0) { label, w, h in
                                    Button(label) {
                                        store.exportWidth = w
                                        store.exportHeight = h
                                        store.refreshExportPreflight()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .tint(store.exportWidth == w && store.exportHeight == h ? MotifTheme.accent : .secondary)
                                }
                            }
                            HStack(spacing: 8) {
                                TextField("宽", value: $store.exportWidth, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                Text("×")
                                TextField("高", value: $store.exportHeight, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                                Picker("FPS", selection: $store.exportFPS) {
                                    ForEach([RationalFPS.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps50, .fps59_94, .fps60, .fps120], id: \.self) { r in
                                        Text("\(r.label) fps").tag(r)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 96)
                            }
                            .onChange(of: store.exportWidth) { _, _ in store.refreshExportPreflight() }
                            .onChange(of: store.exportHeight) { _, _ in store.refreshExportPreflight() }
                            .onChange(of: store.exportFPS) { _, _ in store.refreshExportPreflight() }
                        }
                    }

                    // Range selector (Full / In-Out)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("导出范围")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Picker("范围", selection: $store.exportRangeMode) {
                            Text("全片").tag(ExportRangeMode.full)
                            Text("入点 / 出点").tag(ExportRangeMode.inOut)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: store.exportRangeMode) { _, _ in store.refreshExportPreflight() }

                        let (t0, t1) = store.currentExportRange()
                        Text(String(format: "区间 %.2fs → %.2fs（%.2fs · %d 帧）", t0, t1, max(0, t1 - t0), store.exportFPS.frameCount(inTime: t0, outTime: t1)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }

                    // Alpha, Keep Frames & Existing Sequence Re-encode
                    if !store.exportFormat.isHTML {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("保留透明通道 (Alpha)", isOn: $store.exportIncludeAlpha)
                                .disabled(!store.exportFormat.supportsAlpha)
                                .onChange(of: store.exportIncludeAlpha) { _, _ in store.refreshExportPreflight() }
                            Toggle("保留中间 PNG 序列帧", isOn: $store.exportKeepFrames)
                                .onChange(of: store.exportKeepFrames) { _, _ in store.refreshExportPreflight() }
                        }
                        .font(.system(size: 12))

                        HStack {
                            Button("选择已有序列帧重编码…") {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                if panel.runModal() == .OK {
                                    store.exportExistingFramesDir = panel.url
                                    store.refreshExportPreflight()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if let dir = store.exportExistingFramesDir {
                                Text(dir.lastPathComponent)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .lineLimit(1)
                                Button {
                                    store.exportExistingFramesDir = nil
                                    store.refreshExportPreflight()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        // Optional custom FFmpeg override
                        VStack(alignment: .leading, spacing: 4) {
                            Text("自定义外部 FFmpeg 路径（高级选项，留空默认使用内置 LGPL 9.1）")
                                .font(.system(size: 10.5))
                                .foregroundStyle(MotifTheme.inkSecondary)
                            TextField("例如 /opt/homebrew/bin/ffmpeg", text: $store.exportCustomFFmpegPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .onChange(of: store.exportCustomFFmpegPath) { _, _ in store.refreshExportPreflight() }
                        }
                    }

                    // Preflight capability card
                    if let pre = store.exportPreflight {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: pre.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(pre.ok ? MotifTheme.emeraldOK : MotifTheme.roseWarn)
                                Text(pre.ok ? "能力预检通过" : "预检拦截（请调整规格）")
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer()
                                if let ff = pre.ffmpegPath {
                                    Text((ff as NSString).lastPathComponent)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(MotifTheme.inkSecondary)
                                }
                            }
                            ForEach(Array(pre.issues.enumerated()), id: \.offset) { _, issue in
                                Text("[\(issue.code)] \(issue.message)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(issue.blocking ? MotifTheme.roseWarn : MotifTheme.amberDirty)
                            }
                        }
                        .padding(10)
                        .background(
                            (pre.ok ? MotifTheme.emeraldOK : MotifTheme.roseWarn).opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                    } else {
                        ProgressView("正在检查导出设置…").controlSize(.small)
                    }

                    // Progress & Start / Cancel button
                    if let prog = store.exportProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: prog.fraction)
                                .tint(MotifTheme.accent)
                            HStack {
                                Text("\(prog.phase.uppercased()) · \(prog.completedFrames)/\(prog.totalFrames)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                Spacer()
                                if prog.fps > 0 {
                                    Text(String(format: "%.1f fps", prog.fps))
                                        .font(.system(size: 10.5, design: .monospaced))
                                }
                            }
                            .foregroundStyle(MotifTheme.inkSecondary)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            store.startExportInteractive()
                        } label: {
                            Label("导出 \(store.exportFormat.displayName)", systemImage: "square.and.arrow.up.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MotifTheme.accent)
                        .disabled(store.isExporting || store.exportPreflight?.ok != true)

                        if store.isExporting {
                            Button("取消") { store.cancelExport() }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(16)
            }
            .frame(width: 400)
            .background(MotifTheme.surfaceSolid, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(MotifTheme.hairline, lineWidth: 1))

            // Right Live Export Monitor + FFprobe Verification Card
            VStack(spacing: 12) {
                HStack {
                    Text("导出监视器 · \(store.exportWidth)×\(store.exportHeight) @ \(store.exportFPS.label) fps")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    Spacer()
                    Toggle("透明棋盘", isOn: $store.exportShowCheckerboard)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    Toggle("安全框", isOn: $store.exportShowSafeGuides)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .motifCapsuleGlass()

                // Framed Preview
                ZStack {
                    if store.exportShowCheckerboard {
                        checkerboardBackground
                    }
                    StageCanvasView(store: store, showEditOverlay: false)
                        .allowsHitTesting(false)
                    if store.exportShowSafeGuides {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(MotifTheme.accent.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                            .padding(36)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                // FFprobe real verification card
                if let ver = store.exportVerification {
                    HStack(spacing: 16) {
                        Image(systemName: ver.valid ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(ver.valid ? MotifTheme.emeraldOK : MotifTheme.roseWarn)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("FFprobe 实测核验 · \(ver.valid ? "PASS" : "WARN")")
                                .font(.system(size: 12, weight: .semibold))
                            Text("\(ver.codecName ?? "-") (\(ver.codecTag ?? "-")) · \(ver.width ?? 0)×\(ver.height ?? 0) · \(ver.pixelFormat ?? "-") · Alpha: \(ver.hasAlpha ? "是" : "否") · 音轨: \(ver.audioCodec ?? "无") · \(ByteCountFormatter.string(fromByteCount: ver.fileSizeBytes, countStyle: .file))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MotifTheme.inkSecondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .motifFloatingGlass(cornerRadius: 14)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private var checkerboardBackground: some View {
        Canvas { ctx, size in
            let tile: CGFloat = 14
            for y in stride(from: 0, to: size.height, by: tile) {
                for x in stride(from: 0, to: size.width, by: tile) {
                    let odd = (Int(x / tile) + Int(y / tile)) % 2 == 1
                    ctx.fill(
                        Path(CGRect(x: x, y: y, width: tile, height: tile)),
                        with: .color(odd ? Color.black.opacity(0.05) : Color.white)
                    )
                }
            }
        }
    }
}

#if DEBUG
#Preview("Export Workspace") {
    ZStack {
        MotifTheme.canvasBackdrop
        ExportWorkspaceView(store: .previewMock(mode: .export))
            .padding(.top, 12)
    }
    .frame(width: 1120, height: 680)
}
#endif
