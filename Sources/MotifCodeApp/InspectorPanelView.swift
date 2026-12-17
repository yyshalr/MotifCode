import MotifCore
import SwiftUI

/// Runtime controls and source actions are independent for each property.
public struct InspectorPanelView: View {
    @Bindable var store: WorkbenchStore
    @State private var dxText: String = "0"
    @State private var dyText: String = "0"
    @State private var scaleVal: Double = 1.0
    @State private var rotVal: Double = 0.0
    @State private var fillHex: String = "#7966E9"
    @State private var fillEnabled: Bool = true
    @State private var strokeHex: String = "#4E3DC8"
    @State private var strokeEnabled: Bool = true
    @State private var strokeWidth: Double = 2.0
    @State private var strokeLineCap: String = "round"
    @State private var strokeLineJoin: String = "round"
    @State private var strokeDash: String = ""
    @State private var opacityDraft: Double = 1.0
    @State private var isDraggingOpacity: Bool = false
    @State private var showProjectPalette: Bool = false
    @State private var editingLiteral: EditableLiteralProperty?
    @State private var literalDraft: String = ""

    private let corePropertyKeys: Set<String> = [
        "transform", "opacity", "fill", "stroke", "d"
    ]

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MotifTheme.accent)
                Text("属性检查器")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MotifTheme.inkPrimary)
                Spacer()
                if store.selectedLayerId != nil && !store.hasCurrentRuntimeFrame {
                    Text(store.isPlaying ? "播放中 · 上次暂停帧" : "正在绑定")
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.inkSecondary)
                }
                if let layer = store.selectedLayer {
                    Button {
                        Task { await store.refreshSelectedLayerProperties(forLayerId: layer.id) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MotifTheme.inkSecondary)
                            .frame(width: 22, height: 22)
                            .background(Color.white.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.hasCurrentRuntimeFrame)
                    .help("重新分析当前图层属性机制")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider().overlay(MotifTheme.hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if store.selectedLayerIds.count >= 2 {
                        booleanSection()
                    }

                    if let layer = store.selectedLayer {
                        objectHeaderSection(layer)
                        if let object = layer.three {
                            Label(object.kind + " · " + (object.symbol ?? layer.label), systemImage: object.camera ? "camera" : "cube")
                                .font(.caption.weight(.medium))
                            if let note = layer.cameraWarning { Text(note).font(.caption).foregroundStyle(.secondary) }
                            if let m = object.materialKind { Text(m).font(.caption.monospaced()).foregroundStyle(.secondary) }
                            if object.world.count == 16 {
                                Text(String(format:"世界位置  %.3f, %.3f, %.3f", object.world[12],object.world[13],object.world[14]))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        } else if layer.semanticRole == .dynamicCollection {
                            Text("请选择集合内的具体成员编辑几何与属性。集合显隐由时间轴控制。")
                                .font(.system(size: 10.5))
                                .foregroundStyle(MotifTheme.inkSecondary)
                        } else {
                            transformSection(layer)
                            if showsAppearance(for: layer) {
                                appearanceSection(layer)
                            }
                            compositingSection(layer)
                            if showsVectorSection(for: layer) {
                                vectorPathSection(layer)
                            }
                        }
                        extraPropertiesSection(layer)
                        projectPaletteSection(defaultCollapsed: true)
                    } else {
                        emptySelectionGuide
                        projectPaletteSection(defaultCollapsed: false)
                    }
                }
                .disabled(store.selectedLayerId != nil && !store.hasCurrentRuntimeFrame)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .onChange(of: store.frameGeneration) { _, _ in
                resetTransformDraft()
                isDraggingOpacity = false
            }
            .onChange(of: store.selectedLayer?.runtimeToken) { _, _ in
                isDraggingOpacity = false
                syncDraftsFromSelectedLayer()
            }
            .onChange(of: store.selectedLayerId) { _, _ in
                isDraggingOpacity = false
                syncDraftsFromSelectedLayer()
            }
            .onChange(of: store.layerProperties) { _, _ in
                syncDraftsFromSelectedLayer()
            }
            .onAppear {
                syncDraftsFromSelectedLayer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motifFloatingGlass(cornerRadius: 16)
        .popover(item: $editingLiteral) { prop in
            literalEditPopover(prop)
        }
    }

    // MARK: - Descriptor Lookup Helpers

    private func descriptor(for key: String) -> LayerPropertyDescriptor? {
        store.layerProperties.first(where: { $0.instanceId == store.selectedLayerId && $0.propertyKey == key })
    }

    private func showsAppearance(for layer: MotifLayer) -> Bool {
        let tag = layer.tag.lowercased()
        return !layer.isHTML && tag != "image"
    }

    private func showsVectorSection(for layer: MotifLayer) -> Bool {
        let tag = layer.tag.lowercased()
        if tag == "image" || tag == "text" || tag == "tspan" { return false }
        if store.vectorEditMode { return true }
        let vectorTags: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polygon", "polyline"]
        return vectorTags.contains(tag) || (descriptor(for: "d")?.currentValue.isEmpty == false)
    }

    // MARK: - Object Identity & Scope Header

    @ViewBuilder
    private func objectHeaderSection(_ layer: MotifLayer) -> some View {
        let hasSharedScope = layer.semanticRole == .definitionInstance
            || store.layerProperties.contains(where: { $0.mechanism == .sharedDefinition })
        let hasGeneratorScope = layer.semanticRole == .dynamicCollection
            || store.layerProperties.contains(where: { $0.mechanism == .generatorOrLoop })
        let generatorCount = layer.dynamicCount
            ?? store.layerProperties.first(where: { $0.mechanism == .generatorOrLoop })?.affectedCount

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(MotifTheme.layerTint(hue: layer.colorHue))
                    .frame(width: 4, height: 22)

                VStack(alignment: .leading, spacing: 1) {
                    Text(layer.label)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(layer.semanticRole.displayName)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        if let r = layer.rect {
                            Text("\(Int(r.width.rounded()))×\(Int(r.height.rounded()))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(MotifTheme.inkSecondary)
                        }
                    }
                }

                Spacer()

                // Concise Source Jump Buttons
                HStack(spacing: 4) {
                    if let call = layer.mapping.callsite {
                        Button {
                            store.jumpToLocation(call)
                        } label: {
                            Label("调用", systemImage: "arrow.turn.down.right")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("定位调用位置 (\(call.file):\(call.line ?? 1))")
                    }
                    if let def = layer.mapping.definition {
                        Button {
                            store.jumpToLocation(def)
                        } label: {
                            Label("定义", systemImage: "cube")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("定位公共定义 (\(def.file):\(def.line ?? 1))")
                    }
                }
            }

            // Honest Scope Callout (Shared Definition or Generator/Loop)
            if hasGeneratorScope {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.amberDirty)
                    Text("由生成器 / 循环生成\(generatorCount.map { "（\($0) 个实例）" } ?? "")，修改生成规则将同步作用于全部实例。")
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.inkPrimary)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(MotifTheme.amberDirty.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            } else if hasSharedScope, let defFile = layer.mapping.definition?.file {
                HStack(spacing: 6) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.accent)
                    Text("引用共享定义 \(defFile) · 实例变换仅影响当前实例，修改共享定义会影响其它实例。")
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.inkPrimary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(MotifTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            } else if let reason = store.layerProperties.first(where: { $0.instanceId == layer.id && $0.capabilities.confirmShared })?.reason {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Text(reason)
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.inkSecondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Section 1: Transform (Mechanism-Driven)

    @ViewBuilder
    private func transformSection(_ layer: MotifLayer) -> some View {
        let desc = descriptor(for: "transform")
        let kfTrack = store.inspectorTrack(for: layer, key: "transform")
        let isDynamicExpr = desc?.mechanism == .mathExpression || desc?.mechanism == .customFunction
        let canDirectTransform = layer.canOperate("transform") && desc?.capabilities.runtime != false

        sectionCard(title: "变换", icon: "move.3d") {
            HStack(spacing: 5) {
                if let rect = layer.rect {
                    Text("中心 \(Int(rect.pivotX.rounded())), \(Int(rect.pivotY.rounded()))")
                        .font(.system(size: 9.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(MotifTheme.inkSecondary)
                }
                propertyActionAccessory(layer: layer, propertyKey: "transform", descriptor: desc, track: kfTrack)
            }
        } content: {
            // If driven by real keyframes, show quick keyframe/curve entry
            if let kfTrack, kfTrack.isRealKeyframeTrack {
                keyframeInlineRow(track: kfTrack, currentValue: desc?.currentValue ?? "")
                if store.canEditTrack(kfTrack),
                   let sample = store.evaluateAnimationTrack(trackId: kfTrack.id, atSeconds: store.currentTime) {
                    Text(desc?.capabilities.additiveTransform == true ? "当前帧叠加变换" : "当前帧变换")
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    PropertyValueField(value: sample.valueString, key: "transform", generation: store.frameGeneration) { value in
                        applyValue(value, key: "transform", on: layer)
                    }
                    .id(kfTrack.id)
                }
            }

            // If driven by expression / custom function, show expression entry + confirmed params
            if isDynamicExpr, let desc {
                expressionInlineCallout(desc)
            }

            // Live deltas remain available without a writable source expression.
            if canDirectTransform {
                HStack(spacing: 8) {
                    compactNumericInput("ΔX", text: $dxText)
                    compactNumericInput("ΔY", text: $dyText)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("缩放")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Spacer()
                        Text(String(format: "%.2f×", scaleVal))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { scaleVal },
                        set: { newVal in
                            scaleVal = newVal
                            store.previewLiveDrag(
                                objectId: layer.id,
                                delta: TransformDelta(dx: Double(dxText) ?? 0, dy: Double(dyText) ?? 0, scaleX: newVal, scaleY: newVal, rotation: rotVal, pivotX: layer.rect?.pivotX, pivotY: layer.rect?.pivotY)
                            )
                        }
                    ), in: 0.25...3.0, step: 0.05)
                    .tint(MotifTheme.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("旋转")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Spacer()
                        Text(String(format: "%+.1f°", rotVal))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { rotVal },
                        set: { newVal in
                            rotVal = newVal
                            store.previewLiveDrag(
                                objectId: layer.id,
                                delta: TransformDelta(dx: Double(dxText) ?? 0, dy: Double(dyText) ?? 0, scaleX: scaleVal, scaleY: scaleVal, rotation: newVal, pivotX: layer.rect?.pivotX, pivotY: layer.rect?.pivotY)
                            )
                        }
                    ), in: -180...180, step: 1)
                    .tint(MotifTheme.accent)
                }

                let translated = (Double(dxText) ?? 0) != 0 || (Double(dyText) ?? 0) != 0
                let scaled = abs(scaleVal - 1.0) > 0.005
                let rotated = abs(rotVal) > 0.1
                let hasDelta = translated || scaled || rotated
                let plan = desc?.capabilities.relative
                let canApply = (!translated || plan?.translate == true) && (!scaled || plan?.scale == true)
                    && (!rotated || plan?.rotate == true)
                HStack(spacing: 6) {
                    Button(canApply && plan != nil ? (plan?.shared == true ? "确认共享变换…" : "应用变换") : "预览变换") {
                        guard isCurrentTarget(layer) else { return }
                        let generation = store.frameGeneration
                        let dx = Double(dxText) ?? 0
                        let dy = Double(dyText) ?? 0
                        let delta = TransformDelta(dx: dx, dy: dy, scaleX: scaleVal, scaleY: scaleVal, rotation: rotVal, pivotX: layer.rect?.pivotX, pivotY: layer.rect?.pivotY)
                        store.previewLiveDrag(objectId: layer.id, delta: delta)
                        guard canApply, plan != nil else { return }
                        Task {
                            guard generation == store.frameGeneration, isCurrentTarget(layer) else { return }
                            let result = await store.commitTransform(objectId: layer.id, delta: delta)
                            if result?.applied == true, generation == store.frameGeneration, isCurrentTarget(layer) {
                                resetTransformDraft()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MotifTheme.accent)
                    .controlSize(.small)
                    .disabled(!hasDelta)

                    if hasDelta {
                        Button("重置") {
                            resetTransformDraft()
                            store.previewLiveDrag(objectId: layer.id, delta: TransformDelta(dx: 0, dy: 0, scaleX: 1, scaleY: 1, rotation: 0))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else if !isDynamicExpr && kfTrack == nil {
                // Honest restricted readout + source entry
                restrictedPropertyRow(
                    value: desc?.currentValue ?? (layer.rect.map { "(\(Int($0.x)), \(Int($0.y)))" } ?? "—"),
                    reason: desc?.reason ?? (layer.locked ? "图层已锁定" : "当前未绑定运行时节点"),
                    location: desc?.sourceLocation ?? layer.mapping.callsite ?? layer.mapping.definition
                )
            }
        }
    }

    // MARK: - Section 2: Appearance (Fill & Stroke, Mechanism-Driven)

    @ViewBuilder
    private func appearanceSection(_ layer: MotifLayer) -> some View {
        let fillDesc = descriptor(for: "fill")
        let strokeDesc = descriptor(for: "stroke")
        let swDesc = descriptor(for: "stroke-width")
        let fillTrack = store.inspectorTrack(for: layer, key: "fill")
        let strokeTrack = store.inspectorTrack(for: layer, key: "stroke")
        let widthTrack = store.inspectorTrack(for: layer, key: "stroke-width")
        let swatches = ["#7966E9", "#4E3DC8", "#E95D79", "#E0933B", "#25A870", "#3B82F6", "#1F1D2B", "#FFFFFF"]

        let canFill = canChange("fill", on: layer)
        let canStroke = canChange("stroke", on: layer)

        sectionCard(title: "外观", icon: "paintpalette") {
            EmptyView()
        } content: {
            // Fill property
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Toggle("填充", isOn: Binding(
                        get: { fillEnabled },
                        set: { newValue in
                            guard canFill else { return }
                            fillEnabled = newValue
                            applyValue(fillEnabled ? fillHex : "none", key: "fill", on: layer)
                        }
                    ))
                        .font(.system(size: 11, weight: .medium))
                        .toggleStyle(.checkbox)
                        .disabled(!canFill)
                    Spacer()
                    propertyActionAccessory(layer: layer, propertyKey: "fill", descriptor: fillDesc, track: fillTrack)
                }

                if let fillTrack, fillTrack.isRealKeyframeTrack {
                    keyframeInlineRow(track: fillTrack, currentValue: fillDesc?.currentValue ?? fillHex)
                } else if let fillDesc, fillDesc.animationMechanism == .procedural {
                    expressionInlineCallout(fillDesc)
                }
                if canFill && fillEnabled {
                    HStack(spacing: 6) {
                        ColorPicker("", selection: Binding(
                            get: { MotifTheme.color(fromHex: fillHex) },
                            set: { color in
                                fillHex = paintString(from: color)
                                applyValue(fillEnabled ? fillHex : "none", key: "fill", on: layer)
                            }
                        ), supportsOpacity: true)
                        .labelsHidden()
                        .frame(width: 44, height: 22)

                        TextField("#7966E9", text: $fillHex)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10.5, design: .monospaced))
                            .onSubmit { applyValue(fillEnabled ? fillHex : "none", key: "fill", on: layer) }
                    }

                    HStack(spacing: 5) {
                        ForEach(swatches, id: \.self) { hex in
                            Button {
                                fillEnabled = true
                                fillHex = hex
                                applyValue(fillEnabled ? fillHex : "none", key: "fill", on: layer)
                            } label: {
                                Circle()
                                    .fill(MotifTheme.color(fromHex: hex))
                                    .overlay(
                                        Circle().stroke(
                                            fillHex.caseInsensitiveCompare(hex) == .orderedSame ? MotifTheme.accent : Color.black.opacity(0.18),
                                            lineWidth: fillHex.caseInsensitiveCompare(hex) == .orderedSame ? 2 : 0.7
                                        )
                                    )
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider().overlay(MotifTheme.hairline)

            // Stroke property
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Toggle("描边", isOn: Binding(
                        get: { strokeEnabled },
                        set: { newValue in
                            guard canStroke else { return }
                            strokeEnabled = newValue
                            applyValue(strokeEnabled ? strokeHex : "none", key: "stroke", on: layer)
                        }
                    ))
                        .font(.system(size: 11, weight: .medium))
                        .toggleStyle(.checkbox)
                        .disabled(!canStroke)
                    Spacer()
                    propertyActionAccessory(layer: layer, propertyKey: "stroke", descriptor: strokeDesc, track: strokeTrack)
                }

                if let strokeTrack, strokeTrack.isRealKeyframeTrack {
                    keyframeInlineRow(track: strokeTrack, currentValue: strokeDesc?.currentValue ?? strokeHex)
                } else if let strokeDesc, strokeDesc.animationMechanism == .procedural {
                    expressionInlineCallout(strokeDesc)
                }
                if canStroke && strokeEnabled {
                    HStack(spacing: 6) {
                        ColorPicker("", selection: Binding(
                            get: { MotifTheme.color(fromHex: strokeHex) },
                            set: { color in
                                strokeHex = paintString(from: color)
                                applyValue(strokeEnabled ? strokeHex : "none", key: "stroke", on: layer)
                            }
                        ), supportsOpacity: true)
                        .labelsHidden()
                        .frame(width: 44, height: 22)

                        TextField("#4E3DC8", text: $strokeHex)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10.5, design: .monospaced))
                            .onSubmit { applyValue(strokeEnabled ? strokeHex : "none", key: "stroke", on: layer) }
                    }

                    HStack(spacing: 6) {
                        Text("线宽")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Slider(value: $strokeWidth, in: 0.5...24, step: 0.5) { editing in
                            if !editing { applyValue(String(strokeWidth), key: "stroke-width", on: layer) }
                        }
                        .tint(MotifTheme.accent)
                        .disabled(!canChange("stroke-width", on: layer))
                        Text(String(format: "%.1f", strokeWidth))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .frame(width: 28, alignment: .trailing)
                        propertyActionAccessory(layer: layer, propertyKey: "stroke-width", descriptor: swDesc, track: widthTrack)
                    }
                    if let widthTrack {
                        keyframeInlineRow(track: widthTrack, currentValue: swDesc?.currentValue ?? String(strokeWidth))
                    }

                    HStack(spacing: 6) {
                        Picker("端点", selection: Binding(get: { strokeLineCap }, set: {
                            strokeLineCap = $0
                            applyValue($0, key: "stroke-linecap", on: layer)
                        })) {
                            Text("平头").tag("butt")
                            Text("圆头").tag("round")
                            Text("方头").tag("square")
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(!canChange("stroke-linecap", on: layer))

                        Picker("拐角", selection: Binding(get: { strokeLineJoin }, set: {
                            strokeLineJoin = $0
                            applyValue($0, key: "stroke-linejoin", on: layer)
                        })) {
                            Text("尖角").tag("miter")
                            Text("圆角").tag("round")
                            Text("斜角").tag("bevel")
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(!canChange("stroke-linejoin", on: layer))

                        TextField("虚线 e.g. 6,4", text: $strokeDash)
                            .disabled(!canChange("stroke-dasharray", on: layer))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .onSubmit { applyValue(strokeDash.isEmpty ? "none" : strokeDash, key: "stroke-dasharray", on: layer) }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Compositing & Effects

    @ViewBuilder
    private func compositingSection(_ layer: MotifLayer) -> some View {
        let comp = layer.compositing
        let opDesc = descriptor(for: "opacity")
        let opTrack = store.inspectorTrack(for: layer, key: "opacity")
        let opPersistent = opDesc?.capabilities.modify == true || opTrack.map { store.canEditTrack($0) } == true
        let opRuntime = layer.canOperate("opacity") && opDesc?.capabilities.runtime != false

        sectionCard(title: "合成与效果", icon: "square.stack.3d.forward.dottedline") {
            Text(store.previewCompositingOverrides[layer.permanentId] != nil
                 ? "临时预览" : opPersistent ? "透明度可写" : (opRuntime ? "透明度预览" : "待绑定"))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(opPersistent ? MotifTheme.emeraldOK : MotifTheme.amberDirty)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background((opPersistent ? MotifTheme.emeraldOK : MotifTheme.amberDirty).opacity(0.13), in: Capsule())
        } content: {
            // Opacity (mechanism-aware + smooth live drag without bridge spam!)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("不透明度")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Spacer()
                    Text("\(Int(((isDraggingOpacity ? opacityDraft : comp.opacity) * 100).rounded()))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                    propertyActionAccessory(layer: layer, propertyKey: "opacity", descriptor: opDesc, track: opTrack)
                }

                if let opTrack, opTrack.isRealKeyframeTrack {
                    keyframeInlineRow(track: opTrack, currentValue: opDesc?.currentValue ?? String(format: "%.2f", comp.opacity))
                } else if let opDesc, opDesc.animationMechanism == .procedural {
                    expressionInlineCallout(opDesc)
                }
                if canChange("opacity", on: layer) {
                    Slider(
                        value: Binding(
                            get: { isDraggingOpacity ? opacityDraft : comp.opacity },
                            set: { val in
                                guard isCurrentTarget(layer), store.inspectorTrack(for: layer, key: "opacity") == opTrack else { return }
                                opacityDraft = val
                                if opRuntime { store.previewLayerCompositingLive(layerId: layer.id, opacity: val) }
                            }
                        ),
                        in: 0...1,
                        step: 0.01,
                        onEditingChanged: { editing in
                            guard isCurrentTarget(layer), store.inspectorTrack(for: layer, key: "opacity") == opTrack else { return }
                            isDraggingOpacity = editing
                            if !editing {
                                let finalVal = opacityDraft
                                if let opTrack, store.canEditTrack(opTrack) {
                                    applyValue(String(finalVal), key: "opacity", on: layer)
                                } else {
                                    Task {
                                        guard isCurrentTarget(layer), store.inspectorTrack(for: layer, key: "opacity") == opTrack else { return }
                                        await store.updateLayerCompositing(layerId: layer.id, opacity: finalVal)
                                    }
                                }
                            }
                        }
                    )
                    .tint(MotifTheme.accent)
                    .id([layer.runtimeToken, opTrack?.id])
                    .onChange(of: opTrack?.id) { _, _ in isDraggingOpacity = false }
                }
            }

            // Blend Mode
            HStack {
                Text("混合模式")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
                Spacer()
                Picker("混合模式", selection: Binding(
                    get: { comp.blendMode },
                    set: { mode in
                        Task { await store.updateLayerCompositing(layerId: layer.id, blendMode: mode) }
                    }
                )) {
                    ForEach(LayerBlendMode.allCases, id: \.self) { mode in
                        if mode != .passThrough || layer.kind == .group {
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 132)
                .disabled(!canChange("mix-blend-mode", on: layer))
            }

            // ClipPath & Mask (<defs> refs)
            HStack(spacing: 6) {
                Menu {
                    Button("无裁剪") {
                        Task { await store.updateLayerCompositing(layerId: layer.id, clipPathRef: .some(nil)) }
                    }
                    ForEach(store.availableDefsClipPaths, id: \.self) { cid in
                        Button("#\(cid)") {
                            Task { await store.updateLayerCompositing(layerId: layer.id, clipPathRef: .some(cid)) }
                        }
                    }
                } label: {
                    Label(comp.clipPathRef.map { "裁剪 #\($0)" } ?? "裁剪路径", systemImage: "crop")
                        .font(.system(size: 10))
                        .frame(maxWidth: .infinity)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(!canChange("clip-path", on: layer))

                Menu {
                    Button("无蒙版") {
                        Task { await store.updateLayerCompositing(layerId: layer.id, maskRef: .some(nil)) }
                    }
                    ForEach(store.availableDefsMasks, id: \.self) { mid in
                        Button("#\(mid)") {
                            Task { await store.updateLayerCompositing(layerId: layer.id, maskRef: .some(mid)) }
                        }
                    }
                } label: {
                    Label(comp.maskRef.map { "蒙版 #\($0)" } ?? "图层蒙版", systemImage: "circle.lefthalf.filled")
                        .font(.system(size: 10))
                        .frame(maxWidth: .infinity)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(!canChange("mask", on: layer))
            }

            // Granular Locks
            HStack(spacing: 6) {
                Text("锁定")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
                lockChip("位置", active: layer.locks.position) {
                    var next = layer.locks; next.position.toggle()
                    store.setLayerLocks(ids: [layer.id], locks: next)
                }
                lockChip("内容", active: layer.locks.content) {
                    var next = layer.locks; next.content.toggle()
                    store.setLayerLocks(ids: [layer.id], locks: next)
                }
                lockChip("全部", active: layer.locks.all || layer.selfLocked) {
                    var next = layer.locks; next.all.toggle()
                    store.setLayerLocks(ids: [layer.id], locks: next)
                }
                Spacer()
            }
        }
    }

    // MARK: - Section 4: Vector Path & Path Morphing

    @ViewBuilder
    private func vectorPathSection(_ layer: MotifLayer) -> some View {
        let dDesc = descriptor(for: "d")
        let dTrack = store.inspectorTrack(for: layer, key: "d")

        sectionCard(title: "矢量路径", icon: "scribble.variable") {
            HStack(spacing: 5) {
                propertyActionAccessory(layer: layer, propertyKey: "d", descriptor: dDesc, track: dTrack)
                Button(store.vectorEditMode ? "完成编辑" : "编辑锚点") {
                    Task { await store.toggleVectorMode() }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
                .tint(MotifTheme.accent)
                .disabled(!store.vectorEditMode && (!layer.canOperate("d") || dDesc?.capabilities.runtime == false))
            }
        } content: {
            if let dTrack, dTrack.isRealKeyframeTrack {
                if store.vectorSessionID != nil, let path = store.activeVectorPath {
                    keyframeInlineRow(track: dTrack, currentValue: path.toSVGPathData(), valueLabel: "编辑会话")
                } else if let stop = dTrack.stop(at: store.currentTime) {
                    keyframeInlineRow(track: dTrack, currentValue: stop.value.displayString, valueLabel: "本轨关键帧")
                } else {
                    keyframeInlineRow(track: dTrack, currentValue: layer.computedStyles["d"] ?? "", valueLabel: "画面")
                }
            }

            if let banner = store.vectorSessionBanner, store.vectorEditMode {
                Text(banner)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MotifTheme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MotifTheme.accentSoft, in: RoundedRectangle(cornerRadius: 7))
            }

            if store.vectorEditMode, let session = store.vectorSessionID,
               let path = store.activeVectorPath, !path.subpaths.isEmpty {
                let spIdx = min(store.selectedSubpathIndex, path.subpaths.count - 1)
                let sp = path.subpaths[spIdx]
                HStack {
                    Text("子路径 \(spIdx + 1)/\(path.subpaths.count) · \(sp.anchors.count) 锚点 · \(sp.closed ? "闭合" : "开放")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Spacer()
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                    Button(sp.closed ? "断开" : "闭合") { performPathOperation(.toggleClose, session: session, path: path) }
                    Button("加点") { performPathOperation(.insertAnchor, session: session, path: path) }
                    Button("删点") { performPathOperation(.deleteAnchor, session: session, path: path) }
                    Button("平滑/尖角") { performPathOperation(.setAnchorKind, session: session, path: path) }
                    Button("拆分") { performPathOperation(.splitAtAnchor, session: session, path: path) }
                    Button("反转") { performPathOperation(.reverse, session: session, path: path) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else if dDesc?.mechanism == .mathExpression || dDesc?.mechanism == .customFunction, let dDesc {
                expressionInlineCallout(dDesc)
            } else {
                Text("双击画布上的矢量对象或按 A 键直接编辑锚点与贝塞尔手柄。")
                    .font(.system(size: 10))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
        }
    }

    private func performPathOperation(_ operation: VectorPathOperation, session: UUID, path: VectorPath) {
        Task {
            guard store.vectorSessionID == session, store.activeVectorPath == path else { return }
            _ = await store.performPathOperation(operation)
        }
    }

    // MARK: - Section 5: Extra Animated / Source Properties (only when present)

    @ViewBuilder
    private func extraPropertiesSection(_ layer: MotifLayer) -> some View {
        let extras = store.layerProperties.filter {
            guard $0.instanceId == layer.id else { return false }
            if layer.three != nil || layer.semanticRole == .dynamicCollection { return true }
            if layer.isHTML { return !["opacity", "transform"].contains($0.propertyKey) }
            if $0.propertyKey == "stroke-width" && strokeEnabled && canChange("stroke", on: layer) { return false }
            return !corePropertyKeys.contains($0.propertyKey)
        }
        if !extras.isEmpty {
            sectionCard(title: layer.three != nil ? "三维属性 · 旋转以弧度计" : layer.isHTML ? "HTML 样式" : "其它源码属性", icon: "sparkles.rectangle.stack") {
                EmptyView()
            } content: {
                ForEach(extras) { prop in
                    let tr = store.inspectorTrack(for: layer, key: prop.propertyKey)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(prop.propertyKey)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MotifTheme.inkPrimary)
                                .lineLimit(1)
                                .help(prop.propertyKey)
                            Spacer()
                            if tr == nil && !prop.currentValue.isEmpty {
                                Text(prop.currentValue)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MotifTheme.inkSecondary)
                                    .lineLimit(1)
                            }
                            propertyActionAccessory(layer: layer, propertyKey: prop.propertyKey, descriptor: prop, track: tr)
                        }
                        if canChange(prop.propertyKey, on: layer) {
                            PropertyValueField(value: prop.currentValue, key: prop.propertyKey, generation: store.frameGeneration) { newValue in
                                guard store.inspectorTrack(for: layer, key: prop.propertyKey) == tr else { return }
                                applyValue(newValue, key: prop.propertyKey, on: layer)
                            }
                            .id([layer.runtimeToken, tr?.id])
                            if tr == nil && prop.capabilities.runtime && !(prop.capabilities.modify && prop.capabilities.persist) {
                                Text("仅当前帧预览 · 寻帧后恢复")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(MotifTheme.amberDirty)
                            }
                        }
                        if layer.three != nil, let reason = prop.reason, !canChange(prop.propertyKey, on: layer) {
                            Text(reason).font(.caption2).foregroundStyle(.secondary)
                        }
                        if prop.animationMechanism == .procedural, prop.canExpressionWrite {
                            expressionInlineCallout(prop)
                        }
                        if let tr, tr.isRealKeyframeTrack {
                            keyframeInlineRow(track: tr, currentValue: prop.currentValue)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    // MARK: - Section 6: Boolean Operations (Multi-Select)

    @ViewBuilder
    private func booleanSection() -> some View {
        sectionCard(title: "布尔运算", icon: "square.on.square.intersection.dashed") {
            Text("已选 \(store.selectedLayerIds.count) 层")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(MotifTheme.accent)
        } content: {
            HStack(spacing: 5) {
                ForEach(VectorBooleanOp.allCases, id: \.self) { op in
                    let icon: String = switch op {
                    case .unite: "square.on.square"
                    case .subtract: "square.on.square.squareshape.controlhandles"
                    case .intersect: "square.on.square.intersection.dashed"
                    case .exclude: "square.on.square.dashed"
                    }
                    let zh: String = switch op {
                    case .unite: "合并"
                    case .subtract: "减去"
                    case .intersect: "相交"
                    case .exclude: "差集"
                    }
                    Button {
                        Task { _ = await store.performBooleanOperation(op) }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: icon).font(.system(size: 11, weight: .medium))
                            Text(zh).font(.system(size: 9.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(MotifTheme.accent)
                }
            }
            Toggle("保留原始矢量图层", isOn: $store.booleanKeepOriginals)
                .font(.system(size: 10.5))
                .toggleStyle(.checkbox)
        }
    }

    // MARK: - Project Palette / Source Literals (Collapsible)

    @ViewBuilder
    private func projectPaletteSection(defaultCollapsed: Bool) -> some View {
        if !store.literals.isEmpty {
            let expanded = !defaultCollapsed || showProjectPalette
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        showProjectPalette.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Text("工程色板与常量")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MotifTheme.inkPrimary)
                        Spacer()
                        Text("\(store.literals.count)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                }
                .buttonStyle(.plain)

                if expanded {
                    let colors = store.literals.filter { $0.kind == "color" || $0.value.hasPrefix("#") }
                    if !colors.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 6)], spacing: 6) {
                            ForEach(colors.prefix(12)) { prop in
                                Button {
                                    literalDraft = prop.raw
                                    editingLiteral = prop
                                } label: {
                                    VStack(spacing: 2.5) {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(MotifTheme.color(fromHex: prop.value))
                                            .frame(height: 20)
                                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.12), lineWidth: 0.6))
                                        Text(prop.name)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(MotifTheme.inkPrimary)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("点击编辑或定位 \(prop.file)")
                            }
                        }
                    }

                    let numbers = store.literals.filter { !($0.kind == "color" || $0.value.hasPrefix("#")) }
                    if !numbers.isEmpty {
                        VStack(spacing: 4) {
                            ForEach(numbers.prefix(8)) { prop in
                                Button {
                                    literalDraft = prop.raw
                                    editingLiteral = prop
                                } label: {
                                    HStack {
                                        Text(prop.name)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(MotifTheme.inkPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(prop.value)\(prop.unit)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(MotifTheme.accent)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(MotifTheme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.76), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var emptySelectionGuide: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("未选择图层")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MotifTheme.inkPrimary)
            Text("在画布或时间轴中点选对象，检查器将根据每项属性的真实源码机制自动呈现直接控件、关键帧曲线或表达式编辑器。")
                .font(.system(size: 11))
                .foregroundStyle(MotifTheme.inkSecondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Mechanism-Aware Inline Building Blocks

    @ViewBuilder
    private func propertyActionAccessory(
        layer: MotifLayer,
        propertyKey: String,
        descriptor: LayerPropertyDescriptor?,
        track: AnimationTrack?
    ) -> some View {
        let choices = store.tracks(for: layer, key: propertyKey)
        if choices.count > 1 {
            Menu {
                Button("仅预览当前帧") {
                    if isCurrentTarget(layer), track?.id == store.selectedTrackId { store.selectedTrackId = nil }
                }
                ForEach(choices) { candidate in
                    let start = candidate.keyframes.first?.time.seconds ?? 0
                    let end = candidate.keyframes.last?.time.seconds ?? start
                    let index = (choices.firstIndex { $0.id == candidate.id } ?? 0) + 1
                    Button("\(index) · \(candidate.mechanism.rawValue) · \(String(format: "%.2f – %.2fs", start, end))") {
                        guard isCurrentTarget(layer) else { return }
                        Task { await store.selectTimelineTrack(candidate) }
                    }
                }
            } label: {
                if let track, let index = choices.firstIndex(where: { $0.id == track.id }) {
                    Text("轨道 \(index + 1)/\(choices.count)")
                        .font(.system(size: 10))
                } else {
                    Text("选择轨道")
                        .font(.system(size: 10))
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("此属性有多条轨道，未选择时只预览当前帧")
        }
        if let descriptor, let members = descriptor.capabilities.generatorObjects, !members.isEmpty {
            Button {
                guard isCurrentTarget(layer) else { return }
                Task { await store.editGeneratorProperty(descriptor, on: layer) }
            } label: {
                Image(systemName: "square.stack.3d.up")
            }
            .buttonStyle(.borderless)
            .help("修改生成规则 · \(members.count) 个成员")
            .accessibilityLabel("修改生成规则")
        }
        if let desc = descriptor, desc.capabilities.createTrack {
            Button {
                MotionControls.insertFirstKey(desc, in: store)
            } label: {
                Image(systemName: "diamond")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MotifTheme.accent)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("为 \(propertyKey) 添加首帧")
            .help(desc.capabilities.additiveTransform ? "在原始运动上叠加变换关键帧" : "在播放头为 \(propertyKey) 添加首帧")
        }
        if let desc = descriptor, desc.canExpressionWrite && (desc.animationMechanism == .procedural || desc.mechanism == .sharedDefinition) {
            Button {
                store.openExpressionEditor(for: desc)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "function")
                        .font(.system(size: 9, weight: .bold))
                    Text("表达式")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(MotifTheme.amberDirty)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(MotifTheme.amberDirty.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("编辑 \(propertyKey) 的表达式或函数调用")
        } else if choices.isEmpty, track == nil, descriptor?.capabilities.createTrack != true, let loc = descriptor?.sourceLocation {
            Button {
                store.jumpToLocation(loc)
            } label: {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
            .buttonStyle(.plain)
            .help("定位 \(propertyKey) 源码 (\(loc.file):\(loc.line ?? 1))")
        }
    }

    @ViewBuilder
    private func keyframeInlineRow(track: AnimationTrack, currentValue: String, valueLabel: String = "当前") -> some View {
        let insertHint = "在当前播放头 (\(String(format: "%.2fs", store.currentTime))) 插入/更新 \(track.propertyKey) 关键帧"
        let curveHint = "在曲线编辑器中打开 \(track.propertyKey) 关键帧轨道"
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "diamond.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(MotifTheme.color(fromHex: track.colorHex))
                let mechLabel: String = {
                    switch track.mechanism {
                    case .svgSMIL: "SMIL"
                    case .cssKeyframes: "CSS"
                    case .jsKeyframes: "JS"
                    case .threeKeyframes: "3D"
                    case .waapi: "WAAPI"
                    case .procedural: "程序化"
                    }
                }()
                Text("\(mechLabel) 关键帧 · \(track.keyframes.count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if store.canEditTrack(track) {
                    Button("+ 关键帧") {
                        Task { _ = await store.insertKeyframeOnTrack(track) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help(insertHint)
                    .accessibilityHint(Text(insertHint))
                }
                Button("编辑曲线") {
                    store.showTimelineDock = true
                    Task { await store.selectTimelineTrack(track, showCurve: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(MotifTheme.accent)
                .fixedSize()
                .help(curveHint)
                .accessibilityHint(Text(curveHint))
            }
            if !currentValue.isEmpty {
                Text("\(valueLabel)：\(currentValue)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkSecondary)
                    .lineLimit(1)
                    .help(currentValue)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(MotifTheme.accentSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func expressionInlineCallout(_ desc: LayerPropertyDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(desc.expressionText ?? desc.currentValue)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("编辑") {
                    store.openExpressionEditor(for: desc)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(MotifTheme.amberDirty)
            }
            if !desc.confirmedParams.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(desc.confirmedParams.prefix(5)) { param in
                            Button {
                                if let loc = param.sourceLocation {
                                    store.jumpToLocation(loc)
                                } else {
                                    store.openExpressionEditor(for: desc)
                                }
                            } label: {
                                Text("\(param.name)=\(param.rawExpression)")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(MotifTheme.inkPrimary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(MotifTheme.amberDirty.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func restrictedPropertyRow(value: String, reason: String, location: SourceLocation?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("当前值：\(value)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .lineLimit(1)
                Spacer()
                if let loc = location {
                    Button("源码编辑") {
                        store.jumpToLocation(loc)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            Text(reason)
                .font(.system(size: 9.5))
                .foregroundStyle(MotifTheme.inkSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }

    private func sectionCard<Accessory: View, Content: View>(
        title: String,
        icon: String,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MotifTheme.accent)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MotifTheme.inkPrimary)
                Spacer()
                accessory()
            }
            content()
        }
        .padding(10)
        .background(Color.white.opacity(0.80), in: RoundedRectangle(cornerRadius: 12))
    }

    private func compactNumericInput(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(MotifTheme.inkSecondary)
            TextField("0", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func lockChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? .white : MotifTheme.inkSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(active ? MotifTheme.amberDirty : Color.black.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func literalEditPopover(_ prop: EditableLiteralProperty) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(prop.name)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                Spacer()
                Text((prop.file as NSString).lastPathComponent)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
            TextField("源码字面量值", text: $literalDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .onSubmit {
                    guard prop.editable, !prop.confirmShared else { return }
                    let next = literalDraft
                    editingLiteral = nil
                    Task { await store.editLiteral(prop, newRawValue: next) }
                }
            if prop.confirmShared {
                Text("此处修改源码定义，所有引用都可能受影响。")
                    .font(.caption)
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
            HStack {
                Button("定位源码") {
                    editingLiteral = nil
                    store.jumpToLocation(SourceLocation(file: prop.file, start: prop.start, end: prop.end, label: prop.name))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Button(prop.confirmShared ? "应用到所有引用" : "应用") {
                    let next = literalDraft
                    editingLiteral = nil
                    Task { await store.editLiteral(prop, newRawValue: next, scope: prop.confirmShared ? .global : .local) }
                }
                .buttonStyle(.borderedProminent)
                .tint(MotifTheme.accent)
                .controlSize(.small)
                .disabled(!prop.editable)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    // MARK: - Sync & Color Helpers

    private func resetTransformDraft() {
        dxText = "0"
        dyText = "0"
        scaleVal = 1.0
        rotVal = 0.0
    }

    private func syncDraftsFromSelectedLayer() {
        resetTransformDraft()
        guard let layer = store.selectedLayer else { return }
        if !isDraggingOpacity { opacityDraft = layer.compositing.opacity }
        func current(_ key: String) -> String? {
            if let prop = descriptor(for: key), prop.objectPermanentId == layer.permanentId, !prop.currentValue.isEmpty {
                return prop.currentValue
            }
            return layer.computedStyles[key] ?? layer.svgAttrs?[key]
        }
        if let f = current("fill"), !f.isEmpty {
            fillEnabled = f.lowercased() != "none"
            if fillEnabled { fillHex = MotifTheme.paintText(f) }
        } else {
            fillEnabled = true
            fillHex = "#000000"
        }
        if let s = current("stroke"), !s.isEmpty {
            strokeEnabled = s.lowercased() != "none"
            if strokeEnabled { strokeHex = MotifTheme.paintText(s) }
        } else {
            strokeEnabled = false
            strokeHex = "#4E3DC8"
        }
        let width = current("stroke-width") ?? ""
        strokeWidth = Double(width.hasSuffix("px") ? String(width.dropLast(2)) : width) ?? 1
        strokeLineCap = current("stroke-linecap") ?? "butt"
        strokeLineJoin = current("stroke-linejoin") ?? "miter"
        strokeDash = current("stroke-dasharray") ?? ""
    }

    private func canChange(_ key: String, on layer: MotifLayer) -> Bool {
        guard layer.canOperate(key) else { return false }
        if let track = store.inspectorTrack(for: layer, key: key) { return store.canEditTrack(track) }
        if !store.tracks(for: layer, key: key).isEmpty {
            return descriptor(for: key)?.capabilities.runtime ?? store.previewProperties.contains(key)
        }
        guard let cap = descriptor(for: key)?.capabilities else {
            return store.isPreviewMock || store.previewProperties.contains(key)
        }
        return cap.modify || cap.runtime
    }

    private func isCurrentTarget(_ layer: MotifLayer) -> Bool {
        guard store.hasCurrentRuntimeFrame, let selected = store.selectedLayer else { return false }
        return selected.id == layer.id && selected.permanentId == layer.permanentId
            && selected.runtimeToken == layer.runtimeToken
    }

    // Commit only the control that changed. Sending all swatches would overwrite inherited paints.
    private func applyValue(_ value: String, key: String, on layer: MotifLayer) {
        let generation = store.frameGeneration
        let target = store.inspectorTrack(for: layer, key: key)
        Task {
            guard isCurrentTarget(layer), store.frameGeneration == generation,
                  store.inspectorTrack(for: layer, key: key) == target else { return }
            let result = await store.changeProperty(layerId: layer.id, key: key, value: value)
            guard isCurrentTarget(layer), store.frameGeneration == generation else { return }
            if result.previewOnly == true {
                await store.refreshSelectedLayerProperties(forLayerId: layer.id)
            } else if !result.applied {
                syncDraftsFromSelectedLayer()
            }
        }
    }

    private func paintString(from color: Color) -> String {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemPurple
        let r = Int((ns.redComponent * 255).rounded())
        let g = Int((ns.greenComponent * 255).rounded())
        let b = Int((ns.blueComponent * 255).rounded())
        if ns.alphaComponent < 1 {
            return "rgba(\(r), \(g), \(b), \(ns.alphaComponent))"
        }
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }
}

#if DEBUG
#Preview("Inspector · Unified Source-Aware") {
    ZStack {
        MotifTheme.canvasBackdrop
        InspectorPanelView(store: .previewMock())
            .frame(width: 310, height: 680)
            .padding()
    }
    .frame(width: 350, height: 720)
}
#endif

private struct PropertyValueField: View {
    let value: String
    let key: String
    // Invalidate an unsubmitted edit when the binding changes. A playback tick
    // must never recreate an AppKit text field (or register fresh observers).
    let generation: Int
    let apply: (String) -> Void
    @State private var draft: String?

    var body: some View {
        TextField(key, text: Binding(get: { draft ?? value }, set: { draft = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 10.5, design: .monospaced))
            .onSubmit {
                if let draft, draft != value { apply(draft) }
                draft = nil
            }
            .onChange(of: value) { _, _ in draft = nil }
            .onChange(of: generation) { _, _ in draft = nil }
    }
}
