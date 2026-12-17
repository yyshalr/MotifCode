#if DEBUG
import Foundation
import MotifCore

public enum MotifMockData {
    public static let sampleFiles: [String: String] = [
        "src/shots-full-v2.js": """
        import { renderV02 } from './v2-opening.js';
        import { renderDuet } from './full-v2-stage-night.js';

        export const duration = 255.0;
        export const cuts = [
          { id: 'V01', start: 0.0, end: 18.0, label: '前奏・白金星海' },
          { id: 'V02', start: 64.0, end: 76.0, label: 'V02・月轮与云层' },
          { id: 'V12', start: 91.0, end: 98.0, label: 'V12・ディスコティック' },
          { id: 'P05-duet', start: 162.0, end: 175.0, label: '双人舞・duet-0 / duet-1' }
        ];

        export function frameSVG(t) {
          if (t >= 162 && t < 175) return renderDuet(t);
          return renderV02(t);
        }
        """,
        "src/full-v2-stage-night.js": """
        import { dance } from './character-xiaot.js';

        const duetSpecs = [
          { id: 'duet-0', index: 0, x: 525, y: 846, scale: 1.0, tilt: 0, base: '#F5D9D9', edge: '#AA799B' },
          { id: 'duet-1', index: 1, x: 1395, y: 846, scale: 1.0, tilt: 0, base: '#D9E5F5', edge: '#7966E9' }
        ];

        export function renderDuet(t) {
          return `<svg viewBox="0 0 1920 1080">
            ${duetSpecs.map(spec => dance(t, spec)).join('')}
          </svg>`;
        }
        """,
        "src/v2-opening.js": """
        const orbX = 960;
        const orbY = 420;
        const accentGold = '#E0933B';

        export function renderV02(t) {
          return `<svg viewBox="0 0 1920 1080">
            <rect data-layer="v02-bg" width="1920" height="1080" fill="#F7F7FC"/>
            <g id="v02-orb" data-group="v02-orb" transform="translate(${orbX} ${orbY})">
              <circle id="v02-orb-outer" r="196" fill="none" stroke="${accentGold}" stroke-width="6"/>
              <circle id="v02-orb-core" r="134" fill="#7966E9" opacity="0.24"/>
            </g>
          </svg>`;
        }
        """,
        "src/character-xiaot.js": """
        export function dance(t, spec) {
          const sway = Math.sin(t * 4.2) * 12;
          return `<g id="${spec.id}" data-character="xiaot" transform="translate(${spec.x + sway} ${spec.y}) scale(${spec.scale})">
            <path d="M -32 -120 C -18 -164 18 -164 32 -120 L 44 0 L -44 0 Z" fill="${spec.base}" stroke="${spec.edge}" stroke-width="4"/>
          </g>`;
        }
        """
    ]

