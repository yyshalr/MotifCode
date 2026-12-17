import AppKit
import MotifCore

public struct TrackEvaluationSummary: Sendable, Equatable {
    public let trackId: String
    public let timeSeconds: Double
    public let tick: MediaTick
    public let valueString: String
    public let velocity: [Double]
    public let speed: Double
    public let isRealKeyframeTrack: Bool
    public let pathCompatibility: String?
    public let steppedReason: String?
}

public struct MotionEditOutcome: Sendable {
    public let receipt: BridgeEditResult
    public let track: AnimationTrack?
    public let pathCompatibility: String?
    public var applied: Bool { receipt.applied }
    public var reason: String? { receipt.reason }

    init(_ applied: Bool, _ reason: String?, _ track: AnimationTrack?, _ compatibility: String?) {
        self.init(receipt: BridgeEditResult(applied: applied, reason: reason), track: track, pathCompatibility: compatibility)
    }

    init(receipt: BridgeEditResult, track: AnimationTrack?, pathCompatibility: String?) {
        self.receipt = receipt
        self.track = track
        self.pathCompatibility = pathCompatibility
    }
}

/// Selection is local to one inspected effect. Array indices from native
/// keyframes must never silently retarget a selection after a source edit.
struct MotionSession {
    struct Pending {
        let owner: String
        let property: String
        let mechanism: AnimationSourceMechanism?
        let trackID: String?
        let times: [Double]
    }

    var placementVersion: BridgeWorkspaceVersion?
    var placements: [SourcePlacement] = []
    var placementOwners: [String: Set<String>] = [:]
    var livePlacements: [String: String] = [:]
    var selectedPlacements = Set<String>()
    var lockedPlacements = Set<String>()
    var observedLocks: [String: LayerLocks] = [:]
    var tracks: [AnimationTrack] = []
    var plans: [String: [LayerPropertyDescriptor]] = [:]
    var pending: Pending?
    var selectedID: String? {
        didSet { if selectedID != oldValue { selectedKeys.removeAll() } }
    }
    var selectedKeys: Set<String> = []

    func track(_ id: String?) -> AnimationTrack? {
        guard let id else { return nil }
        let matches = tracks.filter { $0.id == id }
        return matches.count == 1 ? matches[0] : nil
    }

    func effects(layerId: String, owner: String, key: String) -> [AnimationTrack] {
        tracks.filter {
            $0.layerId == layerId && $0.objectPermanentId == owner && $0.propertyKey == key && $0.isRealKeyframeTrack
        }
    }

    func resolve(_ expected: AnimationTrack, on layer: MotifLayer) -> AnimationTrack? {
        guard layer.permanentId == expected.objectPermanentId, layer.id == expected.layerId,
              let live = track(expected.id), live.objectPermanentId == layer.permanentId,
              live.layerId == layer.id, live.propertyKey == expected.propertyKey,
              live.mechanism == expected.mechanism, live.sourceLocation == expected.sourceLocation,
              live.keyframes == expected.keyframes else { return nil }
        return live
    }

