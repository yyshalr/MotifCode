import Foundation
import CoreGraphics
import MotifCore

extension OffscreenWKRenderer {
    // Each marked view is checked against its own clean document before any
    // ID can partition the comparison. Neither DOM paths nor ordinals carry
    // across seeks. Declarations include attributes hidden from the inspector.
    @MainActor private struct TimingSample {
        struct Item {
            var node: RuntimeDOMLayerInput
            let attributes: [String: String]
            let style: [String: String]
            let uses: [RuntimeSVGUse]
            let text: [String]
        }
        var members: [String: [Item]] = [:]
        var others: [Item] = []
        var idCounts: [String: Int] = [:]

        init(frame: RuntimeFrameInput, draft: BridgeTraceDraft, selected: [SourcePlacement],
             trace: OffscreenWKRenderer) async throws {
            let bound = try await bindingInputs(draft: draft, time: frame.time, frame: frame, playback: trace)
            guard let placements = draft.placements, bound.root != nil else {
                throw verificationError("\(frame.time) 秒无法确认时间轴与画面的绑定")
            }
            let ids = Set(selected.map(\.id))
            if let root = frame.rootID, !root.isEmpty { idCounts[root] = 1 }
            var stack = bound.inputs.reversed().map { ($0, String?.none) }
            while let (node, inherited) = stack.popLast() {
                var input = node
                var owner = inherited
                if let index = node.bindingOrigin?.placementIndex, placements.indices.contains(index),
                   ids.contains(placements[index].id) { owner = placements[index].id }
                stack.append(contentsOf: input.children.reversed().map { ($0, owner) })
                input.children.removeAll()
                guard let token = input.runtimeToken, let facts = frame.declarations?[token] else {
                    throw verificationError("无法读取节点的原始属性")
                }
                let item = Item(node: input, attributes: facts.attributes, style: facts.inlineStyle,
                                uses: facts.uses, text: facts.text)
                if let id = input.domId, !id.isEmpty { idCounts[id, default: 0] += 1 }
                if let owner {
                    members[owner, default: []].append(item)
                } else {
                    others.append(item)
                }
            }
            // An ungated source may also render when seeking the exact
            // composition endpoint. Authored windows are always half-open.
            let expected = Set(selected.filter {
                $0.contains(frame.time) || ($0.type == "implicit" && frame.time == $0.end)
            }.map(\.id))
            guard expected == Set(members.keys) else {
                throw verificationError("\(frame.time) 秒的实际消费节点与半开窗口不一致")
            }
        }

