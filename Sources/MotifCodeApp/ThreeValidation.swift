import Foundation
import MotifCore
import simd

extension OffscreenWKRenderer {
    /// Compare two independent observations. Tokens are meaningful only
    /// within one live document. The lexical site and its presentation
    /// must agree across documents before any property is allowed to vary.
    static func compareThreeScenes(_ before: RuntimeFrameInput, _ after: RuntimeFrameInput,
                                   plan: BridgeValidationPlan) throws -> Bool {
        var presentedAddition = false
        let expected = plan.three
        let prior = before.three ?? [], next = after.three ?? []
        let time = after.time
        guard prior.count == next.count else { throw verificationError("三维画布数量改变") }
        var seen = Set<String>()
        func equal(_ a: Double, _ b: Double) -> Bool {
            a.isFinite && b.isFinite && abs(a - b) < 0.00001 * max(1, abs(a), abs(b))
        }
        func sameClock(_ a: Double, _ b: Double) -> Bool {
            a.isFinite && b.isFinite && abs(a - b) <= max(1.0 / 254_016_000_000, 16 * max(a.ulp, b.ulp))
        }
        let observed = plan.observedAt.map { sameClock(time, $0) } ?? false
        func nativeSeries(_ observed: [Double], _ authored: [Double]) -> Bool {
            observed.count == authored.count && zip(observed, authored).allSatisfy { $0 == Double(Float($1)) }
        }
        func same(_ a: [Double]?, _ b: [Double]?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return a.count == b.count && zip(a,b).allSatisfy(equal)
        }
        func matrix(_ a: [Double]) throws -> simd_double4x4 {
            guard a.count == 16 && a.allSatisfy(\.isFinite) else { throw verificationError("三维矩阵无效") }
            let cols = (0..<4).map { i in SIMD4<Double>(a[i*4],a[i*4+1],a[i*4+2],a[i*4+3]) }
            return simd_double4x4(cols)
        }
        for (a,b) in zip(prior,next) {
            guard a.reason == b.reason, a.renderer == b.renderer, a.consumption == b.consumption,
                  a.viewport == b.viewport, a.scissor == b.scissor, a.width == b.width, a.height == b.height else {
                throw verificationError("\(time) 秒时的三维渲染通道、场景或视口改变")
            }
            let lhs = a.objects ?? []
            var rhs = b.objects ?? []
            if let insert = expected?.insert, lhs.first?.source == expected?.scene {
                let active = time >= insert.start && time < insert.end
                let roots = rhs.filter { $0.source == insert.source }
                guard a.reason == nil, roots.count == 1, let root = roots.first, root.label == insert.label,
                      root.kind == insert.root, root.visible == active, root.geometry == insert.geometry,
                      let parent = rhs.first(where: { $0.token == root.parent }), parent.source == insert.parent,
                      !lhs.contains(where: { $0.source == insert.source }), root.mixers.isEmpty,
                      same(insert.position, ["x","y","z"].compactMap({ root.values["position." + $0] })) else {
                    throw verificationError("\(time) 秒时新增三维对象的父级、出现范围或位置不符")
                }
                let wanted = try matrix(parent.world) * matrix(root.matrix)
                let actual = try matrix(root.world)
                guard (0..<4).allSatisfy({ simd_length(wanted[$0]-actual[$0]) < 0.0001 }) else {
                    throw verificationError("新增对象的世界变换不符")
                }
                var subtree = Set([root.token])
                for item in rhs where item.parent.map(subtree.contains) == true { subtree.insert(item.token) }
                let items = rhs.filter { subtree.contains($0.token) }
                if insert.geometry == nil {
                    guard let loaded = insert.loaded, items.contains(where: { $0.parent == root.token && $0.source == loaded }),
                          items.contains(where: { ($0.vertices ?? 0) > 0 && $0.geometry != nil }) else {
                        throw verificationError("GLTF 模型未在目标容器中加载出可观察的几何体")
                    }
                } else {
                    guard items.count == 1, root.texture == insert.loaded, (root.vertices ?? 0) > 0,
                          insert.loaded == nil || root.textureSize?.allSatisfy({ $0 > 0 }) == true else {
                        throw verificationError("未核实实际几何体或纹理")
                    }
                }
                rhs.removeAll { subtree.contains($0.token) }
                presentedAddition = presentedAddition || active
            }
            guard lhs.count == rhs.count else { throw verificationError("\(time) 秒时改变了其他三维对象") }
            var parents: [String: String] = [:]
            var materials: [String: String] = [:], reversed: [String: String] = [:]
            var moving = Set<String>()
            var worlds: [String: simd_double4x4] = [:]
            for (old,new) in zip(lhs,rhs) {
                let changing = old.source.flatMap { expected?.sources.contains($0) } == true
                let scope = changing ? expected : nil
                let key = scope?.key ?? ""
                let clone = scope?.localClone == true
                if let source = old.source, let window = plan.timing?.changes.first(where: { $0.old.threeSource == source }) {
                    guard a.reason == nil, window.windows.count == 1, window.old.contains(time) == old.visible,
                          window.windows[0].threeSource == source, window.windows[0].contains(time) == new.visible else {
                        throw verificationError("\(time) 秒三维对象与计划窗口不符")
                    }
                    seen.insert(source)
                } else if old.visible != new.visible {
                    throw verificationError("\(time) 秒改变了其他三维对象的可见性")
                }
                guard old.kind == new.kind, old.source == new.source, old.label == new.label,
                      old.camera == new.camera, old.geometry == new.geometry,
                      old.materialKind == new.materialKind, clone || old.materialSource == new.materialSource,
                      old.texture == new.texture, old.textureSize == new.textureSize, old.vertices == new.vertices,
                      old.parent.flatMap({ parents[$0] }) == new.parent,
                      old.order == new.order, scope?.motion != nil || old.mixers == new.mixers,
                      old.values.keys == new.values.keys else {
                    throw verificationError("\(time) 秒时场景对象、动画时钟或材质引用改变")
                }
                parents[old.token] = new.token
                if let original = old.material, let result = new.material, !clone {
                    guard materials[original, default: result] == result, reversed[result, default: original] == original else {
                        throw verificationError("改变了未授权的材质共享关系")
                    }
                    materials[original] = result
                    reversed[result] = original
                } else if clone {
                    guard let result = new.material, rhs.filter({ $0.material == result }).count == 1 else {
                        throw verificationError("材质没有独立")
                    }
                }
                if let scope, let source = old.source {
                    guard a.reason == nil, lhs.first?.source == scope.scene,
                          scope.motion != nil || key.hasPrefix("lookAt.") || new.values[key].map({ equal($0,scope.value) }) == true else {
                        throw verificationError("\(time) 秒的 \(key) 未得到目标值")
                    }
                    seen.insert(source)
                    if let change = scope.motion {
                        let matches = new.mixers.flatMap(\.tracks).filter { track in
                            if let source = change.source { return track.source == source }
                            return !old.mixers.flatMap(\.tracks).contains { $0.source == track.source }
                        }
                        guard matches.count == 1, let effect = matches.first, effect.interp == change.interp,
                              effect.duration == change.duration, nativeSeries(effect.times,change.times),
                              nativeSeries(effect.values,change.values), effect.blend == 2500, effect.weight == 1,
                              effect.speed == 1, effect.mode == 2201,
                              let host = new.mixers.first(where: { $0.tracks.contains(effect) }),
                              host.method == "setTime", host.scale == 1,
                              sameClock(host.time,(time - change.origin) * change.rate + change.offset) else {
                            throw verificationError("\(time) 秒时动画剪辑、时钟或实际停点与计划不符")
                        }
                        var local = host.time.truncatingRemainder(dividingBy: effect.duration)
                        if local < 0 { local += effect.duration }
                        guard sameClock(effect.time,local) else { throw verificationError("原生循环周期改变") }
                        let rest = old.mixers.flatMap(\.tracks).filter { $0.source != effect.source }
                        guard rest == new.mixers.flatMap(\.tracks).filter({ $0.source != effect.source }) else {
                            throw verificationError("额外改变了另一个动画属性")
                        }
                        if observed, let requested = change.playheadValue {
                            guard let actual = new.values[key], equal(requested, actual) else {
                                throw verificationError("\(time) 秒时 \(key) 的离散停点在播放头处尚未生效")
                            }
                        }
                        let index = effect.interp == 2300
                            ? effect.times.lastIndex(where: { $0 <= effect.time }) ?? effect.times.indices.first
                            : effect.times.firstIndex(where: { $0 == effect.time })
                        if let i = index {
                            guard let actual = new.values[key], equal(effect.values[i],actual) else {
                                throw verificationError("\(time) 秒时 \(key) 没有消费该停点的数值")
                            }
                        }
                    }
                    if let target = scope.target {
                        guard target.count == 3, new.world.count == 16 else { throw verificationError("缺少取景矩阵") }
                        let direction = SIMD3(target[0]-new.world[12],target[1]-new.world[13],target[2]-new.world[14])
                        let optical = SIMD3(-new.world[8],-new.world[9],-new.world[10])
                        guard simd_dot(simd_normalize(direction),simd_normalize(optical)) > 0.99999 else {
                            throw verificationError("作品摄影机朝向不符")
                        }
                    }
                }
                for (field, value) in old.values where field != key {
                    if scope?.lookAt == true && field.hasPrefix("rotation.") { continue }
                    guard let actual = new.values[field], equal(value,actual) else {
                        throw verificationError("\(time) 秒时额外改变了 \(old.kind) 的 \(field)")
                    }
                }
                let spatial = ["position.","rotation.","scale.","lookAt."].contains { key.hasPrefix($0) }
                let inherited = old.parent.map { moving.contains($0) } == true
                if !spatial && (!same(old.matrix,new.matrix) || !same(old.quaternion,new.quaternion)) {
                    throw verificationError("\(time) 秒时改变了其他局部变换")
                }
                if !spatial && !inherited && !same(old.world,new.world) {
                    throw verificationError("\(time) 秒时改变了其他世界变换")
                }
                let actualWorld = try matrix(new.world)
                if spatial || inherited {
                    moving.insert(old.token)
                    let isExternalCamera = old.camera && old.parent == a.scene && same(old.world,old.matrix)
                    let parent = isExternalCamera ? matrix_identity_double4x4 :
                        (new.parent.flatMap { worlds[$0] } ?? matrix_identity_double4x4)
                    let composed = try parent * matrix(new.matrix)
                    guard (0..<4).allSatisfy({ simd_length(actualWorld[$0]-composed[$0]) < 0.0001 }) else {
                        throw verificationError("局部变换与世界变换不一致")
                    }
                }
                worlds[new.token] = actualWorld
                if scope?.projection == true {
                    guard let projection = new.projection, projection.count == 16, projection.allSatisfy(\.isFinite),
                          old.values[key] == new.values[key] || !same(old.projection,projection) else {
                        throw verificationError("投影参数已改变但摄影机没有更新")
                    }
                } else if !same(old.projection,new.projection) {
                    throw verificationError("未选择的摄影机投影改变")
                }
            }
        }
        if observed, let timing = plan.timing, seen != Set(timing.changes.compactMap({ $0.old.threeSource })) {
            throw verificationError("未能在当前呈现的场景确认全部三维区间")
        }
        if let expected, observed, seen != Set(expected.sources) {
            throw verificationError("未能在当前呈现的场景核对所有目标")
        }
        return presentedAddition
    }
}