    public static let sampleLayers: [MotifLayer] = [
        MotifLayer(
            id: "v02-bg",
            permanentId: "sha256:9f2a4c118b7e",
            hierarchyAddress: "V02-01",
            domId: "v02-bg",
            label: "v02-bg (和纸背景)",
            kind: .standalone,
            stability: .explicit,
            rect: LayerRect(x: 0, y: 0, width: 1920, height: 1080, pivotX: 960, pivotY: 540),
            colorHue: 252,
            visible: true,
            locked: true,
            solo: false,
            mapping: SourceMapping(
                status: .exact,
                precision: .exact,
                sourceKind: "data-layer",
                fallbackTier: .tagOrExpression,
                fallbackLabel: "精确标签",
                locatable: true,
                callsite: SourceLocation(file: "src/v2-opening.js", start: 120, end: 185, line: 7, column: 5, label: "v02-bg")
            ),
            semanticRole: .independent,
            compositing: LayerCompositing(opacity: 1.0, blendMode: .normal, sourceBacked: true),
            locks: LayerLocks(all: true),
            labelColor: .gray
        ),
        MotifLayer(
            id: "v02-orb",
            permanentId: "sha256:3c81d904e5aa",
            hierarchyAddress: "V02-02",
            domId: "v02-orb",
            label: "v02-orb (白金月轮编组)",
            kind: .group,
            stability: .explicit,
            children: [
                MotifLayer(
                    id: "v02-orb-outer",
                    permanentId: "sha256:a77c02bb19f0",
                    hierarchyAddress: "V02-02-01",
                    domId: "v02-orb-outer",
                    label: "v02-orb-outer",
                    kind: .standalone,
                    stability: .explicit,
                    parentId: "v02-orb",
                    rect: LayerRect(x: 764, y: 224, width: 392, height: 392, pivotX: 960, pivotY: 420),
                    colorHue: 266,
                    mapping: SourceMapping(
                        status: .exact,
                        precision: .exact,
                        sourceKind: "svg-id",
                        fallbackTier: .tagOrExpression,
                        fallbackLabel: "精确标签",
                        locatable: true,
                        callsite: SourceLocation(file: "src/v2-opening.js", start: 262, end: 351, line: 9, column: 7, label: "v02-orb-outer")
                    ),
                    semanticRole: .groupChild,
                    compositing: LayerCompositing(opacity: 0.92, blendMode: .screen, sourceBacked: true),
                    labelColor: .orange
                ),
                MotifLayer(
                    id: "v02-orb-core",
                    permanentId: "sha256:b4201f98cd21",
                    hierarchyAddress: "V02-02-02",
                    domId: "v02-orb-core",
                    label: "v02-orb-core",
                    kind: .standalone,
                    stability: .explicit,
                    parentId: "v02-orb",
                    rect: LayerRect(x: 826, y: 286, width: 268, height: 268, pivotX: 960, pivotY: 420),
                    colorHue: 274,
                    mapping: SourceMapping(
                        status: .exact,
                        precision: .exact,
                        sourceKind: "svg-id",
                        fallbackTier: .tagOrExpression,
                        fallbackLabel: "精确标签",
                        locatable: true,
                        callsite: SourceLocation(file: "src/v2-opening.js", start: 358, end: 425, line: 10, column: 7, label: "v02-orb-core")
                    ),
                    semanticRole: .groupChild,
                    compositing: LayerCompositing(opacity: 0.65, blendMode: .multiply, sourceBacked: true),
                    labelColor: .violet
                )
            ],
            rect: LayerRect(x: 764, y: 224, width: 392, height: 392, pivotX: 960, pivotY: 420),
            colorHue: 258,
            mapping: SourceMapping(
                status: .exact,
                precision: .exact,
                sourceKind: "data-group",
                fallbackTier: .tagOrExpression,
                fallbackLabel: "可展开编组",
                locatable: true,
                callsite: SourceLocation(file: "src/v2-opening.js", start: 192, end: 256, line: 8, column: 5, label: "v02-orb")
            ),
            semanticRole: .compositeGroup,
            compositing: LayerCompositing(opacity: 1.0, blendMode: .passThrough, clipPathRef: "stage-clip", sourceBacked: true),
            labelColor: .violet
        ),
        MotifLayer(
            id: "duet-0",
            permanentId: "sha256:e49a8013c6b2",
            hierarchyAddress: "P05-01",
            domId: "duet-0",
            label: "duet-0 (小 t · 左)",
            kind: .standalone,
            stability: .explicit,
            rect: LayerRect(x: 420, y: 640, width: 210, height: 340, pivotX: 525, pivotY: 810),
            colorHue: 286,
            mapping: SourceMapping(
                status: .exact,
                precision: .exact,
                sourceKind: "instance-spec",
                fallbackTier: .callsite,
                fallbackLabel: "独立实例参数",
                locatable: true,
                callsite: SourceLocation(file: "src/full-v2-stage-night.js", start: 68, end: 170, line: 4, column: 3, label: "duet-0"),
                definition: SourceLocation(file: "src/character-xiaot.js", start: 0, end: 260, line: 1, column: 1, label: "dance")
            ),
            semanticRole: .definitionInstance,
            compositing: LayerCompositing(opacity: 1.0, blendMode: .normal, sourceBacked: true),
            labelColor: .magenta
        ),
        MotifLayer(
            id: "duet-1",
            permanentId: "sha256:d15c7742a9e8",
            hierarchyAddress: "P05-02",
            domId: "duet-1",
            label: "duet-1 (小 t · 右)",
            kind: .standalone,
            stability: .explicit,
            rect: LayerRect(x: 1290, y: 640, width: 210, height: 340, pivotX: 1395, pivotY: 810),
            colorHue: 224,
            mapping: SourceMapping(
                status: .exact,
                precision: .exact,
                sourceKind: "instance-spec",
                fallbackTier: .callsite,
                fallbackLabel: "独立实例参数",
                locatable: true,
                callsite: SourceLocation(file: "src/full-v2-stage-night.js", start: 174, end: 278, line: 5, column: 3, label: "duet-1"),
                definition: SourceLocation(file: "src/character-xiaot.js", start: 0, end: 260, line: 1, column: 1, label: "dance")
            ),
            semanticRole: .definitionInstance,
            compositing: LayerCompositing(opacity: 1.0, blendMode: .normal, sourceBacked: true),
            labelColor: .blue
        ),
        MotifLayer(
            id: "v02-stars",
            permanentId: "sha256:71aa39f022bc",
            hierarchyAddress: "V02-03",
            domId: "v02-stars",
            label: "v02-stars (星屑粒子)",
            kind: .dynamic,
            stability: .semantic,
            children: (0..<4).map { i in
                MotifLayer(
                    id: "v02-star-\(i)",
                    permanentId: "sha256:71aa39f0\(i)",
                    hierarchyAddress: "V02-03#\(i + 1)",
                    domId: "v02-star-\(i)",
                    label: "星屑 #\(i + 1)",
                    kind: .standalone,
                    stability: .structural,
                    parentId: "v02-stars",
                    colorHue: 42,
                    mapping: SourceMapping(
                        status: .dynamicParent,
                        precision: .indirect,
                        sourceKind: "generator",
                        fallbackTier: .definitionOrGenerator,
                        fallbackLabel: "间接 · 生成器",
                        locatable: true,
                        callsite: SourceLocation(file: "src/v2-opening.js", start: 10, end: 80, line: 2, column: 1, label: "renderV02"),
                        reason: "循环生成的星屑实例，支持源码定位，不单独写回"
                    ),
                    semanticRole: .groupChild,
                    compositing: LayerCompositing(opacity: 0.72, blendMode: .screen, sourceBacked: false)
                )
            },
            dynamicCount: 12,
            colorHue: 42,
            mapping: SourceMapping(
                status: .dynamicParent,
                precision: .indirect,
                sourceKind: "generator",
                fallbackTier: .definitionOrGenerator,
                fallbackLabel: "间接 · 生成器",
                locatable: true,
                callsite: SourceLocation(file: "src/v2-opening.js", start: 10, end: 80, line: 2, column: 1, label: "renderV02")
            ),
            semanticRole: .dynamicCollection,
            compositing: LayerCompositing(opacity: 0.85, blendMode: .passThrough, sourceBacked: false),
            labelColor: .yellow
        ),
        MotifLayer(
            id: "v12-discotique",
            permanentId: "sha256:55bc18e2f0a1",
            hierarchyAddress: "V12-01",
            domId: "v12-discotique",
            label: "ディスコティック",
            kind: .standalone,
            stability: .semantic,
            rect: LayerRect(x: 480, y: 120, width: 960, height: 140, pivotX: 960, pivotY: 190),
            colorHue: 328,
            mapping: SourceMapping(
                status: .callsiteOnly,
                precision: .indirect,
                sourceKind: "text-literal",
                fallbackTier: .shotFunction,
                fallbackLabel: "间接 · 分镜文本",
                locatable: true,
                callsite: SourceLocation(file: "src/shots-full-v2.js", start: 210, end: 268, line: 8, column: 3, label: "V12"),
                reason: "动态排版文字，支持源码定位（只读）"
            ),
            semanticRole: .independent,
            compositing: LayerCompositing(opacity: 1.0, blendMode: .normal, sourceBacked: false),
            labelColor: .fuchsia
        )
    ]

