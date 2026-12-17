import MotifCore
import SwiftUI

/// Property-level Expression & Function Editor modal backed by real UTF-16 source ranges,
/// inline validation error display, confirmed parameter quick editing, and source editor escape hatch.
public struct ExpressionEditorView: View {
    @Bindable var store: WorkbenchStore
    public let descriptor: LayerPropertyDescriptor
    @State private var draftExpression: String = ""
    @State private var expectedText: String?
    @State private var isSubmitting: Bool = false
    @State private var confirmShared = false
    @State private var validationError: String? = nil
    @State private var coefficients: [String: String] = [:]
    @State private var manual = false
    @State private var preview: ExpressionCalculation?
    @State private var calculationIssue: String?

    public init(store: WorkbenchStore, descriptor: LayerPropertyDescriptor) {
        self.store = store
        self.descriptor = descriptor
        _draftExpression = State(initialValue: descriptor.expressionText ?? descriptor.currentValue)
        if let loc = descriptor.sourceLocation, let file = store.files[loc.file],
           loc.start >= 0, loc.end >= loc.start, loc.end <= file.utf16.count,
           let range = Range(NSRange(location: loc.start, length: loc.end - loc.start), in: file) {
            _expectedText = State(initialValue: String(file[range]))
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "function")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MotifTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(descriptor.instanceId) · \(descriptor.displayName)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)
                    if let loc = descriptor.sourceLocation {
                        Text("\(loc.file):\(loc.line ?? 1):\(loc.column ?? 1)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                }
                Spacer()
                Text(mechanismBadgeTitle(descriptor.mechanism))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MotifTheme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(MotifTheme.accentSoft, in: Capsule())
            }

            // Live runtime readout & scope warning
            HStack(spacing: 10) {
                Label {
                    Text("当前求值：\(descriptor.currentValue.isEmpty ? "—" : descriptor.currentValue)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MotifTheme.inkPrimary)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(MotifTheme.emeraldOK)
                }
                Spacer()
                if descriptor.scopeKind == .definition || descriptor.scopeKind == .generator {
                    let countSuffix = descriptor.affectedCount.map { " (\($0))" } ?? ""
                    Label(
                        descriptor.scopeKind == .definition ? "共享公共定义\(countSuffix)" : "生成器/循环\(countSuffix)",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MotifTheme.amberDirty)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(MotifTheme.canvasBackdrop, in: RoundedRectangle(cornerRadius: 8))

            if let reason = descriptor.reason {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }

            // Confirmed Parameters
            if let original = descriptor.calculation {
                calculator(original)
            } else if !descriptor.confirmedParams.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已确认调用参数（点击定位源码）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(descriptor.confirmedParams) { param in
                                Button {
                                    if let loc = param.sourceLocation {
                                        store.jumpToLocation(loc)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(param.name)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(MotifTheme.accent)
                                        Text("=")
                                            .foregroundStyle(MotifTheme.inkSecondary)
                                        Text(param.rawExpression)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(MotifTheme.inkPrimary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 7))
                                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(MotifTheme.hairline, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // High-Contrast Solid-White Expression Editor Field
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("源码表达式")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)
                    Spacer()
                    if !descriptor.canExpressionWrite {
                        Text("无法安全自动定位单点区间，请使用源码编辑器修改")
                            .font(.system(size: 10))
                            .foregroundStyle(MotifTheme.amberDirty)
                    }
                }
                TextEditor(text: Binding(get: { draftExpression }, set: { value in
                    draftExpression = value
                    manual = value != descriptor.expressionText
                    coefficients.removeAll()
                    calculationIssue = nil
                    preview = nil
                }))
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 88, maxHeight: 136)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(validationError != nil ? MotifTheme.roseWarn : MotifTheme.hairline, lineWidth: 1)
                    )
                    .disabled(!descriptor.canExpressionWrite)
                    .onChange(of: draftExpression) { _, _ in
                        validationError = nil
                    }
            }

            // Inline Validation Error Banner (inside sheet so user sees syntax feedback immediately!)
            if let err = validationError {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(MotifTheme.roseWarn)
                    Text(err)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MotifTheme.roseWarn)
                        .lineLimit(3)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MotifTheme.roseWarn.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if descriptor.mechanism == .mathExpression || descriptor.mechanism == .customFunction {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(MotifTheme.accent)
                    Text("采样仅供查看，保存时保留原有函数和手动停点。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    if let adjustment = adjustmentTrack {
                        Spacer(minLength: 0)
                        Button("添加位移调整轨") {
                            store.activeExpressionDescriptor = nil
                            MotionControls.insertFirstKey(adjustment, in: store)
                        }
                        .controlSize(.small)
                        .disabled(isSubmitting || draftExpression != descriptor.expressionText || !coefficients.isEmpty)
                        .help("在当前时刻写入一枚零位移停点，原属性表达式继续求值")
                    }
                }
            }

            Divider()

            // Footer Actions
            HStack(spacing: 8) {
                if let loc = descriptor.sourceLocation ?? descriptor.definitionLocation {
                    Button {
                        store.jumpToLocation(loc)
                        store.activeExpressionDescriptor = nil
                    } label: {
                        Label("在源码编辑器打开", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("取消") {
                    store.activeExpressionDescriptor = nil
                }
                .buttonStyle(.bordered)

                if descriptor.canExpressionWrite, let loc = descriptor.sourceLocation {
                    Button {
                        if descriptor.capabilities.confirmShared {
                            confirmShared = true
                        } else {
                            submit(loc, scope: nil)
                        }
                    } label: {
                        Label(isSubmitting ? "校验中…" : "校验并应用", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MotifTheme.accent)
                    .disabled(isSubmitting || draftExpression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (!manual && !coefficients.isEmpty && preview == nil))
                    .confirmationDialog("修改共享表达式？", isPresented: $confirmShared, titleVisibility: .visible) {
                        Button("应用到所有引用") {
                            submit(loc, scope: .global)
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("修改将作用于引用此表达式的所有实例，包含其他时刻的引用。")
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 540)
        .background(Color.white)
    }

    private var adjustmentTrack: LayerPropertyDescriptor? {
        guard ["x", "y", "cx", "cy"].contains(descriptor.propertyKey),
              store.selectedLayerId == descriptor.instanceId else { return nil }
        return store.layerProperties.first {
            $0.instanceId == descriptor.instanceId && $0.propertyKey == "transform" &&
            $0.capabilities.createTrack && $0.capabilities.additiveTransform && $0.capabilities.firstValue == "translate(0 0)"
        }
    }

    @ViewBuilder
    private func calculator(_ original: ExpressionCalculation) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("表达式计算器").font(.system(size: 11, weight: .semibold))
                Spacer()
                if manual || !coefficients.isEmpty {
                    Button("还原原式") {
                        manual = false
                        coefficients.removeAll()
                        draftExpression = descriptor.expressionText ?? ""
                        preview = nil
                        calculationIssue = nil
                    }.buttonStyle(.link).controlSize(.small)
                }
            }
            if !manual && !descriptor.confirmedParams.isEmpty {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 12) {
                        ForEach(descriptor.confirmedParams) { param in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(param.name).font(.caption).foregroundStyle(MotifTheme.inkSecondary)
                                TextField(param.name, text: Binding(
                                    get: { coefficients[param.id] ?? param.rawExpression },
                                    set: { value in
                                        preview = nil
                                        calculationIssue = nil
                                        coefficients[param.id] = value == param.rawExpression ? nil : value
                                        if let expression = descriptor.expression(replacing: coefficients) {
                                            draftExpression = expression
                                        } else { calculationIssue = "请输入有限的十进制数值" }
                                    }))
                                    .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder)
                                    .frame(width: 108).disabled(!descriptor.canExpressionWrite || isSubmitting)
                            }
                        }
                    }.padding(.horizontal, 2).padding(.bottom, 3)
                }
            }
            if let calculationIssue {
                Text(calculationIssue).foregroundStyle(MotifTheme.roseWarn).font(.caption)
            }
            let current = preview ?? original
            HStack {
                if preview != nil {
                    Label("原式", systemImage: "minus").foregroundStyle(MotifTheme.inkSecondary)
                    Label("试算", systemImage: "minus").foregroundStyle(MotifTheme.accent)
                    Text("只读采样")
                } else {
                    Text("原式采样 · 只读")
                }
                Spacer()
                Text(String(format: "%.3f s  ·  %.9g", current.time, current.value)).monospacedDigit()
            }.font(.caption).foregroundStyle(MotifTheme.inkSecondary)
            ExpressionPlot(original: original, preview: preview)
        }
        .task(id: coefficients) {
            guard !manual, !coefficients.isEmpty, let expected = descriptor.expressionText,
                  descriptor.expression(replacing: coefficients) != nil, let client = store.frameSource else { return }
            do {
                try await Task.sleep(for: .milliseconds(90))
                let calculation = try await client.calculateExpression(layerId: descriptor.instanceId,
                    propertyKey: descriptor.propertyKey, expected: expected, values: coefficients.compactMapValues(Double.init))
                guard !Task.isCancelled, store.frameSource === client else { return }
                preview = calculation
            } catch {
                if !Task.isCancelled { calculationIssue = error.localizedDescription }
            }
        }
    }

