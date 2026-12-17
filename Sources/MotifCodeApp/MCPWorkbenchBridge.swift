import AppKit
import Foundation
import MotifCore

/// Bridges the native Motif Code MCP server directly to the live `WorkbenchStore` business APIs.
/// UI and MCP execute the exact same business logic on `@MainActor`, never duplicating engine state.
public final class MCPWorkbenchBridge: MotifMCPToolHandler, @unchecked Sendable {
    private weak var store: WorkbenchStore?

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public func listTools() async -> [MotifMCPToolDefinition] {
        Self.toolDefinitions
    }

    public func callTool(name: String, arguments: [String: MotifJSONValue]) async -> MotifMCPToolCallResult {
        guard let store else {
            return .error("Motif Code workbench store is no longer available.")
        }
        return await execute(name: name, args: arguments, store: store)
    }

    // MARK: - Tool Dispatch (Calls exact WorkbenchStore business APIs)

    @MainActor
    private func execute(name: String, args: [String: MotifJSONValue], store: WorkbenchStore) async -> MotifMCPToolCallResult {
        // A default is valid only for an omitted option. Never apply the valid
        // subset of a malformed request or redirect it to the current selection.
        func validNumbers(_ keys: String...) -> Bool {
            keys.allSatisfy { args[$0] == nil || num(args[$0]) != nil }
        }
        func validText(_ keys: String...) -> Bool {
            keys.allSatisfy { args[$0] == nil || str(args[$0]) != nil }
        }
        if case .object(let schema) = Self.toolDefinitions.first(where: { $0.name == name })?.inputSchema,
           case .object(let properties) = schema["properties"] {
            for (key, value) in args {
                guard case .object(let field) = properties[key] else { return .error("Unknown argument \(key) for \(name)") }
                guard field["type"] == .string("boolean") else { continue }
                guard bool(value) != nil else { return .error("\(key) requires a boolean") }
            }
        }
        if let raw = args["scope"] {
            guard let value = str(raw), let scope = EditScopeChoice(rawValue: value),
                  scope != .generator || ["motif_plan_edit", "motif_set_property", "motif_transform_layer"].contains(name)
            else { return .error("Unknown or unsupported edit scope") }
        }
        if name == "motif_select_layer" || name == "motif_set_layer_solo" {
            let selection = name == "motif_select_layer"
            let field = selection ? "mode" : "action"
            let action = str(args[field]) ?? (selection ? "single" : "set")
            guard validText(field), ["toggle", "clear", selection ? "single" : "set"].contains(action),
                  action == "clear" ? args["layerId"] == nil : str(args["layerId"])?.isEmpty == false
            else { return .error("Specify a valid action and a unique target, or clear without a target") }
        }
        // A live layer alias denotes the node at the current playhead. Resolve it
        // only after WebKit has completed the pending seek or paused playback.
        if ["motif_select_layer", "motif_hit_test_canvas", "motif_set_layer_visibility",
            "motif_set_layer_solo", "motif_set_layer_lock"].contains(name),
           !(await store.pauseForInteraction()) {
            return .error("No current frame for layer interaction")
        }
        func monitorState() -> [String:Any] {
            let monitor = store.threeView
            var state: [String:Any] = ["automatic": monitor.automatic, "frameCurrent": store.hasCurrentRuntimeFrame]
            if store.hasCurrentRuntimeFrame {
                state["scene"] = monitor.scene
                state["attached"] = monitor.attached
                state["camera"] = monitor.camera.map(encodeCodable)
                state["warning"] = monitor.warning
            }
            return state
        }
        switch name {
        case "motif_get_app_state":
            return .json(encodeJSON([
                "appVersion": MotifCoreVersion.current,
                "threeView": monitorState(),
                "toolCount": Self.toolDefinitions.count,
                "activeTool": store.activeTool.rawValue,
                "vectorEditMode": store.vectorEditMode,
                "projectRoot": store.projectRoot?.path as Any,
                "projectName": store.projectName,
                "entry": store.entry,
                "entries": store.entries,
                "workspaceMode": store.workspaceMode.rawValue,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "canUndo": store.canUndo,
                "canRedo": store.canRedo,
                "autoUpdate": store.autoUpdate,
                "currentTime": store.currentTime,
                "currentFrame": store.currentFrame,
                "duration": store.duration,
                "fps": store.fps.label,
                "isPlaying": store.isPlaying,
                "frameCurrent": store.hasCurrentRuntimeFrame,
                "activeCues": store.activeCues.map(\.id),
                "cueCount": store.authorCues.count,
                "selectedLayerId": store.selectedLayerId as Any,
                "selectedLayerIds": store.selectedLayerIds.sorted(),
                "soloLayerId": store.soloLayerId as Any,
                "expandedLayerIds": store.expandedLayerIds.sorted(),
                "activeTab": store.activeTab,
                "openTabs": store.openTabs,
                "statusMessage": store.statusMessage,
                "errorBanner": store.errorBanner as Any,
                "sourceSyntaxError": store.sourceSyntaxError as Any,
                "mcpStatus": store.mcpStatus.displayLabel,
                "mcpActiveSessions": store.mcpStatus.activeSessionCount,
                "stageReadyGeneration": store.stageReadyGeneration,
                "stageViewBox": ["x": store.stageViewBox.x, "y": store.stageViewBox.y, "w": store.stageViewBox.w, "h": store.stageViewBox.h],
                "stageZoom": Double(store.stageZoom),
                "audioFile": store.audioURL?.lastPathComponent as Any,
                "audioOffsetSeconds": store.audioTrack.offsetTicks.seconds,
                "waveformBins": store.waveformPeaks.count,
                "isAudioMuted": store.isAudioMuted
            ]))

        case "motif_open_project":
            guard let path = str(args["path"]), !path.isEmpty else {
                return .error("Missing required parameter: path")
            }
            let entry = str(args["entry"])
            let discard = bool(args["discardUnsaved"]) ?? false
            let prevGen = store.stageReadyGeneration
            let ok = await store.openProjectWithGuard(url: URL(fileURLWithPath: path), entry: entry, discardUnsaved: discard)
            if !ok {
                return .json(encodeJSON([
                    "ok": false,
                    "error": store.errorBanner ?? "Project open cancelled or failed",
                    "dirty": store.dirty,
                    "dirtyFiles": store.dirtyFiles.sorted()
                ]), isError: true)
            }
            let stageReady = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 8.0)
            return .json(encodeJSON([
                "ok": stageReady && store.errorBanner == nil,
                "stageReady": stageReady,
                "analysisAvailable": store.bridge != nil && store.sourceSyntaxError == nil,
                "projectName": store.projectName,
                "entry": store.entry,
                "entries": store.entries,
                "filesCount": store.files.count,
                "cueCount": store.authorCues.count,
                "layersCount": countLayers(store.layers),
                "error": store.errorBanner as Any
            ]))

        case "motif_close_project":
            let discard = bool(args["discardUnsaved"]) ?? false
            let closed = await store.closeProject(discardUnsaved: discard)
            return .json(encodeJSON([
                "closed": closed,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "statusMessage": store.statusMessage
            ]), isError: !closed)

        case "motif_select_entry":
            guard let entry = str(args["entry"]), !entry.isEmpty else {
                return .error("Missing required parameter: entry")
            }
            let prevGen = store.stageReadyGeneration
            await store.selectEntry(entry)
            let ready = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 6.0)
            return .json(encodeJSON([
                "ok": ready && store.errorBanner == nil,
                "entry": store.entry,
                "cueCount": store.authorCues.count,
                "layersCount": countLayers(store.layers),
                "error": store.errorBanner as Any
            ]))

        case "motif_save_project":
            let ok = await store.saveProject()
            return .json(encodeJSON([
                "saved": ok,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]), isError: !ok)

        case "motif_check_unsaved_guard":
            let target = str(args["target"]) ?? "closeWindow"
            let action = str(args["action"]) ?? "check"
            guard validText("target", "action", "file"), args["file"] == nil || target == "closeTab" else {
                return .error("Invalid unsaved guard target")
            }
            let context: UnsavedGuardContext
            switch target {
            case "quitApp": context = .quitApp
            case "switchProject": context = .switchProject
            case "closeProject": context = .closeProject
            case "closeTab":
                let file = str(args["file"]) ?? store.activeTab
                context = .closeTab(file: file)
            case "closeWindow": context = .closeWindow
            default: return .error("Unknown unsaved guard target")
            }
            if action == "check" {
                let dirtyList: [String] = if case .closeTab(let f) = context {
                    store.dirtyFiles.contains(f) ? [f] : []
                } else {
                    if store.dirty {
                        store.dirtyFiles.isEmpty && store.memoryBinaryAssets.isEmpty ? ["(未保存草稿)"] :
                            store.dirtyFiles.union(store.memoryBinaryAssets.keys).sorted()
                    } else { [] }
                }
                return .json(encodeJSON([
                    "hasUnsaved": !dirtyList.isEmpty,
                    "dirtyFiles": dirtyList,
                    "wouldPrompt": !dirtyList.isEmpty,
                    "choices": ["save", "discard", "cancel"]
                ]))
            }
            guard let choice = UnsavedGuardChoice(rawValue: action) else {
                return .error("Invalid action: expected check | save | discard | cancel")
            }
            let outcome: UnsavedGuardOutcome
            if case .closeTab(let f) = context {
                outcome = await store.requestCloseFileTab(f, overrideChoice: choice)
            } else {
                outcome = await store.runUnsavedGuard(context: context, overrideChoice: choice)
            }
            return .json(encodeCodable(outcome))

        case "motif_get_layers":
            let includeRuntime = bool(args["includeRuntime"]) ?? true
            if includeRuntime {
                await store.refreshRuntimeLayers(reapplyStageState: false)
            }
            let frameCurrent = store.hasCurrentRuntimeFrame
            let flat = bool(args["flat"]) ?? false
            if flat {
                var list: [[String: Any]] = []
                flattenLayers(store.layers, frameCurrent: frameCurrent, into: &list)
                return .json(encodeJSON([
                    "time": store.inspectedTime as Any,
                    "frameCurrent": frameCurrent,
                    "totalLayers": list.count,
                    "selectedLayerId": store.selectedLayerId as Any,
                    "soloLayerId": store.soloLayerId as Any,
                    "layers": list
                ]))
            }
            return .json(encodeJSON([
                "time": store.inspectedTime as Any,
                "frameCurrent": frameCurrent,
                "totalLayers": countLayers(store.layers),
                "selectedLayerId": store.selectedLayerId as Any,
                "soloLayerId": store.soloLayerId as Any,
                "layers": store.layers.map { serializeLayer($0, frameCurrent: frameCurrent) }
            ]))

        case "motif_select_layer":
            let mode = str(args["mode"]) ?? "single"
            let jump = bool(args["jumpToSource"]) ?? true
            if mode == "clear" {
                store.selectLayer(nil, jumpToSource: false, expandAndScroll: false)
                return .json(encodeJSON(["selectedLayerId": NSNull(), "selectedLayerIds": []]))
            }
            guard let id = str(args["layerId"]), !id.isEmpty else {
                return .error("Missing required parameter: layerId")
            }
            guard let target = store.findLayer(id: id, in: store.layers) else {
                return .error("The requested layer is absent or ambiguous at the current playhead")
            }
            if mode == "toggle" {
                store.toggleLayerSelection(target.id, jumpToSource: jump)
            } else {
                store.selectLayer(target.id, jumpToSource: jump, expandAndScroll: true)
            }
            let layer = store.selectedLayer
            return .json(encodeJSON([
                "selectedLayerId": store.selectedLayerId as Any,
                "selectedLayerIds": store.selectedLayerIds.sorted(),
                "threeView": monitorState(),
                "expandedAncestors": layer.map { store.ancestorIds(of: $0.id, in: store.layers) } ?? [],
                "scrollToLayerId": store.scrollToLayerId as Any,
                "activeTab": store.activeTab,
                "highlightedLocation": store.highlightedLocation.map(serializeLocation) as Any,
                "layer": layer.map { serializeLayer($0, frameCurrent: store.hasCurrentRuntimeFrame) } as Any
            ]))

        case "motif_hit_test_canvas":
            guard let normX = num(args["normX"]), let normY = num(args["normY"]),
                  (0...1).contains(normX), (0...1).contains(normY) else {
                return .error("Missing required parameters: normX, normY (normalized 0...1)")
            }
            let altKey = bool(args["altKey"]) ?? false
            let doSelect = bool(args["select"]) ?? true
            let result = await store.hitTestCanvas(normX: normX, normY: normY, altKey: altKey, select: doSelect)
            return .json(encodeJSON([
                "selectedLayerId": result.selectedLayerId as Any,
                "selectedPermanentId": result.selectedPermanentId as Any,
                "matchedLayerIds": result.matchedLayerIds,
                "skippedHiddenIds": result.skippedHiddenIds,
                "skippedLockedIds": result.skippedLockedIds,
                "expandedAncestors": result.expandedAncestors,
                "storeSelectedLayerId": store.selectedLayerId as Any,
                "scrollToLayerId": store.scrollToLayerId as Any,
                "activeTab": store.activeTab
            ]))

        case "motif_set_layer_visibility":
            guard let layerId = str(args["layerId"]), !layerId.isEmpty else {
                return .error("Missing required parameter: layerId")
            }
            guard let targetBefore = store.findLayer(id: layerId, in: store.layers) else {
                return .error("Layer not present at this time: \(layerId)")
            }
            let nextVisible: Bool
            if let explicit = bool(args["visible"]) {
                nextVisible = explicit
            } else {
                nextVisible = !targetBefore.selfVisible
            }
            guard await store.setLayerVisibilityAsync(targetBefore.permanentId, visible: nextVisible) else {
                return .error("Could not change layer visibility. " + store.statusMessage)
            }
            guard let updated = store.findLayer(id: targetBefore.permanentId, in: store.layers),
                  updated.permanentId == targetBefore.permanentId else {
                return .error("Layer disappeared while updating visibility")
            }
            var checkIds = [updated.id]
            if updated.runtimeToken != nil { checkIds.append(contentsOf: updated.children.map(\.id)) }
            let domReport = await store.inspectRuntimeNodes(layerIds: checkIds)
            return .json(encodeJSON([
                "layerId": updated.id,
                "permanentId": updated.persistentIdentity as Any,
                "identityStability": updated.stability.rawValue,
                "selfVisible": updated.selfVisible,
                "effectiveVisible": updated.visible,
                "renderedVisible": updated.renderedVisible as Any,
                "children": updated.children.map { [
                    "id": $0.id,
                    "selfVisible": $0.selfVisible,
                    "effectiveVisible": $0.visible,
                    "renderedVisible": $0.renderedVisible as Any
                ] },
                "runtimeDOMVerification": domReport.map { encodeRuntimeReport($0) } as Any
            ]))