    public static let sampleCues: [AuthorCue] = [
        AuthorCue(id: "V01", label: "V01 · 白金星海", start: 0, end: 18, colorHex: "#7966E9"),
        AuthorCue(id: "V02", label: "V02 · 月轮与云层", start: 18, end: 36, colorHex: "#8F7CEB"),
        AuthorCue(id: "V12", label: "V12 · ディスコティック", start: 36, end: 52, colorHex: "#A86BD9"),
        AuthorCue(id: "P05-duet", label: "P05 · 双人舞 Duet", start: 52, end: 72, colorHex: "#6E85E8"),
        AuthorCue(id: "P12-outro", label: "P12 · 白金片尾", start: 72, end: 90, colorHex: "#5EA6D8")
    ]

    public static let sampleMarkers: [TimelineMarker] = [
        TimelineMarker(id: "m1", time: 18.0, label: "A 段进入", kind: .section),
        TimelineMarker(id: "m2", time: 36.0, endTime: 40.5, label: "ディスコティック", kind: .lyric),
        TimelineMarker(id: "m3", time: 52.0, label: "副歌双人舞", kind: .section),
        TimelineMarker(id: "m4", time: 60.0, label: "Beat 120", kind: .beat)
    ]

    public static let sampleWaveform: [Float] = (0..<120).map { i in
        let t = Double(i) / 120.0
        let env = sin(t * .pi) * 0.65 + 0.25
        let beat = abs(sin(Double(i) * 0.72)) * 0.35 + abs(cos(Double(i) * 1.9)) * 0.2
        return Float(min(1.0, max(0.08, env * (0.5 + beat))))
    }