    mutating func publish(_ tracks: [AnimationTrack], owner: (String) -> MotifLayer?) {
        var hydrated: [AnimationTrack] = []
        hydrated.reserveCapacity(tracks.count)
        for rawTrack in tracks {
            var track = rawTrack
            guard let live = owner(track.layerId),
                  live.permanentId == track.objectPermanentId else { continue }
            track.layerLabel = live.label
            track.displayName = "\(live.label) · \(track.propertyKey)"

            // Hydrate path keyframes from SVG d strings into VectorPath and analyze PathMorph compatibility
            if track.valueType == "path" {
                var parsedKeys: [AnimationKeyframe] = []
                for var kf in track.keyframes {
                    if case .discrete(let dStr) = kf.value,
                       let vp = try? VectorPathEngine.parse(dStr) {
                        kf.value = .path(vp)
                    }
                    parsedKeys.append(kf)
                }
                track.keyframes = parsedKeys
                if parsedKeys.count >= 2 {
                    var worstStatus = "exact"
                    for idx in 0..<(parsedKeys.count - 1) {
                        if case .path(let a) = parsedKeys[idx].value,
                           case .path(let b) = parsedKeys[idx + 1].value {
                            switch PathMorphEngine.analyzeCompatibility(from: a, to: b) {
                            case .exact:
                                break
                            case .compatibleWithNormalization(let plan):
                                if worstStatus == "exact" {
                                    worstStatus = "normalized(\(plan.notes.joined(separator: "; ")))"
                                }
                            case .incompatible(let reason):
                                worstStatus = "incompatible: \(reason)"
                            }
                        }
                    }
                    track.pathTopologyStatus = worstStatus
                }
            }
            hydrated.append(track)
        }
        let previous = track(selectedID)
        self.tracks = hydrated
        if let pending {
            self.pending = nil
            let matches = hydrated.filter {
                $0.objectPermanentId == pending.owner && $0.propertyKey == pending.property &&
                (pending.mechanism == nil || $0.mechanism == pending.mechanism) &&
                (pending.trackID == nil || $0.id == pending.trackID)
            }
            guard matches.count == 1 else {
                selectedID = nil
                return
            }
            let current = matches[0]
            selectedID = current.id
            selectedKeys = Set(pending.times.compactMap { time in
                let stops = current.keyframes.filter { abs($0.time.seconds - time) < 0.000001 }
                return stops.count == 1 ? stops[0].id : nil
            })
            return
        }
        guard let current = track(selectedID), let previous,
              previous.objectPermanentId == current.objectPermanentId,
              previous.mechanism == current.mechanism else {
            selectedID = nil
            selectedKeys.removeAll()
            return
        }
        selectedKeys.formIntersection(current.keyframes.filter { key in
            previous.keyframes.contains { $0.id == key.id && $0.time == key.time && $0.value == key.value }
        }.map(\.id))
    }
}

extension WorkbenchStore {
    func publishAnimationTracks(_ tracks: [AnimationTrack], properties: [LayerPropertyDescriptor]) {
        let currentLayers = layers
        motion.publish(tracks) { findLayer(id: $0, in: currentLayers) }
        motion.plans = Dictionary(grouping: properties, by: \.objectPermanentId)
    }

    private func confirmSharedAnimationEdit(_ property: String, option: BridgeOperationOption) -> Bool {
        let alert = NSAlert()
        alert.messageText = "要修改共享动画吗？"
        let owners = option.scopeInfo?.affectedObjects ?? option.targets
        let labels = owners.map { findLayer(id: $0, in: layers)?.label ?? $0 }
        let summary = labels.prefix(8).joined(separator: "、") + (labels.count > 8 ? "…" : "")
        alert.informativeText = "修改 \(property) 会影响所有使用此声明的对象。已识别 \(owners.count) 个使用者，包括 \(summary)。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "修改共享动画")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func tracks(for layer: MotifLayer, key: String) -> [AnimationTrack] {
        motion.effects(layerId: layer.id, owner: layer.permanentId, key: key)
    }

    // Authored key IDs and native stop indices are local to an effect.
    func isKeyframeSelected(_ key: AnimationKeyframe, on track: AnimationTrack) -> Bool {
        selectedTrackId == track.id && selectedKeyframeIds.contains(key.id)
    }

    func trackPropertyLabel(_ track: AnimationTrack) -> String {
        let siblings = motion.effects(layerId: track.layerId, owner: track.objectPermanentId, key: track.propertyKey)
        guard siblings.count > 1, let position = siblings.firstIndex(where: { $0.id == track.id }) else {
            return track.propertyKey
        }
        return "\(track.propertyKey) \(position + 1)/\(siblings.count)"
    }

    func singleTrack(for layer: MotifLayer, key: String) -> AnimationTrack? {
        let matches = tracks(for: layer, key: key)
        return matches.count == 1 ? matches[0] : nil
    }

    enum PropertyTrackTarget {
        case inspector
        case requested(String?)
    }

