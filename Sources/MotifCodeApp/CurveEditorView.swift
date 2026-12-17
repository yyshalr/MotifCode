import AppKit
import MotifCore
import SwiftUI

/// Interactive Dual-Mode Value & Speed Curve Editor driven by EffectCraft temporal Bezier evaluation.
/// Features compact empty state (never wastes workspace), Y-axis readouts, draggable keyframes,
/// and live interactive Bezier tangent handles, while strictly separating read-only procedural curves.
public struct CurveEditorView: View {
    @Bindable var store: WorkbenchStore
    @State private var draggingHandle: (keyIndex: Int, isOutgoing: Bool)?
    @State private var previewEase: TemporalEase?
    @State private var draggingKey: (id: String, originalSeconds: Double, currentSeconds: Double, originalValue: Double?, currentValue: Double?)?

    public init(store: WorkbenchStore) {
        self.store = store
    }

    private var activeTrack: AnimationTrack? {
        store.motion.track(store.selectedTrackId)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(MotifTheme.hairline)

            if store.animationTracks.isEmpty {
                // Compact single-row bar so empty curve editor NEVER wastes workspace!
                HStack(spacing: 8) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.system(size: 11))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Text("当前无关键帧轨道 · 选择图层后可为属性添加首帧")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                        .lineLimit(1)
                    Spacer()
                    NewTrackMenu(store: store)
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            store.showCurveEditor = false
                        }
                    } label: {
                        Text("收起")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MotifTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(MotifTheme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            } else {
                // Header bar: Value/Speed mode + Track selector pills + Easing toolbar
                HStack(spacing: 8) {
                    Picker("曲线模式", selection: $store.curveGraphMode) {
                        ForEach(CurveGraphMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 148)
                    .controlSize(.small)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(store.animationTracks) { item in
                                let selected = activeTrack?.id == item.id
                                Button {
                                    Task { await store.selectTimelineTrack(item) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: item.isRealKeyframeTrack ? "diamond.fill" : "function")
                                            .font(.system(size: 8))
                                        Text("\(item.layerLabel).\(store.trackPropertyLabel(item))")
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    }
                                    .foregroundStyle(selected ? .white : MotifTheme.inkPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        selected ? MotifTheme.color(fromHex: item.colorHex) : Color.white.opacity(0.82),
                                        in: Capsule()
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    Spacer()

                    NewTrackMenu(store: store)
                    if let track = activeTrack, store.canEditTrack(track) {
                        HStack(spacing: 4) {
                            Button {
                                Task { _ = await store.insertKeyframeOnTrack(track) }
                            } label: {
                                Label("加帧", systemImage: "plus.diamond.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(MotifTheme.accent)
                            .help("在当前播放头 (\(String(format: "%.2fs", store.currentTime))) 插入关键帧")

                            if track.mechanism == .threeKeyframes {
                                Menu("整轨插值") {
                                    threeInterpolation("线性", .linear, track)
                                    threeInterpolation("平滑", .bezier, track)
                                    threeInterpolation("保持", .hold, track)
                                }.menuStyle(.borderlessButton).fixedSize()
                            } else {
                                easePresetButton("线性", interp: .linear, ease: nil)
                                easePresetButton("缓动", interp: .bezier, ease: .easy)
                                easePresetButton("保持", interp: .hold, ease: nil)
                            }
                            Button {
                                Task {
                                    _ = await store.editAnimationKeyframe(
                                        action: "timeReverse",
                                        layerId: track.layerId,
                                        propertyKey: track.propertyKey,
                                        mechanism: track.mechanism, expectedTrack: track
                                    )
                                }
                            } label: {
                                Image(systemName: "arrow.left.arrow.right")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("时间反转关键帧")
                        }
                    }
                }
                .padding(.horizontal, 12)

                if let track = activeTrack {
                    if !track.isRealKeyframeTrack {
                        proceduralReadOnlyBanner(track)
                    } else {
                        if let status = track.pathTopologyStatus, track.valueType == "path" {
                            HStack(spacing: 6) {
                                Image(systemName: status.hasPrefix("incompatible") ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(status.hasPrefix("incompatible") ? MotifTheme.roseWarn : MotifTheme.emeraldOK)
                                Text("路径形变拓扑：\(status)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MotifTheme.inkSecondary)
                            }
                            .padding(.horizontal, 12)
                        }
                        realKeyframeCanvas(track)
                            .allowsWindowActivationEvents()
                            .id(track.id)
                    }
                } else {
                    Text("选择上方轨道以编辑曲线")
                        .font(.caption)
                        .foregroundStyle(MotifTheme.inkSecondary)
                        .padding(.horizontal, 12)
                }
            }
        }
        .onChange(of: activeTrack) { _, _ in
            draggingHandle = nil
            previewEase = nil
            draggingKey = nil
        }
    }

    private func threeInterpolation(_ name: String, _ mode: KeyframeInterp, _ track: AnimationTrack) -> some View {
        Button {
            Task {
                _ = await store.editAnimationKeyframe(action: "setInterpolation", layerId: track.layerId,
                    propertyKey: track.propertyKey, mechanism: track.mechanism, outInterp: mode, expectedTrack: track)
            }
        } label: {
            if track.keyframes.first?.outInterp == mode { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }

    @ViewBuilder
    private func easePresetButton(_ title: String, interp: KeyframeInterp, ease: TemporalEase?) -> some View {
        Button(title) {
            guard let track = activeTrack else { return }
            let ids = Array(store.selectedKeyframeIds)
            Task {
                _ = await store.editAnimationKeyframe(
                    action: "setPreset",
                    layerId: track.layerId,
                    propertyKey: track.propertyKey,
                    mechanism: track.mechanism,
                    keyframeIds: ids,
                    inInterp: interp,
                    outInterp: interp,
                    inEase: ease,
                    outEase: ease, expectedTrack: track
                )
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    @ViewBuilder
    private func proceduralReadOnlyBanner(_ track: AnimationTrack) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("只读函数采样曲线（非关键帧 · 保留源码表达）")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MotifTheme.amberDirty)
                Spacer()
                if let loc = track.sourceLocation {
                    Button("跳转源码 \(loc.file):\(loc.line ?? 1)") {
                        store.jumpToLocation(loc)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            if let samples = track.proceduralSamples, samples.count > 1 {
                Canvas { ctx, size in
                    let minT = samples.first!.time
                    let spanT = max(0.001, samples.last!.time - minT)
                    let vals = samples.map(\.value)
                    let minV = vals.min() ?? 0
                    let spanV = max(0.001, (vals.max() ?? 1) - minV)
                    var path = Path()
                    for (idx, s) in samples.enumerated() {
                        let x = CGFloat((s.time - minT) / spanT) * size.width
                        let y = (1 - CGFloat((s.value - minV) / spanV)) * (size.height - 16) + 8
                        if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    ctx.stroke(path, with: .color(MotifTheme.amberDirty), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                }
                .frame(height: 82)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 12)
    }

    private func effectiveKeys(for track: AnimationTrack) -> [AnimationKeyframe] {
        var sorted = track.keyframes.sorted { $0.time < $1.time }
        if let drag = draggingHandle, let ease = previewEase, drag.keyIndex < sorted.count {
            if drag.isOutgoing {
                sorted[drag.keyIndex].outInterp = .bezier
                sorted[drag.keyIndex].outEase = [ease]
            } else {
                sorted[drag.keyIndex].inInterp = .bezier
                sorted[drag.keyIndex].inEase = [ease]
            }
        }
        if let kd = draggingKey, let idx = sorted.firstIndex(where: { $0.id == kd.id }) {
            sorted[idx].time = MediaTick.fromSeconds(kd.currentSeconds)
            if let v = kd.currentValue, case .scalar = sorted[idx].value {
                sorted[idx].value = .scalar(v)
            }
            sorted.sort { $0.time < $1.time }
        }
        return sorted
    }

    @ViewBuilder
    private func realKeyframeCanvas(_ track: AnimationTrack) -> some View {
        let sorted = effectiveKeys(for: track)
        let startTick = sorted.first?.time ?? .zero
        let endTick = max(startTick + MediaTick.fromSeconds(0.2), sorted.last?.time ?? MediaTick.fromSeconds(max(1, store.duration)))
        let range = MediaTimeRange(start: startTick, duration: endTick - startTick)
        let samples = KeyframeEvaluator.sampleValueAndSpeed(keys: sorted, range: range, count: 96, dimension: 0, spatial: track.spatial)

        let ySeries = samples.map { store.curveGraphMode == .value ? $0.value : $0.speed }
        let rawMinY = ySeries.min() ?? 0
        let rawMaxY = ySeries.max() ?? 1
        let padY = max(0.12, (rawMaxY - rawMinY) * 0.18)
        let isOpacityValue = store.curveGraphMode == .value && track.propertyKey == "opacity"
        let minY = isOpacityValue ? min(0.0, rawMinY - padY) : (rawMinY - padY)
        let maxY = isOpacityValue ? max(1.08, rawMaxY + padY) : (rawMaxY + padY)
        let spanY = max(0.001, maxY - minY)

        HStack(spacing: 6) {
            // Left Y-Axis Scale Column
            VStack {
                Text(formatAxisVal(maxY))
                Spacer()
                Text(formatAxisVal((maxY + minY) * 0.5))
                Spacer()
                Text(formatAxisVal(minY))
            }
            .font(.system(size: 9, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(MotifTheme.inkSecondary)
            .frame(width: 44, height: 118, alignment: .trailing)

            GeometryReader { geo in
                let w = max(120, geo.size.width)
                let h = max(72, geo.size.height)
                let spanSec = max(0.001, range.duration.seconds)
                let startSec = range.start.seconds
                let innerPadX: CGFloat = 14
                let innerPad: CGFloat = 12
                let plotW = max(60, w - innerPadX * 2)
                let plotH = max(20, h - innerPad * 2)

                let xForTime: (Double) -> CGFloat = { sec in
                    innerPadX + CGFloat((sec - startSec) / spanSec) * plotW
                }
                let yForVal: (Double) -> CGFloat = { val in
                    (1 - CGFloat((val - minY) / spanY)) * plotH + innerPad
                }

                ZStack(alignment: .topLeading) {
                    // Background grid + curve + playhead
                    Canvas { ctx, size in
                        for g in 0...4 {
                            let gy = innerPad + plotH * CGFloat(g) / 4
                            var p = Path()
                            p.move(to: CGPoint(x: 0, y: gy))
                            p.addLine(to: CGPoint(x: size.width, y: gy))
                            ctx.stroke(p, with: .color(MotifTheme.hairline.opacity(g == 2 ? 0.9 : 0.55)), lineWidth: 0.75)
                        }

                        if samples.count > 1 {
                            var curve = Path()
                            for (idx, s) in samples.enumerated() {
                                let yVal = store.curveGraphMode == .value ? s.value : s.speed
                                let pt = CGPoint(x: xForTime(s.time), y: yForVal(yVal))
                                if idx == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                            }
                            ctx.stroke(curve, with: .color(MotifTheme.color(fromHex: track.colorHex)), lineWidth: 2.2)
                        }

                        // Playhead line
                        let phX = xForTime(track.sourceSeconds(at: store.currentTime))
                        if phX >= 0 && phX <= size.width {
                            var ph = Path()
                            ph.move(to: CGPoint(x: phX, y: 0))
                            ph.addLine(to: CGPoint(x: phX, y: size.height))
                            ctx.stroke(ph, with: .color(MotifTheme.accent.opacity(0.65)), lineWidth: 1.2)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let frac = max(0, min(1, Double((location.x - innerPadX) / max(1, plotW))))
                        let clickT = startSec + frac * spanSec
                        let global = track.timelineSeconds(forSource: clickT)
                        guard global >= 0, global <= store.duration else { return }
                        let scale = Double(plotW) * store.duration * (track.phase?.rate ?? 1) / spanSec
                        Task { await store.seek(to: store.snappedTime(for: global, width: scale)) }
                    }

                    // Interactive Keyframe Diamonds + Draggable Bezier Tangent Handles
                    ForEach(Array(sorted.enumerated()), id: \.element.id) { idx, kf in
                        let kx = xForTime(kf.time.seconds)
                        let yVal: Double = store.curveGraphMode == .value
                            ? (kf.value.components.first ?? Double(idx))
                            : KeyframeEvaluator.speed(keys: sorted, at: kf.time, spatial: track.spatial)
                        let ky = yForVal(yVal)
                        let isSelected = store.isKeyframeSelected(kf, on: track)

                        // Outgoing Bezier handle (draggable!)
                        if track.mechanism != .threeKeyframes && kf.outInterp == .bezier && idx + 1 < sorted.count && store.canEditTrack(track) {
                            let nextT = sorted[idx + 1].time.seconds
                            let dt = max(0.001, nextT - kf.time.seconds)
                            let segW = CGFloat(dt / spanSec) * plotW
                            let ease = kf.outEase.first ?? .easy
                            let hx = kx + segW * CGFloat(max(0.05, min(0.95, ease.influence)))
                            let hy = max(6, min(h - 6, ky - CGFloat((ease.speed * dt * ease.influence) / spanY) * plotH))

                            Path { arm in
                                arm.move(to: CGPoint(x: kx, y: ky))
                                arm.addLine(to: CGPoint(x: hx, y: hy))
                            }
                            .stroke(MotifTheme.accent.opacity(0.75), lineWidth: 1.2)
                            .allowsHitTesting(false)

                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.8))
                                .frame(width: 9, height: 9)
                                .position(x: hx, y: hy)
                                .help("拖拽调节出切线缓动（影响度与速度）")
                                .gesture(
                                    DragGesture(minimumDistance: 1)
                                        .onChanged { val in
                                            let nextInf = max(0.05, min(0.95, Double((val.location.x - kx) / max(1, segW))))
                                            let dyVal = Double((ky - val.location.y) / max(1, plotH)) * spanY
                                            let nextSpeed = dyVal / max(0.001, dt * nextInf)
                                            draggingHandle = (idx, true)
                                            previewEase = TemporalEase(speed: nextSpeed, influence: nextInf)
                                        }
                                        .onEnded { _ in
                                            guard activeTrack == track, draggingHandle?.keyIndex == idx,
                                                  draggingHandle?.isOutgoing == true, let finalEase = previewEase else { return }
                                            draggingHandle = nil
                                            previewEase = nil
                                            Task {
                                                _ = await store.editAnimationKeyframe(
                                                    action: "setEase",
                                                    layerId: track.layerId,
                                                    propertyKey: track.propertyKey,
                                                    mechanism: track.mechanism,
                                                    keyframeId: kf.id,
                                                    outInterp: .bezier,
                                                    outEase: finalEase, expectedTrack: track
                                                )
                                            }
                                        }
                                )
                        }

                        // Incoming Bezier handle (draggable!)
                        if track.mechanism != .threeKeyframes && kf.inInterp == .bezier && idx > 0 && store.canEditTrack(track) {
                            let prevT = sorted[idx - 1].time.seconds
                            let dt = max(0.001, kf.time.seconds - prevT)
                            let segW = CGFloat(dt / spanSec) * plotW
                            let ease = kf.inEase.first ?? .easy
                            let hx = kx - segW * CGFloat(max(0.05, min(0.95, ease.influence)))
                            let hy = max(6, min(h - 6, ky + CGFloat((ease.speed * dt * ease.influence) / spanY) * plotH))

                            Path { arm in
                                arm.move(to: CGPoint(x: kx, y: ky))
                                arm.addLine(to: CGPoint(x: hx, y: hy))
                            }
                            .stroke(MotifTheme.accent.opacity(0.55), lineWidth: 1.1)
                            .allowsHitTesting(false)

                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(MotifTheme.accent.opacity(0.85), lineWidth: 1.6))
                                .frame(width: 8, height: 8)
                                .position(x: hx, y: hy)
                                .help("拖拽调节入切线缓动")
                                .gesture(
                                    DragGesture(minimumDistance: 1)
                                        .onChanged { val in
                                            let nextInf = max(0.05, min(0.95, Double((kx - val.location.x) / max(1, segW))))
                                            let dyVal = Double((val.location.y - ky) / max(1, plotH)) * spanY
                                            let nextSpeed = dyVal / max(0.001, dt * nextInf)
                                            draggingHandle = (idx, false)
                                            previewEase = TemporalEase(speed: nextSpeed, influence: nextInf)
                                        }
                                        .onEnded { _ in
                                            guard activeTrack == track, draggingHandle?.keyIndex == idx,
                                                  draggingHandle?.isOutgoing == false, let finalEase = previewEase else { return }
                                            draggingHandle = nil
                                            previewEase = nil
                                            Task {
                                                _ = await store.editAnimationKeyframe(
                                                    action: "setEase",
                                                    layerId: track.layerId,
                                                    propertyKey: track.propertyKey,
                                                    mechanism: track.mechanism,
                                                    keyframeId: kf.id,
                                                    inInterp: .bezier,
                                                    inEase: finalEase, expectedTrack: track
                                                )
                                            }
                                        }
                                )
                        }

                        // Keyframe Diamond Node (click select / double-click ease / drag time + scalar value)
                        ZStack {
                            Color.clear.frame(width: 20, height: 20)
                            if kf.outInterp == .hold {
                                Rectangle()
                                    .fill(isSelected ? MotifTheme.accent : Color.white)
                                    .overlay(Rectangle().stroke(MotifTheme.accent, lineWidth: 1.8))
                                    .frame(width: isSelected ? 11 : 9, height: isSelected ? 11 : 9)
                            } else {
                                Rectangle()
                                    .fill(isSelected ? MotifTheme.accent : Color.white)
                                    .overlay(Rectangle().stroke(MotifTheme.accent, lineWidth: 1.8))
                                    .frame(width: isSelected ? 10 : 8.5, height: isSelected ? 10 : 8.5)
                                    .rotationEffect(.degrees(45))
                            }
                        }
                        .contentShape(Rectangle())
                        .position(x: kx, y: ky)
                        .help("\(track.propertyKey) @ \(String(format: "%.2fs", kf.time.seconds)) = \(kf.value.displayString)" +
                              (track.mechanism == .threeKeyframes ? "（源时间，整轨插值）" : "（拖拽调整时间与数值，双击切换缓动）"))
                        .onTapGesture(count: 2) {
                            guard store.canEditTrack(track), track.mechanism != .threeKeyframes else { return }
                            let side = idx == track.keyframes.count - 1 ? kf.inInterp : kf.outInterp
                            let nextInterp: KeyframeInterp = side == .bezier ? .linear : .bezier
                            Task {
                                _ = await store.editAnimationKeyframe(
                                    action: "setPreset",
                                    layerId: track.layerId,
                                    propertyKey: track.propertyKey,
                                    mechanism: track.mechanism,
                                    keyframeId: kf.id,
                                    inInterp: nextInterp,
                                    outInterp: nextInterp,
                                    inEase: nextInterp == .bezier ? .easy : nil,
                                    outEase: nextInterp == .bezier ? .easy : nil, expectedTrack: track
                                )
                            }
                        }
                        .onTapGesture {
                            let toggle = NSEvent.modifierFlags.contains(.command)
                            Task { await store.selectTimelineTrack(track, key: kf, jump: true, toggle: toggle) }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { val in
                                    guard store.canEditTrack(track) else { return }
                                    let fracX = Double((val.location.x - innerPadX) / max(1, plotW))
                                    let local = max(0, min(track.phase?.period ?? store.duration, startSec + fracX * spanSec))
                                    let global = track.timelineSeconds(forSource: local)
                                    let scale = Double(plotW) * store.duration * (track.phase?.rate ?? 1) / spanSec
                                    let snap = store.timelineSnapEnabled && global >= 0 && global <= store.duration
                                    let snappedT = snap ? track.unwrappedSeconds(at: store.snappedTime(
                                        for: global, width: scale, excluding: track, key: kf.id
                                    )) : local
                                    var origV: Double? = nil
                                    var nextV: Double? = nil
                                    if store.curveGraphMode == .value, case .scalar(let s) = kf.value {
                                        origV = s
                                        let normY = Double((val.location.y - innerPad) / max(1, plotH))
                                        var candidate = maxY - normY * spanY
                                        if track.propertyKey == "opacity" {
                                            candidate = max(0.0, min(1.0, candidate))
                                        }
                                        nextV = (candidate * 1000.0).rounded() / 1000.0
                                    }
                                    // Preserve original time if user is dragging almost purely vertically
                                    let finalT = (abs(val.translation.width) < 5 && abs(val.translation.height) > 6)
                                        ? kf.time.seconds
                                        : snappedT
                                    draggingKey = (kf.id, kf.time.seconds, finalT, origV, nextV)
                                }
                                .onEnded { _ in
                                    defer { draggingKey = nil }
                                    guard activeTrack == track, let kd = draggingKey, kd.id == kf.id, store.canEditTrack(track) else { return }
                                    let timeChanged = MediaTick.fromSeconds(kd.currentSeconds) != MediaTick.fromSeconds(kd.originalSeconds)
                                    let valChanged: Bool = {
                                        guard let o = kd.originalValue, let n = kd.currentValue else { return false }
                                        return abs(n - o) > 0.002
                                    }()
                                    if valChanged, let n = kd.currentValue {
                                        let formatted = String(format: "%.3f", n).replacingOccurrences(of: #"(\.\d*?[1-9])0+$|\.0+$"#, with: "$1", options: .regularExpression)
                                        Task {
                                            _ = await store.editAnimationKeyframe(
                                                action: "update",
                                                layerId: track.layerId,
                                                propertyKey: track.propertyKey,
                                                mechanism: track.mechanism,
                                                time: kd.currentSeconds,
                                                value: formatted,
                                                valueType: track.valueType,
                                                keyframeId: kf.id, expectedTrack: track
                                            )
                                        }
                                    } else if timeChanged {
                                        Task {
                                            _ = await store.editAnimationKeyframe(
                                                action: "move",
                                                layerId: track.layerId,
                                                propertyKey: track.propertyKey,
                                                mechanism: track.mechanism,
                                                time: kd.currentSeconds,
                                                keyframeId: kf.id, expectedTrack: track
                                            )
                                        }
                                    }
                                }
                        )
                    }

                    // Live readout badge (top-right)
                    HStack(spacing: 6) {
                        if let ease = previewEase {
                            Text(String(format: "缓动 影响 %.0f%% · 速度 %.2f", ease.influence * 100, ease.speed))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MotifTheme.accent)
                        } else if let kd = draggingKey {
                            let valStr = kd.currentValue.map { String(format: " · 值 %.2f", $0) } ?? ""
                            Text(String(format: "t = %.2fs%@", kd.currentSeconds, valStr))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MotifTheme.accent)
                        } else {
                            Text("\(sorted.count) 关键帧 · \(track.mechanism.displayName)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(MotifTheme.accent)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.88), in: Capsule())
                    .padding(5)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .allowsHitTesting(false)
                }
                .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(MotifTheme.hairline, lineWidth: 1))
                .frame(width: w, height: h)
            }
            .frame(height: 118)
        }
        .padding(.horizontal, 12)
    }

    private func formatAxisVal(_ v: Double) -> String {
        if abs(v) >= 100 { return String(format: "%.0f", v) }
        if abs(v) >= 10 { return String(format: "%.1f", v) }
        return String(format: "%.2f", v)
    }
}

#if DEBUG
#Preview("Curve Editor · Interactive Value & Speed") {
    let mock = WorkbenchStore.previewMock()
    return VStack(spacing: 12) {
        CurveEditorView(store: mock)
    }
    .padding()
    .background(MotifTheme.canvasBackdrop)
    .frame(width: 820, height: 220)
}
#endif
