import CoreGraphics

/// The SVG viewBox and the CSS viewport have different origins and scales.
/// WebKit owns the root transform, including preserveAspectRatio and HTML layout.
public struct StageProjection: Codable, Sendable, Equatable {
    public let viewport: StageViewBox
    public let rootToViewport: AffineMatrix2D?

    public init(viewport: StageViewBox, rootToViewport: AffineMatrix2D?) {
        self.viewport = viewport
        self.rootToViewport = rootToViewport
    }

    public func canvas(size: CGSize) -> Canvas? {
        guard viewport.w > 0, viewport.h > 0, let rootToViewport else { return nil }
        let forward = AffineMatrix2D.scale(sx: size.width / viewport.w, sy: size.height / viewport.h)
            .multiplied(by: rootToViewport)
        guard let inverse = forward.inverted() else { return nil }
        return Canvas(size: size, toView: forward, toStage: inverse)
    }

    public struct Canvas: Sendable {
        public let size: CGSize
        public let toView: AffineMatrix2D
        public let toStage: AffineMatrix2D

        public func bounds(_ rect: LayerRect) -> CGRect {
            let center = toView.apply(point: CGPoint(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2))
            let w = abs(toView.a) * rect.width + abs(toView.c) * rect.height
            let h = abs(toView.b) * rect.width + abs(toView.d) * rect.height
            return CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
        }

        public func delta(_ translation: CGSize) -> CGVector {
            toStage.apply(vector: CGVector(dx: translation.width, dy: translation.height))
        }
    }
}

/// One same-document <use> edge observed in the validation view.
public struct RuntimeSVGUse: Codable, Sendable, Equatable {
    public let fragment: String
    public let owner: String
}

/// One read of a live WebKit stage. Time is in project seconds.
public struct RuntimeFrameInput: Codable, Sendable {
    public let three: [ThreePresentation]?
    public let time: Double
    public let viewBox: StageViewBox?
    public let projection: StageProjection
    public let rootTag: String
    public let rootID: String?
    public let rootToken: String?
    public let observation: Int?
    /// Complete per-token declarations exist only in the two validation views.
    /// They are not part of a layer's identity or sent to an editing client.
    public struct Declaration: Codable, Sendable {
        public let attributes: [String: String]
        public let inlineStyle: [String: String]
        public let uses: [RuntimeSVGUse]
        public let text: [String]
    }
    public let declarations: [String: Declaration]?
    public let rootAttributes: [String: String]
    public let inputs: [RuntimeDOMLayerInput]
    public let hasStructurePreview: Bool
    public let previewProperties: [String]?
}

/// A SMIL animation observed on its actual SVG target. All times are in
/// seconds on the SVG time container, which may be paused or independently sought.
public struct RuntimeSMIL: Codable, Sendable, Hashable {
    public let tag: String
    public let attributes: [String: String]
    public let time: Double?
    public let start: Double?
    public let duration: Double?
}

/// Web Animations API snapshot. Timing values are milliseconds, not project seconds.
/// An effect can be sampled without proving any editable source keyframes.
public struct RuntimeAnimation: Codable, Sendable, Hashable {
    public struct Timing: Codable, Sendable, Hashable {
        public let delay: Double?
        public let endDelay: Double?
        public let duration: Double?
        public let iterations: Double?
        public let infiniteIterations: Bool
        public let iterationStart: Double?
        public let direction: String?
        public let fill: String?
        public let easing: String?
        public let endTime: Double?
        public let activeDuration: Double?
        public let localTime: Double?
        public let progress: Double?
        public let currentIteration: Double?
    }

    public struct Keyframe: Codable, Sendable, Hashable {
        public let offset: Double?
        public let computedOffset: Double?
        public let easing: String?
        public let composite: String?
        public let properties: [String: String]

        public func excluding(_ accepts: (String) -> Bool) -> Keyframe? {
            let kept = properties.filter { !accepts($0.key) }
            guard !kept.isEmpty else { return nil }
            return Keyframe(offset: nil, computedOffset: computedOffset, easing: easing, composite: composite, properties: kept)
        }
    }

    public struct Source: Codable, Sendable, Hashable {
        public let file: String
        public let start: Int
    }
    public var observedSource: Source?
    public let kind: String
    public let composite: String?
    public let id: String
    public let name: String?
    public let playState: String
    public let currentTime: Double?
    public let startTime: Double?
    public let playbackRate: Double?
    public let computedTiming: Timing?
    public let keyframes: [Keyframe]
}

/// Tokens identify live nodes in one WebKit document. This command never carries source edits.
public struct RuntimeStructurePreview: Encodable, Sendable {
    public enum Action: String, Encodable, Sendable {
        case group, ungroup, duplicate, delete, rename, reorder
    }

    public let action: Action
    public let tokens: [String]
    public let label: String?
    public let direction: String?
    public let parentToken: String?
    public let targetIndex: Int?

    public init(action: Action, tokens: [String], label: String? = nil, direction: String? = nil,
                parentToken: String? = nil, targetIndex: Int? = nil) {
        self.action = action
        self.tokens = tokens
        self.label = label
        self.direction = direction
        self.parentToken = parentToken
        self.targetIndex = targetIndex
    }
}