    // A remote command must never inherit a timeline choice made by the user.
    func inspectorTrack(for layer: MotifLayer, key: String, target: PropertyTrackTarget = .inspector) -> AnimationTrack? {
        let candidates = tracks(for: layer, key: key)
        let id: String?
        switch target {
        case .inspector: id = candidates.count > 1 ? selectedTrackId : nil
        case .requested(let requested): id = requested
        }
        let matches = id.map { id in candidates.filter { $0.id == id } } ?? candidates
        return matches.count == 1 ? matches[0] : nil
    }

    func selectTimelineTrack(_ track: AnimationTrack, key: AnimationKeyframe? = nil,
                             jump: Bool = false, toggle: Bool = false, showCurve: Bool = false) async {
        let version = stageVersion
        if jump, let key {
            stopPlayback()
            let target = track.timelineSeconds(forSource: key.time.seconds)
            guard target >= 0, target <= duration else { statusMessage = "当前循环的停点不在作品范围内"; return }
            await seek(to: target)
        } else if !(await pauseForInteraction()) {
            return
        }
        guard version == stageVersion, hasCurrentRuntimeFrame,
              let layer = findLayer(id: track.objectPermanentId, in: layers),
              let live = motion.resolve(track, on: layer),
              key.map({ live.keyframes.contains($0) }) ?? true else {
            statusMessage = "此轨道不在当前画面中"
            return
        }
        selectLayer(layer.id, jumpToSource: false)
        selectedTrackId = live.id
        if let key {
            if toggle {
                selectedKeyframeIds.formSymmetricDifference([key.id])
            } else {
                selectedKeyframeIds = [key.id]
            }
        }
        if showCurve { showCurveEditor = true }
    }

    public func canEditTrack(_ track: AnimationTrack) -> Bool {
        if isPreviewMock { return track.isRealKeyframeTrack && track.editable }
        guard frameSource != nil, let layer = findLayer(id: track.layerId, in: layers),
              layer.canOperate(track.propertyKey), let live = motion.resolve(track, on: layer), live.editable else { return false }
        // An inspected track already includes source and effect ownership. A
        // pending property inspector must not temporarily revoke that evidence.
        return true
    }

    func keyframeIntent(action: String, layer: MotifLayer, key: String, track: AnimationTrack?,
                        mechanism: AnimationSourceMechanism?, time: Double?, value: String?, valueType: String?,
                        insert: Bool) -> [String: MotifJSONValue] {
        var payload: [String: MotifJSONValue] = [
            "action": .string(action), "layerId": .string(layer.id), "propertyKey": .string(key),
            "permanentId": .string(layer.permanentId), "layerLabel": .string(layer.label)
        ]
        if let mechanism { payload["mechanism"] = .string(mechanism.rawValue) }
        if let time { payload["time"] = .number(time) }
        if let value { payload["value"] = .string(value) }
        if let valueType { payload["valueType"] = .string(valueType) }
        if let track {
            payload["trackId"] = .string(track.id)
            if let loc = track.sourceLocation {
                payload["sourceLocation"] = .object([
                    "file": .string(loc.file), "start": .number(Double(loc.start)), "end": .number(Double(loc.end))
                ])
            }
            payload["duration"] = .number(max(0.001, track.durationTicks.seconds))
        } else if insert {
            payload["newTrack"] = .bool(true)
        }
        return payload
    }