    private func submit(_ location: SourceLocation, scope: EditScopeChoice?) {
        isSubmitting = true
        validationError = nil
        let value = draftExpression
        Task {
            defer { isSubmitting = false }
            let result = await store.editPropertyExpression(
                file: location.file, start: location.start, end: location.end,
                replacement: value, layerId: descriptor.instanceId,
                propertyKey: descriptor.propertyKey, scope: scope, expected: expectedText,
                permanentId: descriptor.objectPermanentId
            )
            if result?.applied != true && !store.isPreviewMock {
                validationError = result?.editResult.reason ?? "校验未通过，已保持原源码不变"
            }
        }
    }

    private func mechanismBadgeTitle(_ kind: PropertyGenerationKind) -> String {
        switch kind {
        case .staticLiteral: "静态字面量"
        case .realKeyframes: "真实关键帧"
        case .mathExpression: "数学表达式"
        case .customFunction: "自定义函数"
        case .generatorOrLoop: "生成器 / 循环"
        case .sharedDefinition: "共享公共定义"
        case .mixedOrOpaque: "混合 / 源码定位"
        }
    }
}

private struct ExpressionPlot: View {
    let original: ExpressionCalculation
    let preview: ExpressionCalculation?

    var body: some View {
        let all = original.samples + (preview?.samples ?? [])
        let minimum = all.min() ?? 0, maximum = all.max() ?? 0
        VStack(spacing: 2) {
            Canvas { context, size in
                let span = maximum - minimum
                guard span.isFinite, original.end > original.start else { return }
                func stroke(_ values: [Double], color: Color) {
                    guard values.count > 1 else { return }
                    var path = Path()
                    for (i, value) in values.enumerated() {
                        let x = Double(i) * size.width / Double(values.count - 1)
                        let y = span > 0 ? (maximum - value) / span : 0.5
                        let point = CGPoint(x: x, y: 5 + (size.height - 10) * y)
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    context.stroke(path, with: .color(color), lineWidth: 1.5)
                }
                stroke(original.samples, color: preview == nil ? MotifTheme.accent : MotifTheme.inkSecondary.opacity(0.45))
                if let preview { stroke(preview.samples, color: MotifTheme.accent) }
                let x = size.width * (original.time - original.start) / (original.end - original.start)
                context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(MotifTheme.inkSecondary.opacity(0.6)))
            }
            .frame(height: 64).background(MotifTheme.canvasBackdrop, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Text(String(format: "%.3g s", original.start))
                Spacer()
                Text(String(format: "采样值  %.6g – %.6g", minimum, maximum))
                Spacer()
                Text(String(format: "%.3g s", original.end))
            }.font(.caption2.monospacedDigit()).foregroundStyle(MotifTheme.inkSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview("Expression Editor · Math Expression") {
    let store = WorkbenchStore.previewMock()
    let desc = LayerPropertyDescriptor(
        objectPermanentId: "perm-orb",
        instanceId: "v02-orb",
        propertyKey: "opacity",
        displayName: "不透明度 (opacity)",
        category: "外观与合成",
        mechanism: .mathExpression,
        animationMechanism: .procedural,
        valueType: "scalar",
        currentValue: "0.78",
        expressionText: "0.35 + 0.65 * Math.sin(t * 2.4)",
        confirmedParams: [
            PropertyParamBinding(id: "p0", name: "amp", rawExpression: "0.65", evaluatedValue: "0.65", editableLiteral: true),
            PropertyParamBinding(id: "p1", name: "freq", rawExpression: "2.4", evaluatedValue: "2.4", editableLiteral: true)
        ],
        sourceLocation: SourceLocation(file: "src/scene.js", start: 120, end: 151, line: 12, column: 24),
        scopeKind: .instance,
        affectedInstances: ["v02-orb"],
        canDirectWrite: false,
        canExpressionWrite: true,
        reason: "由动态时间/数学表达式驱动，已保留原始表达式并开放表达式编辑器"
    )
    ExpressionEditorView(store: store, descriptor: desc)
}
#endif
