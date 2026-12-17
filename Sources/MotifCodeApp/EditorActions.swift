import AppKit
import AVFoundation
import Foundation
import ImageIO
import MotifCore
import UniformTypeIdentifiers

public enum VectorPathOperation: String, Sendable {
    case toggleClose, close, open, insertAnchor, deleteAnchor, setAnchorKind
    case splitAtAnchor, splitSegment, joinSubpaths, reverse
}

/// Geometry is computed without changing selection. A rejected operand cannot
/// redirect a subsequent action that legitimately uses the current selection.
struct VectorEditIntent {
    enum Action {
        case move(delta: VectorPoint2D, local: Bool)
        case handle(outgoing: Bool, point: VectorPoint2D, breakSymmetry: Bool, local: Bool)
        case path(VectorPathOperation, segment: Int?, t: Double, second: Int?, kind: VectorAnchorKind?)
    }

    struct Proposal {
        let path: VectorPath
        let subpath: Int
        let anchor: Int
    }

    let action: Action
    let subpath: Int
    let anchor: Int

    func resolve(_ current: VectorPath, matrix: AffineMatrix2D?) -> Proposal? {
        guard current.subpaths.indices.contains(subpath) else { return nil }
        let updated: VectorPath
        switch action {
        case let .move(delta, local):
            guard local || matrix?.inverted() != nil, delta.x.isFinite, delta.y.isFinite else { return nil }
            let p = local ? delta : VectorPathEngine.unprojectStageDeltaToLocal(delta, worldMatrix: matrix)
            updated = VectorPathEngine.moveAnchor(in: current, subpath: subpath, anchor: anchor, dx: p.x, dy: p.y)
        case let .handle(outgoing, point, breakSymmetry, local):
            guard local || matrix?.inverted() != nil, point.x.isFinite, point.y.isFinite else { return nil }
            let p = local ? point : VectorPathEngine.unprojectStagePointToLocal(point, worldMatrix: matrix)
            updated = VectorPathEngine.moveHandle(in: current, subpath: subpath, anchor: anchor,
                                                  isOutgoing: outgoing, to: p, breakSymmetry: breakSymmetry)
        case let .path(op, segment, t, second, kind):
            guard (0...1).contains(t) else { return nil }
            return pathChange(current, op: op, segmentIndex: segment, t: t, secondSubpath: second, kind: kind)
        }
        guard updated != current else { return nil }
        return Proposal(path: updated, subpath: subpath, anchor: anchor)
    }

    private func pathChange(_ current: VectorPath, op: VectorPathOperation, segmentIndex: Int?,
                            t: Double, secondSubpath: Int?, kind: VectorAnchorKind?) -> Proposal? {
        let spIdx = subpath, aIdx = anchor
        let segIdx = segmentIndex ?? aIdx
        let updated: VectorPath
        var nextSubpath = spIdx, nextAnchor = aIdx
        switch op {
        case .toggleClose:
            let isClosed = current.subpaths[spIdx].closed
            updated = VectorPathEngine.setClosed(in: current, subpath: spIdx, closed: !isClosed)
        case .close:
            updated = VectorPathEngine.setClosed(in: current, subpath: spIdx, closed: true)
        case .open:
            updated = VectorPathEngine.setClosed(in: current, subpath: spIdx, closed: false)
        case .insertAnchor:
            updated = VectorPathEngine.insertAnchor(in: current, subpath: spIdx, segmentIndex: segIdx, t: t)
            guard updated != current else { return nil }
            nextAnchor = segIdx + 1
        case .deleteAnchor:
            updated = VectorPathEngine.deleteAnchor(in: current, subpath: spIdx, anchor: aIdx)
        case .setAnchorKind:
            guard current.subpaths[spIdx].anchors.indices.contains(aIdx) else { return nil }
            let nextKind: VectorAnchorKind = kind ?? {
                let cur = current.subpaths[spIdx].anchors[aIdx].kind
                return cur == .corner ? .smooth : .corner
            }()
            updated = VectorPathEngine.setAnchorKind(in: current, subpath: spIdx, anchor: aIdx, kind: nextKind)
        case .splitAtAnchor:
            updated = VectorPathEngine.splitPath(in: current, subpath: spIdx, atAnchor: aIdx)
        case .splitSegment:
            updated = VectorPathEngine.splitPath(in: current, subpath: spIdx, segmentIndex: segIdx, t: t)
        case .joinSubpaths:
            let second = secondSubpath ?? (current.subpaths.count > 1 ? ((spIdx + 1) % current.subpaths.count) : spIdx)
            updated = VectorPathEngine.joinSubpaths(
                in: current,
                firstSubpath: spIdx,
                firstAtEnd: true,
                secondSubpath: second,
                secondAtEnd: false,
                mergeTolerance: 12.0
            )
            nextSubpath = min(spIdx, max(0, updated.subpaths.count - 1))
        case .reverse:
            updated = VectorPathEngine.reverseSubpath(in: current, subpath: spIdx)
        }
        guard updated != current, updated.subpaths.indices.contains(nextSubpath) else { return nil }
        return Proposal(path: updated, subpath: nextSubpath, anchor: nextAnchor)
    }
}