    public static let sampleLiterals: [EditableLiteralProperty] = [
        EditableLiteralProperty(id: "lit-gold", objectId: "v02-orb-outer", name: "accentGold", kind: "color", value: "#E0933B", raw: "'#E0933B'", unit: "", file: "src/v2-opening.js", start: 54, end: 63, editable: true),
        EditableLiteralProperty(id: "lit-base", objectId: "duet-0", name: "duet-0.base", kind: "color", value: "#F5D9D9", raw: "'#F5D9D9'", unit: "", file: "src/full-v2-stage-night.js", start: 138, end: 147, editable: true),
        EditableLiteralProperty(id: "lit-edge", objectId: "duet-1", name: "duet-1.edge", kind: "color", value: "#7966E9", raw: "'#7966E9'", unit: "", file: "src/full-v2-stage-night.js", start: 266, end: 275, editable: true),
        EditableLiteralProperty(id: "lit-orbx", objectId: "v02-orb", name: "orbX", kind: "parameter", value: "960", raw: "960", unit: "px", min: 0, max: 1920, step: 1, file: "src/v2-opening.js", start: 13, end: 16, editable: true),
        EditableLiteralProperty(id: "lit-scale", objectId: "duet-0", name: "duet-0.scale", kind: "parameter", value: "1.0", raw: "1.0", unit: "x", min: 0.2, max: 3.0, step: 0.05, file: "src/full-v2-stage-night.js", start: 112, end: 115, editable: true)
    ]

    public static let sampleDiffs: [FileDiffItem] = [
        FileDiffItem(
            id: "src/full-v2-stage-night.js",
            file: "src/full-v2-stage-night.js",
            unifiedDiff: """
            @@ -4,1 +4,1 @@
            -  { id: 'duet-0', index: 0, x: 525, y: 846, scale: 1.0, tilt: 0, base: '#F5D9D9', edge: '#AA799B' },
            +  { id: 'duet-0', index: 0, x: 555, y: 831, scale: 1.0, tilt: 0, base: '#F5D9D9', edge: '#AA799B' },
            """
        )
    ]

    public static let sampleAnchors: [SVGPathAnchor] = [
        SVGPathAnchor(index: 0, command: .move, x: -32, y: -120),
        SVGPathAnchor(index: 1, command: .cubic, x: 32, y: -120, c1x: -18, c1y: -164, c2x: 18, c2y: -164),
        SVGPathAnchor(index: 2, command: .line, x: 44, y: 0),
        SVGPathAnchor(index: 3, command: .line, x: -44, y: 0)
    ]

    public static let sampleVerification = FFprobeVerification(
        valid: true,
        codecName: "h264",
        codecTag: "avc1",
        width: 1920,
        height: 1080,
        pixelFormat: "yuv420p",
        hasAlpha: false,
        duration: 5.0,
        frameRate: "24/1",
        hasAudio: true,
        audioCodec: "aac",
        fileSizeBytes: 3_412_980,
        errors: []
    )

