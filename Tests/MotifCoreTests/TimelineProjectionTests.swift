import Foundation
import Testing
@testable import MotifCore

@Suite struct TimelineProjectionTests {
    private func clip(_ i: Int, _ start: Double, _ end: Double) -> SourcePlacement {
        let source = SourceLocation(file: "animation.js", start: i, end: i + 1)
        return .init(id: "p\(i)", originIndex: i, label: "star-\(i)", type: "guard", source: source,
                     consumer: source, start: start, end: end,
                     clock: .init(kind: "static", parentRate: 1, parentOffset: 0, parentFPS: nil,
                                  origin: nil, rate: nil, offset: nil, period: nil), reason: nil)
    }

    private func layer(_ id: String, _ kind: LayerKind = .standalone, children: [MotifLayer] = []) -> MotifLayer {
        .init(id: id, permanentId: "identity/\(id)", hierarchyAddress: "01", label: id, kind: kind,
              stability: .semantic, children: children, mapping: .init(status: .unmapped, precision: .unmapped),
              semanticRole: kind == .dynamic ? .dynamicCollection : .independent)
    }

    @Test func hundredIndependentStarsUseTenLanesWithoutAliasing() throws {
        let clips = (0..<100).map { clip($0, Double($0 / 10), Double($0 / 10 + 1)) }
        let live = (20..<30).map { layer("star-\($0)") }
        let links = Dictionary(uniqueKeysWithValues: zip(live.map(\.permanentId), clips[20..<30].map(\.id)))
        var view = TimelineProjection()
        let lanes = view.rows(layers: live, placements: clips, bindings: links, time: 2)
        #expect(!view.activeOnly)
        #expect(lanes.count == 10)
        #expect(lanes.compactMap(\.layer?.id) == live.reversed().map(\.id))
        #expect(Set(lanes.flatMap(\.clips).map(\.id)).count == 100)
        for lane in lanes {
            #expect(lane.clips.count == 10)
            #expect(lane.clips.filter { $0.contains(2) }.map(\.label) == [try #require(lane.layer).label])
        }
        view.pinned.insert("p55")
        let pinned = view.rows(layers: live, placements: clips, bindings: links, time: 2)
        #expect(pinned.count == 11)
        #expect(pinned.filter { $0.clips.map(\.id) == ["p55"] }.count == 1)
        view.activeOnly = true
        #expect(view.rows(layers: live, placements: clips, bindings: links, time: 2).flatMap(\.clips).count == 10)
        view.activeOnly = false
        view.query = "star-55"
        let result = view.rows(layers: live, placements: clips, bindings: links, time: 2)
        #expect(result.count == 1 && result.first?.layer == nil)
        #expect(result.first?.clips.map(\.id) == ["p55"])
    }

    @Test func aCollapsedOwnerDoesNotHideAnUnrelatedFutureClipOnTheSameLane() {
        var view = TimelineProjection()
        let owner = layer("parent", children: [layer("inside")])
        for open in [true, false] {
            view.expanded = open ? [owner.id] : []
            let rows = view.rows(layers: [owner], placements: [clip(1,1,3), clip(2,6,9)],
                                 bindings: ["identity/inside":"p1"], time: 2)
            #expect(rows.flatMap(\.clips).map(\.id) == (open ? ["p1","p2"] : ["p2"]))
        }
    }

    @Test func seekingDoesNotReplaceRowsOrDetachInactiveChildren() {
        var view = TimelineProjection()
        let group = layer("stars", .dynamic, children: (0..<100).map { layer("spark-\($0)") })
        let end = layer("caption")
        view.observe([group], at: 0)
        view.observe([end], at: 7.5)
        let a = view.rows(layers: [group], time: 0)
        let b = view.rows(layers: [end], time: 7.5)
        #expect(a.count == 2 && b.count == 2)
        #expect(a.map(\.id) == b.map(\.id))
        #expect(b.compactMap(\.layer?.id) == ["caption"])
        view.expanded = ["stars"]
        let open = view.rows(layers: [end], time: 7.5)
        #expect(open.count == 102)
        #expect(open.filter { $0.depth == 1 && $0.layer == nil }.count == 100)
        view.resetObservations()
        #expect(view.rows(layers: [], time: 7).isEmpty)
    }

    @Test func reusableRowIdentityDoesNotFollowThePlayhead() {
        let pair = [clip(0, 0, 2), clip(1, 5, 6)]
        let view = TimelineProjection()
        let a = view.rows(layers: [layer("left")], placements: pair, bindings: ["identity/left":"p0"], time: 1)
        let gap = view.rows(layers: [], placements: pair, time: 3)
        let b = view.rows(layers: [layer("right")], placements: pair, bindings: ["identity/right":"p1"], time: 5)
        #expect(a.count == 1 && a.map(\.id) == gap.map(\.id) && gap.map(\.id) == b.map(\.id))
        #expect(a.first?.clips == pair && b.first?.clips == pair)
        #expect(gap.first?.layer == nil)
    }