protocol EditorReceipt: Sendable {
    var applied: Bool { get }
    var change: any DraftChange { get }
}

extension EditorReceipt where Self: DraftChange {
    var change: any DraftChange { self }
}

protocol PatchedSourceReceipt: EditorReceipt {
    var editResult: BridgeEditResult { get }
}

extension PatchedSourceReceipt {
    var change: any DraftChange { editResult }
}

extension BridgeEditResult: EditorReceipt {}
extension BridgeUndoRedoResult: EditorReceipt {}
extension ExpressionEditResponse: PatchedSourceReceipt {}
extension AnimationKeyframeEditResponse: PatchedSourceReceipt {}
extension AssetImportResponse: PatchedSourceReceipt {}
extension ShotReorderResponse: PatchedSourceReceipt {}
extension BridgeRevertFileResult: EditorReceipt, DraftChange {
    var applied: Bool { reverted }
}
extension BridgeSetFileResult: EditorReceipt, DraftChange {
    var applied: Bool { unchanged != true }
}

/// Keep the current player and the previous selection untouched until the
/// candidate has been accepted. A rejected or cancelled import drops its file.
@MainActor
final class StagedAudio {
    let path: String
    let url: URL
    let player: AVAudioPlayer

    init(path: String, data: Data) throws {
        self.path = path
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("motif-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        url = directory.appendingPathComponent((path as NSString).lastPathComponent)
        do {
            try data.write(to: url, options: .atomic)
            player = try AVAudioPlayer(contentsOf: url)
            guard player.duration.isFinite, player.duration > 0, player.prepareToPlay() else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw SourceBridgeError.remote(code: "AUDIO_IMPORT", message: "无法准备音频 \(path) · \(error.localizedDescription)")
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

@MainActor
final class EditorActions {
    private(set) var busy = false
    private var proposedAudio: StagedAudio?
    private var discardingInput: (file: String, text: String?)?

    func discardIsCurrent(_ draft: ProjectDraft) -> Bool {
        guard let (file, original) = discardingInput else { return true }
        let current = draft.pendingText(for: file)
        guard let original, let current else { return original == nil && current == nil }
        return original.utf8.elementsEqual(current.utf8)
    }
    // The validator sees a private candidate. Publish its clock only once the
    // transaction manager has accepted this exact version.
    var proposedPlayback: (version: BridgeWorkspaceVersion, duration: Double, requests: DocumentRequests)?

    func validateMedia(in candidate: BridgeSaveCandidate) async throws {
        guard let plan = candidate.validation else { return }
        let added = Set(candidate.pendingAssets.keys).subtracting(plan.baseAssets)
        if plan.operation == "asset.importAudio" {
            guard busy, added.count == 1, let path = added.first, let bytes = candidate.pendingAssets[path] else {
                throw SourceBridgeError.invalidResponse
            }
            proposedAudio = try StagedAudio(path: path, data: bytes)
        } else if ["asset.importImage", "vector.importSVG", "asset.add", "asset.place"].contains(plan.operation) {
            for path in added {
                let ext = (path as NSString).pathExtension.lowercased()
                if ["aif", "aiff", "wav", "mp3", "m4a", "flac", "aac", "ogg", "opus"].contains(ext) {
                    guard let data = candidate.pendingAssets[path] else { throw SourceBridgeError.invalidResponse }
                    _ = try StagedAudio(path: path, data: data)
                    continue
                }
                if ["mp4", "m4v", "mov", "webm"].contains(ext) {
                    guard let data = candidate.pendingAssets[path] else { throw SourceBridgeError.invalidResponse }
                    try await validateVideo(path, data: data)
                    continue
                }
                if ["bin", "gltf", "glb", "woff", "woff2", "ttf", "otf", "json", "vtt", "lrc"].contains(ext) { continue }
                guard let bytes = candidate.pendingAssets[path],
                      let image = CGImageSourceCreateWithData(bytes as CFData, nil),
                      CGImageSourceGetStatus(image) == .statusComplete,
                      CGImageSourceCreateThumbnailAtIndex(image, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 64
                      ] as CFDictionary) != nil else {
                    throw SourceBridgeError.remote(code: "IMAGE_IMPORT", message: "无法解码图像 \(path)")
                }
            }
        }
    }

    private func validateVideo(_ path: String, data: Data) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "motif-\(UUID().uuidString)")
            .appendingPathExtension((path as NSString).pathExtension)
        try data.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw SourceBridgeError.remote(code: "VIDEO_IMPORT", message: "无法解码视频 \(path)")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 160, height: 90)
        _ = try await generator.image(at: .zero)
    }