        // Undoing an affine clock can change the last binary digits of
        // interpolated transform arguments. Keep the exact command sequence,
        // punctuation, and separate rendered matrix checks. Never round the
        // source, key data or peer attributes to make two poses agree.
        private static func sameTransform(_ lhs: String, _ rhs: String) -> Bool {
            guard SVGImportEngine.parseTransform(lhs) != nil, SVGImportEngine.parseTransform(rhs) != nil else { return false }
            let number = /[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/
            let a = lhs.matches(of: number), b = rhs.matches(of: number)
            guard a.count == b.count, lhs.replacing(number, with: "#") == rhs.replacing(number, with: "#") else { return false }
            return zip(a, b).allSatisfy { x, y in
                guard let m = Double(x.output), let n = Double(y.output), m.isFinite, n.isFinite else { return false }
                return abs(m - n) <= 8 * max(m.ulp, n.ulp)
            }
        }

        static func equal(_ before: [Item], _ after: [Item], phase: Bool, time: Double, scene: Bool = false) throws {
            guard before.count == after.count else { throw verificationError("\(time) 秒对象数量发生计划外变化") }
            // The camera stays on global time. For a verified scene slot,
            // compare every world matrix in the source camera's coordinates
            // with the corresponding one in the destination camera. The two
            // cameras themselves are checked unchanged at their global times.
            func matrix(_ values: [Double]?) -> CGAffineTransform? {
                guard let v = values, v.count == 6, v.allSatisfy(\.isFinite) else { return nil }
                return CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
            }
            var transfer: CGAffineTransform?
            if scene, let a = matrix(before.first?.node.svgParentMatrix), let b = matrix(after.first?.node.svgParentMatrix),
               abs(a.a * a.d - a.b * a.c) > 1e-12, abs(b.a * b.d - b.b * b.c) > 1e-12 {
                transfer = a.inverted().concatenating(b)
            }
            func sameMatrix(_ a: [Double]?, _ b: [Double]?) -> Bool {
                guard let transfer, let source = matrix(a), let b, b.count == 6 else { return a == b }
                let m = source.concatenating(transfer)
                return zip([m.a, m.b, m.c, m.d, m.tx, m.ty], b).allSatisfy { abs($0 - $1) < 0.00001 }
            }
            // A compensated clock may differ by a few ULPs from the original
            // expression. This tolerance never applies to an unselected value.
            func matches(_ x: [String: String], _ y: [String: String]) -> Bool {
                if x == y { return true }
                guard phase, x.keys == y.keys else { return false }
                for (key, value) in x where value != y[key] {
                    if key == "transform", let other = y[key], sameTransform(value, other) { continue }
                    guard let a = Double(value), let b = Double(y[key] ?? ""), a.isFinite, b.isFinite,
                          abs(a - b) <= 1e-9 * max(1, abs(a), abs(b)) else { return false }
                }
                return true
            }
            for (a, b) in zip(before, after) {
                let first = a.node, second = b.node
                guard first.domId == second.domId, first.namespaceURI == second.namespaceURI, first.tag == second.tag,
                      first.parentDomId == second.parentDomId, first.textContent == second.textContent,
                      matches(a.attributes, b.attributes), a.style == b.style, a.uses == b.uses, a.text == b.text,
                      matches(first.computedStyles, second.computedStyles),
                      sameMatrix(first.svgWorldMatrix, second.svgWorldMatrix), sameMatrix(first.svgParentMatrix, second.svgParentMatrix),
                      effectsPreserved(first, second, changing: nil, requireChange: false) else {
                    let subject = phase ? "原有相位" : "未选实例"
                    throw verificationError("\(time) 秒 \(first.domId ?? first.tag) 的\(subject)、合成或属性已变化")
                }
            }
        }
    }

    static func compareTiming(_ timing: BridgeValidationPlan.Timing, old: RuntimeFrameInput, new: RuntimeFrameInput,
                              baseline: OffscreenWKRenderer, proof: BridgeTraceDraft,
                              before: OffscreenWKRenderer, after: OffscreenWKRenderer) async throws {
        guard old.time == new.time, old.viewBox == new.viewBox, old.projection == new.projection,
              old.rootAttributes == new.rootAttributes, old.rootTag == new.rootTag, old.rootID == new.rootID else {
            throw verificationError("时间操作改变了文档根或投影")
        }
        let proposed = BridgeTraceDraft(witness: timing, base: proof)
        let prior = timing.changes.map(\.old)
        let later = timing.changes.flatMap(\.windows)
        guard prior.allSatisfy({ proof.placements?.contains($0) == true }),
              later.allSatisfy(timing.placements.contains) else { throw verificationError("摆放证据已过期") }
        let reference = try await TimingSample(frame: old, draft: proof, selected: prior, trace: before)
        let candidate = try await TimingSample(frame: new, draft: proposed, selected: later, trace: after)
        for (id, count) in candidate.idCounts where count > 1 && count > reference.idCounts[id, default: 0] {
            throw verificationError("\(new.time) 秒重叠后会同时生成多份 id 为 \(id) 的对象，请错开片段或先区分源码中的标识")
        }
        try TimingSample.equal(reference.others, candidate.others, phase: false, time: new.time)
        var samples = [old.time: reference]
        for change in timing.changes {
            for placement in change.windows where placement.contains(new.time) {
                // Slip and extended trims may expose a phase outside every
                // original window. Those cases rely on the AST clock proof
                // and actual presence, not an invented baseline observation.
                guard let time = change.old.samePhase(as: placement, at: new.time) else { continue }
                if samples[time] == nil {
                    let frame = try await baseline.comparisonFrame(at: time)
                    samples[time] = try await TimingSample(frame: frame, draft: proof, selected: prior, trace: before)
                }
                guard let left = samples[time]?.members[change.old.id], let right = candidate.members[placement.id] else {
                    throw verificationError("无法验证原有相位的实际消费节点")
                }
                try TimingSample.equal(left, right, phase: true, time: new.time, scene: placement.type == "scene")
            }
        }
    }
}