    public static let sampleAnimationTracks: [AnimationTrack] = [
        AnimationTrack(
            objectPermanentId: "sha256:3c81d904e5aa",
            instanceId: "v02-orb",
            layerId: "v02-orb",
            layerLabel: "v02-orb",
            propertyKey: "opacity",
            displayName: "v02-orb · opacity",
            mechanism: .jsKeyframes,
            isRealKeyframeTrack: true,
            valueType: "scalar",
            spatial: false,
            colorHex: "#7966E9",
            editable: true,
            keyframes: [
                AnimationKeyframe(id: "mk-1", time: .fromSeconds(0), value: .scalar(0.2), inInterp: .linear, outInterp: .bezier, outEase: [.easy]),
                AnimationKeyframe(id: "mk-2", time: .fromSeconds(1.2), value: .scalar(1.0), inInterp: .bezier, outInterp: .bezier, inEase: [.easy], outEase: [.easy]),
                AnimationKeyframe(id: "mk-3", time: .fromSeconds(2.5), value: .scalar(0.55), inInterp: .bezier, outInterp: .linear, inEase: [.easy])
            ],
            durationTicks: .fromSeconds(2.5)
        ),
        AnimationTrack(
            objectPermanentId: "sha256:a77c02bb19f0",
            instanceId: "v02-orb-outer",
            layerId: "v02-orb-outer",
            layerLabel: "v02-orb-outer",
            propertyKey: "d",
            displayName: "v02-orb-outer · d (形变)",
            mechanism: .svgSMIL,
            isRealKeyframeTrack: true,
            valueType: "path",
            spatial: false,
            colorHex: "#3D8BFF",
            editable: true,
            keyframes: [
                AnimationKeyframe(id: "mp-1", time: .fromSeconds(0), value: .path(VectorPathEngine.makeRectangle(x: 100, y: 100, width: 160, height: 160, cornerRadius: 0))),
                AnimationKeyframe(id: "mp-2", time: .fromSeconds(2.0), value: .path(VectorPathEngine.makeEllipse(cx: 180, cy: 180, rx: 90, ry: 90)))
            ],
            durationTicks: .fromSeconds(2.0),
            pathTopologyStatus: "exact"
        )
    ]

    public static let sampleLayerProperties: [LayerPropertyDescriptor] = [
        LayerPropertyDescriptor(
            objectPermanentId: "sha256:duet-0",
            instanceId: "duet-0",
            propertyKey: "transform",
            displayName: "变换 (transform)",
            category: "空间与变换",
            mechanism: .mathExpression,
            animationMechanism: .procedural,
            valueType: "transform",
            currentValue: "translate(531.4 846) scale(1)",
            expressionText: "spec.x + Math.sin(t * 4.2) * 12",
            sourceLocation: SourceLocation(file: "src/character-xiaot.js", start: 85, end: 116, line: 3, column: 28),
            scopeKind: .definition,
            affectedInstances: ["duet-0", "duet-1"],
            canDirectWrite: false,
            canExpressionWrite: true,
            reason: "由时间函数驱动，已保留原始表达式并开放表达式编辑器"
        ),
        LayerPropertyDescriptor(
            objectPermanentId: "sha256:duet-0",
            instanceId: "duet-0",
            propertyKey: "opacity",
            displayName: "不透明度 (opacity)",
            category: "外观与合成",
            mechanism: .realKeyframes,
            animationMechanism: .jsKeyframes,
            valueType: "scalar",
            currentValue: "0.86",
            keyframeTrackId: sampleAnimationTracks.first?.id,
            canDirectWrite: true,
            canExpressionWrite: false
        ),
        LayerPropertyDescriptor(
            objectPermanentId: "sha256:duet-0",
            instanceId: "duet-0",
            propertyKey: "fill",
            displayName: "填充 (fill)",
            category: "外观与合成",
            mechanism: .staticLiteral,
            valueType: "color",
            currentValue: "#F5D9D9",
            canDirectWrite: true,
            canExpressionWrite: true
        )
    ]
}
#endif