    // A save, disk adoption and entry switch publish workspace versions too.
    // Keep newly typed text queued until the active publication is complete.
    func begin() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    func end(_ store: WorkbenchStore) {
        proposedAudio = nil
        discardingInput = nil
        proposedPlayback = nil
        busy = false
        store.startSourceWriter()
    }

    // Resolve the complete request before updating focus or executing a preview.
    // UI selection is unordered. Explicit operands retain their order (e.g. subtraction).
    func resolve(_ ids: [String]?, in store: WorkbenchStore, key: String) -> [MotifLayer]? {
        func reject(_ message: String) -> [MotifLayer]? {
            store.statusMessage = message
            return nil
        }
        guard !busy else { return reject("正在处理上一次编辑，请稍后再试") }
        guard store.hasCurrentRuntimeFrame else { return reject("当前画面尚未就绪，请暂停并等待更新") }
        let requested = ids ?? Array(store.selectedLayerIds)
        guard !requested.isEmpty else { return reject("请先选择图层") }
        var targets: [MotifLayer] = []
        var owners = Set<String>()
        for alias in requested {
            guard !alias.isEmpty, let layer = store.findLayer(id: alias, in: store.layers) else {
                return reject("当前画面无法唯一定位图层「\(alias)」，请重新选择")
            }
            guard owners.insert(layer.permanentId).inserted else {
                return reject("重复选择了同一图层「\(layer.id)」")
            }
            if !store.isPreviewMock {
                guard !layer.isLocked(for: key) else { return reject("图层「\(layer.id)」或其父级已锁定") }
                guard key != "children" || !layer.hasLockedDescendant else {
                    return reject("图层「\(layer.id)」包含已锁定的子图层")
                }
                guard layer.runtimeOperable, let path = layer.elementPath else {
                    return reject("图层「\(layer.id)」已隐藏或不在当前画面")
                }
                if let other = targets.first(where: { item in
                    guard let existing = item.elementPath else { return false }
                    return path.starts(with: existing) || existing.starts(with: path)
                }) {
                    return reject("不能同时选择祖先和后代图层「\(other.id)」与「\(layer.id)」")
                }
            }
            targets.append(layer)
        }
        if ids == nil {
            targets.sort { ($0.elementPath ?? []).lexicographicallyPrecedes($1.elementPath ?? []) }
        }
        return targets
    }

