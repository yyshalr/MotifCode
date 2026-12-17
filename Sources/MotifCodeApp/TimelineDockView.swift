import AppKit
import MotifCore
import SwiftUI

/// A property can acquire a new track even when its source is a function.
@MainActor
enum MotionControls {
    static func insertFirstKey(_ property: LayerPropertyDescriptor, in store: WorkbenchStore) {
        guard store.hasCurrentRuntimeFrame, let layer = store.selectedLayer, property.instanceId == layer.id,
              property.capabilities.createTrack else { return }
        let key = property.propertyKey
        guard let value = property.capabilities.firstValue else {
            store.errorBanner = "无法确认 \(key) 的首帧值"
            return
        }
        let time = store.currentTime
        Task {
            guard store.selectedLayer?.permanentId == layer.permanentId,
                  store.selectedLayer?.runtimeToken == layer.runtimeToken, store.currentTime == time,
                  store.layerProperties.contains(property) else { return }
            let result = await store.editAnimationKeyframe(
                action: "upsert", layerId: layer.id, propertyKey: key, mechanism: nil,
                time: time, value: value, valueType: property.valueType
            )
            if result.applied { store.showTimelineDock = true }
        }
    }
}

struct NewTrackMenu: View {
    let store: WorkbenchStore

    var body: some View {
        let choices = store.layerProperties.filter {
            $0.instanceId == store.selectedLayerId && $0.capabilities.createTrack
        }
        Menu {
            if choices.isEmpty {
                Text(store.selectedLayer == nil ? "请先选择图层" : "当前没有可新建轨道的属性")
            }
            ForEach(choices) { property in
                Button(property.displayName) {
                    MotionControls.insertFirstKey(property, in: store)
                }
            }
        } label: {
            Label("新建轨道", systemImage: "plus.diamond")
                .font(.system(size: 10, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!store.hasCurrentRuntimeFrame)
        .help("为选中图层的属性添加首个关键帧")
    }
}

/// ScrollGeometry includes legacy AppKit scrollbars. Measure the actual
/// clip view once and when it resizes, independently of the scroll offset.
private struct TimelineViewportWidth: NSViewRepresentable {
    struct ZoomTarget {
        let documentWidth: CGFloat
        let origin: CGPoint
    }

    @Binding var width: CGFloat?
    @Binding var target: ZoomTarget?

    func makeNSView(context: Context) -> Reader { Reader(output: $width, target: $target) }
    func updateNSView(_ view: Reader, context: Context) {
        view.output = $width
        view.target = $target
        if target != nil { view.measure() }
    }

    final class Reader: NSView {
        var output: Binding<CGFloat?>
        var target: Binding<ZoomTarget?>
        private weak var clip: NSClipView?
        private var queued = false

        init(output: Binding<CGFloat?>, target: Binding<ZoomTarget?>) {
            self.output = output
            self.target = target
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            clip = enclosingScrollView?.contentView
            guard window != nil, let clip else { return }
            for view in [clip, clip.documentView].compactMap({ $0 }) {
                view.postsFrameChangedNotifications = true
                center.addObserver(self, selector: #selector(measure(_:)), name: NSView.frameDidChangeNotification, object: view)
            }
            measure()
        }

        @objc func measure(_ notification: Notification? = nil) {
            guard !queued else { return }
            queued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.queued = false
                guard let clip = self.clip, clip.bounds.width > 0 else { return }
                if clip.bounds.width != self.output.wrappedValue { self.output.wrappedValue = clip.bounds.width }
                // SwiftUI can report the new content size before AppKit
                // resizes the document. Earlier scroll requests get clamped
                // at the old right edge, especially during a quick pinch.
                guard let request = self.target.wrappedValue,
                      abs(clip.documentRect.width - request.documentWidth) <= 1 else { return }
                self.target.wrappedValue = nil
                clip.scroll(to: request.origin)
                self.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
    }
}

private struct TimelineEvidenceLegend: View {
    let survey: TimelineSurvey

    var body: some View {
        HStack(spacing: 4) {
            if let progress = survey.progress {
                ProgressView(value: progress).frame(width: 32).controlSize(.mini)
                Text("观测 \(Int(progress * 100))%").monospacedDigit()
            } else if survey.incomplete {
                Label("观测不完整", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MotifTheme.amberDirty)
            } else {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(MotifTheme.accent, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .frame(width: 15, height: 9)
                Text("逐帧")
                Circle().frame(width: 4, height: 4).padding(.leading, 3)
                Text("观测点")
            }
        }
        .font(.system(size: 10)).foregroundStyle(MotifTheme.inkSecondary).lineLimit(1)
        .help("实线为源码区间，虚线为逐帧观测，帧间的变化未知。单点只代表该时刻出现。点击色条可定位到对应图层。")
    }
}

/// A single scrolling tree of project layers, placements, and effects.
public struct TimelineDockView: View {
    @Bindable var store: WorkbenchStore
    @State private var horizontal: CGFloat = 0
    @State private var vertical: CGFloat = 0
    @State private var scrollWidth: CGFloat?
    @State private var position = ScrollPosition()
    @State private var zoomTarget: TimelineViewportWidth.ZoomTarget?
    @GestureState private var pinch: Pinch?
    @State private var pendingPinch: (zoom: Double, anchor: Pinch)?
    @State private var showCompactControls = false
    @State private var placementDrag: ClipDrag?
    @State private var showAudioPopover: Bool = false
    @State private var draggingKeyframe: (track: AnimationTrack, keyId: String, previewSeconds: Double)?

    private let headerColumnWidth: CGFloat = 268
    private let rulerHeight: CGFloat = 28
    private let layerRowHeight: CGFloat = 27
    private let keyTrackRowHeight: CGFloat = 22
    private let audioRowHeight: CGFloat = 28

    public init(store: WorkbenchStore) {
        self.store = store
    }

    private var realTracks: [AnimationTrack] {
        store.animationTracks.filter(\.isRealKeyframeTrack)
    }

    public var body: some View {
        GeometryReader { bounds in
            let compact = bounds.size.height < WorkbenchStore.timelineHeightWithControls
            VStack(spacing: 0) {
                if !compact {
                    transportControlBar
                    Divider().overlay(MotifTheme.hairline)
                }
                lanes(compact: compact)
                if store.showCurveEditor {
                    CurveEditorView(store: store)
                        .padding(.bottom, 6)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        }
        .motifFloatingGlass(cornerRadius: 16)
    }

    // MARK: - Top Transport & Controls Bar

    private var transportControlBar: some View {
        HStack(spacing: 8) {
            // Transport Controls
            HStack(spacing: 5) {
                Button { Task { await store.stepFrames(-1) } } label: {
                    Image(systemName: "backward.frame.fill").font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .help("上一帧")

                Button { store.togglePlayback() } label: {
                    Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 22)
                        .background(MotifTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("播放 / 暂停 (Space)")

                Button { Task { await store.stepFrames(1) } } label: {
                    Image(systemName: "forward.frame.fill").font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .help("下一帧")
            }

            // SMPTE Timecode & Frame Counter
            HStack(spacing: 5) {
                Text(store.fps.formatTimecode(at: MediaTick.fromSeconds(store.currentTime)))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(MotifTheme.inkPrimary)
                Text("F\(store.fps.frameIndex(at: MediaTick.fromSeconds(store.currentTime)))")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(MotifTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MotifTheme.accentSoft, in: Capsule())
                Text("/ \(store.fps.formatTimecode(at: MediaTick.fromSeconds(store.duration)))")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(MotifTheme.inkSecondary)
            }

            if let cue = store.navigationCue {
                Text(cue.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.75), in: Capsule())
                    .frame(maxWidth: 180, alignment: .leading)
            }

            Spacer(minLength: 4)

            if store.projectRoot != nil {
                TimelineEvidenceLegend(survey: store.timelineSurvey)
            }

            // In / Out markers
            HStack(spacing: 4) {
                Button("入 \(formatShort(store.inTime))") {
                    store.setExportMarks(start: store.currentTime)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("将入点设为当前播放头位置")

                Button("出 \(formatShort(store.outTime))") {
                    store.setExportMarks(end: store.currentTime)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("将出点设为当前播放头位置")
            }

            // BGM Audio Pill + Interactive Offset Popover
            Button {
                showAudioPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: store.audioURL == nil ? "waveform.badge.plus" : (store.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"))
                        .font(.system(size: 10))
                    if let audio = store.audioURL {
                        Text(audio.lastPathComponent)
                            .font(.system(size: 10, design: .monospaced))
                            .lineLimit(1)
                            .frame(maxWidth: 74, alignment: .leading)
                        if abs(store.audioTrack.offsetTicks.seconds) > 0.005 {
                            Text(String(format: "%+.1fs", store.audioTrack.offsetTicks.seconds))
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                        }
                    } else {
                        Text("BGM").font(.system(size: 10, weight: .medium))
                    }
                }
                .foregroundStyle(store.audioURL != nil && !store.isAudioMuted ? MotifTheme.accent : MotifTheme.inkSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(store.audioURL != nil ? MotifTheme.accentSoft.opacity(0.75) : Color.white.opacity(0.75), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("BGM 音轨管理、静音与时间偏移")
            .popover(isPresented: $showAudioPopover, arrowEdge: .top) {
                bgmAudioPopover
            }

            // Snap toggle
            Button {
                store.timelineSnapEnabled.toggle()
            } label: {
                Image(systemName: "scope")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(store.timelineSnapEnabled ? .white : MotifTheme.inkSecondary)
                    .frame(width: 22, height: 20)
                    .background(store.timelineSnapEnabled ? MotifTheme.accent : Color.white.opacity(0.72), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(store.timelineSnapEnabled ? "已开启帧、边界与关键帧吸附" : "已关闭时间轴吸附")

            // Zoom slider + fit
            HStack(spacing: 3) {
                Image(systemName: "minus.magnifyingglass")
                    .font(.system(size: 9.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
                    .onTapGesture { store.setTimelineZoom(store.timelineZoom / 1.5) }

                Slider(value: $store.timelineZoom, in: WorkbenchStore.timelineZoomRange)
                    .frame(width: 64)
                    .controlSize(.mini)
                    .tint(MotifTheme.accent)

                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 9.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
                    .onTapGesture { store.setTimelineZoom(store.timelineZoom * 1.5) }

                Text("\(String(format: "%.1f×", store.timelineZoom))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MotifTheme.inkSecondary)
                    .frame(width: 28, alignment: .trailing)
            }
            .help("在时间标尺或轨道上双指捏合，围绕指针缩放")

            // FPS menu
            Menu {
                ForEach([RationalFPS.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps60], id: \.label) { rate in
                    Button("\(rate.label) fps") { store.fps = rate }
                }
            } label: {
                Text("\(store.fps.label) fps")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkPrimary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Curve Editor Toggle
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.showCurveEditor.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.system(size: 10))
                    Text("曲线")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !realTracks.isEmpty {
                        Text("\(realTracks.count)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(store.showCurveEditor ? Color.white.opacity(0.25) : MotifTheme.accent.opacity(0.18), in: Capsule())
                    }
                }
                .foregroundStyle(store.showCurveEditor ? .white : MotifTheme.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(store.showCurveEditor ? MotifTheme.accent : MotifTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("展开 / 收起数值与速度曲线编辑器")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func timeRulerView(width: CGFloat, duration: Double, inX: CGFloat, outX: CGFloat) -> some View {
        let pxPerSec = width / CGFloat(max(0.1, duration))
        let majorStep: Double = {
            let candidates = [0.25, 0.5, 1.0, 2.0, 5.0, 10.0, 15.0, 30.0, 60.0]
            return candidates.first(where: { CGFloat($0) * pxPerSec >= 68 }) ?? 60.0
        }()
        let minorDivs = majorStep <= 1.0 ? 4 : 5

        return ZStack(alignment: .topLeading) {
            Color.white.opacity(0.85)

            // Work area (In/Out) highlight bar along bottom of ruler
            Rectangle()
                .fill(MotifTheme.accent.opacity(0.22))
                .frame(width: max(4, outX - inX), height: 4)
                .offset(x: inX, y: rulerHeight - 4)

            Canvas { ctx, size in
                let stepMinor = majorStep / Double(minorDivs)
                let first = max(0, horizontal / width * duration - majorStep)
                var tickIdx = Int(first / stepMinor)
                var t = Double(tickIdx) * stepMinor
                while t <= duration + 0.0001 {
                    let x = CGFloat(t / duration) * size.width
                    let isMajor = (tickIdx % minorDivs) == 0
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: isMajor ? 5 : 14))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(
                        line,
                        with: .color(isMajor ? MotifTheme.inkSecondary.opacity(0.45) : MotifTheme.hairline),
                        lineWidth: isMajor ? 1 : 0.7
                    )
                    if isMajor && x + 36 < size.width {
                        let label = t >= 60
                            ? String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
                            : (majorStep < 1.0 ? String(format: "%.2fs", t) : String(format: "%.0fs", t))
                        ctx.draw(
                            Text(label)
                                .font(.system(size: 8.5, design: .monospaced))
                                .foregroundStyle(MotifTheme.inkSecondary),
                            at: CGPoint(x: x + 4, y: 7),
                            anchor: .topLeading
                        )
                    }
                    t += stepMinor
                    tickIdx += 1
                }
                for marker in store.markers {
                    let x = marker.time / duration * size.width
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 2, y: 16, width: 5, height: 5)), with: .color(MotifTheme.amberDirty))
                }
                for cue in store.authorCues {
                    let x = cue.start / duration * size.width
                    ctx.fill(Path(CGRect(x: x - 1, y: 19, width: 2, height: 6)), with: .color(MotifTheme.accent.opacity(0.7)))
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let frac = min(1, max(0, Double(value.location.x / max(1, width))))
                    let rawT = frac * duration
                    let targetT = store.timelineSnapEnabled ? store.snappedTime(for: rawT, width: width) : rawT
                    Task { await store.seek(to: targetT) }
                }
        )
        .contextMenu {
            Button("在播放头设置入点") { store.setExportMarks(start: store.currentTime) }
            Button("在播放头设置出点") { store.setExportMarks(end: store.currentTime) }
            if !store.markers.isEmpty {
                Menu("作品标记") {
                    ForEach(store.markers) { marker in
                        Button("\(marker.label) · \(formatShort(marker.time))") { Task { await store.seek(to: marker.time) } }
                    }
                }
            }
            if !store.authorCues.isEmpty {
                Menu("作者区间") {
                    ForEach(store.authorCues) { cue in
                        Button("\(cue.label) · \(formatShort(cue.start))") { Task { await store.seek(to: cue.start) } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func keyframeLane(track: AnimationTrack, width: CGFloat, duration: Double) -> some View {
        let isTrackSelected = store.selectedTrackId == track.id
        ZStack(alignment: .leading) {
            Color.white.opacity(isTrackSelected ? 0.72 : 0.38)
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { val in
                            guard store.canEditTrack(track) else { return }
                            let frac = min(1, max(0, Double(val.location.x / max(1, width))))
                            let rawT = frac * duration
                            let targetT = store.timelineSnapEnabled ? store.snappedTime(for: rawT, width: width) : rawT
                            // The store revalidates this exact source track after seeking.
                            Task { _ = await store.insertKeyframeOnTrack(track, at: targetT) }
                        }
                )

            // Connecting bar between first and last keyframe
            if let firstT = track.keyframes.map({ track.timelineSeconds(forSource: $0.time.seconds) }).min(),
               let lastT = track.keyframes.map({ track.timelineSeconds(forSource: $0.time.seconds) }).max(),
               lastT > firstT {
                let x0 = CGFloat(max(0,firstT) / duration) * width
                let x1 = CGFloat(min(duration,lastT) / duration) * width
                Capsule()
                    .fill(MotifTheme.color(fromHex: track.colorHex).opacity(0.24))
                    .frame(width: max(4, x1 - x0), height: 4)
                    .offset(x: x0)
                    .allowsHitTesting(false)
            }

            ForEach(track.keyframes.filter { (0...duration).contains(track.timelineSeconds(forSource: $0.time.seconds)) }) { kf in
                let keyTime = track.timelineSeconds(forSource: kf.time.seconds)
                let displaySec = (draggingKeyframe?.track == track && draggingKeyframe?.keyId == kf.id)
                    ? (draggingKeyframe?.previewSeconds ?? keyTime)
                    : keyTime
                let kx = CGFloat(max(0, min(1, displaySec / duration))) * width
                let selected = store.isKeyframeSelected(kf, on: track)

                Image(systemName: kf.outInterp == .hold ? "square.fill" : "diamond.fill")
                    .font(.system(size: selected ? 10.5 : 9))
                    .foregroundStyle(selected ? MotifTheme.accent : MotifTheme.color(fromHex: track.colorHex))
                    .padding(3)
                    .background(selected ? Color.white : Color.clear, in: Circle())
                    .offset(x: max(2, kx - 8))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help("\(track.propertyKey) @ \(formatShort(displaySec)) = \(kf.value.displayString)（拖拽调整时间）")
                    .onTapGesture {
                        let toggle = NSEvent.modifierFlags.contains(.command)
                        Task { await store.selectTimelineTrack(track, key: kf, jump: true, toggle: toggle) }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 3)
                            .onChanged { val in
                                guard store.canEditTrack(track) else { return }
                                if let drag = draggingKeyframe, drag.track != track || drag.keyId != kf.id { return }
                                let deltaSec = Double(val.translation.width / max(1, width)) * duration
                                let rawT = max(0, min(duration, keyTime + deltaSec))
                                let snapped = store.timelineSnapEnabled ? store.snappedTime(for: rawT, width: width, excluding: track, key: kf.id) : rawT
                                draggingKeyframe = (track, kf.id, snapped)
                            }
                            .onEnded { _ in
                                defer { draggingKeyframe = nil }
                                guard let drag = draggingKeyframe, drag.track == track,
                                      drag.keyId == kf.id, store.canEditTrack(track) else { return }
                                let target = track.unwrappedSeconds(at: drag.previewSeconds)
                                if MediaTick.fromSeconds(target) != kf.time {
                                    Task {
                                        _ = await store.editAnimationKeyframe(
                                            action: "move",
                                            layerId: track.layerId,
                                            propertyKey: track.propertyKey,
                                            mechanism: track.mechanism,
                                            time: target,
                                            keyframeId: kf.id, expectedTrack: track
                                        )
                                    }
                                }
                            }
                    )
                    .contextMenu {
                        Button("在曲线编辑器中查看") {
                            Task { await store.selectTimelineTrack(track, key: kf, showCurve: true) }
                        }
                        Divider()
                        Group {
                            if track.mechanism != .threeKeyframes {
                                Button("设为缓动 (Easy Ease)") {
                                    Task {
                                        _ = await store.editAnimationKeyframe(
                                            action: "setPreset", layerId: track.layerId, propertyKey: track.propertyKey,
                                            mechanism: track.mechanism, keyframeId: kf.id,
                                            inInterp: .bezier, outInterp: .bezier, inEase: .easy, outEase: .easy, expectedTrack: track
                                        )
                                    }
                                }
                                Button("设为线性 (Linear)") {
                                    Task {
                                        _ = await store.editAnimationKeyframe(
                                            action: "setPreset", layerId: track.layerId, propertyKey: track.propertyKey,
                                            mechanism: track.mechanism, keyframeId: kf.id,
                                            inInterp: .linear, outInterp: .linear, expectedTrack: track
                                        )
                                    }
                                }
                                Button("设为保持 (Hold)") {
                                    Task {
                                        _ = await store.editAnimationKeyframe(
                                            action: "setPreset", layerId: track.layerId, propertyKey: track.propertyKey,
                                            mechanism: track.mechanism, keyframeId: kf.id,
                                            inInterp: .hold, outInterp: .hold, expectedTrack: track
                                        )
                                    }
                                }
                                Divider()
                            }
                            Button("复制到当前播放头") {
                                Task {
                                    _ = await store.editAnimationKeyframe(
                                        action: "copy", layerId: track.layerId, propertyKey: track.propertyKey,
                                        mechanism: track.mechanism, time: track.sourceSeconds(at: store.currentTime), keyframeId: kf.id, expectedTrack: track
                                    )
                                }
                            }
                            Button("删除关键帧", role: .destructive) {
                                Task {
                                    _ = await store.editAnimationKeyframe(
                                        action: "delete", layerId: track.layerId, propertyKey: track.propertyKey,
                                        mechanism: track.mechanism, keyframeId: kf.id, expectedTrack: track
                                    )
                                }
                            }
                        }
                        .disabled(!store.canEditTrack(track))
                    }
            }
        }
        .frame(width: width, height: keyTrackRowHeight)
    }

    // MARK: - BGM Audio Popover (Direct GUI Offset, Mute & Import)

    private var bgmAudioPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "waveform")
                    .foregroundStyle(MotifTheme.accent)
                Text("BGM 音轨与对齐")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button("导入音频…") {
                    showAudioPopover = false
                    store.importAudioFilePanel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let url = store.audioURL {
                Text(url.lastPathComponent)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .lineLimit(1)

                Toggle("静音 BGM", isOn: Binding(
                    get: { store.isAudioMuted },
                    set: { _ in store.toggleAudioMute() }
                ))
                .font(.system(size: 11.5))

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("时间偏移")
                            .font(.system(size: 11))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Spacer()
                        Text(String(format: "%+.2fs", store.audioTrack.offsetTicks.seconds))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(MotifTheme.accent)
                    }
                    Slider(
                        value: Binding(
                            get: { store.audioTrack.offsetTicks.seconds },
                            set: { store.setAudioOffset(($0 * 20).rounded() / 20) }
                        ),
                        in: -10...10,
                        step: 0.05
                    )
                    .tint(MotifTheme.accent)

                    HStack {
                        Stepper("微调 0.1s", value: Binding(
                            get: { store.audioTrack.offsetTicks.seconds },
                            set: { store.setAudioOffset(($0 * 10).rounded() / 10) }
                        ), in: -60...60, step: 0.1)
                        .font(.system(size: 10.5))
                        .controlSize(.small)

                        Spacer()

                        Button("归零") {
                            store.setAudioOffset(0)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            } else {
                Text("尚未导入音频。支持 WAV / MP3 / M4A / FLAC / AIFF，导入后自动生成 PCM 波形并同步播放。")
                    .font(.system(size: 11))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func shortMechLabel(_ mech: AnimationSourceMechanism) -> String {
        switch mech {
        case .jsKeyframes: "JS"
        case .threeKeyframes: "3D"
        case .svgSMIL: "SMIL"
        case .cssKeyframes: "CSS"
        case .waapi: "WAAPI"
        case .procedural: "ƒ(t)"
        }
    }

    private func formatShort(_ seconds: Double) -> String {
        String(format: "%.2fs", seconds)
    }
}

#if DEBUG
#Preview("Timeline Dock · Two-Column Refactored") {
    ZStack(alignment: .bottom) {
        MotifTheme.canvasBackdrop
        TimelineDockView(store: .previewMock())
            .frame(height: 240)
            .padding()
    }
    .frame(width: 1040, height: 280)
}

#Preview("Timeline Dock · Curve Expanded") {
    let mock = WorkbenchStore.previewMock()
    let _ = { mock.showCurveEditor = true }()
    return ZStack(alignment: .bottom) {
        MotifTheme.canvasBackdrop
        TimelineDockView(store: mock)
            .frame(height: 390)
            .padding()
    }
    .frame(width: 1040, height: 420)
}
#endif

private extension TimelineDockView {
    // SwiftUI reports cumulative magnification. Keep both coordinates at
    // gesture start so rounding the scroll offset never moves the anchor.
    struct Pinch {
        let initialZoom: Double
        let timeFraction: CGFloat
        let viewportFraction: CGFloat
    }

    func magnify(viewport: CGFloat) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.002)
            .updating($pinch) { value, gesture, _ in
                guard gesture == nil else { return }
                let x = value.startLocation.x - headerColumnWidth
                let pivot = x < 0 ? 0.5 : min(1, x / viewport)
                let zoom = store.timelineZoom
                let time = (horizontal / viewport + pivot) / zoom
                gesture = Pinch(initialZoom: zoom, timeFraction: time, viewportFraction: pivot)
            }
            .onChanged { value in
                guard let pinch else { return }
                store.setTimelineZoom(pinch.initialZoom * value.magnification)
                // A quick gesture can end before the resized content is laid
                // out. Keep its anchor until that zoom has been applied.
                pendingPinch = (store.timelineZoom, pinch)
            }
    }

    struct ClipDrag {
        let primary: SourcePlacement
        let ids: [String]
        let edge: TimelineEngine.DragEdge
        let version: BridgeWorkspaceVersion?
        let action: String
        let delta: MediaTick
        let snapped: Bool

        func bounds(of clip: SourcePlacement) -> (start: Double, end: Double) {
            (clip.start + (edge == .trimEnd ? 0 : delta.seconds),
             clip.end + (edge == .trimStart ? 0 : delta.seconds))
        }

        func rate(of clip: SourcePlacement) -> Double? {
            guard clip.clock.kind != "static" else { return nil }
            guard action.hasPrefix("stretch") else { return clip.clock.rate }
            let range = bounds(of: clip)
            return clip.sourceRate(stretchedTo: range.end - range.start)
        }
    }

    // The grabbed clip can be just a few pixels wide. Keep the numbers
    // stationary and readable even when dragging an edge off the viewport.
    func dragReadout(_ drag: ClipDrag) -> some View {
        let range = drag.bounds(of: drag.primary)
        let action = drag.action.hasPrefix("stretch") ? "拉伸" : (drag.edge == .move ? "移动" : "裁切")
        return HStack(spacing: 6) {
            Text(action)
                .foregroundStyle(MotifTheme.accent)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(MotifTheme.accentSoft, in: Capsule())
            Text(String(format: "%.3f – %.3f s", range.start, range.end))
                .foregroundStyle(MotifTheme.inkPrimary)
            Spacer(minLength: 0)
            if drag.snapped { Image(systemName: "scope").foregroundStyle(MotifTheme.accent) }
            if let rate = drag.rate(of: drag.primary) {
                Text(String(format: "%.4g×", rate)).foregroundStyle(MotifTheme.inkSecondary)
            }
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 9)
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
    }

    func lanes(compact: Bool) -> some View {
        GeometryReader { geo in
            // macOS can reserve room for a non-overlay vertical scroller.
            // Use the same visible width for the ruler, hit targets and bars.
            let available = min(geo.size.width, scrollWidth ?? geo.size.width)
            let viewport = max(100, available - headerColumnWidth)
            let width = viewport * CGFloat(max(1, store.timelineZoom))
            let duration = max(0.001, store.duration)
            let all = store.timelineRows
            let tracks = Dictionary(grouping: realTracks, by: \.layerId)
            let window = Double(horizontal / width) * duration ..< Double((horizontal + viewport) / width) * duration
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    layerTools(compact: compact).frame(width: headerColumnWidth)
                        .opacity(placementDrag == nil ? 1 : 0)
                        .accessibilityHidden(placementDrag != nil)
                        .overlay { if let drag = placementDrag { dragReadout(drag) } }
                    timeRulerView(width: width, duration: duration, inX: width * store.inTime / duration,
                                  outX: width * store.outTime / duration)
                        .frame(width: width, height: rulerHeight)
                        .timelineDropArea(.ruler)
                        .offset(x: -horizontal)
                        .frame(width: viewport, alignment: .leading).clipped()
                }
                .frame(width: geo.size.width, height: rulerHeight, alignment: .leading)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(all) { row in
                                let layerTracks = effects(row.layer, in: tracks)
                                lane(row, tracks: layerTracks, width: width, duration: duration, window: window)
                                    .id(row.id)
                                if let layer = row.layer, !store.timelineView.collapsedProperties.contains(layer.permanentId) {
                                    ForEach(layerTracks) { track in
                                        pair(width: width) {
                                            trackHeader(track)
                                        } content: {
                                            keyframeLane(track: track, width: width, duration: duration)
                                        }
                                    }
                                    if store.selectedLayerId == layer.id,
                                       let prop = store.layerProperties.first(where: { $0.mechanism == .mathExpression || $0.mechanism == .customFunction }) {
                                        pair(width: width) {
                                            Button { store.openExpressionEditor(for: prop) } label: {
                                                Label("\(prop.propertyKey) · 表达式", systemImage: "function")
                                            }
                                            .buttonStyle(.plain).foregroundStyle(MotifTheme.amberDirty)
                                            .padding(.leading, 30).font(.system(size: 10)).frame(height: keyTrackRowHeight)
                                        } content: {
                                            observationMark(width: width, duration: duration, time: store.inspectedTime)
                                                .frame(height: keyTrackRowHeight)
                                        }
                                    }
                                }
                            }
                            if !store.waveformPeaks.isEmpty || store.audioURL != nil {
                                pair(width: width) { audioHeader } content: { waveform(width: width, duration: duration) }
                            }
                            if all.isEmpty {
                                pair(width: width) {
                                    Text(store.projectRoot == nil ? "打开工程后显示图层" : "没有匹配的图层")
                                        .padding(.leading, 12).font(.caption)
                                        .foregroundStyle(.secondary).frame(height: layerRowHeight)
                                } content: { Color.clear.frame(height: layerRowHeight) }
                            }
                        }
                        .frame(width: headerColumnWidth + width, alignment: .leading)
                        .background(TimelineViewportWidth(width: $scrollWidth, target: $zoomTarget).allowsHitTesting(false))
                    }
                    .frame(width: geo.size.width)
                    .scrollIndicators(compact ? .never : .automatic, axes: .horizontal)
                    .scrollPosition($position)
                    .onChange(of: store.timelineZoom) { old, zoom in
                        let anchor = pendingPinch?.zoom == zoom ? pendingPinch?.anchor : nil
                        pendingPinch = nil
                        let ratio = anchor?.timeFraction ?? min(1, max(0, store.currentTime / duration))
                        let pivot = anchor?.viewportFraction ?? min(1, max(0, ratio * old - horizontal / viewport))
                        let x = viewport * min(zoom - 1, max(0, ratio * zoom - pivot))
                        zoomTarget = .init(documentWidth: headerColumnWidth + width, origin: CGPoint(x: x, y: vertical))
                    }
                    .onScrollGeometryChange(for: CGPoint.self) { $0.contentOffset } action: { _, offset in
                        horizontal = offset.x
                        vertical = offset.y
                    }
                    .onChange(of: store.scrollToLayerToken) { _, _ in
                        guard let id = store.scrollToLayerId, let layer = store.findLayer(id: id, in: store.layers) else { return }
                        if let row = all.first(where: { $0.layer?.permanentId == layer.permanentId }) {
                            proxy.scrollTo(row.id)
                        }
                        let x = width * store.currentTime / duration
                        if x < horizontal || x > horizontal + viewport {
                            position.scrollTo(x: min(width - viewport, max(0, x - viewport / 2)))
                        }
                    }
                    .onChange(of: store.draft.version) { _, _ in placementDrag = nil }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(magnify(viewport: viewport))
            .timelineDropArea(.viewport(column: headerColumnWidth))
            .overlay(alignment: .topLeading) {
                let x = width * store.currentTime / duration - horizontal
                if x >= 0 && x <= viewport {
                    Rectangle().fill(MotifTheme.accent)
                        .frame(width: 1.6)
                        .overlay(alignment: .top) {
                            RoundedRectangle(cornerRadius: 2).fill(MotifTheme.accent).frame(width: 9, height: 10)
                        }
                        .offset(x: headerColumnWidth + x).allowsHitTesting(false)
                }
            }
        }
    }

    func effects(_ layer: MotifLayer?, in groups: [String: [AnimationTrack]]) -> [AnimationTrack] {
        guard let layer else { return [] }
        return (groups[layer.id] ?? []).filter { $0.objectPermanentId == layer.permanentId || store.isPreviewMock }
    }

    func pair<Header: View, Content: View>(width: CGFloat, @ViewBuilder header: () -> Header,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0) {
            header()
                .frame(width: headerColumnWidth, alignment: .leading)
                .background(MotifTheme.surfaceSubtle.background(Color.white))
                .overlay(alignment: .trailing) { Divider() }
                .offset(x: horizontal).zIndex(1)
            content().frame(width: width, alignment: .leading)
        }
        .overlay(alignment: .bottom) { Divider().opacity(0.45).allowsHitTesting(false) }
    }

    func layerTools(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if compact {
                Button { showCompactControls.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.plain)
                .help("播放、缩放与时间轴设置")
                .accessibilityLabel("时间轴控制栏")
                .popover(isPresented: $showCompactControls, arrowEdge: .top) {
                    transportControlBar.frame(width: 1040)
                }
            }
            Menu {
                Button("新建矩形") { Task { await store.createNewLayer(tag: "rect", label: "新建矩形") } }
                Button("新建圆形") { Task { await store.createNewLayer(tag: "circle", label: "新建圆形") } }
                Button("新建文字") { Task { _ = await store.createVectorShape(kind: .text, text: "Motif Text", label: "文字图层") } }
                Button("新建编组") { Task { await store.createNewLayer(tag: "g", label: "新建编组") } }
                Divider()
                Button("打开素材库") { store.showLibraryPanel = true }
            } label: { Image(systemName: "plus") }
            .help("新建图层").accessibilityLabel("新建图层")
            Button { store.splitSelectedPlacements() } label: { Image(systemName: "scissors") }
                .buttonStyle(.plain).help("在播放头分割所选片段 ⌘B").accessibilityLabel("分割片段")
                .disabled(!store.canSplitSelectedPlacements)
            TextField("搜索图层或片段", text: $store.timelineView.query)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .accessibilityLabel("搜索时间轴")
            Menu {
                Toggle("仅显示当前时刻活动图层", isOn: $store.timelineView.activeOnly)
                Divider()
                Picker("图层角色", selection: $store.timelineView.role) {
                    Text("全部").tag(nil as LayerSemanticRole?)
                    ForEach([LayerSemanticRole.independent, .definitionInstance, .compositeGroup, .dynamicCollection, .groupChild], id: \.self) {
                        Text($0.displayName).tag($0 as LayerSemanticRole?)
                    }
                }
                Divider()
                Button("折叠所有图层") { store.expandedLayerIds.removeAll() }
                Button("清除显示筛选") {
                    store.timelineView.query = ""
                    store.timelineView.role = nil
                    store.timelineView.activeOnly = false
                }
                Button("恢复行复用") { store.timelineView.pinned.removeAll() }
            } label: {
                Image(systemName: store.timelineView.activeOnly || store.timelineView.role != nil ?
                      "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel("筛选时间轴").help("图层筛选与行复用")
            Menu {
                Button("编辑完整实例") { Task { await store.setEditTimeTarget(.instance) } }
                Button("仅限工作区间") { Task { await store.setEditTimeTarget(.window(store.inTime, store.outTime)) } }
                    .disabled(store.currentTime < store.inTime || store.currentTime >= store.outTime)
                ForEach(store.activeCues) { cue in
                    Button("限于作者区间 · \(cue.label)") { Task { await store.setEditTimeTarget(.cue(cue.id)) } }
                }
            } label: { Image(systemName: store.editTimeTarget.kind == .instance ? "scope" : "rectangle.dashed") }
            .accessibilityLabel("编辑范围").help("编辑范围 · \(store.editTimeTarget.kind.rawValue)")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 8)
    }

    func lane(_ row: TimelineLane, tracks: [AnimationTrack], width: CGFloat, duration: Double,
              window: Range<Double>) -> some View {
        let selected = row.layer.map { store.selectedLayerIds.contains($0.id) } ?? false
        let chosen = store.selectedPlacementIDs
        let active = selected || row.clips.contains { chosen.contains($0.id) }
        return pair(width: width) {
            header(row, tracks: tracks)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: layerRowHeight)
                .background(active ? MotifTheme.accentSoft : Color.clear)
        } content: {
            ZStack(alignment: .leading) {
                Color.white.opacity(active ? 0.76 : 0.26)
                if row.temporaryCount != nil {
                    Text("起止未知").font(.system(size: 9)).foregroundStyle(MotifTheme.inkSecondary)
                        .padding(.leading, 7).offset(x: horizontal)
                } else if row.clips.isEmpty && row.observations.isEmpty {
                    observationMark(width: width, duration: duration, time: store.inspectedTime)
                } else if row.clips.isEmpty {
                    ForEach(row.observations) { member in
                        appearances(member, width: width, duration: duration, window: window,
                                    selected: selected && row.layer?.permanentId == member.identity)
                    }
                } else {
                    ForEach(row.visibleClips(in: window)) { clip in
                        chip(clip, width: width, duration: duration, selected: chosen.contains(clip.id))
                    }
                }
            }
            .frame(width: width, height: layerRowHeight).clipped()
            .timelineDropArea(.lane(row.layer?.permanentId))
        }
    }

    // These marks navigate to a witnessed object. Only source placements
    // below have trim handles or a drag action that writes to the project.
    @ViewBuilder
    func appearances(_ member: TimelineLane.Observation, width: CGFloat, duration: Double,
                     window: Range<Double>, selected: Bool) -> some View {
        let scale = width / duration
        let visible = member.appearances.filter {
            $0.start < window.upperBound && ($0.end ?? $0.start) >= window.lowerBound
        }
        let points = visible.filter { $0.end == nil }.map(\.start)
        if !points.isEmpty {
            Canvas { context, _ in
                for t in points {
                    let x = min(width - 2.5, max(2.5, scale * t))
                    let dot = CGRect(x: x - 2.5, y: (layerRowHeight - 5) / 2, width: 5, height: 5)
                    context.fill(Path(ellipseIn: dot), with: .color(selected ? MotifTheme.accent : MotifTheme.inkSecondary))
                }
            }
            .frame(width: width, height: layerRowHeight)
            .contentShape(pointTargets(points, scale: scale, width: width))
            .onTapGesture { point in
                if let t = points.min(by: { abs($0 * scale - point.x) < abs($1 * scale - point.x) }) {
                    Task { await store.revisit(member, at: t) }
                }
            }
            .help("\(member.label) · 仅在标记处观测到，起止时间未知")
        }
        ForEach(visible.filter { $0.end != nil }, id: \.start) { span in
            if let end = span.end {
                let w = max(2, (end - span.start) * scale - 1)
                let observed = span.evidence == .frames
                let evidence = observed ? "逐帧观测 · \(store.fps.label) fps，帧间变化未知" : "源码区间"
                let bounds = end - span.start < 0.01 ? "\(span.start)s – \(end)s" : "\(formatShort(span.start)) – \(formatShort(end))"
                let name = "\(member.label) · \(bounds)"
                Button {
                    Task { await store.revisit(member, at: span.start) }
                } label: {
                    RoundedRectangle(cornerRadius: min(3, w / 2))
                        .fill(selected ? MotifTheme.accent : MotifTheme.accent.opacity(observed ? 0.35 : 0.42))
                        .overlay {
                            RoundedRectangle(cornerRadius: min(3, w / 2)).strokeBorder(
                                MotifTheme.accent.opacity(0.72),
                                style: StrokeStyle(lineWidth: 0.9, dash: observed ? [4, 2] : []))
                        }
                        .overlay(alignment: .leading) {
                            if w > 40 {
                                Text(member.label).font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(selected ? Color.white : MotifTheme.inkPrimary)
                                    .lineLimit(1).padding(.horizontal, 5)
                            }
                        }
                        .frame(width: w, height: layerRowHeight - 7).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("定位 \(name) · \(evidence)")
                .help("\(member.label) · [\(span.start), \(end))\n\(evidence) · 点击定位")
                .contextMenu { appearanceMenu(member, at: span.start) }
                .offset(x: min(width - w, scale * span.start))
            }
        }
    }

    func pointTargets(_ points: [Double], scale: Double, width: CGFloat) -> Path {
        var path = Path()
        for t in points {
            let x = min(width - 2.5, max(2.5, scale * t))
            path.addRect(CGRect(x: x - 4, y: 3, width: 8, height: layerRowHeight - 6))
        }
        return path
    }

    @ViewBuilder
    func appearanceMenu(_ member: TimelineLane.Observation, at time: Double) -> some View {
        Button("定位到 \(formatShort(time)) · \(member.label)") { Task { await store.revisit(member, at: time) } }
        if let source = member.source { Button("定位源码") { store.jumpToLocation(source) } }
        Button(store.timelineView.pinned.contains(member.identity) ? "恢复行复用" : "独立显示此图层") {
            store.toggleTimelinePin(member.identity)
        }
    }

    func observationMark(width: CGFloat, duration: Double, time: Double?) -> some View {
        ZStack(alignment: .leading) {
            Color.clear
            if let time {
                Capsule().fill(MotifTheme.inkSecondary.opacity(0.65)).frame(width: 4, height: 14)
                    .offset(x: max(0, min(width - 4, width * time / duration - 3)))
                    .help("仅在 \(formatShort(time)) 观察到，未推断出现区间")
            }
        }
    }

    @ViewBuilder
    func header(_ row: TimelineLane, tracks: [AnimationTrack]) -> some View {
        if let layer = row.layer {
            layerHeader(layer, row: row, hasTracks: !tracks.isEmpty)
        } else if let first = row.clips.first {
            let primary = row.clips.first { store.selectedPlacementIDs.contains($0.id) } ??
                row.clips.first { $0.contains(store.currentTime) } ?? first
            HStack(spacing: 5) {
                Image(systemName: "rectangle.stack")
                if row.clips.count == 1 {
                    Button(primary.label) { Task { await store.selectPlacement(primary) } }
                        .buttonStyle(.plain)
                } else {
                    Menu("\(primary.label) · \(row.clips.count) 个独立片段") {
                        ForEach(row.clips) { p in
                            Button("\(p.label) · \(formatShort(p.start))") { Task { await store.selectPlacement(p) } }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
                Spacer()
                pinButton(primary.id)
            }
            .font(.system(size: 10.5)).foregroundStyle(MotifTheme.inkSecondary)
            .lineLimit(1).padding(.horizontal, 10)
            .contextMenu { timeMenu(primary) }
        } else if let count = row.temporaryCount {
            HStack(spacing: 4) {
                disclosure(row.id, label: "仅当前帧可辨认的节点", hasChildren: row.hasChildren)
                Image(systemName: "questionmark.dashed")
                Text("临时节点 · 当前帧 \(count) 个")
            }
            .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(MotifTheme.inkSecondary)
            .padding(.leading, 6 + CGFloat(min(6, row.depth)) * 10)
            .help("缺少跨时间的身份证据。展开后可在当前帧单独选择，切换时间后会重新辨认。")
        } else if let member = row.observation {
            HStack(spacing: 4) {
                disclosure(member.layerID, label: member.label, hasChildren: row.hasChildren)
                Image(systemName: member.role == .dynamicCollection ? "square.stack.3d.up" : "clock")
                    .frame(width: 12)
                Button { Task { await store.revisit(member) } } label: {
                    Text(member.label).truncationMode(.middle)
                        .frame(maxWidth: .infinity, minHeight: layerRowHeight - 2, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .help("定位到观测时刻 \(formatShort(member.time)) · \(member.label)")
                if member.appearances.allSatisfy({ $0.end == nil }) {
                    Text("起止未知").font(.system(size: 9))
                }
                memberPicker(row)
                pinButton(member.identity)
            }
            .font(.system(size: 11)).lineLimit(1).buttonStyle(.plain).foregroundStyle(MotifTheme.inkSecondary)
            .padding(.leading, 6 + CGFloat(min(6, row.depth)) * 10).padding(.trailing, 9)
            .contextMenu { appearanceMenu(member, at: member.time) }
        }
    }

    @ViewBuilder
    func memberPicker(_ row: TimelineLane) -> some View {
        if row.observations.count > 1 {
            Menu("\(row.observations.count) 层") {
                ForEach(row.observations) { item in
                    Button("\(item.label) · \(formatShort(item.time))") { Task { await store.revisit(item) } }
                }
            }
            .font(.system(size: 10)).controlSize(.mini).menuStyle(.borderlessButton).fixedSize()
            .help("该行包含多个错时出现的独立图层，可分别定位或固定")
        }
    }

    @ViewBuilder
    func disclosure(_ id: String, label: String, hasChildren: Bool) -> some View {
        if hasChildren {
            let expanded = store.expandedLayerIds.contains(id)
            Button {
                if expanded { store.expandedLayerIds.remove(id) } else { store.expandedLayerIds.insert(id) }
            } label: {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold)).frame(width: 12, height: 20)
            }
            .accessibilityLabel("\(expanded ? "折叠" : "展开") \(label)")
        } else { Color.clear.frame(width: 12) }
    }

    func layerHeader(_ layer: MotifLayer, row: TimelineLane, hasTracks: Bool) -> some View {
        let selected = store.selectedLayerIds.contains(layer.id)
        let key = layer.permanentId
        return HStack(spacing: 4) {
            disclosure(layer.id, label: row.label, hasChildren: row.hasChildren)
            RoundedRectangle(cornerRadius: 2)
                .fill(layer.labelColor.hexColor.map { MotifTheme.color(fromHex: $0) } ?? MotifTheme.layerTint(hue: layer.colorHue))
                .frame(width: 3, height: 17)
            Image(systemName: iconName(for: layer)).frame(width: 12)
                .contentShape(Rectangle())
                .modifier(TimelineDragSource(store: store, item: .layer(key), title: row.label))
                .help("拖到同级图层以调整实际合成顺序")
            Button {
                store.selectRow(layer, flags: NSEvent.modifierFlags)
            } label: {
                HStack(spacing: 3) {
                    Text(row.label).lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    if let count = layer.dynamicCount {
                        Text("×\(count)").font(.system(size: 9, design: .monospaced))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: layerRowHeight - 2)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("选择图层 \(row.label)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help("\(row.label) · \(layer.semanticRole.displayName) · \(layer.hierarchyAddress) · \(layer.mapping.fallbackLabel ?? layer.mapping.precision.rawValue)")
            if row.clips.isEmpty { memberPicker(row) }
            if row.clips.isEmpty && row.observations.allSatisfy({ $0.appearances.allSatisfy { $0.end == nil } }) {
                Text("起止未知").font(.system(size: 9)).foregroundStyle(MotifTheme.inkSecondary)
            }
            if hasTracks {
                let closed = store.timelineView.collapsedProperties.contains(key)
                Button {
                    if closed { store.timelineView.collapsedProperties.remove(key) }
                    else { store.timelineView.collapsedProperties.insert(key) }
                } label: { Image(systemName: closed ? "diamond" : "diamond.fill").foregroundStyle(MotifTheme.accent) }
                .help(closed ? "展开属性轨道" : "收起属性轨道")
            }
            if store.timelineView.pinned.contains(key) { pinButton(key) }
            Button { store.withCurrentLayer(key) { store.toggleLayerSolo($0.permanentId) } } label: {
                Text("S").bold().frame(width: 13, height: 15)
                    .foregroundStyle(layer.solo ? MotifTheme.accent : MotifTheme.inkSecondary)
            }
            .help("独奏图层").accessibilityLabel("独奏 \(row.label)")
            Button { store.withCurrentLayer(key) { store.toggleLayerLock($0.permanentId) } } label: {
                Image(systemName: layer.locked || layer.locks.any ? "lock.fill" : "lock.open")
                    .frame(width: 14).foregroundStyle(layer.locks.any ? MotifTheme.amberDirty : MotifTheme.inkSecondary)
            }
            .help("锁定或解锁").accessibilityLabel("切换锁定 \(row.label)")
            Button { store.withCurrentLayer(key) { store.toggleLayerVisibility($0.permanentId) } } label: {
                Image(systemName: layer.visible ? "eye" : "eye.slash").frame(width: 15)
            }
            .help("切换工作台显隐").accessibilityLabel("切换显示 \(row.label)")
        }
        .font(.system(size: 10))
        .foregroundStyle(layer.visible ? MotifTheme.inkPrimary : MotifTheme.inkSecondary.opacity(0.65))
        .buttonStyle(.plain)
        .padding(.leading, 6 + CGFloat(min(6, row.depth)) * 10).padding(.trailing, 9)
        .contentShape(Rectangle())
        .contextMenu { LayerMenuItems(commands: store.layerCommands(for: layer)) }
    }

    func pinButton(_ id: String) -> some View {
        let pinned = store.timelineView.pinned.contains(id)
        return Button { store.toggleTimelinePin(id) } label: { Image(systemName: pinned ? "pin.fill" : "pin") }
            .buttonStyle(.plain).help(pinned ? "恢复行复用" : "独立显示")
    }

    func chip(_ clip: SourcePlacement, width: CGFloat, duration: Double, selected: Bool) -> some View {
        let drag = placementDrag.flatMap { $0.ids.contains(clip.id) ? $0 : nil }
        let (start, end) = drag?.bounds(of: clip) ?? (clip.start, clip.end)
        let rate = drag?.rate(of: clip) ?? clip.clock.rate
        let span = max(2, width * (min(end, duration) - start) / duration - 1)
        let inset = span < 12 ? 0 : min(8, span / 4)
        let selected = selected || drag != nil
        let locked = store.lockedPlacementIDs.contains(clip.id)
        return HStack(spacing: span > 40 ? 4 : 1) {
            if inset > 0 { Capsule().frame(width: 2, height: 11).opacity(0.5) }
            if span > 28 {
                if locked { Image(systemName: "lock.fill") }
                Text(clip.label).lineLimit(1).font(.system(size: 10, weight: .medium))
            }
            Spacer(minLength: 0)
            if span >= 96, clip.clock.kind != "static", let rate, abs(rate - 1) > 1e-9 {
                Text(String(format: "%.4g×", rate)).font(.system(size: 10, weight: .medium))
                    .monospacedDigit().lineLimit(1).layoutPriority(1)
            }
            if end > duration, span > 26 { Image(systemName: "chevron.right.2").font(.system(size: 8)) }

            if inset > 0 { Capsule().frame(width: 2, height: 11).opacity(0.5) }
        }
        .padding(.horizontal, inset * 0.55)
        .foregroundStyle(selected ? Color.white : MotifTheme.inkPrimary)
        .frame(width: span, height: layerRowHeight - 6)
        .background(selected ? MotifTheme.accent : MotifTheme.accent.opacity(clip.contains(store.currentTime) ? 0.32 : 0.16),
                    in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4).stroke(MotifTheme.accent.opacity(0.42), lineWidth: 0.7)
            if drag?.snapped == true { RoundedRectangle(cornerRadius: 4).stroke(.white, lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("片段 \(clip.label) · \(formatShort(clip.start)) – \(formatShort(clip.end))")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { Task { await store.selectPlacement(clip) } }
        .overlay {
            TimelineClipSurface(
                select: { multi in Task { await store.selectPlacement(clip, additive: multi) } },
                update: { dx, edge, flags in
                    updateDrag(clip, dx: dx, edge: edge, flags: flags, width: width, duration: duration)
                },
                finish: { commit in finishDrag(commit: commit) }
            )
        }
        .help("\(clip.label) · [\(clip.start), \(clip.end)) · \(clip.source.file)\n\(clip.reason ?? "拖动中部移动，拖动边缘裁切，按住 ⌥ 拖边拉伸")")
        .contextMenu { timeMenu(clip) }
        .offset(x: width * start / duration)
    }

    func updateDrag(_ clip: SourcePlacement, dx: CGFloat, edge: TimelineEngine.DragEdge,
                    flags: NSEvent.ModifierFlags, width: CGFloat, duration: Double) {
        guard store.hasCurrentRuntimeFrame else { store.statusMessage = "暂停以调整片段时间"; return }
        let group = store.selectedPlacementIDs
        let alongside = !flags.intersection([.command, .shift]).isEmpty
        let ids = placementDrag?.ids ?? (group.contains(clip.id) || alongside ? group.union([clip.id]).sorted() : [clip.id])
        let filtered = store.placements.filter { ids.contains($0.id) }
        guard store.lockedPlacementIDs.isDisjoint(with: ids) else {
            store.statusMessage = "所选片段或上级已锁定"
            return
        }
        if let reason = filtered.compactMap(\.reason).first { store.statusMessage = reason; return }
        let intervals = Dictionary(uniqueKeysWithValues: filtered.map { ($0.id, $0.interval) })
        let engine = store.timelineEngine
        let tolerance = store.timelineSnapEnabled ? engine.tolerance(pixels: 6, width: width) : MediaTick.zero
        let clippedTail = edge == .trimEnd && dx < 0 ? max(0, clip.end - duration) : 0
        let delta = MediaTick.fromSeconds(dx * duration / width - clippedTail)
        guard intervals.count == ids.count,
              let change = engine.drag(edge, intervals: intervals, delta: delta, tolerance: tolerance,
                                       anchors: store.snapTargets + [TimelineAnchor(time: store.currentTick)]) else { return }
        let stretch = flags.contains(.option) && edge != .move
        let action = stretch ? (edge == .trimStart ? "stretchStart" : "stretch") : edge.rawValue
        guard !stretch || filtered.allSatisfy({ $0.clock.rate != nil && $0.clock.kind != "static" }) else {
            store.statusMessage = "没有可验证的运动时钟，松开 ⌥ 可裁切"
            return
        }
        if placementDrag?.delta == change.delta { return }
        let version = placementDrag?.version ?? store.draft.version
        placementDrag = ClipDrag(primary: clip, ids: ids, edge: edge, version: version, action: action,
                                 delta: change.delta, snapped: change.anchor != nil)
        if change.delta != .zero && version == store.draft.version {
            store.timelinePreview.update(store.placementIntent(action, ids, delta: change.delta.seconds), store: store)
        } else {
            store.timelinePreview.stop()
        }
    }

    func finishDrag(commit: Bool) {
        store.timelinePreview.stop()
        defer { placementDrag = nil }
        guard commit, let drag = placementDrag, drag.delta != .zero else { return }
        let intent = store.placementIntent(drag.action, drag.ids, delta: drag.delta.seconds)
        Task { await store.performTimelineGesture(intent, version: drag.version, selecting: Set(drag.ids)) }
    }

    @ViewBuilder
    func timeMenu(_ clip: SourcePlacement) -> some View {
        let version = store.draft.version
        let selected = store.selectedPlacementIDs
        let ids = selected.contains(clip.id) ? selected.sorted() : [clip.id]
        let cursor = store.currentTime
        Button("选择 \(clip.label)") { Task { await store.selectPlacement(clip) } }
        Button("定位时间来源") { store.jumpToLocation(clip.source) }
        Button("定位消费位置") { store.jumpToLocation(clip.consumer) }
        Button(store.timelineView.pinned.contains(clip.id) ? "恢复行复用" : "独立显示此片段") { store.toggleTimelinePin(clip.id) }
        Divider()
        Text("操作 \(ids.count) 个片段")
        Button("移动起点到播放头") { perform("move", ids, version, delta: cursor - clip.start) }
        Button("裁切开头到播放头") { perform("trimStart", ids, version, at: cursor) }
        Button("裁切结尾到播放头") { perform("trimEnd", ids, version, at: cursor) }
        Button("在播放头分割") { perform("split", ids, version, at: cursor) }
        Button("拉伸开头至播放头") { perform("stretchStart", ids, version, at: cursor) }
        Button("拉伸结尾至播放头") { perform("stretch", ids, version, at: cursor) }
        Text("按住 ⌥ 拖动边缘可拉伸")
        Button("移动指定秒数…") {
            if let delta = numericInput("移动秒数", value: 0) { perform("move", ids, version, delta: delta) }
        }
        Button("滑移取源…") {
            if let delta = numericInput("源时间偏移（秒）", value: 0) { perform("slip", ids, version, delta: delta) }
        }
        Button("更改速率…") {
            if let rate = numericInput("源速率（负值倒放，零为冻结）", value: clip.clock.rate ?? 1) {
                perform("rate", ids, version, rate: rate)
            }
        }
        if ids.count > 1 {
            let gaps = TimelineEngine.gaps(in: store.placements.filter { ids.contains($0.id) }.map(\.interval))
            Button("波纹 · 仅闭合所选片段间的 \(gaps.count) 处空隙") {
                perform("ripple", ids, version, gaps: gaps)
            }
        }
        if let reason = clip.reason { Text(reason) }
    }

    func numericInput(_ title: String, value: Double) -> Double? {
        let dialog = NSAlert()
        dialog.messageText = title
        let field = NSTextField(string: String(value))
        field.frame.size = NSSize(width: 220, height: 24)
        dialog.accessoryView = field
        dialog.addButton(withTitle: "确定")
        dialog.addButton(withTitle: "取消")
        dialog.window.initialFirstResponder = field
        guard dialog.runModal() == .alertFirstButtonReturn else { return nil }
        guard let value = Double(field.stringValue), value.isFinite else {
            store.statusMessage = "请输入有限数值"
            return nil
        }
        return value
    }

    func perform(_ action: String, _ ids: [String], _ version: BridgeWorkspaceVersion?,
                 at: Double? = nil, delta: Double? = nil, rate: Double? = nil, gaps: [MediaTimeRange] = []) {
        let params = store.placementIntent(action, ids, at: at, delta: delta, rate: rate, gaps: gaps)
        Task { await store.performTimelineGesture(params, version: version) }
    }

    func iconName(for layer: MotifLayer) -> String {
        switch layer.tag.lowercased() {
        case "image": return "photo"
        case "text": return "textformat"
        case "path": return "scribble.variable"
        default:
            switch layer.semanticRole {
            case .independent: return "diamond"
            case .definitionInstance: return "cube.fill"
            case .compositeGroup: return "folder.fill"
            case .dynamicCollection: return "sparkles"
            case .groupChild: return "circle.grid.2x1"
            }
        }
    }

    @ViewBuilder func trackHeader(_ track: AnimationTrack) -> some View {
        let isTrackSelected = store.selectedTrackId == track.id
        HStack(spacing: 5) {
            Image(systemName: "diamond.fill")
                .font(.system(size: 7.5))
                .foregroundStyle(MotifTheme.color(fromHex: track.colorHex))
            Text(store.trackPropertyLabel(track))
                .font(.system(size: 10, weight: isTrackSelected ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(MotifTheme.inkPrimary)
                .lineLimit(1)
            Spacer(minLength: 2)
            if store.canEditTrack(track) {
                Button {
                    Task { _ = await store.insertKeyframeOnTrack(track) }
                } label: {
                    Image(systemName: "plus.diamond")
                        .font(.system(size: 9))
                        .foregroundStyle(MotifTheme.accent)
                }
                .buttonStyle(.plain)
                .help("在当前播放头为 \(store.trackPropertyLabel(track)) 添加关键帧")
            }
            Text(shortMechLabel(track.mechanism))
                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                .foregroundStyle(MotifTheme.color(fromHex: track.colorHex))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(MotifTheme.color(fromHex: track.colorHex).opacity(0.14), in: Capsule())
        }
        .padding(.leading, 30)
        .padding(.trailing, 8)
        .frame(height: keyTrackRowHeight)
        .background(isTrackSelected ? MotifTheme.accentSoft.opacity(0.55) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await store.selectTimelineTrack(track) }
        }
    }

    var audioHeader: some View {
        HStack(spacing: 5) {
            Button { store.toggleAudioMute() } label: {
                Image(systemName: store.isAudioMuted ? "speaker.slash.fill" : "waveform")
                    .font(.system(size: 10))
                    .foregroundStyle(store.isAudioMuted ? MotifTheme.inkSecondary : MotifTheme.accent)
            }
            .buttonStyle(.plain)
            Text(store.audioURL?.lastPathComponent ?? "BGM 音频")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(MotifTheme.inkPrimary)
                .lineLimit(1)
            Spacer()
            if abs(store.audioTrack.offsetTicks.seconds) > 0.005 {
                Text(String(format: "%+.1fs", store.audioTrack.offsetTicks.seconds))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(MotifTheme.accent)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: audioRowHeight)
        .contentShape(Rectangle())
        .onTapGesture { showAudioPopover = true }
    }

    @ViewBuilder func waveform(width: CGFloat, duration: Double) -> some View {
        let offsetX = CGFloat(store.audioTrack.offsetTicks.seconds / duration) * width
        let waveW = store.audioTrack.durationTicks.seconds > 0
            ? max(24, CGFloat(store.audioTrack.durationTicks.seconds / duration) * width)
            : width
        ZStack(alignment: .leading) {
            Color.white.opacity(0.45)
            Canvas { ctx, size in
                let count = store.waveformPeaks.count
                guard count > 0 else { return }
                let barW = size.width / CGFloat(count)
                for i in 0..<count {
                    let amp = CGFloat(store.waveformPeaks[i])
                    let barH = max(2, amp * (size.height - 4))
                    let rect = CGRect(
                        x: CGFloat(i) * barW,
                        y: (size.height - barH) / 2,
                        width: max(1, barW - 0.8),
                        height: barH
                    )
                    ctx.fill(
                        Path(roundedRect: rect, cornerRadius: 1),
                        with: .color(MotifTheme.accent.opacity(store.isAudioMuted ? 0.16 : 0.52))
                    )
                }
            }
            .frame(width: waveW, height: audioRowHeight - 2)
            .offset(x: offsetX)
        }
        .frame(width: width, height: audioRowHeight)
        .clipped()
    }
}