    @discardableResult
    public func editAnimationKeyframe(
        action: String,
        layerId: String,
        propertyKey: String,
        mechanism: AnimationSourceMechanism? = nil,
        time: Double? = nil,
        deltaTime: Double? = nil,
        value: String? = nil,
        valueType: String? = nil,
        keyframeId: String? = nil,
        keyframeIds: [String] = [],
        inInterp: KeyframeInterp? = nil,
        outInterp: KeyframeInterp? = nil,
        inEase: TemporalEase? = nil,
        outEase: TemporalEase? = nil,
        normalizePathMorph: Bool = false,
        confirmShared: Bool? = nil,
        expectedTrack: AnimationTrack? = nil,
        reviewed: String? = nil
    ) async -> MotionEditOutcome {
        if isPreviewMock {
            statusMessage = "关键帧 \(action)（预览模拟）"
            return .init(true, nil, expectedTrack, nil)
        }
        guard let bridge = frameSource else { return .init(false, "源码与画面尚未完成绑定", nil, nil) }

        guard !isPlaying, var layer = findLayer(id: layerId, in: layers), layer.canOperate(propertyKey) else {
            return .init(false, "当前画面中没有可操作的目标", nil, nil)
        }
        let candidates = tracks(for: layer, key: propertyKey)
        let existingTrack: AnimationTrack?
        if let expectedTrack {
            guard expectedTrack.propertyKey == propertyKey, let match = motion.resolve(expectedTrack, on: layer) else {
                return .init(false, "原轨道不属于当前对象或源码已变化", nil, nil)
            }
            existingTrack = match
        } else {
            let matching = candidates.filter { mechanism == nil || $0.mechanism == mechanism }
            guard matching.count <= 1, candidates.isEmpty || !matching.isEmpty else {
                return .init(false, "轨道来源不唯一或与请求不符", nil, nil)
            }
            existingTrack = matching.first
        }
        if let existingTrack, !canEditTrack(existingTrack) {
            return .init(false, "尚未验证该轨道的修改范围", existingTrack, nil)
        }
        let requested = keyframeId.map { [$0] } ?? keyframeIds
        let wanted = Set(requested)
        let selected = existingTrack?.keyframes.filter { wanted.contains($0.id) } ?? []
        guard (keyframeId == nil || keyframeIds.isEmpty), wanted.count == requested.count,
              Set(selected.map(\.id)) == wanted, selected.count == wanted.count else {
            return .init(false, "关键帧选择已过期、重复或不属于此轨道", nil, nil)
        }
        let insert = (action == "upsert" || action == "create") && wanted.isEmpty
        let time = time ?? (insert ? currentTime : nil)
        let origin = currentTime
        var destinations: [Double] = []
        if insert, let time {
            destinations = [time]
        } else if let track = existingTrack, track.mechanism == .jsKeyframes {
            let selectedTimes = selected.map { $0.time.seconds }
            switch action {
            case "update", "move", "upsert":
                if let time { destinations = [time] }
            case "copy":
                if let time, let start = selectedTimes.min() { destinations = selectedTimes.map { time + ($0 - start) } }
            case "batchMove":
                if let deltaTime { destinations = selectedTimes.map { $0 + deltaTime } }
            case "timeReverse":
                if let start = track.keyframes.first?.time.seconds, let end = track.keyframes.last?.time.seconds {
                    destinations = track.keyframes.map { start + (end - $0.time.seconds) }
                }
            default: break
            }
            // Existing key edits carry source times. Verify the visible
            // instance at the corresponding position on the project timeline.
            destinations = destinations.map { track.timelineSeconds(forSource: $0) }
        }
        guard destinations.allSatisfy({ t in
            t.isFinite && t >= 0 && t <= duration
        }) else { return .init(false, "关键帧时间超出了目标实例的时间范围", nil, nil) }

        // An explicit value still needs the same live instance at its destination.
        // A time-changing batch is checked in full before it can produce a draft.
        destinations = destinations.filter { abs($0 - origin) > 0.000001 }
        if !insert, !destinations.isEmpty { destinations.append(origin) }
        let version = stageVersion
        let previousSelection = selectedLayer?.permanentId
        for destination in destinations {
            await seek(to: destination)
            guard self.bridge === bridge, !isPlaying, stageVersion == version,
                  abs(currentTime - destination) < 0.000001 else {
                return .init(false, "候选时间检查期间画面已变化", nil, nil)
            }
            guard frameSource === bridge,
                  let live = findLayer(id: layer.permanentId, in: layers),
                  live.permanentId == layer.permanentId, live.canOperate(propertyKey),
                  existingTrack.map({ motion.resolve($0, on: live) != nil })
                    ?? tracks(for: live, key: propertyKey).isEmpty else {
                await seek(to: origin)
                if selectedLayerId == nil, let previousSelection, let restored = findLayer(id: previousSelection, in: layers),
                   restored.permanentId == previousSelection {
                    selectLayer(restored.id, jumpToSource: false)
                }
                return .init(false, "目标或轨道不在所请求的时间", nil, nil)
            }
            layer = live
        }
        var first: LayerPropertyDescriptor?
        if existingTrack == nil, insert, value == nil {
            let generation = frameGeneration
            let plans = await inspectLayerProperties(forLayerId: layer.id)
            first = plans.first { $0.propertyKey == propertyKey && $0.capabilities.createTrack }
            guard generation == frameGeneration, first?.capabilities.firstValue != nil else {
                return .init(false, first?.reason ?? "没有可验证的首帧值", nil, nil)
            }
        }
        let sampling = value == nil && insert && existingTrack != nil
        var value = value ?? first?.capabilities.firstValue
        if value == nil, insert, let track = existingTrack, let time {
            // A source curve is a fallback for individually addressable authored
            // values such as an additive transform, never a composite measurement.
            value = evaluateAnimationTrack(trackId: track.id, atSeconds: time)?.valueString
            guard value != nil else { return .init(false, "当前位置无法取得有效的轨道值", track, nil) }
        }
        let resolvedType = valueType ?? existingTrack?.valueType ?? first?.valueType ?? (propertyKey == "d" ? "path" : nil)
        var pathCompatLabel: String? = nil
        var normalizedKeyValues: [[String: MotifJSONValue]]? = nil

        // Path morph data-correctness check BEFORE writing source!
        if resolvedType == "path" || propertyKey == "d",
           let newD = value, !newD.isEmpty,
           (action == "upsert" || action == "create" || action == "update") {
            guard let newPath = try? VectorPathEngine.parse(newD) else {
                let msg = "无效的 SVG 路径数据，拒绝写入关键帧"
                errorBanner = msg
                return .init(false, msg, nil, "incompatible")
            }
            if let existingTrack,
               let refKey = existingTrack.keyframes.first(where: { $0.id != keyframeId }),
               case .path(let refPath) = refKey.value {
                let compat = PathMorphEngine.analyzeCompatibility(from: refPath, to: newPath)
                switch compat {
                case .exact:
                    pathCompatLabel = "exact"
                case .compatibleWithNormalization(let plan):
                    pathCompatLabel = "normalized: \(plan.notes.joined(separator: "; "))"
                    if normalizePathMorph {
                        normalizedKeyValues = [
                            ["id": .string(refKey.id), "t": .number(refKey.time.seconds), "v": .string(plan.normalizedFrom.toSVGPathData())]
                        ]
                    }
                case .incompatible(let reason):
                    pathCompatLabel = "incompatible: \(reason)"
                    // Explicitly refuse speculative morphing unless user accepts stepped boundary; keep source intact!
                    if normalizePathMorph {
                        let msg = "路径拓扑不兼容，拒绝强制归一化：\(reason)"
                        errorBanner = msg
                        return .init(false, msg, existingTrack, pathCompatLabel)
                    }
                }
            }
        }

        let resolvedMechanism = existingTrack?.mechanism ?? mechanism

        var payload = keyframeIntent(action: action, layer: layer, key: propertyKey, track: existingTrack,
                                     mechanism: resolvedMechanism, time: time, value: value,
                                     valueType: resolvedType, insert: insert)
        if sampling { payload["preserveMotion"] = .bool(true) }
        if existingTrack?.shared == true { payload["scope"] = .string("global") }
        if let dt = deltaTime { payload["deltaTime"] = .number(dt) }
        if let kid = keyframeId { payload["keyframeId"] = .string(kid) }
        if !keyframeIds.isEmpty { payload["keyframeIds"] = .array(keyframeIds.map { .string($0) }) }
        if let ii = inInterp { payload["inInterp"] = .string(ii.rawValue) }
        if let oi = outInterp { payload["outInterp"] = .string(oi.rawValue) }
        if let ie = inEase {
            payload["inEase"] = .object(["speed": .number(ie.speed), "influence": .number(ie.influence)])
        }
        if let oe = outEase {
            payload["outEase"] = .object(["speed": .number(oe.speed), "influence": .number(oe.influence)])
        }
        if let normalizedKeyValues {
            payload["normalizedKeyValues"] = .array(normalizedKeyValues.map { .object($0) })
        }

        do {
            var digest = reviewed
            if existingTrack?.shared == true && confirmShared != true {
                let intent = confirmShared == nil ? payload : payload.filter { $0.key != "scope" }
                let option = try await bridge.inspectOperation("animation.editKeyframe", params: intent)
                guard option.ok, confirmShared == nil, digest == nil || digest == option.digest,
                      confirmSharedAnimationEdit(propertyKey, option: option) else {
                    let receipt = BridgeEditResult(applied: false, reason: option.reason ?? "已取消共享动画修改", decision: option)
                    return .init(receipt: receipt, track: existingTrack, pathCompatibility: pathCompatLabel)
                }
                digest = option.digest
            }
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.editAnimationKeyframe(payload: payload, reviewed: digest)
            }
            guard self.bridge === bridge else { return .init(false, "工程已切换", nil, nil) }
            if res.applied {
                if propertyKey == "opacity" {
                    previewCompositingOverrides.removeValue(forKey: layer.permanentId)
                }
                let updated = res.track
                motion.pending = MotionSession.Pending(
                    owner: layer.permanentId, property: propertyKey, mechanism: resolvedMechanism,
                    trackID: existingTrack?.id ?? updated?.id, times: res.selectionTimes ?? []
                )
                selectedKeyframeIds.removeAll()
                statusMessage = "已更新关键帧 \(layerId).\(propertyKey) (\(action))"
                if insert, let sample = existingTrack?.phase, sample.time == time,
                   abs(sample.time - sample.sourceTime) > 0.000001 {
                    statusMessage += String(format: " · 对应源动画 %.4f 秒", sample.sourceTime)
                }
                return .init(receipt: res.editResult, track: updated, pathCompatibility: pathCompatLabel ?? updated?.pathTopologyStatus)
            } else {
                let reason = res.editResult.reason ?? "关键帧操作未生效"
                errorBanner = reason
                return .init(receipt: res.editResult, track: nil, pathCompatibility: pathCompatLabel)
            }
        } catch {
            errorBanner = error.localizedDescription
            return .init(false, error.localizedDescription, nil, pathCompatLabel)
        }
    }

    func liveSample(of track: AnimationTrack, at seconds: Double) -> AnimationTrack.PlayheadSample? {
        guard !isPlaying, !draft.needsReload, abs(currentTime - seconds) < 0.000001,
              let layer = findLayer(id: track.objectPermanentId, in: layers),
              let live = motion.resolve(track, on: layer), let sample = live.playheadSample,
              abs(sample.time - seconds) < 0.000001 else { return nil }
        return sample
    }

    func evaluateObservedTrack(trackId: String, atSeconds seconds: Double) async -> TrackEvaluationSummary? {
        guard seconds.isFinite, seconds >= 0, let track = motion.track(trackId),
              let layer = findLayer(id: track.objectPermanentId, in: layers), motion.resolve(track, on: layer) != nil,
              let client = frameSource, let proof = inspectedProof else { return nil }
        let generation = frameGeneration
        do {
            let snapshot = try await client.workspaceSnapshot(expectedRevision: proof.revision)
            if let owner = layer.three, track.mechanism == .threeKeyframes {
                guard let measured = try await OffscreenWKRenderer.observeThree(
                    track, owner: owner, at: seconds, snapshot: snapshot, viewport: documentViewport
                ), frameSource === client, generation == frameGeneration,
                   snapshot.version == draft.version, snapshot.version == proof.version else { return nil }
                return evaluate(measured, at: seconds, sample: measured.playheadSample)
            }
            guard let observation = try await OffscreenWKRenderer.observe(layer, time: seconds, snapshot: snapshot,
                                                                           proof: proof, viewport: documentViewport),
                  generation == frameGeneration, frameSource === client else { return nil }
            let measured = try await client.sampleAnimation(track, at: seconds, observation: observation)
            guard frameSource === client, generation == frameGeneration, snapshot.version == draft.version,
                  measured.id == track.id, measured.sourceLocation == track.sourceLocation else { return nil }
            var observed = track
            observed.phase = measured.phase
            observed.playheadSample = measured.playheadSample
            return evaluate(observed, at: seconds, sample: measured.playheadSample)
        } catch {
            recordDiagnostic(level: "warn", source: "animation", message: error.localizedDescription)
            return nil
        }
    }

    public func evaluateAnimationTrack(trackId: String, atSeconds seconds: Double) -> TrackEvaluationSummary? {
        guard seconds.isFinite, let track = motion.track(trackId) else { return nil }
        return evaluate(track, at: seconds, sample: liveSample(of: track, at: seconds))
    }

    private func evaluate(_ track: AnimationTrack, at seconds: Double,
                          sample: AnimationTrack.PlayheadSample?) -> TrackEvaluationSummary? {
        let tick = MediaTick.fromSeconds(seconds)
        let sourceTick = MediaTick.fromSeconds(track.sourceSeconds(at: seconds))
        if track.valueType == "path" {
            guard let res = KeyframeEvaluator.evaluatePathMorph(keys: track.keyframes, at: sourceTick) else { return nil }
            switch res {
            case .interpolated(let vp, let compat):
                let compatStr: String = switch compat {
                case .exact: "exact"
                case .compatibleWithNormalization(let plan): "normalized(\(plan.notes.joined(separator: "; ")))"
                case .incompatible(let r): "incompatible: \(r)"
                }
                return TrackEvaluationSummary(
                    trackId: track.id,
                    timeSeconds: seconds,
                    tick: tick,
                    valueString: sample?.value ?? vp.toSVGPathData(),
                    velocity: [],
                    speed: 0,
                    isRealKeyframeTrack: track.isRealKeyframeTrack,
                    pathCompatibility: compatStr,
                    steppedReason: nil
                )
            case .stepped(let vp, let reason):
                return TrackEvaluationSummary(
                    trackId: track.id,
                    timeSeconds: seconds,
                    tick: tick,
                    valueString: sample?.value ?? vp.toSVGPathData(),
                    velocity: [],
                    speed: 0,
                    isRealKeyframeTrack: track.isRealKeyframeTrack,
                    pathCompatibility: "incompatible",
                    steppedReason: reason
                )
            }
        }
        guard let val = KeyframeEvaluator.evaluate(keys: track.keyframes, at: sourceTick, spatial: track.spatial) else { return nil }
        let vel = KeyframeEvaluator.velocity(keys: track.keyframes, at: sourceTick, spatial: track.spatial)
        let spd = KeyframeEvaluator.speed(keys: track.keyframes, at: sourceTick, spatial: track.spatial)
        return TrackEvaluationSummary(
            trackId: track.id,
            timeSeconds: seconds,
            tick: tick,
            valueString: sample?.value ?? val.displayString,
            velocity: vel,
            speed: spd,
            isRealKeyframeTrack: track.isRealKeyframeTrack,
            pathCompatibility: nil,
            steppedReason: nil
        )
    }

    var timelineEngine: TimelineEngine {
        TimelineEngine(cues: authorCues, markers: markers, fps: fps, duration: duration)
    }

    var snapTargets: [TimelineAnchor] {
        var anchors = [TimelineAnchor(time: .fromSeconds(inTime)), TimelineAnchor(time: .fromSeconds(outTime))]
        for p in placements {
            anchors.append(.init(owner: p.id, time: .fromSeconds(p.start)))
            anchors.append(.init(owner: p.id, time: .fromSeconds(p.end)))
        }
        for track in animationTracks {
            for key in track.keyframes {
                let global = track.timelineSeconds(forSource: key.time.seconds)
                if global >= 0 && global <= duration {
                    anchors.append(.init(owner: track.id + "/" + key.id, time: .fromSeconds(global)))
                }
            }
        }
        return anchors
    }

    func snappedTime(for rawSeconds: Double, width: Double, excluding track: AnimationTrack? = nil, key: String? = nil) -> Double {
        guard timelineSnapEnabled else { return max(0, min(duration, rawSeconds)) }
        var skip = Set<String>()
        if let track, let key {
            let moving = motion.selectedID == track.id && motion.selectedKeys.contains(key) ? motion.selectedKeys : [key]
            skip = Set(moving.map { track.id + "/" + $0 })
        }
        return timelineEngine.snap(.fromSeconds(rawSeconds), pixelRadius: 6, width: width,
                                   anchors: snapTargets, excluding: skip).seconds
    }
}