    func perform<T: EditorReceipt>(_ store: WorkbenchStore, on client: SourceBridgeClient,
                                    input: (file: String, text: String)? = nil, discarding: String? = nil,
                                    _ submit: () async throws -> T) async throws -> T {
        guard store.bridge === client, let version = store.draft.version,
              input != nil || discarding != nil || store.draft.textQueue.isEmpty, begin() else {
            throw SourceBridgeError.remote(code: "SAVE_BUSY", message: "请等待当前编辑完成或处理未接受的输入")
        }
        defer { end(store) }
        if let file = discarding { discardingInput = (file, store.draft.pendingText(for: file)) }
        let reply = try await submit()
        guard store.bridge === client, store.draft.version == version else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "操作期间工作区已更换")
        }
        guard reply.applied || input != nil else { return reply }
        let change = reply.change
        guard let snapshot = change.snapshot, version.documentId == snapshot.documentId,
              snapshot.epoch > version.epoch || (input != nil || discarding != nil) && version == snapshot.version else {
            throw SourceBridgeError.invalidResponse
        }
        if let input {
            guard snapshot.files[input.file]?.utf8.elementsEqual(input.text.utf8) == true else {
                throw SourceBridgeError.invalidResponse
            }
            store.draft.acceptText(input.text, for: input.file, snapshot: snapshot)
        } else {
            guard store.draft.adopt(snapshot) else { throw SourceBridgeError.invalidResponse }
            // A keystroke may also land between the final validation and the
            // Node receipt. Publish the receipt, but retain the newer text.
            if let file = discarding, discardIsCurrent(store.draft) { store.draft.dropInput(for: file) }
        }
        store.reconcileSourceTabs()
        if reply.applied {
            if let measured = proposedPlayback, measured.version == snapshot.version {
                store.acceptDuration(measured.duration)
                store.draft.validatedRequests = measured.requests
            }
            store.applyProjectAnalysis(change.model, graph: change.sourceGraph, issue: change.error)
            store.errorBanner = change.error?.message
            if let proposedAudio {
                store.draft.priorAudio[proposedAudio.path] = store.audioSelection
                store.installAudio(proposedAudio)
            }
            // The text writer coalesces stage reloads when several keystrokes arrive together.
            if input == nil && store.autoUpdate && change.error == nil { store.stageVersion += 1 }
        }
        return reply
    }
}

