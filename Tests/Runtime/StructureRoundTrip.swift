import Foundation
import MotifCore

extension EditorRoundTripProbe {
    func dynamicStructure(edit: Bool, record: URL) async throws {
        struct Dot: Decodable {
            let r: Int
            let cx, opacity: Double
            let fill: String
        }

        // Each call advances the author's counter. An extra evaluation, removal or
        // argument swap changes the radii, even if the two pictures still look alike.
        @discardableResult
        func inspect(_ radii: [Int], ids: [String]? = nil, grouped: Bool = false,
                     colored: Bool = false, opacity: Double = 1) async throws -> [MotifLayer] {
            let dots: [Dot] = try await read("""
                const svg = document.querySelector('svg');
                return Array.from(svg.querySelectorAll('circle'), n => {
                  if (n.hasAttribute('id') || (grouped ? n.parentElement.parentElement : n.parentElement) !== svg)
                    throw Error('Unexpected structure of anonymous circle');
                  const style = getComputedStyle(n);
                  return {r:+n.getAttribute('r'), cx:+n.getAttribute('cx'), opacity:+style.opacity, fill:style.fill};
                });
                """, ["grouped": grouped])
            try check(dots.map(\.r) == radii, "Changed call count or order, expected \(radii), got \(dots.map(\.r))")
            let layers = grouped ? store.layers.flatMap(\.children) : store.layers
            try check(layers.count == dots.count && Set(layers.map(\.permanentId)).count == dots.count &&
                      layers.allSatisfy { $0.tag == "circle" && $0.runtimeOperable } &&
                      (!grouped || store.layers.count == 1 && store.layers[0].tag == "g"), "Lost circle bindings")
            if let ids { try check(layers.map(\.permanentId) == ids, "Wrong identity order \(layers.map(\.permanentId))") }
            for (index, dot) in dots.enumerated() {
                let copy = dots.count == 3 && index == 1
                let x = dot.r == 11 ? 45 + store.currentTime * 4 : 160
                try check(abs(dot.cx - x) < 0.001 && abs(dot.opacity - (copy ? opacity : 1)) < 0.001 &&
                          dot.fill == (copy && colored ? "rgb(255, 0, 0)" : "rgb(51, 117, 187)"),
                          "Unexpected motion or cross-instance edit at \(index), \(dot)")
            }
            return layers
        }

        await store.seek(to: 0.5)
        let saved: [String]
        if edit {
            let before = store.files
            let original = try await inspect([11, 12])
            let ids = original.map(\.permanentId)
            func undoStructure(_ operation: String) async throws {
                await store.undo()
                try check(store.files == before, "\(operation) undo did not restore the original source")
                try await reload()
                try await inspect([11, 12], ids: ids)
            }
            store.selectLayer(original[0].id, jumpToSource: false)
            await store.reorderSelectedLayer(direction: "up")
            try check(store.files != before, "Reorder missing from draft")
            try await reload()
            try await inspect([12, 11], ids: [ids[1], ids[0]])
            try await undoStructure("Reorder")

            store.selectLayer(original[0].id, jumpToSource: false)
            store.toggleLayerSelection(original[1].id)
            await store.groupSelectedLayers()
            try check(store.files != before, "Group missing from draft")
            try await reload()
            try await inspect([11, 12], ids: ids, grouped: true)
            try await undoStructure("Group")

            store.selectLayer(original[0].id, jumpToSource: false)
            await store.deleteSelectedLayers()
            try check(store.files != before, "Delete missing from draft")
            try await reload()
            try await inspect([12], ids: [ids[1]])
            try await undoStructure("Delete")

            store.selectLayer(original[0].id, jumpToSource: false)
            await store.duplicateSelectedLayers()
            try check(store.files != before, "Duplicate missing from draft")
            try await reload()
            let copies = try await inspect([11, 11, 12])
            saved = copies.map(\.permanentId)
            try check(saved[0] == ids[0] && saved[2] == ids[1], "Duplication changed original identities")
            let duplicate = store.files
            try check(await store.setProperty(layerId: copies[1].id, key: "fill", value: "#ff0000") &&
                      store.files != duplicate, "Cannot edit copy independently")
            try await reload()
            let colored = try await inspect([11, 11, 12], ids: saved, colored: true)
            try await opacityPlan(colored[1], existingTrack: false)
            for (time, value) in [(0.5, 0.2), (1.5, 0.8)] {
                await store.seek(to: time)
                let key = await store.editAnimationKeyframe(action: "upsert", layerId: saved[1], propertyKey: "opacity",
                                                            time: time, value: String(value), valueType: "scalar")
                try check(key.applied, key.reason ?? "Copy key refused")
                try await reload()
                let keyed = try await inspect([11, 11, 12], ids: saved, colored: true, opacity: value)
                try keys(time == 0.5 ? [0.5] : [0.5, 1.5], for: keyed[1].id, mechanism: .jsKeyframes)
            }
            try check(await store.saveProject(), "Cannot save dynamic structure")
            try JSONEncoder().encode(saved).write(to: record)
        } else {
            saved = try JSONDecoder().decode([String].self, from: Data(contentsOf: record))
        }
        for (time, value) in [(1.5, 0.8), (1, 0.5), (0.5, 0.2)] {
            await store.seek(to: time)
            let live = try await inspect([11, 11, 12], ids: saved, colored: true, opacity: value)
            try keys([], for: live[0].id)
            try keys([0.5, 1.5], for: live[1].id, mechanism: .jsKeyframes)
            try keys([], for: live[2].id)
        }
        try check(!store.dirty, "Dynamic structure remains unsaved")
        print("PASS dynamic structure \(edit ? "reorder, group, delete, undo, copy and save" : "reopen"), isolated copy motion")
    }
}

extension EditorRoundTripProbe {
    func reorderScenes(edit: Bool) async throws {
        func verify(_ time: Double, _ clip: String, _ x: Double) async throws {
            await store.seek(to: time)
            let result: String = try await read(
                "const r=document.querySelector('rect');return r.id+':'+r.getAttribute('x');")
            let spec = clip + ":" + String(format: "%g", x)
            try check(result == spec && store.navigationCue?.id == clip, "Shot mismatch at \(time), \(result) vs \(spec)")
        }
        if edit {
            try await verify(1, "b", 0)
            let original = store.files
            let rejected = await store.reorderShots(["a","a"])
            try check(!rejected.applied && original == store.files && !store.dirty && !store.canUndo, "Repeated shot was accepted")
            let valid = await store.reorderShots(["b","a"])
            try check(valid.applied, valid.reason ?? "Could not reorder two verified clips")
            try await reload()
            try await verify(1, "b", 1)
            try await verify(2, "a", 0)
            await store.undo()
            try await reload()
            try await verify(2, "b", 1)
            try check(original == store.files, "Shot undo lost original formatting")
            await store.redo()
            try await reload()
            try check(await store.saveProject(), "Shot save failed")
        }
        try check(store.authorCues.map(\.id) == ["b","a"] && store.files[store.entry]?.contains("/* boundary */") == true,
                  "Missing reordered timeline or comments")
        try await verify(0.5, "b", 0.5)
        try await verify(2, "a", 0)
        try await verify(2.75, "a", 0.75)
        print("PASS shot permutation and local clock at 0.5, 2 and 2.75s")
    }
}