extension WorkbenchStore {
    var lockedPlacementIDs: Set<String> {
        let locked = Set(granularLocksOverrides.filter { $0.value.any }.keys)
        guard !locked.isEmpty else { return motion.lockedPlacements }
        // Before a placement has appeared in this revision, its ancestors
        // are unknown. A missing observation cannot disprove an active lock.
        return motion.lockedPlacements.union(motion.placements.compactMap { placement in
            guard let owners = motion.placementOwners[placement.id] else { return placement.id }
            return locked.isDisjoint(with: owners) ? nil : placement.id
        })
    }

    func placementIntent(_ action: String, _ ids: [String], at: Double? = nil, delta: Double? = nil,
                         rate: Double? = nil, linked: [String] = [], gaps: [MediaTimeRange] = []) -> [String: MotifJSONValue] {
        var args: [String: MotifJSONValue] = [
            "action": .string(action), "placementIds": .array(ids.map(MotifJSONValue.string)),
            "linkedIds": .array(linked.map(MotifJSONValue.string)),
            "lockedPlacementIds": .array(lockedPlacementIDs.sorted().map(MotifJSONValue.string))
        ]
        args["at"] = at.map(MotifJSONValue.number)
        args["delta"] = delta.map(MotifJSONValue.number)
        args["rate"] = rate.map(MotifJSONValue.number)
        if !gaps.isEmpty {
            args["gaps"] = .array(gaps.map { .object(["start": .number($0.start.seconds), "end": .number($0.end.seconds)]) })
        }
        return args
    }

