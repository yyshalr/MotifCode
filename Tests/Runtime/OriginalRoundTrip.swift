import Foundation
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    private struct ActorReceipt: Codable {
        let identity: String
        let before: [ActorFrame]
        let localShape: String
    }

    // Only tests projection and navigation. No edits or saves on this path.
    private func inspectTimeline() async throws {
        let version = store.draft.version
        let files = store.files
        try await awaitProjection(seconds: 180)
        try check(store.currentTime == 0 && store.selectedLayer == nil, "Survey moved the editor")
        let rows = store.timelineRows
        let ids = rows.map(\.id)
        let members = rows.flatMap(\.observations)
        try check(Set(ids).count == ids.count && rows.count < members.count && members.count > 100,
                  "Expected distinct, reused lanes with full-project evidence")
        func observed(_ label: String, _ time: Double) throws -> TimelineLane.Observation {
            let query = store.timelineView.query
            store.timelineView.query = label
            defer { store.timelineView.query = query }
            let matches = store.timelineRows.flatMap(\.observations).filter {
                $0.label == label && $0.appearances.contains { $0.contains(time) }
            }
            guard matches.count == 1 else { throw Failure("Expected one \(label) at \(time), found \(matches.count)") }
            return matches[0]
        }
        let cursor = try observed("folio-cursor", 0)
        let peek = try observed("folio-peek", 2.5)
        let solo = try observed("shower-solo", 235)
        let overlap = 94.996053 - 0.4
        let outgoing = try observed("v12-encore", overlap + 0.2)
        let incoming = try observed("turntable-skater", overlap + 0.2)
        try check(cursor.appearances.first?.end == 1.66 && peek.appearances.first?.start == Double(1.08).nextUp,
                  "Opening gates not observed at source thresholds")
        try check(incoming.appearances.first?.start == overlap && incoming.appearances.first?.end == 94.996053 &&
                  outgoing.appearances.first?.end == 94.996053 && incoming.identity != outgoing.identity,
                  "Overlapping consumers lost their original timing")
        try check(members.contains { item in item.appearances.count > 1 && item.appearances.last?.end == store.duration } &&
                  members.contains { $0.role == .dynamicCollection } && solo.appearances.first?.end == 238.145,
                  "Missing disjoint end coverage, generator collections or late appearance")
        guard let stars = rows.compactMap(\.layer).first(where: { $0.kind == .dynamic && $0.dynamicCount == 37 }) else {
            throw Failure("Missing the original star generator")
        }
        let starIDs = Set(stars.children.compactMap(\.persistentIdentity))
        try check(starIDs.count == 37 && starIDs.isDisjoint(with: members.map(\.identity)),
                  "Individual stars leaked into the collapsed projection")
        for t in [2.5, 15, 94.7, 184, 235, store.duration, 0] {
            await store.seek(to: t)
            try check(store.timelineRows.map(\.id) == ids, "Seeking to \(t) replaced timeline rows")
        }
        await store.seek(to: 235)
        store.expandedLayerIds.insert(stars.id)
        let offline = store.timelineRows.flatMap(\.observations).filter { starIDs.contains($0.identity) }
        try check(Set(offline.map(\.identity)) == starIDs, "Expanding an absent generator lost its members")
        guard let star = offline.first(where: { $0.identity == stars.children[16].permanentId }) else {
            throw Failure("Missing indexed star")
        }
        for member in [star, solo, outgoing, incoming, peek, cursor] {
            try check(await store.revisit(member, at: member.appearances[0].start), "Could not navigate to \(member.label)")
            try check(store.selectedLayer?.persistentIdentity == member.identity, "Wrong instance for \(member.label)")
        }
        try check(store.draft.version == version && store.files == files && !store.canUndo && !store.dirty,
                  "Timeline navigation changed the accepted revision")
        print("PASS projection \(rows.count) initial lanes, \(members.count) members, " +
              "\(members.flatMap(\.appearances).count) appearances, \(store.duration)s, 37 folded stars, source offsets, overlap and reselection")
    }

    static func original(in scratch: URL, sample: String, phase: String) async throws {
        let projection = sample == "projection" && phase == "inspect"
        guard projection || (["actor", "vectors", "iris", "retime"].contains(sample) && ["edit", "reopen"].contains(phase)) else {
            throw Failure("Use --original with an unmodified project")
        }
        let root = scratch.appendingPathComponent(sample)
        guard root.resolvingSymlinksInPath().path == root.path else { throw Failure("Unsafe working copy") }
        let scene = EditorRoundTripProbe(root: root)
        let record = scratch.appendingPathComponent(sample + ".json")
        try await scene.open(.project)
        if projection {
            try await scene.inspectTimeline()
            await scene.store.bridge?.shutdown()
            return
        }
        await scene.store.seek(to: 2.5)
        let baseline = scene.store.files
        try scene.check(!scene.store.dirty, "Expected a clean copy")
        if phase == "edit" {
            if sample == "retime" {
                try await scene.retimeCharacter(record)
            } else if sample == "actor" {
                try await scene.exerciseActor(record)
            } else if sample == "iris" {
                try await scene.exerciseIris(record)
            } else {
                try await scene.vectors()
                let records = try await scene.vectors(retaining: true)
                try JSONEncoder().encode(records).write(to: record)
                try await scene.verifyVectors(record)
            }
            let changes = scene.store.files.filter { baseline[$0.key] != $0.value }
            try scene.check(!changes.isEmpty && changes["src/character-xiaot.js"] == nil, "Changed the shared character")
            for file in changes.keys {
                try scene.check(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) == baseline[file],
                                "A source edit leaked to disk before save")
            }
            try scene.check(await scene.store.saveProject(), "Save failed")
            for (file, value) in changes {
                try scene.check(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) == value,
                                "Disk bytes differ from the accepted candidate")
            }
            print("PASS \(sample) saved \(changes.keys.sorted())")
        } else {
            if sample == "retime" { try await scene.verifyRetime(record) }
            else if sample == "actor" { try await scene.verifyActor(record) }
            else if sample == "iris" { try await scene.verifyIris(record) }
            else { try await scene.verifyVectors(record) }
            try scene.check(!scene.store.dirty && !scene.store.canUndo, "Unexpected history on reopen")
            print("PASS \(sample) new process restored source, identities and evaluated values")
            if sample == "retime" { try await scene.moveSecondRole() }
        }
        await scene.store.bridge?.shutdown()
    }

    private struct RetimeReceipt: Codable {
        let placement: String
        let start: Double
        let phases: [String]
        let frames: [String]
        let times: [Double]
    }

    private func characterSample(_ t: Double, role: String = "folio-cursor") async throws -> [String] {
        await store.seek(to: t)
        return try await read("""
            const root=document.querySelector('svg').cloneNode(true);
            const roles=root.querySelectorAll('[data-character="'+role+'"]');
            if (roles.length>1) throw Error('Duplicate character');
            const actor=roles[0]?.outerHTML??"";
            roles[0]?.remove();
            return [actor,root.outerHTML];
            """, ["role": role])
    }

    private func moveSecondRole() async throws {
        let role = "folio-peek"
        let times = [0, 1.08, 1.08.nextUp, 1.5, 2.5, 7.5, 8.5, 9.08, 9.5, 10.5, 15.5, 16.0]
        var peers = [String](), poses = [String]()
        for t in times { peers.append(try await characterSample(t, role: role)[1]) }
        for t in [1.5, 2.5, 7.5] { poses.append(try await characterSample(t, role: role)[0]) }
        await store.seek(to: 2.5)
        guard let layer = store.findLayer(id: role, in: store.layers), let clip = store.placement(for: layer),
              clip.start == 1.08.nextUp, !poses.contains("") else { throw Failure("Missing second role or strict boundary") }
        let files = store.files, ids = store.placements.map(\.id), mcp = MCPWorkbenchBridge(store: store)
        var args: [String: MotifJSONValue] = ["action": .string("move"), "placementIds": .array([.string(clip.id)]),
                                             "delta": .number(8), "dryRun": .bool(true)]
        let option = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: args))
        guard let digest = option["digest"] as? String, option["ok"] as? Bool == true, !store.dirty else {
            throw Failure("No independent second edit · \(option["reason"] ?? "")")
        }
        args.removeValue(forKey: "dryRun")
        args["planDigest"] = .string(digest)
        store.autoUpdate = false
        let result = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: args))
        try check(result["applied"] as? Bool == true, "Second role · \(result["reason"] ?? "")")
        await store.manualRefreshStage()
        try await reload()
        store.autoUpdate = true
        try check(store.placements.map(\.id) == ids, "Independent roles lost their identities")
        for (i,t) in times.enumerated() {
            let actual = try await characterSample(t,role: role)
            try check(actual[1] == peers[i] && !actual[0].isEmpty == (t > 9.08 && t < clip.end+8),
                      "Wrong peer, cut or boundary at \(t)")
        }
        for (i,t) in [9.5, 10.5, 15.5].enumerated() {
            try check(try await characterSample(t,role: role)[0] == poses[i], "Callable motion changed at \(t)")
        }
        await store.undo()
        try await reload()
        try check(store.files == files && !store.dirty, "Second move affected the saved role")
        print("PASS independent callable motion after reopen · MCP +8s, strict in point, unchanged peers, undo")
    }

    private func retimeCharacter(_ record: URL) async throws {
        guard let boundary = store.markers.first(where: { $0.kind == .section })?.endTime else {
            throw Failure("No section boundary")
        }
        let destination = boundary + 0.5
        let times = [0.0, 0.5, 1.5, 1.66, 2.5, boundary, destination + 0.5, destination + 3, 94.796053, 235]
        var frames = [String](), phases = [String]()
        for t in times { frames.append(try await characterSample(t)[1]) }
        for t in [0.0, 0.5, 1.5] { phases.append(try await characterSample(t)[0]) }
        await store.seek(to: 0.5)
        guard let layer = store.findLayer(id: "folio-cursor", in: store.layers),
              let clip = store.placement(for: layer) else {
            throw Failure("Missing editable actor · \(store.placements.map(\.label)) · \(store.statusMessage)")
        }
        try check(clip.start == 0 && clip.end == 1.66 && !phases.contains(""), "Incorrect actor interval")
        let before = store.files
        store.revealInTimeline(layer)
        store.timelineView.query = "folio-cursor"
        store.timelineZoom = 8
        store.timelineSnapEnabled = false
        try await dragPlacement(clip, at: 0.5, by: destination)
        guard let next = store.placements.first(where: { $0.id == clip.id }), next.start > boundary,
              abs(next.start - destination) < 0.05 else { throw Failure("Did not cross the parent boundary") }
        let sample = RetimeReceipt(placement: clip.id, start: next.start, phases: phases, frames: frames, times: times)
        try JSONEncoder().encode(sample).write(to: record)
        try await verifyRetime(record)
        await store.undo()
        try await reload()
        try check(store.files == before && !store.canUndo, "Undo did not restore the original scene sources")
        await store.redo()
        try await reload()
        try await verifyRetime(record)
        print("PASS actual drag across section \(boundary) to \(next.start) at original speed")
    }

    private func verifyRetime(_ record: URL) async throws {
        let sample = try JSONDecoder().decode(RetimeReceipt.self, from: Data(contentsOf: record))
        for (i,t) in sample.times.enumerated() {
            let view = try await characterSample(t)
            let visible = t >= sample.start && t < sample.start + 1.66
            try check(view[0].isEmpty != visible && view[1] == sample.frames[i], "Changed peers, camera or timing at \(t)")
        }
        for (i,t) in [0.0, 0.5, 1.5].enumerated() {
            let view = try await characterSample(sample.start + t)
            try check(view[0] == sample.phases[i], "Actor phase changed at \(t)")
        }
        guard let layer = store.findLayer(id: "folio-cursor", in: store.layers),
              let clip = store.placement(for: layer), clip.id == sample.placement else { throw Failure("Unbound relocated actor") }
        let plan = try await store.planTimelineEdit(store.placementIntent("move", [clip.id], delta: 0.1))
        try check(plan.ok, "Relocated actor cannot be edited again · \(plan.reason ?? "")")
    }

    private func exerciseActor(_ record: URL) async throws {
        guard let layer = store.findLayer(id: actorID, in: store.layers), layer.bindingOrigin != nil else {
            throw Failure("Missing live actor")
        }
        try checkNavigation(layer)
        try keys([])
        var before = [ActorFrame]()
        for time in [2.0, 2.25, 2.5] {
            await store.seek(to: time)
            before.append(try await actor())
        }
        store.fps = .fps24
        try check(store.currentFrame == 60 && store.navigationCue?.id == "title-01", "P01 clock")
        store.selectLayer(layer.id,jumpToSource:false)
        for t in [2.947521, 3.8, 2.947521-1.0/24, 2.5] {
            await store.seek(to:t)
            try check(store.selectedLayer?.permanentId == layer.permanentId, "Persistent actor lost across author cuts")
            before.append(try await actor())
        }
        let move = await store.commitTransform(objectId: layer.permanentId, delta: TransformDelta(dx: 7))
        try check(move?.applied == true, move?.reason ?? "Missing actor translation")
        try await reload()
        try await moved(before[2], opacity: before[2].opacity)
        for (time, value) in [(2.5, "0.54"), (2, "0.24"), (2.25, "0.43")] {
            await store.seek(to: time)
            let result = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                propertyKey: "opacity", time: time, value: value, valueType: "scalar", confirmShared: false)
            try check(result.applied, result.reason ?? "Keyframe edit failed")
            try await reload()
        }
        let edited = store.files
        try keys([2, 2.25, 2.5])
        try await moved(before[1], opacity: 0.43, editedAt: before[2])
        await store.undo()
        try await reload()
        try await moved(before[1], opacity: 0.39, editedAt: before[2])
        await store.redo()
        try await reload()
        try check(edited == store.files, "Redo did not restore the exact draft")
        try await moved(before[1], opacity: 0.43, editedAt: before[2])
        await store.undo()
        try await reload()
        await store.seek(to: 2.5)
        await store.setEditTimeTarget(.cue("title-01"))
        let inserted = await store.createVectorShape(kind:.rectangle)
        guard inserted?.applied == true, let local = inserted?.layerId else { throw Failure(inserted?.reason ?? "P01 shape") }
        try await reload()
        await store.setEditTimeTarget(.instance)
        let receipt = ActorReceipt(identity:layer.permanentId,before:before,localShape:local)
        try JSONEncoder().encode(receipt).write(to:record)
        try await verifyActor(record)
        print("PASS actor transform, two keys, interpolation, third key and undo/redo")
    }

    private func verifyActor(_ record: URL) async throws {
        let receipt = try JSONDecoder().decode(ActorReceipt.self, from: Data(contentsOf: record))
        for (i, value) in [0.24, 0.39, 0.54].enumerated() {
            let frame = receipt.before[i]
            await store.seek(to: 2 + 0.25 * Double(i))
            let owner = store.findLayer(id: actorID, in: store.layers)
            try check(owner?.permanentId == receipt.identity, "Lost the actor identity")
            try keys([2, 2.5], mechanism: .jsKeyframes)
            try await moved(frame, opacity: value, editedAt: receipt.before[2])
        }
        let visits = [2.947521, 3.8, 2.947521-1.0/24, 2.5]
        for (i,time) in visits.enumerated() {
            await store.seek(to: time)
            let owner = store.findLayer(id:actorID,in:store.layers)
            try check(owner?.permanentId == receipt.identity, "Continuous actor changed identity")
            let count:Int = try await read("return document.querySelectorAll('#'+CSS.escape(id)).length",
                                           ["id":receipt.localShape])
            try check(count == (time < 2.947521 ? 1 : 0), "Local insertion expanded or missing at \(time)")
            try await moved(receipt.before[i+3], opacity:0.54, editedAt:receipt.before[2])
        }
        print("PASS P01 7 px and 0.24 0.39 0.54, same actor and authored movement across 2.947521, shape confined")
    }

    private func verifyVectors(_ record: URL) async throws {
        let receipts = try JSONDecoder().decode([VectorReceipt].self, from: Data(contentsOf: record))
        try check(receipts.count == 4 && Set(receipts.map(\.identity)).count == 4, "Merged anonymous owners")
        for item in receipts {
            let layer = store.findLayer(elementPath: item.path, in: store.layers)
            try check(layer?.permanentId == item.identity && layer?.bindingOrigin != nil, "Lost \(item.path)")
            let d: String = try await read("""
                return path.reduce((p,i)=>p.children[i],document.querySelector('svg')).getAttribute('d')
                """, ["path": item.path])
            try check(d == item.geometry, "Saved geometry diverged at \(item.path)")
        }
    }
}