extension WorkbenchStore {
    func replaceSource(file: String, text: String, expectedVersion: String) async throws {
        guard let bridge, let previous = draft.files[file], let revision = draft.revision,
              draft.textQueue.isEmpty, draft.sourceVersion(for: file) == expectedVersion else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "源码已更新或仍有手写输入，请重新读取后再编辑")
        }
        _ = try await editorActions.perform(self, on: bridge) {
            try await bridge.setFile(file: file, text: text, expectedRevision: revision, expectedText: previous)
        }
    }

    public func refreshSelectedLayerProperties(forLayerId explicitLayerId: String? = nil) async {
        guard !isPreviewMock else { return }
        let bridge = self.bridge
        guard let targetId = explicitLayerId ?? selectedLayerId else {
            self.layerProperties = []
            return
        }
        let time = currentTime, version = stageVersion, generation = frameGeneration
        let props = await inspectPropertyPlans(forLayerId: targetId)
        guard generation == frameGeneration, selectedLayerId == targetId, time == currentTime, version == stageVersion, self.bridge === bridge else { return }
        layerProperties = props
    }

    public func inspectLayerProperties(forLayerId targetId: String) async -> [LayerPropertyDescriptor] {
        let plans = await inspectPropertyPlans(forLayerId: targetId)
        return findLayer(id: targetId, in: layers)?.applyingLocks(to: plans) ?? []
    }

    // Even if the source parser or its process is unavailable, the WebKit
    // runtime reports its own previewable keys. It cannot grant persistence.
    func previewDescriptors(for layer: MotifLayer) -> [LayerPropertyDescriptor] {
        guard layer.runtimeToken != nil, hasCurrentRuntimeFrame else { return [] }
        return previewProperties.sorted().compactMap { key in
            guard let value = layer.computedStyles[key] ?? layer.svgAttrs?[key] else { return nil }
            var plan = LayerPropertyDescriptor(
                objectPermanentId: layer.permanentId, instanceId: layer.id, propertyKey: key,
                currentValue: value, reason: "当前画面尚无有效的源码绑定，仅支持运行时预览"
            )
            plan.capabilities.runtime = layer.runtimeOperable
            return plan
        }
    }

    private func inspectPropertyPlans(forLayerId targetId: String) async -> [LayerPropertyDescriptor] {
        guard let layer = findLayer(id: targetId, in: layers) else { return [] }
        guard let bridge = frameSource else { return previewDescriptors(for: layer) }
        let generation = frameGeneration
        let style = await onStageReadLayerStyle?(layer.id, layer.runtimeToken)
        guard generation == frameGeneration, self.bridge === bridge else { return [] }
        do {
            let res = try await bridge.inspectProperties(
                layerId: layer.id, svgAttrs: style?.attrs ?? layer.svgAttrs ?? [:],
                computedStyles: style?.computed ?? layer.computedStyles, elementPath: layer.elementPath,
                semanticRole: layer.semanticRole.rawValue, layerKind: layer.kind.rawValue,
                dynamicCount: layer.dynamicCount, mapping: layer.mapping
            )
            guard generation == frameGeneration, self.bridge === bridge else { return [] }
            return res.properties
        } catch {
            recordDiagnostic(level: "warn", source: "property", message: error.localizedDescription)
            return generation == frameGeneration ? previewDescriptors(for: layer) : []
        }
    }

    func previewProperties(_ values: [String: String], on layer: MotifLayer, generation: Int,
                           decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
        func isBound() -> Bool {
            guard frameGeneration == generation, hasCurrentRuntimeFrame,
                  let current = findLayer(id: layer.permanentId, in: layers) else { return false }
            return current.permanentId == layer.permanentId && current.runtimeToken == layer.runtimeToken && values.keys.allSatisfy { current.canOperate($0) }
        }
        let stale = BridgeEditResult(applied: false, reason: "当前目标已失效")
        guard isBound(), let token = layer.runtimeToken else { return stale }
        let shown = await onStagePreviewProperties?(token, values) == true
        guard isBound() else { return stale }
        statusMessage = shown ? "仅当前帧预览 · 未写入草稿，寻帧后恢复" : "无法验证属性或当前目标，未应用预览"
        return BridgeEditResult(applied: false, reason: statusMessage, previewOnly: shown, decision: decision)
    }

    @discardableResult
    func inspectPropertyEdit(layer: MotifLayer, key: String, value: String, target: PropertyTrackTarget,
                             scope: EditScopeChoice?) async throws -> BridgeOperationOption {
        guard let client = frameSource, layer.canOperate(key) else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "目标已失效或锁定")
        }
        let track = inspectorTrack(for: layer, key: key, target: target)
        if case .requested(.some) = target, track == nil {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "指定轨道不存在或不属于当前属性")
        }
        let method: String
        var params: [String: MotifJSONValue]
        if let track {
            method = "animation.editKeyframe"
            params = keyframeIntent(action: "upsert", layer: layer, key: key, track: track, mechanism: track.mechanism,
                                    time: currentTime, value: value, valueType: track.valueType, insert: true)
        } else {
            method = "property.set"
            params = ["layerId": .string(layer.id), "key": .string(key), "value": .string(value)]
        }
        if let scope, track == nil || scope == .generator || scope == .global && track?.shared == true {
            params["scope"] = .string(scope.rawValue)
        }
        return try await client.inspectOperation(method, params: params)
    }

    func editGeneratorProperty(_ property: LayerPropertyDescriptor, on layer: MotifLayer) async {
        guard let members = property.capabilities.generatorObjects, !members.isEmpty else { return }
        let generation = frameGeneration
        let alert = NSAlert()
        alert.messageText = "修改生成规则中的 \(property.displayName)"
        alert.informativeText = "将同时修改此规则生成的 \(members.count) 个成员。若只改当前成员，请取消并使用普通属性输入框。\n" +
            members.joined(separator: "、")
        let input = NSTextField(string: property.currentValue)
        input.frame.size = NSSize(width: 340, height: 24)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "应用到生成规则")
        guard alert.runModal() == .alertSecondButtonReturn, input.stringValue != property.currentValue else { return }
        do {
            let key = property.propertyKey
            let value = input.stringValue
            let option = try await inspectPropertyEdit(layer: layer, key: key, value: value, target: .requested(nil), scope: .generator)
            guard option.ok, generation == frameGeneration, selectedLayer?.runtimeToken == layer.runtimeToken,
                  option.scopeInfo?.affectedObjects == members else {
                statusMessage = option.reason ?? "生成成员已变化，请重新检查目标"
                return
            }
            _ = await changeProperty(layerId: layer.id, key: key, value: value, confirmShared: true,
                                     target: .requested(nil), scope: .generator, reviewed: option.digest)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func setProperty(layerId: String, key: String, value: String, confirmShared: Bool? = nil) async -> Bool {
        await changeProperty(layerId: layerId, key: key, value: value, confirmShared: confirmShared).applied
    }

    @discardableResult
    func changeProperty(layerId: String, key: String, value: String, confirmShared: Bool? = nil,
                        target: PropertyTrackTarget = .inspector, scope: EditScopeChoice? = nil,
                        reviewed: String? = nil) async -> BridgeEditResult {
        let stale = BridgeEditResult(applied: false, reason: "当前目标已失效")
        guard !editorActions.busy, hasCurrentRuntimeFrame, let layer = findLayer(id: layerId, in: layers), layer.canOperate(key) else { return stale }
        let generation = frameGeneration
        let track = inspectorTrack(for: layer, key: key, target: target)
        if key == "opacity", !(await finishOpacityDrag(for: layer)) { return stale }
        guard generation == frameGeneration, hasCurrentRuntimeFrame,
              let live = findLayer(id: layer.permanentId, in: layers), live.permanentId == layer.permanentId,
              live.runtimeToken == layer.runtimeToken, live.canOperate(key),
              inspectorTrack(for: live, key: key, target: target) == track else { return stale }
        if case .requested(.some) = target, track == nil {
            return BridgeEditResult(applied: false, reason: "指定轨道不存在或不属于当前属性")
        }
        func preview(_ decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
            await previewProperties([key: value], on: layer, generation: generation, decision: decision)
        }
        guard let bridge = frameSource else {
            if reviewed != nil { return stale }
            return await preview()
        }
        do {
            if let track {
                guard scope != .generator else {
                    return BridgeEditResult(applied: false, reason: "此动画不支持生成规则写回")
                }
                guard canEditTrack(track) else {
                    statusMessage = "请先选定可编辑的属性轨道"
                    return BridgeEditResult(applied: false, reason: statusMessage)
                }
                let result = await editAnimationKeyframe(action: "upsert", layerId: layer.id, propertyKey: key, mechanism: track.mechanism,
                                                   time: currentTime, value: value, valueType: track.valueType, confirmShared: confirmShared, expectedTrack: track, reviewed: reviewed)
                return result.receipt
            }
            if !tracks(for: live, key: key).isEmpty {
                guard previewProperties.contains(key) else {
                    return BridgeEditResult(applied: false, reason: "请先选定此属性的目标轨道")
                }
                let option = try await inspectPropertyEdit(layer: live, key: key, value: value, target: target, scope: scope)
                guard reviewed == nil || reviewed == option.digest else { return stale }
                guard option.previewOnly, option.needsScopeConfirmation != true else {
                    return BridgeEditResult(applied: false, reason: option.reason ?? "请先选定此属性的目标轨道", decision: option)
                }
                if key == "opacity", let opacity = Double(value), (0...1).contains(opacity) {
                    var composition = live.compositing
                    composition.opacity = opacity
                    return await previewCompositing(composition, on: live, keys: [key], generation: generation, decision: option)
                }
                return await preview(option)
            }
            let result = try await editorActions.perform(self, on: bridge) {
                try await bridge.setProperty(layerId: layer.id, key: key, value: value, scope: scope, reviewed: reviewed)
            }
            guard self.bridge === bridge else { return BridgeEditResult(applied: false, reason: "当前目标已失效") }
            if result.needsScopeConfirmation == true {
                if confirmShared == nil {
                    requestScope(for: result, layer: layer, action: .property(key, value))
                    if layer.bindingOrigin?.reusedMarkup == true { _ = await preview() }
                }
                return result
            }
            if result.previewOnly == true { return await preview(result.decision) }
            handleLayerBridgeResult(result, successMessage: "已修改草稿 · " + key)
            return result
        } catch {
            errorBanner = error.localizedDescription
            return BridgeEditResult(applied: false, reason: error.localizedDescription)
        }
    }

    public func openExpressionEditor(for descriptor: LayerPropertyDescriptor) {
        activeExpressionDescriptor = descriptor
        if let loc = descriptor.sourceLocation {
            jumpToLocation(loc)
        }
    }

    @discardableResult
    public func editPropertyExpression(
        file: String,
        start: Int,
        end: Int,
        replacement: String,
        layerId: String,
        propertyKey: String,
        scope: EditScopeChoice? = nil,
        expected: String? = nil,
        permanentId: String? = nil
    ) async -> ExpressionEditResponse? {
        if isPreviewMock {
            statusMessage = "已更新表达式 \(propertyKey)（预览模拟）"
            activeExpressionDescriptor = nil
            return nil
        }
        guard let bridge = frameSource, let layer = findLayer(id: layerId, in: layers),
              layer.canOperate(propertyKey), permanentId == nil || permanentId == layer.permanentId,
              let text = files[file], start >= 0, end >= start, end <= text.utf16.count,
              let range = Range(NSRange(location: start, length: end - start), in: text),
              expected == nil || text[range].utf8.elementsEqual((expected ?? "").utf8) else {
            statusMessage = "此属性已锁定或表达式来源已变化"
            return nil
        }
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.editExpression(
                    file: file,
                    start: start,
                    end: end,
                    replacement: replacement,
                    layerId: layer.id,
                    propertyKey: propertyKey,
                    scope: scope, permanentId: layer.permanentId, expected: String(text[range])
                )
            }
            guard self.bridge === bridge else { return nil }
            if res.applied {
                activeExpressionDescriptor = nil
                statusMessage = "已安全更新表达式 \(layerId).\(propertyKey)"
                recordDiagnostic(level: "info", source: "expression", message: "更新表达式 \(layerId).\(propertyKey)")
            } else {
                // Cleanly rolled back or rejected without corrupting source syntax:
                // keep sourceSyntaxError nil so subsequent saves of valid source are NEVER blocked!
                let reason = res.editResult.reason ?? "表达式修改未生效"
                errorBanner = reason
                statusMessage = reason
            }
            return res
        } catch {
            errorBanner = error.localizedDescription
            return nil
        }
    }

    // MARK: - PNG / JPG Image & BGM Audio Import (Never Mutates Source Files)

    public func importImageFilePanel() {
        let panel = NSOpenPanel()
        panel.title = "导入图像资源（PNG / JPG）"
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await importImageAsset(sourcePath: url.path)
        }
    }

    @discardableResult
    public func importImageAsset(
        sourcePath: String,
        x: Double? = nil,
        y: Double? = nil,
        width: Double = 0,
        height: Double = 0,
        label: String? = nil,
        parentGroupId: String? = nil
    ) async -> AssetImportResponse {
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.isReadableFile(atPath: srcURL.path) else {
            let msg = "无法读取图像源文件：\(sourcePath)"
            errorBanner = msg
            return AssetImportResponse(BridgeEditResult(applied: false, reason: msg))
        }
        if isPreviewMock {
            statusMessage = "已导入图像 \(srcURL.lastPathComponent)（预览模拟）"
            return AssetImportResponse(BridgeEditResult(applied: true, layerId: "img-preview"), assetPath: "assets/\(srcURL.lastPathComponent)")
        }
        guard let bridge else { return AssetImportResponse(BridgeEditResult(applied: false, reason: "未打开工程")) }
        guard let target = insertionTarget(parentId: parentGroupId),
              width.isFinite, height.isFinite, width >= 0, height >= 0,
              let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Double, let h = info[kCGImagePropertyPixelHeight] as? Double,
              w > 0, h > 0 else {
            let message = "无法读取图像尺寸或确认父层坐标"
            errorBanner = message
            return AssetImportResponse(BridgeEditResult(applied: false, reason: message))
        }
        let rotated = (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let (nw, nh) = rotated ? (h, w) : (w, h)
        let scale = width > 0 ? width / nw : height > 0 ? height / nh :
            min(1, stageViewBox.w * 0.8 / nw, stageViewBox.h * 0.8 / nh)
        let box = stageViewBox.insertionRect(x: x, y: y, width: width > 0 ? width : nw * scale,
                                             height: height > 0 ? height : nh * scale)
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.importImageAsset(
                    sourcePath: srcURL.path, x: box.x, y: box.y, width: box.width, height: box.height,
                    label: label ?? srcURL.lastPathComponent, parentGroupId: target.parent?.id,
                    sourceOrigin: sourceOrigin(for: target.parent?.id), layerId: nextUniqueLayerId(prefix: "image"),
                    transform: target.local == .identity ? nil : SVGImportEngine.matrixString(target.local)
                )
            }
            guard self.bridge === bridge else { return AssetImportResponse(BridgeEditResult(applied: false, reason: "工程已更换")) }
            if res.applied, let assetPath = res.assetPath, res.editResult.snapshot?.pendingAssets[assetPath] != nil {
                let prevGen = stageReadyGeneration
                await acceptCreatedLayer(res.editResult, after: prevGen, message: "已导入图像 \(srcURL.lastPathComponent) → \(assetPath)")
                recordDiagnostic(level: "info", source: "asset", message: "导入图像 \(assetPath)")
                return res
            } else {
                let reason = res.editResult.reason ?? "导入图像失败"
                errorBanner = reason
                return res
            }
        } catch {
            errorBanner = error.localizedDescription
            return AssetImportResponse(BridgeEditResult(applied: false, reason: error.localizedDescription))
        }
    }

    public func importAudioFilePanel() {
        let panel = NSOpenPanel()
        panel.title = "导入 BGM 音频（WAV / MP3 / M4A / FLAC / AIFF）"
        panel.allowedContentTypes = [.wav, .mp3, .mpeg4Audio, .aiff, .audio]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await importAudioAsset(sourcePath: url.path)
        }
    }

    @discardableResult
    public func importAudioAsset(sourcePath: String) async -> AssetImportResponse {
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.isReadableFile(atPath: srcURL.path) else {
            let msg = "无法读取音频源文件：\(sourcePath)"
            errorBanner = msg
            return AssetImportResponse(BridgeEditResult(applied: false, reason: msg))
        }
        if isPreviewMock {
            configureAudioPlayer(from: srcURL, fileName: srcURL.lastPathComponent)
            statusMessage = "已导入音频 \(srcURL.lastPathComponent)（预览模拟）"
            return AssetImportResponse(BridgeEditResult(applied: true), assetPath: "assets/\(srcURL.lastPathComponent)", fileName: srcURL.lastPathComponent)
        }
        guard let bridge else { return AssetImportResponse(BridgeEditResult(applied: false, reason: "未打开工程")) }
        do {
            let res = try await editorActions.perform(self, on: bridge) { try await bridge.importAudioAsset(sourcePath: srcURL.path) }
            guard self.bridge === bridge else { return AssetImportResponse(BridgeEditResult(applied: false, reason: "工程已更换")) }
            if res.applied, let assetPath = res.assetPath {
                refreshExportPreflight()
                statusMessage = "已加载 BGM：\(res.fileName ?? srcURL.lastPathComponent)"
                recordDiagnostic(level: "info", source: "audio", message: "导入音频 \(assetPath)")
            } else {
                errorBanner = res.reason ?? "导入音频失败"
            }
            return res
        } catch {
            errorBanner = error.localizedDescription
            return AssetImportResponse(BridgeEditResult(applied: false, reason: error.localizedDescription))
        }
    }

    public func setAudioOffset(_ offsetSeconds: Double) {
        audioTrack.offsetTicks = MediaTick.fromSeconds(offsetSeconds)
        if isPlaying, let player = audioPlayer {
            if let t = audioTrack.audioTime(forTimelineTick: MediaTick.fromSeconds(currentTime)) {
                player.currentTime = t
                if !player.isPlaying { player.play() }
            } else {
                player.pause()
            }
        }
        refreshExportPreflight()
    }

    public func setAudioRange(inSeconds: Double, outSeconds: Double) {
        let clampedIn = max(0, inSeconds)
        let clampedOut = max(clampedIn, outSeconds)
        audioTrack.inTick = MediaTick.fromSeconds(clampedIn)
        audioTrack.outTick = MediaTick.fromSeconds(clampedOut)
        refreshExportPreflight()
    }
}