    @Test func witnessedFramesCoalesceOnlyWhenAdjacentAndVisitsDoNotFillGaps() throws {
        var index = TimelineInventory()
        let caption = layer("caption")
        for t in [1,2,6,7] {
            index.record([caption], during: .init(start: Double(t), end: Double(t+1), evidence: .frames))
        }
        var view = TimelineProjection()
        view.install(index)
        view.observe([caption], at: 2.25)
        view.observe([caption], at: 9)
        let row = try #require(view.rows(layers: [], time: 5).first)
        let info = try #require(row.observation)
        #expect(info.appearances == [.init(start: 1, end: 3, evidence: .frames),
                                     .init(start: 6, end: 8, evidence: .frames), .init(start: 9)])
        #expect(!info.appearances.contains { $0.contains(3) || $0.contains(4) || $0.contains(8) })
        #expect(row.clips.isEmpty)
    }

    @Test func navigableEvidenceCanReuseARowWithoutBecomingEditable() {
        var index = TimelineInventory()
        let stars = (0..<100).map { layer("spark-\($0)") }
        for (i, star) in stars.enumerated() {
            index.record([star], during: .init(start: Double(i / 10), end: Double(i / 10 + 1), evidence: .frames))
        }
        var view = TimelineProjection()
        view.install(index)
        let a = view.rows(layers: Array(stars.prefix(10)), time: 0)
        let b = view.rows(layers: Array(stars.suffix(10)), time: 9)
        #expect(a.map(\.id) == b.map(\.id))
        #expect(a.count == 10 && a.allSatisfy { $0.observations.count == 10 && $0.clips.isEmpty })
        #expect(Set(a.flatMap(\.observations).map(\.id)).count == 100)
        view.pinned.insert(stars[53].permanentId)
        #expect(view.rows(layers: [], time: 0).count == 11)
        view.query = "spark-53"
        #expect(view.rows(layers: [], time: 0).first?.observation?.identity == stars[53].permanentId)
    }

    @Test func virtualGroupsRemainDistinctAndDoNotLeakStaleNodes() {
        let first = layer("A", .dynamic, children: (0..<420).map { layer("a-\($0)") })
        let second = layer("B", .dynamic, children: [layer("b-1"), layer("b-2")])
        var view = TimelineProjection()
        #expect(view.rows(layers: [first, second], time: 0).count == 2)
        view.pinned.insert("identity/a-2")
        #expect(view.rows(layers: [first, second], time: 0).compactMap(\.layer?.id) == ["B", "A", "a-2"])
        view.expanded = ["A"]
        let shown = view.rows(layers: [first, second], time: 0, selected: ["a-123"])
        #expect(shown.count == 422)
        #expect(shown[2].layer?.id == "a-123")
        view.expanded = []
        view.query = "b-1"
        #expect(view.rows(layers: [first, second], time: 0).compactMap(\.layer?.id) == ["B", "b-1"])
        view.query = ""
        var transient = layer("unknown")
        transient.stability = .structural
        view.observe([layer("before"), transient], at: 0.25)
        view.observe([layer("before")], at: 1.5)
        let past = view.rows(layers: [], time: 3)
        #expect(past.count == 1 && past.first?.observation?.time == 1.5)
        #expect(past.first?.layer == nil && past.first?.clips.isEmpty == true)
        view.activeOnly = true
        #expect(view.rows(layers: [], time: 3).isEmpty)
    }

    @Test func unverifiedSiblingsHaveOneDisclosureAndNeverAcquireAnIdentity() throws {
        let nodes = (0..<40).map { i -> MotifLayer in
            var item = layer("copy-\(i)")
            item.stability = .structural
            return item
        }
        let group = layer("group", .group, children: nodes)
        var inventory = TimelineInventory(), view = TimelineProjection()
        inventory.record([group], during: .init(start: 1, end: 2, evidence: .frames))
        view.install(inventory)
        view.expanded = ["group"]
        let visible = view.rows(layers: [group], time: 1)
        let missing = view.rows(layers: [], time: 4)
        #expect(visible.count == 2)
        #expect(visible.map(\.id) == missing.map(\.id))
        let transient = try #require(visible.last)
        #expect(transient.temporaryCount == 40 && missing.last?.temporaryCount == 0)
        #expect(transient.layer == nil && transient.observations.isEmpty)
        view.expanded.insert(transient.id)
        #expect(view.rows(layers: [group], time: 1).compactMap(\.layer).count == 41)
        #expect(view.rows(layers: [], time: 4).compactMap(\.layer).isEmpty)
        view.expanded.remove(transient.id)
        let selected = view.rows(layers: [group], time: 1, selected: ["copy-7"])
        #expect(selected.contains { $0.layer?.id == "copy-7" })
    }

    @Test func installingSurveyRetainsOffGridWitnessesAndActiveFilterDuringPlayback() throws {
        var inventory = TimelineInventory(), view = TimelineProjection()
        let title = layer("title")
        view.observe([title], at: 3.003)
        view.observe([title], at: 0.75)
        view.observe([title], at: 0.5)
        inventory.record([title], during: .init(start: 0, end: 1, evidence: .frames))
        view.install(inventory)
        let info = try #require(view.observation(for: title.permanentId))
        #expect(info.appearances == [.init(start: 0, end: 1, evidence: .frames), .init(start: 3.003)])
        view.activeOnly = true
        #expect(view.rows(layers: [], time: 0.5, boundFrame: false).count == 1)
        #expect(view.rows(layers: [], time: 2, boundFrame: false).isEmpty)
        #expect(view.rows(layers: [], time: 0.5, boundFrame: true).isEmpty)
    }

    @Test func sparseOverviewReusesRowsWithoutInventingCoverageBetweenProbes() {
        var inventory = TimelineInventory(overview: true), view = TimelineProjection()
        for i in 0..<24 {
            let spark = layer("star-\(i)")
            inventory.record([spark], during: .init(start: Double(i)))
            inventory.record([spark], during: .init(start: Double(i) + 0.5))
        }
        view.install(inventory)
        let rows = view.rows(layers: [], time: 4.5)
        #expect(rows.count == 1 && rows[0].observation?.label == "star-4")
        #expect(rows.flatMap(\.observations).count == 24)
        #expect(rows.flatMap(\.observations).flatMap(\.appearances).allSatisfy { $0.end == nil })
    }

    @Test func partialCoverageKeepsLaterObservationsAndRejectsReplacedDocument() throws {
        let first = BridgeWorkspaceVersion(documentId: "one", revision: "abc", epoch: 1)
        let second = BridgeWorkspaceVersion(documentId: "two", revision: "abc", epoch: 1)
        let a = layer("early"), b = layer("late")
        var preview = TimelineInventory(version: first, overview: true), full = TimelineInventory(version: first)
        var view = TimelineProjection()
        view.resetObservations(version: first)
        preview.record([a], during: .init(start: 0))
        preview.record([b], during: .init(start: 9))
        view.install(preview)
        full.record([a], during: .init(start: 0, end: 1, evidence: .frames))
        view.install(full, continuing: true)
        #expect(view.observation(for: b.permanentId)?.appearances == [.init(start: 9)])
        #expect(view.observation(for: a.permanentId)?.appearances == [.init(start: 0, end: 1, evidence: .frames)])
        let ids = view.rows(layers: [a], time: 0).map(\.id)
        full.record([b], during: .init(start: 8, end: 10, evidence: .frames))
        view.install(full)
        #expect(view.rows(layers: [b], time: 9).map(\.id) == ids)
        view.observe([b], at: 10)
        #expect(view.rows(layers: [b], time: 10).map(\.id) == ids)
        view.resetObservations(version: second)
        view.install(full)
        #expect(view.rows(layers: [], time: 0).isEmpty)
    }

    @Test func aWiderSourceWindowCannotReplaceTheActualLifetimeOfItsOnlyMember() throws {
        let banner = layer("banner")
        let binding = [banner.permanentId: "p1"]
        var inventory = TimelineInventory(), view = TimelineProjection()
        inventory.record([banner], during: .init(start: 2, end: 3, evidence: .frames), bindings: binding)
        inventory.record([banner], during: .init(start: 6, end: 7, evidence: .frames), bindings: binding)
        view.install(inventory)
        let rows = view.rows(layers: [banner], placements: [clip(1, 1, 9)], bindings: binding, time: 2.5)
        let layerRow = try #require(rows.first { $0.layer?.permanentId == banner.permanentId })
        #expect(layerRow.clips.isEmpty)
        #expect(layerRow.observations.first?.appearances.map(\.start) == [2, 6])
        #expect(rows.filter { $0.layer == nil }.flatMap(\.clips).map(\.id) == ["p1"])
    }

    @Test func recyclingAcrossCollapsedParentsDoesNotRevealHiddenMembers() {
        let a = layer("a"), b = layer("b")
        let left = layer("left", .group, children: [a])
        let right = layer("right", .group, children: [b])
        let clips = [clip(1, 0, 1), clip(2, 2, 3)]
        var view = TimelineProjection()
        view.observe([left], at: 0, bindings: [a.permanentId:"p1"])
        view.observe([right], at: 2, bindings: [b.permanentId:"p2"])
        view.expanded = [right.id]
        let visible = view.rows(layers: [left], placements: clips, bindings: [a.permanentId:"p1"], time: 0)
        #expect(visible.flatMap(\.clips).map(\.id) == ["p2"])
        #expect(!visible.contains { $0.layer?.id == a.id })
        view.pinned = ["p1"]
        let pinned = view.rows(layers: [], placements: clips, time: 1)
        #expect(pinned.flatMap(\.clips).map(\.id) == ["p1", "p2"])
    }

    @Test func manyNodesFromOneConsumerNeverSelectAnArbitraryMember() {
        let layers = [layer("a"), layer("b")]
        let bindings = ["identity/a":"p1", "identity/b":"p1"]
        let rows = TimelineProjection().rows(layers: layers, placements: [clip(1, 0, 1)], bindings: bindings, time: 0)
        #expect(rows.filter { $0.layer == nil }.flatMap(\.clips).map(\.id) == ["p1"])
        #expect(rows.compactMap(\.layer?.id) == ["b", "a"])
        #expect(rows.filter { $0.layer != nil }.allSatisfy { $0.clips.isEmpty })
    }
}