extension EditorRoundTripProbe {
    private struct Transition: Codable, Equatable {
        let outgoing, incoming: String?
        let iris: Double?
        let opacity: Double?
    }
    private struct IrisReference: Codable {
        let times: [Double]
        let frames: [Transition]
    }
    private func iris(at time: Double) async throws -> Transition {
        await store.seek(to: time)
        return try await read("""
            const front = document.querySelector('[data-character="v12-encore"]');
            const next = document.querySelector('[data-character="turntable-skater"]');
            const circle = document.querySelector('clipPath#m47-disc > circle');
            return {outgoing:front?.outerHTML, incoming:next ? next.getAttribute('transform')+next.innerHTML : null,
                    iris:circle ? +circle.getAttribute('r') : null, opacity:next ? +getComputedStyle(next).opacity : null};
            """)
    }
    private func exerciseIris(_ record: URL) async throws {
        let out = 94.996053, mid = 94.796053, gap = 1.0 / 24
        let times = [mid, out, out-0.401, mid+gap, out-gap, out+gap, mid-gap, out-0.401+gap, out-0.401-gap, mid]
        var frames: [Transition] = []
        for t in times { frames.append(try await iris(at:t)) }
        try check(frames.first == frames.last && frames[0].iris == 625 &&
                  frames[0].outgoing != nil && frames[0].incoming != nil &&
                  frames[1].outgoing == nil && frames[1].iris == nil && frames[1].incoming != nil &&
                  frames[2].outgoing != nil && frames[2].iris == nil && frames[2].incoming == nil,
                  "Transition layers or repeated seek mismatched")
        let (_, from) = try await element(#"[data-character="v12-encore"]"#)
        let (_, group) = try await element(#"[clip-path="url(#m47-disc)"]"#)
        let (_, to) = try await element(#"[data-character="turntable-skater"]"#)
        try check(Set([from.permanentId,group.permanentId,to.permanentId]).count == 3 &&
                  group.compositing.clipPathRef == "m47-disc" && store.availableDefsClipPaths.contains("m47-disc"),
                  "Transition ownership or clipping reference was conflated")
        for item in [from,group,to] {
            store.selectLayer(item.id,jumpToSource:false)
            try check(store.selectedLayer?.permanentId == item.permanentId, "Distinguish outgoing, aperture and incoming")
            print("M47",item.id,item.mapping.callsite?.file ?? "unknown",item.mapping.definition?.file ?? "unknown",
                  item.mapping.status.rawValue)
        }
        let baseline = store.files
        let denied = await store.reorderShots(store.authorCues.map(\.id).reversed())
        try check(!denied.applied && denied.reason != nil && !store.canUndo && store.files == baseline,
                  "An interdependent dynamic table was rearranged")
        store.errorBanner = nil
        let change = await store.changeProperty(layerId:to.permanentId,key:"opacity",value:"0.73",confirmShared:false)
        try check(change.applied,change.reason ?? "No independent incoming instance")
        try await reload()
        try JSONEncoder().encode(IrisReference(times:times,frames:frames)).write(to:record)
        try await verifyIris(record)
    }

    private func verifyIris(_ record: URL) async throws {
        let ref = try JSONDecoder().decode(IrisReference.self,from:Data(contentsOf:record))
        for (t,before) in zip(ref.times,ref.frames) {
            let after = try await iris(at:t)
            try check(after.outgoing == before.outgoing && after.iris == before.iris && after.incoming == before.incoming,
                      "Changed outgoing motion, iris, or skater artwork")
            if before.incoming != nil {
                // The same performer is produced by a different localStage
                // invocation after the transition, outside the selected use.
                let expected = before.iris != nil ? 0.73 : (before.opacity ?? 1)
                try check(abs((after.opacity ?? -1) - expected) < 1e-5,
                          "Wrong incoming opacity at \(t) \(String(describing:after.opacity))")
            }
        }
        print("PASS M47 opening 625 and outgoing + incoming separation, 24 fps neighbours, deterministic seek and edited consumer")
    }
}