        case "motif_set_layer_solo":
            let action = str(args["action"]) ?? "set"
            let layerId = str(args["layerId"])
            var next: String?
            if action != "clear", let layerId {
                guard let target = store.findLayer(id: layerId, in: store.layers) else {
                    return .error("Layer not present at this time: \(layerId)")
                }
                if action != "toggle" || (store.soloLayerId != target.permanentId && store.soloLayerId != target.id) {
                    next = target.permanentId
                }
            }
            guard await store.setLayerSoloAsync(next) else {
                return .error("Could not change solo. " + store.statusMessage)
            }
            let domReport = await store.inspectRuntimeNodes(layerIds: nil)
            return .json(encodeJSON([
                "soloLayerId": store.soloLayerId as Any,
                "visibleLayerIds": collectIds(store.layers, where: \.visible),
                "hiddenLayerIds": collectIds(store.layers, where: { !$0.visible }),
                "runtimeDOMVerification": domReport.map { encodeRuntimeReport($0) } as Any
            ]))

        case "motif_set_layer_lock":
            guard let layerId = str(args["layerId"]), !layerId.isEmpty else {
                return .error("Missing required parameter: layerId")
            }
            guard let target = store.findLayer(id: layerId, in: store.layers) else {
                return .error("Layer not found: \(layerId)")
            }
            let nextLocked = bool(args["locked"]) ?? !target.selfLocked
            store.setLayerLocks(ids: [target.permanentId], locks: LayerLocks(all: nextLocked))
            let updated = store.findLayer(id: target.permanentId, in: store.layers)
            return .json(encodeJSON([
                "layerId": updated?.id ?? target.id,
                "selfLocked": updated?.selfLocked ?? nextLocked,
                "effectiveLocked": updated?.locked ?? nextLocked,
                "children": (updated?.children ?? []).map { ["id": $0.id, "selfLocked": $0.selfLocked, "effectiveLocked": $0.locked] }
            ]))