    func planTimelineEdit(_ intent: [String: MotifJSONValue]) async throws -> BridgeOperationOption {
        if motion.observedLocks != granularLocksOverrides { await refreshRuntimeLayers() }
        guard let client = frameSource else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "请等待当前作品修订和画面同步")
        }
        return try await client.inspectOperation("timeline.edit", params: withCurrentLocks(intent))
    }

    private func withCurrentLocks(_ intent: [String: MotifJSONValue]) -> [String: MotifJSONValue] {
        var args = intent
        args["lockedPlacementIds"] = .array(lockedPlacementIDs.sorted().map(MotifJSONValue.string))
        return args
    }

    @discardableResult
    func editTimeline(_ intent: [String: MotifJSONValue], reviewed: String? = nil) async -> BridgeEditResult {
        guard await pauseForInteraction() else { return BridgeEditResult(applied: false, reason: "画面尚未就绪") }
        if motion.observedLocks != granularLocksOverrides { await refreshRuntimeLayers() }
        guard let client = frameSource else { return BridgeEditResult(applied: false, reason: "画面或修订已变化") }
        let args = withCurrentLocks(intent)
        do {
            let selection = selectedPlacementIDs
            let result = try await editorActions.perform(self, on: client) {
                try await client.editTimeline(args, reviewed: reviewed)
            }
            if result.applied, let changes = result.timingChanges, selection == selectedPlacementIDs {
                var next = selection
                for change in changes where change.windows.count == 2 && selection.contains(change.old.id) {
                    if let current = change.windows.first(where: { $0.contains(currentTime) }) {
                        next.remove(change.old.id)
                        next.insert(current.id)
                    }
                }
                if next != selection { motion.selectedPlacements = next }
            }
            handleLayerBridgeResult(result, successMessage: "已更新时间轴")
            return result
        } catch {
            statusMessage = error.localizedDescription
            return BridgeEditResult(applied: false, reason: error.localizedDescription)
        }
    }
}