extension OffscreenWKRenderer {
    /// The displayed iteration can be absent at the requested project time.
    /// Match the same render call, construction and consumed track in a fresh
    /// observation rather than reusing the last visible object's value.
    static func observeThree(_ track: AnimationTrack, owner: ThreeObject, at seconds: Double,
                             snapshot: BridgeWorkspaceSnapshot, viewport: StageViewBox?) async throws -> AnimationTrack? {
        guard let program = snapshot.three, let source = owner.source, let location = track.sourceLocation,
              let scene = owner.sceneSource, let rendererID = owner.renderer,
              let site = owner.consumption, owner.warning == nil else { return nil }
        let renderer = OffscreenWKRenderer()
        defer { renderer.teardown() }
        try await renderer.setupOffscreenWebView(
            projectRoot: URL(fileURLWithPath: snapshot.root), files: snapshot.files,
            binaryAssets: snapshot.pendingAssets, resourceStamps: snapshot.resourceStamps,
            entry: snapshot.entry, width: 960, height: 540, transparent: false, viewport: viewport, three: program
        )
        let frame = try await renderer.comparisonFrame(at: seconds)
        let passes = frame.three?.filter { $0.reason == nil && $0.renderer == rendererID &&
            $0.consumption == site && $0.objects?.first?.source == scene } ?? []
        guard passes.count == 1, let objects = passes.first?.objects?.filter({ $0.source == source }),
              objects.count == 1, let object = objects.first, object.kind == owner.kind,
              let value = object.values[track.propertyKey], value.isFinite else { return nil }
        let matching = object.mixers.flatMap(\.tracks).filter { effect in
            guard let origin = program.sites[effect.source] else { return false }
            return origin.file == location.file && origin.start == location.start && origin.end == location.end
        }
        guard matching.count == 1, let effect = matching.first, effect.time.isFinite,
              effect.values.count == track.keyframes.count, effect.weight == 1, effect.blend == 2500,
              effect.mode == 2201, track.phase?.period == effect.duration,
              abs(effect.time - track.sourceSeconds(at: seconds)) < 0.00001 else { return nil }
        var measured = track
        measured.phase = .init(time: seconds, sourceTime: effect.time, rate: track.phase?.rate, period: effect.duration)
        measured.playheadSample = .init(time: seconds, sourceTime: effect.time, value: String(value))
        return measured
    }
}