        case "motif_layer_structure":
            guard let action = str(args["action"]) else {
                return .error("Missing required parameter: action (create|delete|duplicate|rename|reorder|group|ungroup)")
            }
            let prevGen = store.stageReadyGeneration
            let operands: Set<String>
            switch action {
            case "create": operands = ["tag", "parentId", "label"]
            case "duplicate", "delete": operands = ["layerId", "layerIds"]
            case "group": operands = ["layerId", "layerIds", "label"]
            case "rename": operands = ["layerId", "newLabel"]
            case "reorder": operands = ["layerId", "direction", "targetParentId", "targetIndex"]
            case "ungroup": operands = ["layerId", "groupId"]
            default: return .error("Unknown layer_structure action: \(action)")
            }
            guard args.keys.allSatisfy({ $0 == "action" || operands.contains($0) }),
                  args["groupId"] == nil || args["layerId"] == nil,
                  args["targetIndex"] == nil || args["direction"] == nil,
                  validText("layerId", "parentId", "groupId", "targetParentId", "label", "newLabel", "tag", "direction"),
                  args["targetIndex"] == nil || integer(args["targetIndex"]).map({ $0 >= 0 }) == true,
                  args["direction"] == nil || ["up", "down"].contains(str(args["direction"]) ?? "")
            else { return .error("Invalid layer operands or destination") }
            let receipt: BridgeEditResult?
            var batch: [String]?
            if ["delete", "duplicate", "group"].contains(action) {
                guard args["layerId"] == nil || args["layerIds"] == nil else {
                    return .error("Provide either layerId or layerIds")
                }
                let ids: [String]?
                if let input = args["layerIds"] {
                    guard let parsed = strArray(input) else {
                        return .error("layerIds must be an array of layer identifiers")
                    }
                    ids = parsed
                } else if let input = args["layerId"] {
                    guard let id = str(input) else { return .error("Invalid layerId") }
                    ids = [id]
                } else {
                    ids = nil
                }
                batch = ids
            }
            switch action {
            case "create":
                let tag = str(args["tag"]) ?? "rect"
                let label = str(args["label"]) ?? "新建图层"
                let parentId = str(args["parentId"])
                receipt = await store.createNewLayer(tag: tag, label: label, parentId: parentId)
            case "delete":
                receipt = await store.deleteSelectedLayers(requestedIDs: batch)
            case "duplicate":
                receipt = await store.duplicateSelectedLayers(requestedIDs: batch)
            case "rename":
                guard let id = str(args["layerId"]), let newLabel = str(args["newLabel"]) else {
                    return .error("rename requires layerId and newLabel")
                }
                receipt = await store.renameLayer(id: id, newLabel: newLabel)
            case "reorder":
                guard let id = str(args["layerId"]) ?? store.selectedLayerId else {
                    return .error("Reordering requires an unlocked individual layer")
                }
                let direction = str(args["direction"]) ?? "up"
                let targetParentId = str(args["targetParentId"])
                let targetIndex = integer(args["targetIndex"])
                receipt = await store.reorderSelectedLayer(direction: direction, targetParentId: targetParentId, targetIndex: targetIndex, layerId: id)
            case "group":
                let label = str(args["label"]) ?? "新建编组"
                receipt = await store.groupSelectedLayers(label: label, requestedIDs: batch)
            case "ungroup":
                guard let gid = str(args["groupId"]) ?? str(args["layerId"]) else {
                    return .error("ungroup requires groupId")
                }
                receipt = await store.ungroupLayer(groupId: gid)
            default:
                return .error("Unknown layer_structure action: \(action)")
            }
            guard let receipt else { return .error(store.statusMessage) }
            if receipt.applied && store.autoUpdate && store.errorBanner == nil {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
            }
            return .json(encodeJSON([
                "action": action,
                "applied": receipt.applied,
                "previewOnly": receipt.previewOnly == true,
                "reason": receipt.reason as Any,
                "decision": receipt.decision.map { encodeCodable($0) } as Any,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "layersCount": countLayers(store.layers),
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_set_layer_compositing":
            guard let layerId = str(args["layerId"]) else {
                return .error("Missing required parameter: layerId")
            }
            let mode = str(args["blendMode"]).flatMap(LayerBlendMode.recognized)
            guard validNumbers("opacity"), args["blendMode"] == nil || mode != nil,
                  ["maskRef", "clipPathRef"].allSatisfy({ args[$0] == nil || args[$0] == .null || str(args[$0]) != nil })
            else { return .error("Invalid compositing parameters") }
            let edit = WorkbenchStore.CompositingChange(
                opacity: num(args["opacity"]),
                blendMode: mode,
                maskRef: args.keys.contains("maskRef") ? .some(str(args["maskRef"])) : nil,
                clipPathRef: args.keys.contains("clipPathRef") ? .some(str(args["clipPathRef"])) : nil
            )
            guard !edit.properties.isEmpty else { return .error("Specify opacity, blendMode, maskRef or clipPathRef") }
            guard store.hasCurrentRuntimeFrame, let target = store.findLayer(id: layerId, in: store.layers),
                  edit.allowed(on: target) else { return .error("The compositing target is absent or locked") }
            let trackId = str(args["trackId"])
            guard args["trackId"] == nil || trackId?.isEmpty == false else { return .error("Invalid trackId") }
            let prevGen = store.stageReadyGeneration
            let result = await store.changeCompositing(layerId: target.id, edit: edit, confirmShared: str(args["scope"]) == "global",
                                                       target: .requested(trackId), scope: str(args["scope"]).flatMap(EditScopeChoice.init(rawValue:)))
            let applied = result.applied
            if applied && store.autoUpdate && store.errorBanner == nil && store.stageVersion > 0 {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 3.0)
            }
            let updated = store.findLayer(id: target.permanentId, in: store.layers)
            return .json(encodeJSON([
                "layerId": updated?.id ?? target.id,
                "applied": applied,
                "decision": result.decision.map { encodeCodable($0) } as Any,
                "previewOnly": result.previewOnly == true,
                "reason": result.reason as Any,
                "compositing": updated.map { [
                    "opacity": $0.compositing.opacity,
                    "blendMode": $0.compositing.blendMode.rawValue,
                    "maskRef": $0.compositing.maskRef as Any,
                    "clipPathRef": $0.compositing.clipPathRef as Any,
                    "previewActive": store.previewCompositingOverrides[$0.permanentId] != nil
                ] } as Any,
                "dirty": store.dirty,
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_transform_layer":
            guard let layerId = str(args["layerId"]), !layerId.isEmpty else {
                return .error("Missing required parameter: layerId")
            }
            guard let beforeLayer = store.findLayer(id: layerId, in: store.layers) else {
                return .error("A current, unambiguous transform target is required")
            }
            guard args["rotation"] == nil || args["dRotDeg"] == nil,
                  validNumbers("dx", "dy", "scaleX", "scaleY", "scale", "rotation", "dRotDeg", "pivotX", "pivotY")
            else { return .error("Invalid numeric transform parameter") }
            let dx = num(args["dx"]) ?? 0
            let dy = num(args["dy"]) ?? 0
            let sx = num(args["scaleX"]) ?? num(args["scale"]) ?? 1
            let sy = num(args["scaleY"]) ?? num(args["scale"]) ?? 1
            let rot = num(args["rotation"]) ?? num(args["dRotDeg"]) ?? 0
            let pivotX = num(args["pivotX"]) ?? beforeLayer.rect?.pivotX
            let pivotY = num(args["pivotY"]) ?? beforeLayer.rect?.pivotY
            let scope = str(args["scope"]).flatMap { EditScopeChoice(rawValue: $0) } ?? .local
            let delta = TransformDelta(dx: dx, dy: dy, scaleX: sx, scaleY: sy, rotation: rot, pivotX: pivotX, pivotY: pivotY)

            let prevGen = store.stageReadyGeneration
            let res = await store.commitTransform(objectId: beforeLayer.id, delta: delta, scope: scope)
            var reloaded = false
            if res?.applied == true && store.autoUpdate {
                reloaded = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 5.0)
            }
            let afterLayer = store.findLayer(id: beforeLayer.permanentId, in: store.layers)
            let domReport = if let afterLayer, afterLayer.permanentId == beforeLayer.permanentId {
                await store.inspectRuntimeNodes(layerIds: [afterLayer.id])
            } else { nil as RuntimeDOMInspectionReport? }
            return .json(encodeJSON([
                "applied": res?.applied ?? false,
                "decision": res?.decision.map { encodeCodable($0) } as Any,
                "previewOnly": res?.previewOnly == true,
                "needsScopeConfirmation": res?.needsScopeConfirmation ?? false,
                "reason": res?.reason as Any,
                "scopeInfo": res?.scopeInfo.map { [
                    "scopeKind": $0.scopeKind.rawValue,
                    "canLocal": $0.canLocal,
                    "canGenerator": $0.canGenerator,
                    "canGlobal": $0.canGlobal,
                    "affectedObjects": $0.affectedObjects,
                    "affectedIntervals": $0.affectedIntervals.map { ["start": $0.start, "end": $0.end] },
                    "reason": $0.reason as Any
                ] } as Any,
                "reloaded": reloaded,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "patchedFiles": Array(res?.patchedFiles?.keys.sorted() ?? []),
                "diffs": res?.diffs ?? [:],
                "beforeRect": beforeLayer.rect.map(serializeRect) as Any,
                "afterRect": afterLayer?.rect.map(serializeRect) as Any,
                "runtimeDOMVerification": domReport.map { encodeRuntimeReport($0) } as Any,
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_vector_edit":
            let action = str(args["action"]) ?? "inspect"
            let operation = VectorPathOperation(rawValue: action)
            let coords = str(args["coordSpace"]) ?? "stage"
            let kind = str(args["kind"]).flatMap(VectorAnchorKind.init(rawValue:))
            let anchor = integer(args["index"])
            let indices = ["subpath", "index", "segmentIndex", "secondSubpath"]
            guard args["action"] == nil || str(args["action"]) != nil,
                  args["layerId"] == nil || str(args["layerId"])?.isEmpty == false,
                  operation != nil || ["inspect", "exit", "moveAnchor", "moveHandle"].contains(action),
                  indices.allSatisfy({ args[$0] == nil || integer(args[$0]).map { $0 >= 0 } == true }),
                  args["coordSpace"] == nil || ["stage", "local"].contains(str(args["coordSpace"]) ?? ""),
                  args["kind"] == nil || kind != nil,
                  args["t"] == nil || num(args["t"]).map({ (0...1).contains($0) }) == true,
                  ["isOutgoing", "breakSymmetry"].allSatisfy({ args[$0] == nil || bool(args[$0]) != nil }),
                  action != "moveAnchor" || (anchor != nil && num(args["dx"]) != nil && num(args["dy"]) != nil),
                  action != "moveHandle" || (anchor != nil && num(args["x"]) != nil && num(args["y"]) != nil)
            else { return .error("Invalid vector action, geometry, index or coordinate space") }
            let allowed: Set<String>
            switch action {
            case "moveAnchor": allowed = ["index", "dx", "dy", "coordSpace"]
            case "moveHandle": allowed = ["index", "x", "y", "isOutgoing", "breakSymmetry", "coordSpace"]
            case "splitAtAnchor", "deleteAnchor", "setAnchorKind":
                guard anchor != nil else { return .error("\(action) requires an anchor index") }
                allowed = action == "setAnchorKind" ? ["index", "kind"] : ["index"]
            case "insertAnchor", "splitSegment":
                guard (anchor != nil) != (args["segmentIndex"] != nil) else {
                    return .error("Specify exactly one segmentIndex or start anchor index")
                }
                allowed = ["index", "segmentIndex", "t"]
            case "joinSubpaths": allowed = ["secondSubpath"]
            default: allowed = []
            }
            let common: Set<String> = action == "exit" ? ["action"] : ["action", "layerId", "trackId", "scope", "subpath"]
            guard args.keys.allSatisfy({ common.contains($0) || allowed.contains($0) }) else {
                return .error("Arguments do not match the vector operation")
            }
            if action == "exit" {
                store.exitVectorEditMode()
                return .json(encodeJSON(["vectorEditMode": false]))
            }
            guard let id = str(args["layerId"]) ?? store.selectedLayerId,
                  let layer = store.findLayer(id: id, in: store.layers), layer.canOperate("d") else {
                return .error("A live vector node is required")
            }
            let trackId = str(args["trackId"])
            let requested = store.inspectorTrack(for: layer, key: "d", target: .requested(trackId))
            guard args["trackId"] == nil || (trackId?.isEmpty == false && requested != nil) else {
                return .error("trackId must identify a d track on this layer")
            }
            if requested == nil && store.tracks(for: layer, key: "d").count > 1 {
                return .error("Multiple path effects on this layer. Specify trackId from motif_list_animations.")
            }
            if action != "inspect", requested?.shared == true, str(args["scope"]) != "global" {
                return .error("Shared path animation requires explicit scope=global")
            }
            if action == "inspect" {
                if store.selectedLayerId != layer.id {
                    store.selectLayer(layer.id, jumpToSource: false, expandAndScroll: false)
                }
                if store.inspectorTrack(for: layer, key: "d") != requested { store.selectedTrackId = requested?.id }
                if store.vectorSessionID == nil || store.activeVectorPath == nil {
                    await store.enterVectorEditMode(for: layer)
                }
                guard store.selectedLayer?.permanentId == layer.permanentId,
                      store.selectedLayer?.runtimeToken == layer.runtimeToken,
                      store.inspectorTrack(for: layer, key: "d") == requested,
                      store.vectorSessionID != nil, store.activeVectorPath != nil else {
                    return .error("No bound vector path at the current playhead")
                }
            }
            @MainActor func targetPath() -> VectorPath? {
                guard store.vectorSessionID != nil,
                      store.selectedLayer?.permanentId == layer.permanentId,
                      store.inspectorTrack(for: layer, key: "d")?.id == requested?.id else { return nil }
                return store.activeVectorPath
            }
            let spIdx = integer(args["subpath"]) ?? 0
            if action == "inspect" {
                let path = store.activeVectorPath
                let worldM = store.vectorPathWorldMatrix
                let subpathsPayload: [[String: Any]] = (path?.subpaths ?? []).enumerated().map { idx, sp in
                    let anchors: [[String: Any]] = sp.anchors.enumerated().map { aIdx, a in
                        let stagePt = VectorPathEngine.projectPointToStage(a.point, worldMatrix: worldM)
                        var item: [String: Any] = [
                            "index": aIdx,
                            "kind": a.kind.rawValue,
                            "localX": a.point.x,
                            "localY": a.point.y,
                            "stageX": stagePt.x,
                            "stageY": stagePt.y
                        ]
                        if let hIn = a.handleIn {
                            let sIn = VectorPathEngine.projectPointToStage(hIn, worldMatrix: worldM)
                            item["handleInLocal"] = ["x": hIn.x, "y": hIn.y]
                            item["handleInStage"] = ["x": sIn.x, "y": sIn.y]
                        }
                        if let hOut = a.handleOut {
                            let sOut = VectorPathEngine.projectPointToStage(hOut, worldMatrix: worldM)
                            item["handleOutLocal"] = ["x": hOut.x, "y": hOut.y]
                            item["handleOutStage"] = ["x": sOut.x, "y": sOut.y]
                        }
                        return item
                    }
                    return [
                        "index": idx,
                        "closed": sp.closed,
                        "anchorCount": sp.anchors.count,
                        "anchors": anchors
                    ]
                }
                let matrixArr: [Double]? = worldM.map { [$0.a, $0.b, $0.c, $0.d, $0.tx, $0.ty] }
                return .json(encodeJSON([
                    "vectorEditMode": store.vectorEditMode,
                    "layerId": layer.id,
                    "trackId": requested?.id as Any,
                    "sourceTag": store.vectorPathSourceTag,
                    "banner": store.vectorSessionBanner as Any,
                    "worldMatrix": matrixArr as Any,
                    "pathD": path?.sourcePathData as Any,
                    "subpathCount": path?.subpaths.count ?? 0,
                    "subpaths": subpathsPayload,
                    "anchorCount": path?.anchorCount ?? 0,
                    "statusMessage": store.statusMessage
                ]))
            }
            let previous = store.stageReadyGeneration
            let scope = str(args["scope"]).flatMap(EditScopeChoice.init(rawValue:)) ?? .local
            let change: VectorEditIntent.Action
            if action == "moveAnchor", let dx = num(args["dx"]), let dy = num(args["dy"]) {
                change = .move(delta: .init(x: dx, y: dy), local: coords == "local")
            } else if action == "moveHandle", let x = num(args["x"]), let y = num(args["y"]) {
                change = .handle(outgoing: bool(args["isOutgoing"]) ?? true, point: .init(x: x, y: y),
                                 breakSymmetry: bool(args["breakSymmetry"]) ?? false, local: coords == "local")
            } else if let operation {
                change = .path(operation, segment: integer(args["segmentIndex"]), t: num(args["t"]) ?? 0.5,
                               second: integer(args["secondSubpath"]), kind: kind)
            } else {
                return .error("No vector operation")
            }
            let intent = VectorEditIntent(action: change, subpath: spIdx, anchor: anchor ?? 0)
            let receipt = await store.applyVectorIntent(intent, to: layer, track: requested, scope: scope)
            if receipt?.applied == true && store.autoUpdate {
                _ = await store.waitForStageReload(previousGeneration: previous, timeoutSeconds: 4)
            }
            let path = targetPath()
            let closed = path.flatMap { $0.subpaths.indices.contains(spIdx) ? $0.subpaths[spIdx].closed : nil }
            return .json(encodeJSON([
                "action": action,
                "applied": receipt?.applied ?? false,
                "previewOnly": receipt?.previewOnly == true,
                "reason": receipt?.reason as Any,
                "decision": receipt?.decision.map { encodeCodable($0) } as Any,
                "needsScopeConfirmation": receipt?.needsScopeConfirmation == true,
                "layerId": layer.id,
                "trackId": requested?.id as Any,
                "pathD": path?.sourcePathData as Any,
                "anchorCount": path?.anchorCount as Any,
                "subpathCount": path?.subpaths.count as Any,
                "closed": closed as Any,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_vector_create":
            guard let kindStr = str(args["kind"]),
                  validText("label", "pathD", "parentId", "fill", "stroke", "text"),
                  validNumbers("x", "y", "width", "height", "cornerRadius", "starInnerRatio", "strokeWidth", "opacity"),
                  (0...1).contains(num(args["opacity"]) ?? 1),
                  (0.15...0.92).contains(num(args["starInnerRatio"]) ?? 0.5),
                  (num(args["strokeWidth"]) ?? 0) >= 0, (num(args["cornerRadius"]) ?? 0) >= 0,
                  ["sides", "starPoints"].allSatisfy({ key in
                      args[key] == nil || integer(args[key]).map { (3...65536).contains($0) } == true
                  }) else { return .error("Invalid shape parameters or parent") }
            guard let kind = DrawingToolKind(rawValue: kindStr) else {
                return .error("Unknown drawing kind: \(kindStr). Expected rectangle | ellipse | line | polygon | star | pen | pencil | text")
            }
            let rect = store.stageViewBox.insertionRect(x: num(args["x"]), y: num(args["y"]),
                                                        width: num(args["width"]), height: num(args["height"]))
            var pts: [VectorPoint2D]? = nil
            if let raw = args["points"] {
                guard case .array(let rawPts) = raw, rawPts.count >= 2 else { return .error("At least two points are required") }
                pts = rawPts.compactMap { entry -> VectorPoint2D? in
                    switch entry {
                    case .object(let obj):
                        if let px = num(obj["x"]), let py = num(obj["y"]) {
                            return VectorPoint2D(x: px, y: py)
                        }
                    case .array(let pair) where pair.count == 2:
                        if let px = num(pair[0]), let py = num(pair[1]) {
                            return VectorPoint2D(x: px, y: py)
                        }
                    case .string(let s):
                        let parts = s.split { $0 == "," || $0 == " " || $0 == "\t" }
                        if parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite {
                            return VectorPoint2D(x: x, y: y)
                        }
                    default:
                        break
                    }
                    return nil
                }
                guard pts?.count == rawPts.count else { return .error("Every point needs finite x and y coordinates") }
            }
            let appearance = VectorAppearance(
                fill: str(args["fill"]) ?? (kind == .line || kind == .pencil ? "none" : store.activeAppearance.fill),
                stroke: str(args["stroke"]) ?? store.activeAppearance.stroke,
                strokeWidth: num(args["strokeWidth"]) ?? store.activeAppearance.strokeWidth,
                opacity: num(args["opacity"]) ?? 1.0
            )
            let res = await store.createVectorShape(
                kind: kind,
                rect: rect,
                points: pts,
                pathD: str(args["pathD"]),
                cornerRadius: num(args["cornerRadius"]),
                sides: integer(args["sides"]),
                starPoints: integer(args["starPoints"]),
                starInnerRatio: num(args["starInnerRatio"]),
                text: str(args["text"]),
                label: str(args["label"]),
                appearance: appearance,
                parentId: str(args["parentId"])
            )
            let createdId = res?.applied == true ? res?.layerId : nil
            let runtime = await createdRuntime(createdId, in: store)
            return .json(encodeJSON([
                "applied": res?.applied ?? false,
                "decision": res?.decision.map { encodeCodable($0) } as Any,
                "layerId": createdId as Any,
                "runtimeBound": runtime != nil,
                "kind": kind.rawValue,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "canUndo": store.canUndo,
                "statusMessage": store.statusMessage,
                "reason": res?.reason as Any,
                "runtimeNode": runtime.map { serializeRuntimeNode($0.node) } as Any
            ]))

        case "motif_vector_appearance":
            guard validText("fill", "stroke", "strokeLineCap", "strokeLineJoin", "strokeDashArray", "fillRule"),
                  validNumbers("strokeWidth", "opacity", "fillOpacity", "strokeOpacity")
            else { return .error("Invalid appearance parameters") }
            guard let layerId = str(args["layerId"]), let target = store.findLayer(id: layerId, in: store.layers),
                  target.canOperate("fill"), !store.isPlaying else {
                return .error("motif_vector_appearance requires a live layerId")
            }
            let appearance = VectorAppearance(
                fill: str(args["fill"]),
                stroke: str(args["stroke"]),
                strokeWidth: num(args["strokeWidth"]),
                fillOpacity: num(args["fillOpacity"]),
                strokeOpacity: num(args["strokeOpacity"]),
                strokeLineCap: str(args["strokeLineCap"]),
                strokeLineJoin: str(args["strokeLineJoin"]),
                strokeDashArray: str(args["strokeDashArray"]),
                fillRule: str(args["fillRule"]),
                opacity: num(args["opacity"])
            )
            let prevGen = store.stageReadyGeneration
            let res = await store.setVectorAppearance(objectId: target.id, appearance: appearance, confirmShared: str(args["scope"]) == "global",
                                                     scope: str(args["scope"]).flatMap(EditScopeChoice.init(rawValue:)))
            if res?.applied == true && store.autoUpdate {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
            }
            let updatedLayer = store.findLayer(id: target.permanentId, in: store.layers)
            let runtime = if let updatedLayer, updatedLayer.permanentId == target.permanentId {
                await store.inspectRuntimeNodes(layerIds: [updatedLayer.id])
            } else { nil as RuntimeDOMInspectionReport? }
            return .json(encodeJSON([
                "applied": res?.applied ?? false,
                "decision": res?.decision.map { encodeCodable($0) } as Any,
                "previewOnly": res?.previewOnly ?? false,
                "reason": res?.reason as Any,
                "layerId": layerId,
                "svgAttrs": updatedLayer?.svgAttrs as Any,
                "dirty": store.dirty,
                "statusMessage": store.statusMessage,
                "runtimeNode": runtime?.nodes.first.map(serializeRuntimeNode) as Any
            ]))

        case "motif_vector_boolean":
            guard let opStr = str(args["op"]), let op = VectorBooleanOp(rawValue: opStr) else {
                return .error("motif_vector_boolean requires op: unite | subtract | intersect | exclude")
            }
            var sourceIds: [String]?
            if let raw = args["sourceIds"] {
                guard let ids = strArray(raw) else {
                    return .error("sourceIds must be an array of layer identifiers")
                }
                sourceIds = ids
            }
            let keepOriginals = bool(args["keepOriginals"]) ?? false
            guard let res = await store.performBooleanOperation(op, sourceIds: sourceIds, keepOriginals: keepOriginals)
            else { return .error(store.statusMessage) }
            let resultId = res.applied ? res.layerId : nil
            let runtime = await createdRuntime(resultId, in: store)
            let resultPathD = runtime?.layer.svgAttrs?["d"]
            let payload: [String: Any] = [
                "applied": res.applied,
                "decision": res.decision.map { encodeCodable($0) } as Any,
                "op": op.rawValue,
                "resultLayerId": resultId as Any,
                "runtimeBound": runtime != nil,
                "resultPathD": resultPathD as Any,
                "dirty": store.dirty,
                "canUndo": store.canUndo,
                "statusMessage": store.statusMessage,
                "reason": res.reason as Any,
                "runtimeNode": runtime.map { serializeRuntimeNode($0.node) } as Any
            ]
            return .json(encodeJSON(payload))

        case "motif_import_svg":
            guard let svgContent = str(args["svg"]), !svgContent.isEmpty, validText("parentId", "name") else {
                return .error("motif_import_svg requires non-empty svg string")
            }
            let name = str(args["name"]) ?? "imported-svg"
            let parentId = str(args["parentId"])
            let fitToCanvas = bool(args["fitToCanvas"]) ?? true
            let res = await store.importSVGString(svgContent, name: name, parentId: parentId, fitToCanvas: fitToCanvas)
            let groupId = res?.applied == true ? res?.layerId : nil
            let groupLayer = await createdRuntime(groupId, in: store)?.layer
            return .json(encodeJSON([
                "applied": res?.applied ?? false,
                "decision": res?.decision.map { encodeCodable($0) } as Any,
                "groupId": groupId as Any,
                "runtimeBound": groupLayer != nil,
                "childCount": groupLayer?.children.count ?? 0,
                "children": (groupLayer?.children ?? []).map { ["id": $0.id, "label": $0.label, "tag": $0.tag, "childCount": $0.children.count] },
                "dirty": store.dirty,
                "canUndo": store.canUndo,
                "statusMessage": store.statusMessage,
                "reason": res?.reason as Any
            ]))

        case "motif_asset_library":
            guard let client = store.bridge, let current = store.draft.version,
                  args["bindTime"] == nil || bool(args["bindTime"]) != nil,
                  validText("action", "definition", "assetPath", "sourcePath", "primitive", "layerId", "parentId", "planDigest"),
                  validNumbers("start", "end", "offset", "rate", "volume", "x", "y", "z", "width", "height", "depth") else {
                return .error("Open a workspace and provide valid asset parameters.")
            }
            let action = str(args["action"]) ?? "list"
            if action == "list" {
                do { return .json(encodeCodable(try await client.assetCatalog())) }
                catch { return .error(error.localizedDescription) }
            }
            guard ["add", "place", "configure"].contains(action) else { return .error("Invalid library action") }
            let operation = "asset." + action
            var input = args.filter { !["action", "dryRun", "planDigest"].contains($0.key) }
            if action == "add" {
                guard input.count == 1, str(input["sourcePath"]) != nil else { return .error("add requires a sourcePath") }
            } else if action == "configure" {
                guard input.count == 2, str(input["layerId"]) != nil, case .array = input["args"] else {
                    return .error("configure requires a live layerId and a complete args array")
                }
            } else {
                guard ["sourcePath", "assetPath", "primitive"].compactMap({ str(input[$0]) }).count == 1,
                      num(input["start"]) != nil, num(input["end"]) != nil else {
                    return .error("place requires one source, start and end")
                }
                if input["layerId"] == nil { input["layerId"] = .string(store.nextAssetID()) }
            }
            let review = str(args["planDigest"])
            if bool(args["dryRun"]) == true {
                do {
                    guard await store.pauseForInteraction(), store.bridge === client,
                          current == store.draft.version else { return .error("Workspace changed") }
                    let intent = try await store.assetIntent(operation, input, client: client)
                    return .json(encodeCodable(try await client.inspectOperation(operation, params: intent)))
                } catch { return .error(error.localizedDescription) }
            }
            let previous = store.stageReadyGeneration
            let receipt = await store.changeAsset(operation, input, reviewed: review)
            if receipt.applied && store.autoUpdate { _ = await store.waitForStageReload(previousGeneration: previous) }
            return .json(encodeJSON([
                "applied": receipt.applied, "reason": receipt.reason as Any, "assetPath": receipt.assetPath as Any,
                "layerId": receipt.layerId as Any, "decision": receipt.decision.map(encodeCodable) as Any
            ]), isError: !receipt.applied)

        case "motif_timeline_control":
            let action = str(args["action"]) ?? "get"
            switch action {
            case "get":
                break
            case "seek":
                guard let t = num(args["time"]) else { return .error("seek requires time") }
                await store.seek(to: t)
            case "step":
                let delta = integer(args["frames"]) ?? 1
                await store.stepFrames(delta)
            case "play":
                store.startPlayback()
            case "pause":
                guard await store.pauseForInteraction() else { return .error("Could not bind the paused frame") }
            case "setInOut":
                func seconds(_ field: String) -> Double? {
                    if case .number(let value) = args[field] { return value }
                    return nil
                }
                let start = seconds("inTime"), end = seconds("outTime")
                guard args["inTime"] == nil || start != nil, args["outTime"] == nil || end != nil,
                      store.setExportMarks(start: start, end: end)
                else { return .error("setInOut requires numeric markers within the work and an ordered interval") }
            case "selectCue":
                guard let id = str(args["cueId"]) else { return .error("Missing cue id") }
                let matches = store.authorCues.filter { $0.id == id }
                guard matches.count == 1, let cue = matches.first, cue.start < store.duration else {
                    return .error("No unique author cue at this ID")
                }
                await store.seek(to: cue.start)
            case "selectPlacement":
                guard let id = str(args["placementId"]), let clip = store.placements.first(where: { $0.id == id }),
                      await store.selectPlacement(clip, additive: bool(args["additive"]) ?? false)
                else { return .error("Choose a current source placement") }
            case "selectAppearance":
                guard let id = str(args["layerId"]), let member = store.timelineView.observation(for: id),
                      validNumbers("time"), await store.revisit(member, at: num(args["time"])) else {
                    return .error("Choose a current member permanentId and a listed appearance start")
                }
            case "view":
                guard validText("query", "role", "layerId", "placementId"),
                      args["offset"] == nil || (integer(args["offset"]) ?? -1) >= 0 else {
                    return .error("Use a text filter and a nonnegative row offset")
                }
                var role = store.timelineView.role
                if let raw = str(args["role"]) {
                    role = LayerSemanticRole(rawValue: raw)
                    if raw != "all" && role == nil { return .error("Unknown layer role") }
                }
                var target: String?
                var expandID: String?
                if let id = str(args["layerId"]) {
                    guard args["placementId"] == nil else { return .error("Choose a layer or a placement") }
                    if let member = store.timelineView.observation(for: id), member.version == store.draft.version {
                        expandID = member.layerID
                        target = member.identity
                    } else {
                        guard await store.pauseForInteraction(), let row = store.findLayer(id: id, in: store.layers)
                        else { return .error("No unique layer or observed permanentId") }
                        expandID = row.id
                        target = row.permanentId
                    }
                } else if let id = str(args["placementId"]) {
                    guard store.placements.contains(where: { $0.id == id }) else { return .error("Unknown placement") }
                    target = id
                }
                guard args["pin"] == nil || target != nil, args["expanded"] == nil || expandID != nil else {
                    return .error("pin needs an exact target and expanded needs a layer")
                }
                if let expandID, let expanded = bool(args["expanded"]) {
                    if expanded { store.expandedLayerIds.insert(expandID) }
                    else { store.expandedLayerIds.remove(expandID) }
                }
                if let target, let pin = bool(args["pin"]), pin != store.timelineView.pinned.contains(target) {
                    store.toggleTimelinePin(target)
                }
                if let query = str(args["query"]) { store.timelineView.query = query }
                if let active = bool(args["activeOnly"]) { store.timelineView.activeOnly = active }
                store.timelineView.role = role
                let rows = store.timelineRows
                let offset = min(rows.count, integer(args["offset"]) ?? 0)
                let page: [[String: Any]] = rows.dropFirst(offset).prefix(250).map { row in
                    let time: Double? = row.layer == nil ? row.observation?.time : store.inspectedTime
                    let members: [[String: Any]] = row.observations.map { member in
                        ["permanentId": member.identity, "label": member.label, "role": member.role.rawValue,
                         "observedAt": member.time, "appearances": encodeCodable(member.appearances)]
                    }
                    let permanent: String? = row.layer?.persistentIdentity ?? row.observation?.identity
                    return ["id": row.id, "layerId": row.layer?.id as Any, "permanentId": permanent as Any,
                            "depth": row.depth, "label": row.label, "hasChildren": row.hasChildren, "members": members,
                            "temporaryCount": row.temporaryCount as Any, "placementIds": row.clips.map(\.id),
                            "observedAt": time as Any]
                }
                return .json(encodeJSON(["rowCount": rows.count, "rows": page, "offset": offset,
                                         "surveyProgress": store.timelineSurvey.progress as Any,
                                         "incomplete": store.timelineSurvey.incomplete || store.timelineSurvey.progress != nil,
                                         "fps": store.fps.value,
                                         "activeOnly": store.timelineView.activeOnly, "query": store.timelineView.query,
                                         "role": role?.rawValue ?? "all", "pinned": store.timelineView.pinned.sorted()]))
            case "setEditRange":
                let target: EditTimeTarget
                switch str(args["timeScope"]) {
                case "instance": target = .instance
                case "window":
                    guard let start = num(args["inTime"]), let end = num(args["outTime"]),
                          start >= 0, start <= store.currentTime, store.currentTime < end, end <= store.duration
                    else { return .error("Choose an ordered window containing the current time") }
                    target = .window(start, end)
                case "cue":
                    let id = str(args["cueId"])
                    let matching = store.activeCues.filter { id == nil || $0.id == id }
                    guard matching.count == 1, let cue = matching.first,
                          store.authorCues.filter({ $0.id == cue.id }).count == 1 else {
                        return .error("Choose one observed author interval")
                    }
                    target = .cue(cue.id)
                default: return .error("Choose instance, window or cue")
                }
                await store.setEditTimeTarget(target)
            case "setZoom":
                if let z = num(args["zoom"]) { store.setTimelineZoom(z) }
            case "setSnap":
                if let s = bool(args["snap"]) { store.timelineSnapEnabled = s }
            case "toggleCurveEditor":
                store.showCurveEditor = bool(args["show"]) ?? !store.showCurveEditor
                if let m = str(args["curveMode"]) {
                    store.curveGraphMode = (m == "speed") ? .speed : .value
                }
            case "move", "trimStart", "trimEnd", "split", "slip", "stretch", "stretchStart", "rate", "ripple":
                guard let ids = strArray(args["placementIds"]), !ids.isEmpty,
                      args["linkedIds"] == nil || strArray(args["linkedIds"]) != nil,
                      validText("planDigest"), validNumbers("time", "delta", "rate"),
                      await store.pauseForInteraction() else { return .error("Choose complete placement IDs and a current document") }
                var gaps: [MediaTimeRange] = []
                if let value = args["gaps"] {
                    guard case .array(let array) = value else { return .error("Expected an array of gaps") }
                    for entry in array {
                        guard case .object(let gap) = entry, gap.count == 2, let start = num(gap["start"]), let end = num(gap["end"]),
                              0 <= start, start < end, end <= store.duration else { return .error("Invalid gap") }
                        let a = MediaTick.fromSeconds(start)
                        gaps.append(.init(start: a, duration: .fromSeconds(end) - a))
                    }
                }
                let intent = store.placementIntent(action, ids, at: num(args["time"]), delta: num(args["delta"]),
                                                   rate: num(args["rate"]), linked: strArray(args["linkedIds"]) ?? [], gaps: gaps)
                if bool(args["dryRun"]) == true {
                    do { return .json(encodeCodable(try await store.planTimelineEdit(intent))) }
                    catch { return .error(error.localizedDescription) }
                }
                let generation = store.stageReadyGeneration
                let result = await store.editTimeline(intent, reviewed: str(args["planDigest"]))
                let refreshed: Bool
                if result.applied && store.autoUpdate {
                    refreshed = await store.waitForStageReload(previousGeneration: generation, timeoutSeconds: 12)
                } else { refreshed = false }
                return .json(encodeJSON([
                    "applied": result.applied, "stageReady": refreshed, "reason": result.reason as Any,
                    "decision": result.decision.map(encodeCodable) as Any, "placements": encodeCodable(store.placements)
                ]), isError: !result.applied)
            case "reorderShots":
                guard let ids = strArray(args["shotIds"]), ids.count >= 2, Set(ids).count == ids.count else {
                    return .error("reorderShots requires all shot IDs exactly once")
                }
                let prevGen = store.stageReadyGeneration
                let r = await store.reorderShots(ids)
                if r.applied && store.autoUpdate {
                    _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
                }
                return .json(encodeJSON([
                    "applied": r.applied,
                    "reason": r.reason as Any,
                    "authorCues": store.authorCues.map { ["id": $0.id, "label": $0.label, "start": $0.start, "end": $0.end] }
                ]))
            default:
                return .error("Unknown timeline action: \(action)")
            }
            return .json(encodeJSON([
                "currentTime": store.currentTime,
                "currentTick": String(store.currentTick.rawValue),
                "currentFrame": store.currentFrame,
                "timecode": store.fps.formatTimecode(at: store.currentTick),
                "duration": store.duration,
                "fps": store.fps.label,
                "isPlaying": store.isPlaying,
                "frameCurrent": store.hasCurrentRuntimeFrame,
                "inTime": store.inTime,
                "outTime": store.outTime,
                "zoom": store.timelineZoom,
                "timeScope": store.editTimeTarget.kind.rawValue,
                "placements": encodeCodable(store.placements),
                "lockedPlacementIds": store.lockedPlacementIDs.sorted(),
                "selectedPlacementIds": store.selectedPlacementIDs.sorted(),
                "selectedPermanentId": store.selectedLayer?.permanentId as Any,
                "snapEnabled": store.timelineSnapEnabled,
                "showCurveEditor": store.showCurveEditor,
                "curveMode": store.curveGraphMode == .speed ? "speed" : "value",
                "activeCues": store.activeCues.map(\.id),
                "cueCount": store.authorCues.count,
                "authorCues": store.authorCues.map { ["id": $0.id, "label": $0.label, "start": $0.start, "end": $0.end] },
                "resourceReloadCount": store.resourceManager.reloadCount,
                "layersCount": countLayers(store.layers)
            ]))

        case "motif_inspect_properties":
            let targetLayerId = str(args["layerId"]) ?? store.selectedLayerId
            guard let targetLayerId, !targetLayerId.isEmpty else {
                return .error("motif_inspect_properties requires layerId or an active selection")
            }
            guard let layer = store.findLayer(id: targetLayerId, in: store.layers) else {
                return .error("Layer is not present at the current playhead")
            }
            let version = store.stageVersion, time = store.currentTime
            let properties = await store.inspectLayerProperties(forLayerId: layer.id)
            guard store.hasCurrentRuntimeFrame, store.stageVersion == version, store.currentTime == time,
                  store.findLayer(id: layer.id, in: store.layers)?.permanentId == layer.permanentId else {
                return .error("The target changed while reading properties. Inspect the current frame again.")
            }
            return .json(encodeCodable(properties))

        case "motif_plan_edit", "motif_set_property":
            guard let id = str(args["layerId"]), let key = str(args["propertyKey"]),
                  let value = str(args["value"]), let layer = store.findLayer(id: id, in: store.layers),
                  layer.canOperate(key) else {
                return .error("A live layerId, propertyKey and value are required")
            }
            let trackId = str(args["trackId"])
            guard args["trackId"] == nil || trackId?.isEmpty == false else { return .error("Invalid trackId") }
            let scope = str(args["scope"]).flatMap(EditScopeChoice.init(rawValue:))
            guard args["scope"] == nil || scope != nil else { return .error("Invalid scope") }
            if name == "motif_plan_edit" {
                do {
                    let option = try await store.inspectPropertyEdit(layer: layer, key: key, value: value,
                                                                     target: .requested(trackId), scope: scope)
                    return .json(encodeCodable(option))
                } catch { return .error(error.localizedDescription) }
            }
            let previousGeneration = store.stageReadyGeneration
            let reviewed = str(args["planDigest"])
            guard args["planDigest"] == nil || reviewed?.isEmpty == false else { return .error("Invalid planDigest") }
            let result = await store.changeProperty(layerId: layer.id, key: key, value: value,
                                                   confirmShared: scope == .global, target: .requested(trackId),
                                                   scope: scope, reviewed: reviewed)
            let applied = result.applied
            if applied && store.autoUpdate {
                _ = await store.waitForStageReload(previousGeneration: previousGeneration, timeoutSeconds: 4)
            }
            return .json(encodeJSON([
                "applied": applied,
                "previewOnly": result.previewOnly == true,
                "reason": result.reason as Any,
                "decision": result.decision.map { encodeCodable($0) } as Any,
                "needsScopeConfirmation": result.needsScopeConfirmation == true,
                "layerId": layer.id,
                "propertyKey": key,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_calculate_expression":
            guard let layerId = str(args["layerId"]), let layer = store.findLayer(id: layerId, in: store.layers),
                  let key = str(args["propertyKey"]), let expected = str(args["expected"]),
                  case .object(let values) = args["values"], let client = store.frameSource else {
                return .error("Choose a current layer, property, expression and numeric operand values")
            }
            let numbers = values.compactMapValues { value -> Double? in
                if case .number(let n) = value, n.isFinite { return n }
                return nil
            }
            guard values.count == numbers.count else { return .error("Each operand must be a finite number") }
            let version = store.draft.version, time = store.currentTime
            do {
                let preview = try await client.calculateExpression(layerId: layer.id, propertyKey: key,
                                                                   expected: expected, values: numbers)
                guard store.frameSource === client, store.draft.version == version, store.currentTime == time else {
                    return .error("The inspected time or source changed. Inspect again.")
                }
                return .json(encodeCodable(preview))
            } catch { return .error(error.localizedDescription) }

        case "motif_edit_expression":
            guard let file = str(args["file"]),
                  let start = integer(args["start"]),
                  let end = integer(args["end"]),
                  let replacement = str(args["replacement"]), let layerId = str(args["layerId"]),
                  let propertyKey = str(args["propertyKey"]), let expected = str(args["expected"]) else {
                return .error("motif_edit_expression requires file, start, end, expected, replacement, layerId and propertyKey")
            }
            let scopeChoice = str(args["scope"]).flatMap(EditScopeChoice.init(rawValue:))
            let prevGen = store.stageReadyGeneration
            let res = await store.editPropertyExpression(
                file: file, start: start, end: end, replacement: replacement,
                layerId: layerId, propertyKey: propertyKey, scope: scopeChoice, expected: expected
            )
            if res?.applied == true && store.autoUpdate {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
            }
            return .json(encodeJSON([
                "applied": res?.applied ?? false,
                "rolledBack": res?.editResult.rolledBack ?? false,
                "decision": res?.editResult.decision.map { encodeCodable($0) } as Any,
                "reason": res?.editResult.reason as Any,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "canUndo": store.canUndo,
                "statusMessage": store.statusMessage
            ]))

        case "motif_list_animations":
            let tracksPayload: [[String: Any]] = store.animationTracks.map { tr in
                [
                    "id": tr.id,
                    "objectPermanentId": tr.objectPermanentId,
                    "instanceId": tr.instanceId,
                    "layerId": tr.layerId,
                    "layerLabel": tr.layerLabel,
                    "propertyKey": tr.propertyKey,
                    "mechanism": tr.mechanism.rawValue,
                    "sourceLocation": tr.sourceLocation.map(serializeLocation) as Any,
                    "isRealKeyframeTrack": tr.isRealKeyframeTrack,
                    "valueType": tr.valueType,
                    "editable": store.canEditTrack(tr),
                    "shared": tr.shared,
                    "durationSeconds": tr.durationTicks.seconds,
                    "pathTopologyStatus": tr.pathTopologyStatus as Any,
                    "keyframeCount": tr.keyframes.count,
                    "keyframes": tr.keyframes.map { kf in
                        [
                            "id": kf.id,
                            "time": kf.time.seconds,
                            "tick": kf.time.rawValue,
                            "value": kf.value.displayString,
                            "inInterp": kf.inInterp.rawValue,
                            "outInterp": kf.outInterp.rawValue
                        ]
                    }
                ]
            }
            return .json(encodeJSON([
                "frameCurrent": store.hasCurrentRuntimeFrame,
                "time": store.inspectedTime as Any,
                "trackCount": store.animationTracks.count,
                "realTrackCount": store.animationTracks.filter(\.isRealKeyframeTrack).count,
                "tracks": tracksPayload,
                "defs": [
                    "gradients": store.availableDefsGradients,
                    "patterns": store.availableDefsPatterns,
                    "filters": store.availableDefsFilters,
                    "clipPaths": store.availableDefsClipPaths,
                    "masks": store.availableDefsMasks
                ]
            ]))

        case "motif_edit_keyframe":
            guard let action = str(args["action"]),
                  let layerId = str(args["layerId"]),
                  let propertyKey = str(args["propertyKey"]) else {
                return .error("motif_edit_keyframe requires action, layerId, propertyKey")
            }
            guard let target = store.findLayer(id: layerId, in: store.layers), target.canOperate(propertyKey) else {
                return .error("The target layer is not present or operable")
            }
            let mech = str(args["mechanism"]).flatMap(AnimationSourceMechanism.init(rawValue:))
            guard args["mechanism"] == nil || mech != nil else { return .error("Unknown animation mechanism") }
            let time = num(args["time"])
            let deltaTime = num(args["deltaTime"])
            let valStr: String? = str(args["value"]) ?? num(args["value"]).map { String($0) }
            let valType = str(args["valueType"])
            let kfId = str(args["keyframeId"])
            let parsedIds = strArray(args["keyframeIds"])
            guard args["keyframeId"] == nil || kfId?.isEmpty == false,
                  args["keyframeIds"] == nil || parsedIds?.isEmpty == false,
                  args["time"] == nil || time != nil,
                  args["deltaTime"] == nil || deltaTime != nil,
                  args["value"] == nil || valStr != nil else {
                return .error("Invalid keyframe selection, time or value")
            }
            let kfIds = parsedIds ?? []
            let inInterp = str(args["inInterp"]).flatMap(KeyframeInterp.init(rawValue:))
            let outInterp = str(args["outInterp"]).flatMap(KeyframeInterp.init(rawValue:))
            func ease(_ key: String) -> TemporalEase? {
                guard case .object(let fields) = args[key], let speed = num(fields["speed"]),
                      let influence = num(fields["influence"]), (0...1).contains(influence) else { return nil }
                return TemporalEase(speed: speed, influence: influence)
            }
            let inEase = ease("inEase"), outEase = ease("outEase")
            guard args["inInterp"] == nil || inInterp != nil,
                  args["outInterp"] == nil || outInterp != nil,
                  args["inEase"] == nil || inEase != nil, args["outEase"] == nil || outEase != nil,
                  args["valueType"] == nil || valType != nil,
                  args["normalizePathMorph"] == nil || bool(args["normalizePathMorph"]) != nil else {
                return .error("Invalid interpolation, ease handle or value type")
            }
            var expected: AnimationTrack?
            if let requested = args["trackId"] {
                guard let id = str(requested) else { return .error("Invalid trackId") }
                let matches = store.tracks(for: target, key: propertyKey).filter { $0.id == id }
                guard matches.count == 1, let track = matches.first, mech == nil || track.mechanism == mech else {
                    return .error("Track is absent, ambiguous or does not match this layer and property")
                }
                expected = track
            }
            let normalizeMorph = bool(args["normalizePathMorph"]) ?? false
            let prevGen = store.stageReadyGeneration
            let res = await store.editAnimationKeyframe(
                action: action, layerId: target.id, propertyKey: propertyKey, mechanism: mech,
                time: time, deltaTime: deltaTime, value: valStr, valueType: valType,
                keyframeId: kfId, keyframeIds: kfIds, inInterp: inInterp, outInterp: outInterp,
                inEase: inEase, outEase: outEase, normalizePathMorph: normalizeMorph,
                confirmShared: str(args["scope"]) == "global", expectedTrack: expected
            )
            var published: AnimationTrack?
            if res.applied && store.autoUpdate,
               await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0),
               store.frameSource != nil, store.draft.version == res.receipt.snapshot?.version,
               let owner = store.findLayer(id: target.permanentId, in: store.layers),
               owner.permanentId == target.permanentId {
                published = store.inspectorTrack(for: owner, key: propertyKey, target: .requested(expected?.id ?? res.track?.id))
            }
            let trackID: String? = published?.id ?? res.track?.id ?? expected?.id
            return .json(encodeJSON([
                "applied": res.applied,
                "reason": res.reason as Any,
                "decision": res.receipt.decision.map { encodeCodable($0) } as Any,
                "trackId": trackID as Any,
                "keyframeCount": published?.keyframes.count as Any,
                "pathCompatibility": res.pathCompatibility as Any,
                "dirty": store.dirty,
                "canUndo": store.canUndo,
                "statusMessage": store.statusMessage
            ]))

        case "motif_evaluate_track":
            guard let trackId = str(args["trackId"]), let t = num(args["time"]) else {
                return .error("motif_evaluate_track requires trackId and time")
            }
            guard let eval = await store.evaluateObservedTrack(trackId: trackId, atSeconds: t) else {
                return .error("Track not found or empty: \(trackId)")
            }
            return .json(encodeJSON([
                "trackId": eval.trackId,
                "time": eval.timeSeconds,
                "tick": eval.tick.rawValue,
                "value": eval.valueString,
                "velocity": eval.velocity,
                "speed": eval.speed,
                "isRealKeyframeTrack": eval.isRealKeyframeTrack,
                "pathCompatibility": eval.pathCompatibility as Any,
                "steppedReason": eval.steppedReason as Any
            ]))

        case "motif_import_image":
            guard let sourcePath = str(args["sourcePath"]), !sourcePath.isEmpty else {
                return .error("motif_import_image requires sourcePath")
            }
            guard validNumbers("x", "y", "width", "height"), validText("label", "parentId")
            else { return .error("Invalid image placement") }
            let x = num(args["x"])
            let y = num(args["y"])
            let w = num(args["width"]) ?? 0
            let h = num(args["height"]) ?? 0
            let label = str(args["label"])
            let parentId = str(args["parentId"])
            let prevGen = store.stageReadyGeneration
            let res = await store.importImageAsset(
                sourcePath: sourcePath, x: x, y: y, width: w, height: h, label: label, parentGroupId: parentId
            )
            if res.applied && store.autoUpdate && store.stageReadyGeneration <= prevGen {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
            }
            let runtime = await createdRuntime(res.applied ? res.layerId : nil, in: store)
            return .json(encodeJSON([
                "applied": res.applied,
                "decision": res.editResult.decision.map { encodeCodable($0) } as Any,
                "layerId": res.layerId as Any,
                "runtimeBound": runtime != nil,
                "assetPath": res.assetPath as Any,
                "reason": res.reason as Any,
                "dirty": store.dirty,
                "canUndo": store.canUndo,
                "runtimeNode": runtime.map { serializeRuntimeNode($0.node) } as Any
            ]))

        case "motif_audio_control":
            let action = str(args["action"]) ?? "get"
            guard validText("action", "sourcePath"), validNumbers("offsetSeconds", "inSeconds", "outSeconds"),
                  args["muted"] == nil || action == "setMute",
                  args["sourcePath"] == nil || action == "import",
                  args["offsetSeconds"] == nil || action == "setOffset",
                  (args["inSeconds"] == nil && args["outSeconds"] == nil) || action == "setRange"
            else { return .error("Invalid audio parameters") }
            switch action {
            case "get":
                break
            case "import":
                guard let path = str(args["sourcePath"]), !path.isEmpty else {
                    return .error("audio import requires sourcePath")
                }
                let res = await store.importAudioAsset(sourcePath: path)
                return .json(encodeJSON([
                    "applied": res.applied,
                    "decision": res.editResult.decision.map { encodeCodable($0) } as Any,
                    "assetPath": res.assetPath as Any,
                    "fileName": res.fileName as Any,
                    "reason": res.reason as Any,
                    "duration": store.audioTrack.durationTicks.seconds,
                    "waveformBinCount": store.waveformPeaks.count
                ]))
            case "setMute":
                let muted = bool(args["muted"]) ?? !store.isAudioMuted
                if muted != store.isAudioMuted { store.toggleAudioMute() }
            case "setOffset":
                guard let off = num(args["offsetSeconds"]) else { return .error("Missing offsetSeconds") }
                store.setAudioOffset(off)
            case "setRange":
                let inS = num(args["inSeconds"]) ?? store.audioTrack.inTick.seconds
                let outS = num(args["outSeconds"]) ?? store.audioTrack.outTick.seconds
                guard args["inSeconds"] != nil || args["outSeconds"] != nil, inS >= 0, outS >= inS else {
                    return .error("Audio range requires a non-negative start and an end at or after it")
                }
                store.setAudioRange(inSeconds: inS, outSeconds: outS)
            default:
                return .error("Unknown audio action: \(action)")
            }
            return .json(encodeJSON([
                "hasAudio": store.audioURL != nil,
                "fileName": store.audioTrack.fileName as Any,
                "durationSeconds": store.audioTrack.durationTicks.seconds,
                "offsetSeconds": store.audioTrack.offsetTicks.seconds,
                "inSeconds": store.audioTrack.inTick.seconds,
                "outSeconds": store.audioTrack.outTick.seconds,
                "muted": store.isAudioMuted,
                "waveformBinCount": store.waveformPeaks.count
            ]))

        case "motif_source_inspect":
            let action = str(args["action"]) ?? "read"
            switch action {
            case "read":
                let file = str(args["file"]) ?? store.activeTab
                guard store.files[file] != nil || store.draft.pendingText(for: file) != nil else {
                    return .error("File not found in project: \(file)")
                }
                let content = store.editorText(for: file)
                let lines = content.components(separatedBy: "\n")
                let startLine = max(1, integer(args["startLine"]) ?? 1)
                let endLine = min(lines.count, integer(args["endLine"]) ?? min(lines.count, min(lines.count, startLine) + 120))
                let slice = startLine <= endLine ? lines[(startLine - 1)...(endLine - 1)].joined(separator: "\n") : ""
                return .json(encodeJSON([
                    "file": file,
                    "revision": store.draft.revision as Any,
                    "pending": store.draft.textQueue.contains { $0.file == file },
                    "version": store.draft.sourceVersion(for: file) as Any,
                    "totalLines": lines.count,
                    "startLine": startLine,
                    "endLine": endLine,
                    "dirty": store.dirtyFiles.contains(file),
                    "activeTab": store.activeTab,
                    "highlightedLocation": store.highlightedLocation.map(serializeLocation) as Any,
                    "content": slice
                ]))
            case "diff":
                let diffs = await store.getDiffsWithoutSheet()
                return .json(encodeJSON([
                    "dirty": store.dirty,
                    "dirtyFiles": store.dirtyFiles.sorted(),
                    "diffs": diffs.map { ["file": $0.file, "unifiedDiff": $0.unifiedDiff] }
                ]))
            case "openTab":
                guard let file = str(args["file"]), store.files[file] != nil || store.draft.pendingText(for: file) != nil else {
                    return .error("Unknown file")
                }
                store.openFileTab(file)
                return .json(encodeJSON(["activeTab": store.activeTab, "openTabs": store.openTabs]))
            case "setText":
                guard let file = str(args["file"]), let text = str(args["text"]) else {
                    return .error("setText requires file and text")
                }
                guard let expected = str(args["expectedVersion"]) else {
                    return .error("setText requires expectedVersion from the last read of this file")
                }
                let prevGen = store.stageReadyGeneration
                let version = store.stageVersion
                do { try await store.replaceSource(file: file, text: text, expectedVersion: expected) }
                catch { return .error(error.localizedDescription) }
                if store.stageVersion != version && store.autoUpdate && store.errorBanner == nil {
                    _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4.0)
                }
                return .json(encodeJSON([
                    "file": file,
                    "revision": store.draft.revision as Any,
                    "version": store.draft.sourceVersion(for: file) as Any,
                    "dirty": store.dirty,
                    "dirtyFiles": store.dirtyFiles.sorted(),
                    "error": store.errorBanner as Any
                ]))
            default:
                return .error("Unknown source_inspect action: \(action)")
            }

        case "motif_history":
            let action = str(args["action"]) ?? "status"
            guard validText("action"), ["undo", "redo", "status"].contains(action) else {
                return .error("Unknown history action")
            }
            let prevGen = store.stageReadyGeneration
            let previous = store.stageVersion
            let result: WorkbenchStore.HistoryOutcome?
            switch action {
            case "undo": result = await store.undo()
            case "redo": result = await store.redo()
            default: result = nil
            }
            let version = store.draft.version
            if store.stageVersion != previous, store.errorBanner == nil {
                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 4)
            }
            return .json(encodeJSON([
                "action": action,
                "applied": result?.applied ?? false,
                "discardedInput": result?.discardedInput ?? false,
                "reason": result?.reason as Any,
                "version": version.map { encodeCodable($0) } as Any,
                "canUndo": store.canUndo,
                "canRedo": store.canRedo,
                "dirty": store.dirty,
                "dirtyFiles": store.dirtyFiles.sorted(),
                "statusMessage": store.statusMessage,
                "error": store.errorBanner as Any
            ]))

        case "motif_inspect_runtime_render":
            let layerIds = strArray(args["layerIds"])
            let captureSnapshot = bool(args["captureSnapshot"]) ?? false
            let report = await store.inspectRuntimeNodes(layerIds: layerIds)
            var snapshotInfo: [String: Any] = ["captured": false]
            if captureSnapshot, let img = await store.onStageCaptureSnapshot?() {
                snapshotInfo = [
                    "captured": true,
                    "width": Int(img.size.width),
                    "height": Int(img.size.height)
                ]
            }
            return .json(encodeJSON([
                "ok": report?.ok ?? false,
                "hasSvg": report?.hasSvg ?? false,
                "time": report?.time ?? store.currentTime,
                "nodes": (report?.nodes ?? []).map(serializeRuntimeNode),
                "snapshot": snapshotInfo
            ]))

        case "motif_export":
            let action = str(args["action"]) ?? "preflight"
            let format = str(args["format"]).flatMap(ExportFormat.init(rawValue:))
            let range = str(args["rangeMode"]).flatMap(ExportRangeMode.init(rawValue:))
            let width = integer(args["width"])
            let height = integer(args["height"])
            let alpha = bool(args["includeAlpha"])
            let path = str(args["outputPath"])
            guard args["action"] == nil || str(args["action"]) != nil,
                  action == "run" || action == "preflight",
                  args["format"] == nil || format != nil,
                  args["rangeMode"] == nil || range != nil,
                  args["includeAlpha"] == nil || alpha != nil,
                  args["width"] == nil || width.map(ExportRequest.dimensionRange.contains) == true,
                  args["height"] == nil || height.map(ExportRequest.dimensionRange.contains) == true,
                  (args["outputPath"] == nil && action != "run") ||
                    path.map({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) == true
            else { return .error("Invalid export options or missing absolute outputPath") }
            guard !store.isExporting else { return .error("An export is already running") }

            if let format { store.exportFormat = format }
            if let width { store.exportWidth = width }
            if let height { store.exportHeight = height }
            if let range { store.exportRangeMode = range }
            if let alpha { store.exportIncludeAlpha = alpha }
            let destination = path.map { URL(fileURLWithPath: $0) }
            if action == "preflight" {
                do {
                    let report = try await store.requestExportPreflight(outputURL: destination)
                    return .json(encodeCodable(report))
                } catch { return .error(error.localizedDescription) }
            }
            guard let destination else { return .error("run requires outputPath") }
            do {
                let result = try await store.runExport(to: destination)
                return .json(encodeCodable(result))
            } catch {
                return .json(encodeJSON(["status": "failed", "error": error.localizedDescription]), isError: true)
            }

        case "motif_get_diagnostics":
            let scan = await store.scanExternalChanges()
            return .json(encodeJSON([
                "errorBanner": store.errorBanner as Any,
                "statusMessage": store.statusMessage,
                "rssMB": ProcessMetrics.currentRSSMB(),
                "resourceReloadCount": store.resourceManager.reloadCount,
                "externalConflictsCount": scan?.conflicts.count ?? 0,
                "logs": store.diagnosticLogs.suffix(50).map { [
                    "timestamp": $0.timestamp,
                    "level": $0.level,
                    "source": $0.source,
                    "message": $0.message
                ] }
            ]))

        default:
            return .error("Unknown tool: \(name)")
        }
    }

    // MARK: - Helpers

    // A missing target produces a diagnostic row with found=false. A newly
    // written draft can also precede the stage reload by several frames.
    @MainActor
    private func createdRuntime(_ id: String?, in store: WorkbenchStore) async -> (layer: MotifLayer, node: RuntimeDOMNodeState)? {
        let generation = store.frameGeneration
        guard let id, !store.draft.needsReload, !store.isPlaying,
              let layer = store.findLayer(id: id, in: store.layers), layer.domId == id, let token = layer.runtimeToken,
              let report = await store.inspectRuntimeNodes(layerIds: [layer.id]), report.ok,
              let time = report.time, abs(time - store.currentTime) < 0.0001,
              let node = report.nodes.first, node.found, node.id == layer.id,
              generation == store.frameGeneration, !store.draft.needsReload,
              store.findLayer(id: layer.permanentId, in: store.layers)?.runtimeToken == token else { return nil }
        return (layer, node)
    }

    private func str(_ val: MotifJSONValue?) -> String? {
        if case .string(let s) = val { return s }
        return nil
    }

    private func num(_ val: MotifJSONValue?) -> Double? {
        switch val {
        case .number(let n) where n.isFinite: return n
        case .string(let s): return Double(s).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }

    private func integer(_ val: MotifJSONValue?) -> Int? {
        num(val).flatMap { Int(exactly: $0) }
    }

    private func bool(_ val: MotifJSONValue?) -> Bool? {
        if case .bool(let b) = val { return b }
        return nil
    }

    private func strArray(_ val: MotifJSONValue?) -> [String]? {
        guard case .array(let arr) = val else { return nil }
        let values = arr.compactMap { str($0) }
        guard values.count == arr.count, values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        return values
    }

    private func countLayers(_ list: [MotifLayer]) -> Int {
        list.reduce(0) { $0 + 1 + countLayers($1.children) }
    }

    private func collectIds(_ list: [MotifLayer], where predicate: (MotifLayer) -> Bool) -> [String] {
        var out: [String] = []
        for item in list {
            if predicate(item) { out.append(item.id) }
            out.append(contentsOf: collectIds(item.children, where: predicate))
        }
        return out
    }

    @MainActor
    private func flattenLayers(_ list: [MotifLayer], frameCurrent: Bool, into out: inout [[String: Any]]) {
        for item in list {
            let dict = serializeLayer(item, frameCurrent: frameCurrent, recursive: false)
            out.append(dict)
            flattenLayers(item.children, frameCurrent: frameCurrent, into: &out)
        }
    }

    private func serializeRect(_ r: LayerRect) -> [String: Any] {
        ["x": r.x, "y": r.y, "width": r.width, "height": r.height, "pivotX": r.pivotX, "pivotY": r.pivotY]
    }

    private func serializeLocation(_ loc: SourceLocation) -> [String: Any] {
        [
            "file": loc.file,
            "start": loc.start,
            "end": loc.end,
            "line": loc.line as Any,
            "column": loc.column as Any,
            "label": loc.label as Any
        ]
    }

    @MainActor
    private func serializeLayer(_ layer: MotifLayer, frameCurrent: Bool, recursive: Bool = true) -> [String: Any] {
        var result: [String: Any] = [
            "id": layer.id,
            "permanentId": layer.persistentIdentity as Any,
            "identityStability": layer.stability.rawValue,
            "dynamicCount": layer.dynamicCount as Any,
            "hierarchyAddress": layer.hierarchyAddress,
            "domId": layer.domId as Any,
            "tag": layer.tag,
            "namespaceURI": layer.namespaceURI as Any,
            "label": layer.label,
            "kind": layer.kind.rawValue,
            "semanticRole": layer.semanticRole.rawValue,
            "runtimeOperable": frameCurrent && layer.runtimeOperable,
            "positionLocked": layer.isLocked(for: "transform"),
            "contentLocked": layer.isLocked(for: "d"),
            "bindingOrigin": layer.bindingOrigin.map { origin in
                [
                    "revision": origin.revision,
                    "index": origin.index,
                    "memberCount": origin.memberCount as Any,
                    "memberIndex": origin.memberIndex as Any,
                    "iterationIndex": origin.iterationIndex as Any,
                    "keyAttribute": origin.keyAttribute as Any,
                    "reusedMarkup": origin.reusedMarkup as Any,
                    "callsiteIndices": origin.callsiteIndices as Any
                ] as [String: Any]
            } as Any,
            "parentId": layer.parentId as Any,
            "selfVisible": layer.selfVisible,
            "effectiveVisible": layer.visible,
            "renderedVisible": layer.renderedVisible as Any,
            "selfLocked": layer.selfLocked,
            "effectiveLocked": layer.locked,
            "solo": layer.solo,
            "elementPath": layer.elementPath as Any,
            "rect": layer.rect.map(serializeRect) as Any,
            "mapping": [
                "status": layer.mapping.status.rawValue,
                "precision": layer.mapping.precision.rawValue,
                "locatable": layer.mapping.locatable,
                "fallbackTier": layer.mapping.fallbackTier?.rawValue as Any,
                "fallbackLabel": layer.mapping.fallbackLabel as Any,
                "callsite": layer.mapping.callsite.map(serializeLocation) as Any,
                "definition": layer.mapping.definition.map(serializeLocation) as Any,
                "reason": layer.mapping.reason as Any
            ],
            "compositing": [
                "opacity": layer.compositing.opacity,
                "blendMode": layer.compositing.blendMode.rawValue,
                "maskRef": layer.compositing.maskRef as Any,
                "clipPathRef": layer.compositing.clipPathRef as Any
            ],
        ]
        if frameCurrent {
            if let object = layer.three { result["three"] = encodeCodable(object) }
            if let id = store?.livePlacementID(for: layer) { result["placementId"] = id }
        }
        if let warning = layer.cameraWarning { result["cameraWarning"] = warning }
        if recursive { result["children"] = layer.children.map { serializeLayer($0, frameCurrent: frameCurrent) } }
        return result
    }

    private func serializeRuntimeNode(_ n: RuntimeDOMNodeState) -> [String: Any] {
        [
            "id": n.id as Any,
            "found": n.found,
            "tag": n.tag as Any,
            "elementPath": n.elementPath as Any,
            "computedVisibility": n.computedVisibility as Any,
            "computedOpacity": n.computedOpacity as Any,
            "computedDisplay": n.computedDisplay as Any,
            "computedPointerEvents": n.computedPointerEvents as Any,
            "renderedVisible": n.renderedVisible,
            "transformAttr": n.transformAttr as Any,
            "rect": n.rect.map { ["x": $0.x, "y": $0.y, "width": $0.width, "height": $0.height] } as Any
        ]
    }

    private func encodeRuntimeReport(_ r: RuntimeDOMInspectionReport) -> [String: Any] {
        [
            "ok": r.ok,
            "hasSvg": r.hasSvg,
            "time": r.time as Any,
            "nodes": r.nodes.map(serializeRuntimeNode)
        ]
    }

    private func encodeJSON(_ dict: [String: Any]) -> MotifJSONValue {
        let sanitized = sanitizeForJSON(dict)
        guard let data = try? JSONSerialization.data(withJSONObject: sanitized),
              let decoded = try? JSONDecoder().decode(MotifJSONValue.self, from: data) else {
            return .object(["error": .string("Failed to serialize JSON")])
        }
        return decoded
    }

    private func encodeCodable<T: Encodable>(_ value: T) -> MotifJSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(MotifJSONValue.self, from: data) else {
            return .object(["error": .string("Failed to encode codable result")])
        }
        return decoded
    }

    private func sanitizeForJSON(_ value: Any) -> Any {
        if let json = value as? MotifJSONValue,
           let data = try? JSONEncoder().encode(json),
           let plain = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) { return plain }
        if value is NSNull { return NSNull() }
        if let opt = value as? OptionalProtocol {
            if let unwrapped = opt.unwrappedValue {
                return sanitizeForJSON(unwrapped)
            }
            return NSNull()
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = sanitizeForJSON(v) }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map(sanitizeForJSON)
        }
        if let d = value as? Double, !d.isFinite {
            return NSNull()
        }
        return value
    }

    // MARK: - Tool Schema Definitions

    private static func objSchema(_ props: [String: MotifJSONValue], required: [String] = []) -> MotifJSONValue {
        var schema: [String: MotifJSONValue] = [
            "type": .string("object"),
            "properties": .object(props)
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map { .string($0) })
        }
        return .object(schema)
    }

    private static func prop(_ type: String, _ desc: String) -> MotifJSONValue {
        .object(["type": .string(type), "description": .string(desc)])
    }

    private static let toolDefinitions: [MotifMCPToolDefinition] = [
        MotifMCPToolDefinition(
            name: "motif_get_app_state",
            description: "Query Motif Code application state: open project, entry, dirty files, undo/redo, author cues, timeline clock, selection, visibility/solo, errors, and MCP session status.",
            inputSchema: objSchema([:])
        ),
        MotifMCPToolDefinition(
            name: "motif_open_project",
            description: "Open a Motif Code animation project folder or HTML entry and wait for WKWebView stage ready.",
            inputSchema: objSchema([
                "path": prop("string", "Absolute path to project directory or entry file"),
                "entry": prop("string", "Optional relative entry file path"),
                "discardUnsaved": prop("boolean", "Discard unsaved edits on currently open project if any")
            ], required: ["path"])
        ),
        MotifMCPToolDefinition(
            name: "motif_close_project",
            description: "Close the currently open project (enforces unsaved guard unless discardUnsaved is true).",
            inputSchema: objSchema([
                "discardUnsaved": prop("boolean", "Discard unsaved edits when closing")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_select_entry",
            description: "Switch the active animation entry file inside the current project.",
            inputSchema: objSchema(["entry": prop("string", "Relative entry path")], required: ["entry"])
        ),
        MotifMCPToolDefinition(
            name: "motif_save_project",
            description: "Atomically save modified project source files and persistent .motif/ metadata. Fails if syntax or runtime errors exist.",
            inputSchema: objSchema([:])
        ),
        MotifMCPToolDefinition(
            name: "motif_check_unsaved_guard",
            description: "Inspect or exercise the unsaved-changes protection guard for window close, app quit, project switch, project close, or dirty tab close.",
            inputSchema: objSchema([
                "target": prop("string", "closeWindow | quitApp | switchProject | closeProject | closeTab"),
                "action": prop("string", "check | save | discard | cancel"),
                "file": prop("string", "Relative file path when target is closeTab")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_get_layers",
            description: "Return the inspected hierarchy, time and frameCurrent. Live nodes include a placementId when the source window is known. During playback this may be the last paused snapshot. Only a non-null permanentId can be resolved across frames. For structural nodes use id on the current frame. elementPath is frame-local.",
            inputSchema: objSchema([
                "flat": prop("boolean", "Return flattened list instead of nested tree"),
                "includeRuntime": prop("boolean", "Refresh runtime layers from WKWebView before returning (default true)")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_select_layer",
            description: "Select a layer by id or permanentId, auto-expanding ancestors, scrolling Layers panel, and jumping to source location.",
            inputSchema: objSchema([
                "layerId": prop("string", "Layer id or permanentId"),
                "mode": prop("string", "single | toggle | clear"),
                "jumpToSource": prop("boolean", "Jump source editor to mapped location (default true)")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_hit_test_canvas",
            description: "Hit-test a normalized canvas coordinate (0..1, 0..1) in WKWebView, skipping hidden and locked objects, and optionally auto-selecting the hit layer.",
            inputSchema: objSchema([
                "normX": prop("number", "Normalized X coordinate (0..1)"),
                "normY": prop("number", "Normalized Y coordinate (0..1)"),
                "altKey": prop("boolean", "Cycle to underlying overlapping layer"),
                "select": prop("boolean", "Apply selection & auto-expand/scroll (default true)")
            ], required: ["normX", "normY"])
        ),
        MotifMCPToolDefinition(
            name: "motif_set_layer_visibility",
            description: "Set or toggle a layer's own visibility and verify real computed DOM visibility of the layer and its descendants in WKWebView.",
            inputSchema: objSchema([
                "layerId": prop("string", "Layer id or permanentId"),
                "visible": prop("boolean", "Target selfVisible state; omit to toggle")
            ], required: ["layerId"])
        ),
        MotifMCPToolDefinition(
            name: "motif_set_layer_solo",
            description: "Set, toggle, or clear layer solo mode and verify real DOM computed visibility across the stage.",
            inputSchema: objSchema([
                "action": prop("string", "set | toggle | clear"),
                "layerId": prop("string", "Target layer id or permanentId")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_set_layer_lock",
            description: "Set or toggle lock state on a layer (cascades effectiveLocked to descendants).",
            inputSchema: objSchema([
                "layerId": prop("string", "Layer id or permanentId"),
                "locked": prop("boolean", "Target selfLocked state; omit to toggle")
            ], required: ["layerId"])
        ),
        MotifMCPToolDefinition(
            name: "motif_layer_structure",
            description: "Perform source-backed layer structure operations: create, delete, duplicate, rename, reorder, group, ungroup.",
            inputSchema: objSchema([
                "action": prop("string", "create | delete | duplicate | rename | reorder | group | ungroup"),
                "layerId": prop("string", "Single target layer id"),
                "layerIds": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                "groupId": prop("string", "Group id for ungroup"),
                "parentId": prop("string", "Parent group id for create"),
                "tag": prop("string", "SVG tag for create (rect|circle|g)"),
                "label": prop("string", "Display label for create/group"),
                "newLabel": prop("string", "New label for rename"),
                "direction": prop("string", "up | down for reorder"),
                "targetParentId": prop("string", "Target parent for reorder"),
                "targetIndex": prop("number", "Target index for reorder")
            ], required: ["action"])
        ),
        MotifMCPToolDefinition(
            name: "motif_set_layer_compositing",
            description: "Update a layer's opacity, blendMode, maskRef, or clipPathRef (writes to source or reports previewOnly honestly).",
            inputSchema: objSchema([
                "scope": prop("string", "Use global only to confirm changes to a shared animation"),
                "layerId": prop("string", "Target layer id"),
                "trackId": prop("string", "Choose one track for a single animated property. Multiple tracks without a choice only preview."),
                "opacity": prop("number", "Opacity 0..1"),
                "blendMode": prop("string", "SVG/CSS blend mode name"),
                "maskRef": prop("string", "Mask id in <defs> or null to clear"),
                "clipPathRef": prop("string", "ClipPath id in <defs> or null to clear")
            ], required: ["layerId"])
        ),
        MotifMCPToolDefinition(
            name: "motif_transform_layer",
            description: "Commit a relative transform (move, scale, rotation) on a layer through SourceBridge, returning scope analysis, diffs, and verified post-edit runtime geometry.",
            inputSchema: objSchema([
                "layerId": prop("string", "Target layer id or permanentId"),
                "dx": prop("number", "Delta X in SVG stage units"),
                "dy": prop("number", "Delta Y in SVG stage units"),
                "scale": prop("number", "Uniform scale multiplier"),
                "scaleX": prop("number", "Scale X multiplier"),
                "scaleY": prop("number", "Scale Y multiplier"),
                "rotation": prop("number", "Delta rotation in degrees"),
                "dRotDeg": prop("number", "Alternate name for rotation. Supply only one rotation value."),
                "pivotX": prop("number", "Optional pivot X"),
                "pivotY": prop("number", "Optional pivot Y"),
                "scope": prop("string", "Optional edit scope: local | generator | global")
            ], required: ["layerId"])
        ),
        MotifMCPToolDefinition(
            name: "motif_vector_edit",
            description: "Inspect CTM-projected SVG path anchors/handles, move anchors/handles, or run path operations (toggleClose, close, open, insertAnchor, deleteAnchor, setAnchorKind, splitAtAnchor, splitSegment, joinSubpaths, reverse, exit).",
            inputSchema: objSchema([
                "action": prop("string", "inspect | moveAnchor | moveHandle | toggleClose | close | open | insertAnchor | deleteAnchor | setAnchorKind | splitAtAnchor | splitSegment | joinSubpaths | reverse | exit"),
                "layerId": prop("string", "Optional layer id to select before vector op"),
                "trackId": prop("string", "Target d track from motif_list_animations. Omit for current-frame preview when multiple d tracks exist."),
                "subpath": prop("number", "Subpath index (default 0)"),
                "index": prop("number", "Anchor index, required for moveAnchor, moveHandle, deleteAnchor, splitAtAnchor and setAnchorKind"),
                "segmentIndex": prop("number", "For insertAnchor/splitSegment supply segmentIndex or the start anchor index"),
                "t": prop("number", "Subdivision parameter 0..1 (default 0.5)"),
                "dx": prop("number", "Anchor delta X"),
                "dy": prop("number", "Anchor delta Y"),
                "x": prop("number", "Handle target X for moveHandle"),
                "y": prop("number", "Handle target Y for moveHandle"),
                "isOutgoing": prop("boolean", "true for handleOut, false for handleIn"),
                "breakSymmetry": prop("boolean", "Break handle symmetry (Alt-drag)"),
                "coordSpace": prop("string", "stage (default, unprojects via CTM inverse) | local"),
                "kind": prop("string", "corner | smooth | symmetric (for setAnchorKind)"),
                "secondSubpath": prop("number", "Second subpath index for joinSubpaths"),
                "scope": prop("string", "Optional edit scope: local | global")
            ], required: ["action"])
        ),
        MotifMCPToolDefinition(
            name: "motif_vector_create",
            description: "Create an SVG shape or path (rectangle, ellipse, line, polygon, star, pen, pencil, text) directly in source in stage coordinates.",
            inputSchema: objSchema([
                "kind": prop("string", "rectangle | ellipse | line | polygon | star | pen | pencil | text"),
                "x": prop("number", "Top-left X in stage coordinates"),
                "y": prop("number", "Top-left Y in stage coordinates"),
                "width": prop("number", "Width in stage coordinates"),
                "height": prop("number", "Height in stage coordinates"),
                "cornerRadius": prop("number", "Corner radius for rectangle"),
                "sides": prop("number", "Side count for polygon (3..65536)"),
                "starPoints": prop("number", "Point count for star (3..65536)"),
                "starInnerRatio": prop("number", "Inner/outer radius ratio for star (0.15..0.92)"),
                "pathD": prop("string", "Explicit SVG path d for pen/path"),
                "points": .object([
                    "type": .string("array"),
                    "description": .string("Array of {x, y} points for line/pencil"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "x": prop("number", "Stage X coordinate"),
                            "y": prop("number", "Stage Y coordinate")
                        ]),
                        "required": .array([.string("x"), .string("y")])
                    ])
                ]),
                "text": prop("string", "Text content for text tool"),
                "label": prop("string", "Optional human-readable layer label"),
                "fill": prop("string", "Fill color or 'none'"),
                "stroke": prop("string", "Stroke color or 'none'"),
                "strokeWidth": prop("number", "Stroke width"),
                "opacity": prop("number", "Opacity 0..1"),
                "parentId": prop("string", "Optional current parent group id")
            ], required: ["kind"])
        ),
        MotifMCPToolDefinition(
            name: "motif_vector_appearance",
            description: "Edit only the supplied paint properties of a bound vector node.",
            inputSchema: objSchema([
                "scope": prop("string", "Use global only to confirm changes to a shared animation"),
                "layerId": prop("string", "Target layer id"),
                "fill": prop("string", "Fill color or 'none'"),
                "stroke": prop("string", "Stroke color or 'none'"),
                "strokeWidth": prop("number", "Stroke width"),
                "fillOpacity": prop("number", "Fill opacity 0..1"),
                "strokeOpacity": prop("number", "Stroke opacity 0..1"),
                "strokeLineCap": prop("string", "butt | round | square"),
                "strokeLineJoin": prop("string", "miter | round | bevel"),
                "strokeDashArray": prop("string", "SVG stroke-dasharray"),
                "fillRule": prop("string", "nonzero | evenodd"),
                "opacity": prop("number", "Opacity 0..1")
            ], required: ["layerId"])
        ),
        MotifMCPToolDefinition(
            name: "motif_vector_boolean",
            description: "Execute a 2D boolean path operation (unite, subtract, intersect, exclude) across 2+ vector layers in world stage space and write the resulting SVG path to source.",
            inputSchema: objSchema([
                "op": prop("string", "unite | subtract | intersect | exclude"),
                "sourceIds": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Ordered source layer IDs (back to front)")]),
                "keepOriginals": prop("boolean", "Keep original source layers instead of replacing them")
            ], required: ["op"])
        ),
        MotifMCPToolDefinition(
            name: "motif_import_svg",
            description: "Import raw SVG markup into the active animation scene while preserving group hierarchy, transforms, appearance, and local definitions and references.",
            inputSchema: objSchema([
                "svg": prop("string", "Raw SVG XML markup"),
                "name": prop("string", "Imported group name"),
                "parentId": prop("string", "Optional current parent group id"),
                "fitToCanvas": prop("boolean", "Fit imported SVG into the current stage viewBox (default true)")
            ], required: ["svg"])
        ),
        MotifMCPToolDefinition(
            name: "motif_asset_library",
            description: "List accepted assets, explicit module definitions, verified uses and missing dependencies. Import or place once in the current composition, or configure one live generator call. Use dryRun before writing to inspect scope.",
            inputSchema: objSchema([
                "action": prop("string", "list | add | place | configure"),
                "assetPath": prop("string", "Accepted project file"),
                "sourcePath": prop("string", "Explicitly authorized external source and its relative dependencies"),
                "definition": prop("string", "Exported component"),
                "bindTime": prop("boolean", "Supply local seconds for firstParameter (default true). Set false and include its scalar in args to opt out."),
                "layerId": prop("string", "New unique layer name, or a live id or permanentId for configure"),
                "parentId": prop("string", "Target SVG container or a presented Three.js Scene, Group or Object3D. Required for a 3D object."),
                "primitive": prop("string", "box | sphere | plane in a Three.js container, instead of an asset path"),
                "z": prop("number", "Local Z in Three.js units"),
                "depth": prop("number", "Box depth in Three.js units"),
                "args": .object(["type": .string("array"), "items": .object([:]),
                    "description": .string("Complete array of scalar values, as in uses[].args. Omit the bound local clock.")]),
                "start": prop("number", "Inclusive start"), "end": prop("number", "Exclusive end"),
                "x": prop("number", "Local x"), "y": prop("number", "Local y"),
                "width": prop("number", "Display width"), "height": prop("number", "Display height"),
                "offset": prop("number", "Source seconds at start"), "rate": prop("number", "Source seconds per second"),
                "volume": prop("number", "Media gain from 0 to 1"),
                "dryRun": prop("boolean", "Plan without writing"), "planDigest": prop("string", "Exact reviewed plan")
            ], required: [] )
        ),
        MotifMCPToolDefinition(
            name: "motif_timeline_control",
            description: "Control timeline transport, edit range, row visibility, placement selection and timing. Use get to read the source windows and view to inspect the displayed rows. Edit exact placementIds. Optional dryRun returns the same plan, scope, timing and digest used by the editor. reorderShots applies only to explicit author tables.",
            inputSchema: objSchema([
                "action": prop("string", "get | seek | step | play | pause | setInOut | setEditRange | selectCue | selectPlacement | selectAppearance | view | setZoom | setSnap | toggleCurveEditor | move | trimStart | trimEnd | split | slip | stretch | stretchStart | rate | ripple | reorderShots"),
                "time": prop("number", "Global seconds for seek, split, trim or stretch. stretch moves the end, stretchStart moves the start. selectAppearance uses the listed start."),
                "query": prop("string", "View search, empty to clear"),
                "role": prop("string", "all | independent | definitionInstance | compositeGroup | dynamicCollection | groupChild"),
                "offset": prop("number", "First row to list, 250 per page"),
                "activeOnly": prop("boolean", "Filter view to current activity"),
                "layerId": prop("string", "Live layer or observed member permanentId for expanded or pin. Use a member permanentId for selectAppearance"),
                "placementId": prop("string", "Exact placement to select or pin"),
                "additive": prop("boolean", "Toggle in current timeline selection"),
                "expanded": prop("boolean", "Expand layer children"),
                "pin": prop("boolean", "Display independently"),
                "placementIds": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                "linkedIds": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                "delta": prop("number", "Seconds for move, relative trim or source slip"),
                "rate": prop("number", "New source rate, including zero and reverse"),
                "dryRun": prop("boolean", "Return plan without changing source"),
                "planDigest": prop("string", "Require a matching inspected plan"),
                "gaps": .object(["type": .string("array"), "items": objSchema([
                    "start": prop("number", "Gap start"), "end": prop("number", "Gap end")
                ], required: ["start", "end"])]),
                "frames": prop("number", "Frame delta for step"),
                "inTime": prop("number", "In point seconds"),
                "outTime": prop("number", "Out point seconds"),
                "timeScope": prop("string", "instance | window (inTime and outTime) | cue for setEditRange"),
                "cueId": prop("string", "Exact author cue ID for navigation or a bounded edit"),
                "zoom": prop("number", "Timeline zoom multiplier 1..24"),
                "snap": prop("boolean", "Enable or disable frame/placement/keyframe snapping"),
                "show": prop("boolean", "Show or hide curve editor"),
                "curveMode": prop("string", "value | speed"),
                "shotIds": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Ordered shot IDs for reorderShots")])
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_inspect_properties",
            description: "Inspect live values and per-property runtime, modify, createTrack, editTrack, persist, confirmShared, firstValue, relative (translate, scale, rotate, shared) and additiveTransform capabilities, source mechanisms, parameters and UTF-16 ranges without changing selection.",
            inputSchema: objSchema([
                "layerId": prop("string", "Target layer id (defaults to selected layer)")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_plan_edit",
            description: "Preview the exact source plan for motif_set_property without editing the draft or selecting layers. Returns owners, version, source ranges, confirmation needs and a digest.",
            inputSchema: objSchema([
                "scope": prop("string", "local, generator or global"),
                "layerId": prop("string", "Current layer ID or unambiguous alias"),
                "propertyKey": prop("string", "Inspected property key"),
                "trackId": prop("string", "Exact track ID if the property has multiple effects"),
                "value": prop("string", "Requested value")
            ], required: ["layerId", "propertyKey", "value"])
        ),
        MotifMCPToolDefinition(
            name: "motif_set_property",
            description: "Set one bound property on a current-frame node. Uses the same edit planner as the inspector. Applied means the draft changed. Save separately.",
            inputSchema: objSchema([
                "scope": prop("string", "Use generator for a proven member rule, global to confirm a shared definition or local for the current instance"),
                "planDigest": prop("string", "Digest from motif_plan_edit to reject a changed request or observation"),
                "layerId": prop("string", "Current layer id"),
                "propertyKey": prop("string", "Property returned by motif_inspect_properties"),
                "trackId": prop("string", "Choose one track from motif_list_animations. Multiple tracks without a choice only preview."),
                "value": prop("string", "New property value")
            ], required: ["layerId", "propertyKey", "value"])
        ),
        MotifMCPToolDefinition(
            name: "motif_calculate_expression",
            description: "Preview the current value and read-only curve of a verified numeric expression. Use confirmedParams IDs from motif_inspect_properties. No source, keyframe or history changes.",
            inputSchema: objSchema([
                "layerId": prop("string", "Current layer id"),
                "propertyKey": prop("string", "Inspected property with a calculation"),
                "expected": prop("string", "The exact expressionText from inspection"),
                "values": .object(["type": .string("object"), "additionalProperties": .object(["type": .string("number")]),
                                   "description": .string("Map of operand ID to proposed value. An empty object evaluates the original.")])
            ], required: ["layerId", "propertyKey", "expected", "values"])
        ),
        MotifMCPToolDefinition(
            name: "motif_edit_expression",
            description: "Edit the verified UTF-16 range of an expression or a confirmed numeric operand. An operand accepts one finite decimal number. Validates the actual target before adding an undo entry.",
            inputSchema: objSchema([
                "file": prop("string", "Relative source file path"),
                "start": prop("number", "UTF-16 start offset"),
                "end": prop("number", "UTF-16 end offset"),
                "replacement": prop("string", "Replacement expression text"),
                "expected": prop("string", "Exact previous text at the inspected UTF-16 range"),
                "layerId": prop("string", "Target layer id"),
                "propertyKey": prop("string", "Property key"),
                "scope": prop("string", "Optional scope: local | generator | global")
            ], required: ["file", "start", "end", "expected", "replacement", "layerId", "propertyKey"])
        ),
        MotifMCPToolDefinition(
            name: "motif_list_animations",
            description: "List the inspected real tracks (SVG SMIL, CSS @keyframes, Web Animations API, JavaScript keyframes), frameCurrent, topology and <defs>. Playback can report the last paused snapshot.",
            inputSchema: objSchema([:])
        ),
        MotifMCPToolDefinition(
            name: "motif_edit_keyframe",
            description: "Use upsert for a first key when capabilities.createTrack is true. Additive transform keys use local deltas. Edit existing keys via update, move, copy, delete, setEase, setPreset, batchMove or timeReverse. Use setPreset with matching inInterp and outInterp for all adjacent intervals. Three.js uses setInterpolation plus outInterp for the whole native track (linear, hold or bezier for smooth).",
            inputSchema: objSchema([
                "action": prop("string", "upsert | create | update | move | copy | delete | setEase | setPreset | setInterpolation | batchMove | timeReverse"),
                "layerId": prop("string", "Target layer id"),
                "propertyKey": prop("string", "Property key (e.g. opacity, fill, d, transform.x, transform.rotation)"),
                "mechanism": prop("string", "Optional mechanism: jsKeyframes | svgSMIL | cssKeyframes | waapi | threeKeyframes"),
                "time": prop("number", "Keyframe timestamp in seconds"),
                "deltaTime": prop("number", "Delta seconds for batchMove"),
                "value": prop("string", "Value literal (number, color hex, SVG path d string, etc.)"),
                "valueType": prop("string", "scalar | vec2 | color | path | discrete"),
                "keyframeId": prop("string", "Target keyframe id"),
                "keyframeIds": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Keyframe IDs for batch operations")]),
                "inInterp": prop("string", "linear | bezier | hold"),
                "outInterp": prop("string", "linear | bezier | hold"),
                "inEase": .object(["type": .string("object"), "properties": .object(["speed": prop("number", "Incoming speed"), "influence": prop("number", "Incoming influence 0..1")])]),
                "outEase": .object(["type": .string("object"), "properties": .object(["speed": prop("number", "Outgoing speed"), "influence": prop("number", "Outgoing influence 0..1")])]),
                "scope": prop("string", "Use global only to confirm a shared animation edit"),
                "trackId": prop("string", "Select the exact source track when a property has multiple animations"),
                "normalizePathMorph": prop("boolean", "Validate and normalize path morph compatibility before committing")
            ], required: ["action", "layerId", "propertyKey"])
        ),
        MotifMCPToolDefinition(
            name: "motif_evaluate_track",
            description: "Seek an isolated WebKit page and evaluate the selected effect at its observed local time. Velocity and speed describe the source curve.",
            inputSchema: objSchema([
                "trackId": prop("string", "Exact source track ID from motif_list_animations"),
                "time": prop("number", "Evaluation time in seconds")
            ], required: ["trackId", "time"])
        ),
        MotifMCPToolDefinition(
            name: "motif_import_image",
            description: "Import a PNG/JPG/WebP/GIF image file into the project assets (never modifying the original source file) and reference it from a native SVG image element.",
            inputSchema: objSchema([
                "sourcePath": prop("string", "Absolute path to source PNG/JPG image file"),
                "x": prop("number", "Stage X position"),
                "y": prop("number", "Stage Y position"),
                "width": prop("number", "Optional width (0 = auto-fit natural size)"),
                "height": prop("number", "Optional height (0 = auto-fit natural size)"),
                "label": prop("string", "Optional layer label"),
                "parentId": prop("string", "Optional parent group id")
            ], required: ["sourcePath"])
        ),
        MotifMCPToolDefinition(
            name: "motif_audio_control",
            description: "Inspect or control project BGM audio track: get, import, setMute, setOffset, setRange, including PCM waveform bin count.",
            inputSchema: objSchema([
                "action": prop("string", "get | import | setMute | setOffset | setRange"),
                "sourcePath": prop("string", "Absolute audio file path for import"),
                "muted": prop("boolean", "Mute flag for setMute"),
                "offsetSeconds": prop("number", "Audio timeline offset in seconds"),
                "inSeconds": prop("number", "Audio in-point seconds"),
                "outSeconds": prop("number", "Audio out-point seconds")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_source_inspect",
            description: "Inspect source files, line counts, diffs, highlighted location, open tabs, or edit file text.",
            inputSchema: objSchema([
                "action": prop("string", "read | diff | openTab | setText"),
                "file": prop("string", "Relative file path"),
                "startLine": prop("number", "1-based start line for read"),
                "endLine": prop("number", "1-based end line for read"),
                "expectedVersion": prop("string", "Required for setText. Pass version from a fresh read of this file with pending=false."),
                "text": prop("string", "Full file content for setText, including any lines outside the read slice")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_history",
            description: "Query history status or execute undo / redo through the live edit transaction stack.",
            inputSchema: objSchema([
                "action": prop("string", "status | undo | redo")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_inspect_runtime_render",
            description: "Inspect live WKWebView DOM computed styles (visibility, opacity, display, pointerEvents, transform, rect) and optional stage snapshot.",
            inputSchema: objSchema([
                "layerIds": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                "captureSnapshot": prop("boolean", "Also capture WKWebView snapshot dimensions")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_export",
            description: "Run export preflight or execute an actual export (HTML review, PNG sequence, H.264/H.265/ProRes) with ffprobe verification.",
            inputSchema: objSchema([
                "action": prop("string", "preflight | run"),
                "format": prop("string", "ExportFormat rawValue (e.g. mp4H264, htmlReviewSingle, pngSequence)"),
                "width": prop("number", "Output width"),
                "height": prop("number", "Output height"),
                "rangeMode": prop("string", "full | inOut"),
                "includeAlpha": prop("boolean", "Include alpha channel"),
                "outputPath": prop("string", "Absolute output path when action is run")
            ])
        ),
        MotifMCPToolDefinition(
            name: "motif_get_diagnostics",
            description: "Return recent structured runtime logs, errors, external file conflict scan, resource reload count, and memory RSS.",
            inputSchema: objSchema([:])
        )
    ]
}

private protocol OptionalProtocol {
    var unwrappedValue: Any? { get }
}

extension Optional: OptionalProtocol {
    var unwrappedValue: Any? {
        switch self {
        case .some(let v): return v
        case .none: return nil
        }
    }
}
