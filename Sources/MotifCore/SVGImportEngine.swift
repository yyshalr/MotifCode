import Foundation

// Adapted from VectorCraft v0.25.3 (26330f3f), MIT OR Apache-2.0:
// crates/svg/src/import/{layers,convert,css_transform}.rs.

public struct ImportedSVGDocument: Sendable, Equatable {
    public let viewBox: LayerRect
    public let rootNodes: [ImportedSVGNode]
    fileprivate let root: SVGImportElement

    public var defsMarkup: String? { SVGImportEngine.serializeDefinitions(root) }
}

public struct ImportedSVGNode: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let tag: String
    public let transform: String?
    public let attributes: [String: String]
    public let appearance: VectorAppearance
    public let textContent: String?
    public let children: [ImportedSVGNode]
}

public struct SVGImportGenerationResult: Sendable, Equatable {
    public let markup: String
    public let groupId: String
    /// Only authored DOM IDs are addressable in the generated source.
    public let createdLayerIds: [String]
    public let layerCount: Int
    public let defsMarkup: String?
}

public enum SVGImportError: Error, Sendable, Equatable {
    case invalidXML(line: Int, column: Int)
    case missingSVGRoot
    case unsupportedDocumentType
}

public enum SVGImportEngine {
    private static let paintDefaults = [
        "fill": "black", "stroke": "none", "stroke-width": "1", "fill-opacity": "1",
        "stroke-opacity": "1", "stroke-linecap": "butt", "stroke-linejoin": "miter",
        "stroke-dasharray": "none", "fill-rule": "nonzero"
    ]
    // These active or HTML breakout elements must not escape the imported SVG.
    private static let blockedElements: Set<String> = [
        "script", "foreignobject", "iframe", "object", "embed", "link", "base", "form", "input",
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "h1", "h2",
        "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta", "nobr", "ol",
        "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table", "tt", "u", "ul", "var"
    ]
    private static let cssAttributeKeys: Set<String> = [
        "style", "fill", "stroke", "filter", "clip-path", "mask", "cursor",
        "marker", "marker-start", "marker-mid", "marker-end", "from", "to", "by", "values"
    ]
    private static let auxiliaryElements: Set<String> = [
        "defs", "metadata", "style", "title", "desc", "animate", "animatemotion", "animatetransform", "set", "mpath",
        "symbol", "clippath", "mask", "pattern", "lineargradient", "radialgradient", "filter", "marker"
    ]
    private static let hrefKeys = ["href", "xlink:href"]
    private static let timingKeys = ["begin", "end"]
    private static let idListKeys = ["aria-labelledby", "aria-describedby", "aria-controls", "aria-owns", "aria-flowto", "aria-details"]

    /// `idPrefix`, when provided, namespaces definition IDs and their references.
    public static func parse(_ svg: String, idPrefix: String? = nil, resolveResource: ((String) -> String?)? = nil) throws -> ImportedSVGDocument {
        let documentDeclarations = #/<!--[\s\S]*?-->|<!\[CDATA\[[\s\S]*?\]\]>|<\?[^?]*(?:\?(?!>)[^?]*)*\?>|<!DOCTYPE/#
        guard !svg.matches(of: documentDeclarations).contains(where: { $0.output == "<!DOCTYPE" }) else {
            throw SVGImportError.unsupportedDocumentType
        }
        let reader = SVGImportXMLReader()
        let parser = XMLParser(data: Data(svg.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil else {
            throw SVGImportError.invalidXML(line: parser.lineNumber, column: parser.columnNumber)
        }
        guard let root = reader.root, root.isSVG, root.tag == "svg" else { throw SVGImportError.missingSVGRoot }

        let attrs = root.attributes
        let values = attrs["viewBox"].flatMap(numbers)
        let box: (Double, Double, Double, Double)
        if let values, values.count == 4, values[2] > 0, values[3] > 0 {
            box = (values[0], values[1], values[2], values[3])
        } else {
            let width = attrs["width"].flatMap(absoluteLength).flatMap { $0 > 0 ? $0 : nil } ?? 1920
            let height = attrs["height"].flatMap(absoluteLength).flatMap { $0 > 0 ? $0 : nil } ?? 1080
            box = (0, 0, width, height)
        }
        let viewBox = LayerRect(x: box.0, y: box.1, width: box.2, height: box.3,
                                pivotX: box.0 + box.2 / 2, pivotY: box.1 + box.3 / 2)

        var ids = UniqueIDs()
        var references: [String: String] = [:]
        let prefix = idPrefix.map { safeID($0, fallback: "svg") + "-" } ?? ""
        guard let authoredRoot = importElement(root, isLayer: false, inDefinitions: false,
                                               prefix: prefix, ids: &ids, references: &references) else {
            throw SVGImportError.missingSVGRoot
        }
        let importedRoot = relink(authoredRoot, references: references, resolveResource: resolveResource)
        let rootPaint = metadataAttributes(importedRoot.attributes)
        let rootOpacity = rootPaint["opacity"].flatMap(opacity) ?? 1
        // Reserve every authored ID before making display-only keys for anonymous nodes.
        let layers = importedRoot.children.filter(\.isLayer).map {
            importNode($0, inherited: rootPaint, parentOpacity: rootOpacity, metadataIDs: &ids)
        }
        return ImportedSVGDocument(viewBox: viewBox, rootNodes: layers, root: importedRoot)
    }

    /// Composes the functions in SVG list order using column vectors.
    public static func parseTransform(_ source: String) -> AffineMatrix2D? {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if source == "none" { return .identity }
        var matrix = AffineMatrix2D.identity
        var cursor = source.startIndex
        var found = false
        let transformFunction = #/([a-zA-Z]+)\s*\(([^()]*)\)/#
        for match in source.matches(of: transformFunction) {
            let gap = source[cursor..<match.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard gap.isEmpty || (found && gap == ","), let args = tokens(String(match.2)),
                  let function = transform(String(match.1), args) else { return nil }
            matrix = matrix.multiplied(by: function)
            cursor = match.range.upperBound
            found = true
        }
        guard found, source[cursor...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              matrixValues(matrix).allSatisfy(\.isFinite) else { return nil }
        return matrix
    }

    public static func generateSourceMarkup(
        document: ImportedSVGDocument, groupId: String, label: String, existingIds: Set<String>,
        namespaceIDs: Bool = false, fitToCanvas: (width: Double, height: Double)? = nil,
        canvasToParent: AffineMatrix2D = .identity
    ) -> SVGImportGenerationResult {
        var authoredIDs: [(id: String, isLayer: Bool)] = []
        var layerCount = 0
        var hasStylesheet = false
        func collect(_ element: SVGImportElement) {
            if element.isLayer { layerCount += 1 }
            if element.tag == "style" { hasStylesheet = true }
            if let id = nonempty(element.attributes["id"]) {
                authoredIDs.append((id, element.isLayer))
            }
            for child in element.children { collect(child) }
        }
        collect(document.root)
        // A conflict with "art" must not take "art-2" away from another authored element.
        var ids = UniqueIDs(taken: existingIds)
        if !namespaceIDs { ids.taken.formUnion(authoredIDs.map(\.id)) }
        let groupId = ids.claim(safeID(groupId, fallback: "svg-import"))
        // Two scheduled copies need disjoint fragments even when neither has
        // a live DOM. Reserve '-' as separator and keep the prefix CSS-safe.
        let prefix = namespaceIDs ? groupId.replacingOccurrences(of: "_", with: "_u")
            .replacingOccurrences(of: "-", with: "_h").replacingOccurrences(of: ".", with: "_d") + "-" : ""
        var references: [String: String] = [:]
        var layerIDs: [String] = []
        for (id, isLayer) in authoredIDs {
            let resolved = namespaceIDs || existingIds.contains(id) ? ids.claim(prefix + id) : id
            references[id] = resolved
            if isLayer { layerIDs.append(resolved) }
        }
        var root = relink(document.root, references: references, renameIDs: true)
        root.attributes["xmlns"] = "http://www.w3.org/2000/svg"
        var viewportAttributes: [String: String]?
        var wrapperAttributes = ["id": groupId, "data-label": label]
        if let fitToCanvas {
            let box = document.viewBox
            root.attributes["width"] = root.attributes["width"] ?? String(box.width)
            root.attributes["height"] = root.attributes["height"] ?? String(box.height)
            let absoluteWidth = root.attributes["width"].flatMap(absoluteLength)
            let absoluteHeight = root.attributes["height"].flatMap(absoluteLength)
            let width = absoluteWidth.flatMap { $0 > 0 ? $0 : nil } ?? box.width
            let height = absoluteHeight.flatMap { $0 > 0 ? $0 : nil } ?? box.height
            if absoluteWidth == nil || absoluteHeight == nil || root.attributes["style"] != nil || hasStylesheet {
                // A group does not establish a viewport. Keep authored percentages
                // and CSS relative to the same rectangle that we fit below,
                // irrespective of the host scene's viewport or parent matrix.
                // WebKit applies the transform to a <g> but can ignore it
                // on an embedded <svg>. Keep the two responsibilities separate.
                viewportAttributes = ["width": String(width), "height": String(height), "overflow": "visible"]
            }
            let viewport = LayerRect(x: 0, y: 0, width: width, height: height, pivotX: width / 2, pivotY: height / 2)
            let fit = fitTransform(viewport, width: fitToCanvas.width, height: fitToCanvas.height)
            wrapperAttributes["transform"] = matrixString(canvasToParent.multiplied(by: fit))
        }
        let scope = "[id=\"\(groupId)\"] > svg" + (viewportAttributes == nil ? "" : " > svg")
        var content = serialize(root, scope: scope)
        if let viewportAttributes {
            content = "<svg" + attributeMarkup(viewportAttributes) + ">" + content + "</svg>"
        }
        let markup = "<g" + attributeMarkup(wrapperAttributes) + ">\n  " + content + "\n</g>"
        return SVGImportGenerationResult(markup: markup, groupId: groupId, createdLayerIds: layerIDs, layerCount: layerCount, defsMarkup: nil)
    }

    // This projection feeds the editor's metadata. WebKit evaluates the unchanged authored markup.
    private static func importNode(_ element: SVGImportElement, inherited: [String: String],
                                   parentOpacity: Double, metadataIDs: inout UniqueIDs) -> ImportedSVGNode {
        var attrs = metadataAttributes(element.attributes)
        let id = nonempty(element.attributes["id"]) ?? metadataIDs.claim(element.tag)
        attrs["id"] = nil
        let label = ["data-label", "inkscape:label", "aria-label", "data-name", "id"]
            .lazy.compactMap { nonempty(element.attributes[$0]) }.first ?? element.tag
        let transform = attrs.removeValue(forKey: "transform").flatMap(parseTransform).map(matrixString)
        let ownPaint = attrs.filter { paintDefaults[$0.key] != nil && $0.value != "inherit" }
        let paint = inherited.merging(ownPaint) { _, own in own }
        let localOpacity = attrs["opacity"] == "inherit" ? parentOpacity : attrs["opacity"].flatMap(opacity)
        let appearance = VectorAppearance(
            fill: paint["fill"] ?? paintDefaults["fill"], stroke: paint["stroke"] ?? paintDefaults["stroke"],
            strokeWidth: (paint["stroke-width"] ?? paintDefaults["stroke-width"]).flatMap(absoluteLength),
            fillOpacity: (paint["fill-opacity"] ?? paintDefaults["fill-opacity"]).flatMap(opacity),
            strokeOpacity: (paint["stroke-opacity"] ?? paintDefaults["stroke-opacity"]).flatMap(opacity),
            strokeLineCap: paint["stroke-linecap"] ?? paintDefaults["stroke-linecap"],
            strokeLineJoin: paint["stroke-linejoin"] ?? paintDefaults["stroke-linejoin"],
            strokeDashArray: paint["stroke-dasharray"] ?? paintDefaults["stroke-dasharray"],
            fillRule: paint["fill-rule"] ?? paintDefaults["fill-rule"],
            opacity: localOpacity ?? (element.tag == "g" ? nil : 1)
        )
        return ImportedSVGNode(id: id, label: label, tag: element.tag, transform: transform, attributes: attrs,
                               appearance: appearance, textContent: element.tag == "text" ? element.text : nil,
                               children: element.children.filter(\.isLayer).map {
            importNode($0, inherited: paint, parentOpacity: localOpacity ?? 1, metadataIDs: &metadataIDs)
        })
    }

    private static func metadataAttributes(_ attributes: [String: String]) -> [String: String] {
        var result = attributes
        for declaration in attributes["style"]?.split(separator: ";") ?? [] {
            let pair = declaration.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { result[pair[0].trimmingCharacters(in: .whitespacesAndNewlines)] = nonempty(pair[1].description) }
        }
        return result
    }

    private static func importElement(
        _ element: SVGImportXMLReader.Element, isLayer: Bool, inDefinitions: Bool, prefix: String,
        ids: inout UniqueIDs, references: inout [String: String]
    ) -> SVGImportElement? {
        let name = element.tag.lowercased()
        guard element.isSVG, !blockedElements.contains(name) else { return nil }
        if name == "font", element.attributes.keys.contains(where: { ["color", "face", "size"].contains($0) }) {
            return nil
        }
        var attrs = element.attributes.filter {
            let key = $0.key.lowercased()
            return !key.hasPrefix("on") && key != "xml:base" && key != "src" && !key.hasPrefix("data-motif-origin")
        }
        if let target = attrs["attributeName"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           (target.hasPrefix("on") || hrefKeys.contains(target) || ["src", "style", "xml:base", "id"].contains(target))
            && auxiliaryElements.contains(name) {
            return nil
        }
        if let original = nonempty(attrs["id"]) {
            let id = ids.claim(inDefinitions ? prefix + original : original)
            attrs["id"] = id
            if references[original] == nil { references[original] = id }
        }
        let content: [SVGImportElement.Content] = element.content.compactMap { item in
            switch item {
            case .text(let text): return .text(text)
            case .element(let child):
                let childName = child.tag.lowercased()
                let definition = inDefinitions || name == "defs"
                let layer = !definition && ["svg", "g", "a", "switch"].contains(name)
                    && !auxiliaryElements.contains(childName)
                return importElement(child, isLayer: layer, inDefinitions: definition, prefix: prefix,
                                     ids: &ids, references: &references).map(SVGImportElement.Content.element)
            }
        }
        return SVGImportElement(tag: element.tag, attributes: attrs, content: content, isLayer: isLayer)
    }

    private static func relink(
        _ element: SVGImportElement, references: [String: String], renameIDs: Bool = false, resolveResource: ((String) -> String?)? = nil
    ) -> SVGImportElement {
        var result = element
        for (key, value) in element.attributes where cssAttributeKeys.contains(key) {
            // shortcut: escaped CSS requires contextual source serialization, retain it when that path has a CSS tokenizer.
            result.attributes[key] = value.contains("\\") ? nil : rewriteURLs(value, references: references, resolveResource: resolveResource)
        }
        for key in hrefKeys {
            if let value = result.attributes[key] {
                result.attributes[key] = resourceReference(value, ids: references, resolveResource: resolveResource)
            }
        }
        for key in timingKeys {
            if let value = result.attributes[key] {
                result.attributes[key] = replacing(#"[A-Za-z_][\w.-]*(?=\.[A-Za-z])"#, in: value) { match in
                    references[match] ?? match
                }
            }
        }
        for key in idListKeys {
            if let value = result.attributes[key] {
                result.attributes[key] = value.split(whereSeparator: \.isWhitespace)
                    .map { references[String($0)] ?? String($0) }.joined(separator: " ")
            }
        }
        if renameIDs, let id = element.attributes["id"], let link = references[id] {
            result.attributes["id"] = link
        }
        if element.tag == "style" {
            result.content = [.text(rewriteStyleSheet(element.text, references: references, resolveResource: resolveResource))]
        } else {
            result.content = element.content.map { item in
                if case .element(let child) = item {
                    return .element(relink(child, references: references, renameIDs: renameIDs, resolveResource: resolveResource))
                }
                return item
            }
        }
        return result
    }

    private static func resourceReference(_ input: String, ids: [String: String], resolveResource: ((String) -> String?)?) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#"), let id = value.dropFirst().description.removingPercentEncoding.flatMap({ ids[$0] }) {
            return "#" + id
        }
        guard let decoded = value.removingPercentEncoding, !decoded.isEmpty,
              !decoded.hasPrefix("#"), !decoded.hasPrefix("/"), !decoded.contains(":"), !decoded.contains("\\"),
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if let resolveResource { return resolveResource(value) }
        return value
    }

    private static func rewriteURLs(_ source: String, references: [String: String], resolveResource: ((String) -> String?)?) -> String? {
        // CSS escapes or comments can disguise an active URL function. Inline authored
        // text and geometry are preserved separately from URL-bearing attributes.
        let normalized = source.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        let name = #/(?i:url)\s*\(/#
        guard normalized.contains(name) else { return source }
        if normalized.contains("\\") { return nil }
        let url = #/(?i:url)\s*\(\s*(?:"([^"]*)"|'([^']*)'|([^\s()]+))\s*\)/#
        var result = normalized
        for match in normalized.matches(of: url).reversed() {
            let input = match.1 ?? match.2 ?? match.3 ?? ""
            let safe = resourceReference(String(input), ids: references, resolveResource: resolveResource) ?? "about:invalid"
            let quoted = safe.contains(where: { $0.isWhitespace || "'\"()".contains($0) })
            result.replaceSubrange(match.range, with: quoted ? "url(\"\(safe.replacingOccurrences(of: "\"", with: "%22"))\")" : "url(\(safe))")
        }
        return result
    }

    private static func rewriteStyleSheet(_ source: String, references: [String: String], resolveResource: ((String) -> String?)?) -> String {
        guard !source.contains("\\"), !source.contains("`"), !source.contains("${"),
              !source.contains("<"),
              let css = rewriteURLs(source, references: references, resolveResource: resolveResource) else { return "" }
        let boundaries = #/\/\*[\s\S]*?\*/|"[^"]*"|'[^']*'|[{};]/#
        var output = ""
        var start = css.startIndex
        var depth = 0
        for match in css.matches(of: boundaries) where match.output.count == 1 {
            let prelude = css[start..<match.range.lowerBound]
            let trimmed = prelude.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if match.output == "{" { depth += 1 }
            if match.output == "}" { depth -= 1 }
            guard depth >= 0 else { return "" }
            if match.output == "{", !trimmed.hasPrefix("@") {
                // Only actual fragment selectors follow a renamed ID. Text in
                // [data-id="..."], content strings and declaration colors stays literal.
                let tokens = #/\[\s*(id|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([\w-]+))\s*\]|"[^"]*"|'[^']*'|#[\p{L}\p{N}_-]+|:root(?![\w-])/#
                let selector = String(prelude).replacing(tokens) { token in
                    let text = String(token.0)
                    if let key = token.1, let value = token.2 ?? token.3 ?? token.4 {
                        let prefix = key == "href" ? "#" : ""
                        guard value.hasPrefix(prefix), let newID = references[String(value.dropFirst(prefix.count))] else { return text }
                        return "\(token.0[..<value.startIndex])\(prefix)\(newID)\(token.0[value.endIndex...])"
                    }
                    if text == ":root" { return ":scope" }
                    guard text.hasPrefix("#"), let id = references[String(text.dropFirst())] else { return text }
                    return "#" + id
                }
                output += selector + "{"
            } else if match.output != ";" || !trimmed.lowercased().hasPrefix("@import") {
                output += String(prelude) + match.output
            }
            start = match.range.upperBound
        }
        guard depth == 0 else { return "" }
        if !css[start...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("@import") {
            output += css[start...]
        }
        return output
    }

    private static func replacing(_ pattern: String, in source: String, with replacement: (String) -> String) -> String {
        let expression = try! NSRegularExpression(pattern: pattern)
        var result = source
        for match in expression.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            if let range = Range(match.range, in: source) { result.replaceSubrange(range, with: replacement(String(source[range]))) }
        }
        return result
    }

    fileprivate static func serializeDefinitions(_ root: SVGImportElement) -> String? {
        func collect(_ element: SVGImportElement) -> [SVGImportElement] {
            element.tag == "defs" ? element.children : element.children.flatMap(collect)
        }
        let definitions = collect(root)
        return definitions.isEmpty ? nil : definitions.map { serialize($0) }.joined(separator: "\n")
    }

    private static func serialize(_ element: SVGImportElement, scope: String? = nil) -> String {
        let opening = "<\(element.tag)" + attributeMarkup(element.attributes)
        if element.tag == "style" {
            let body = element.text
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
            let css = scope.map { "@scope (\($0)) { \(body) }" } ?? body
            return opening + ">" + css.replacingOccurrences(of: "&", with: "&amp;") + "</style>"
        }
        if element.content.isEmpty { return opening + "/>" }
        let body = element.content.map { item in
            switch item {
            case .text(let value): return escape(value)
            case .element(let child): return serialize(child, scope: scope)
            }
        }.joined()
        return opening + ">" + body + "</\(element.tag)>"
    }

    private static func attributeMarkup(_ attributes: [String: String]) -> String {
        attributes.sorted { $0.key < $1.key }.map {
            " \($0.key)=\"\(escape($0.value))\""
        }.joined()
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            // The destination may embed this markup in a JavaScript template literal.
            .replacingOccurrences(of: "`", with: "&#96;")
            .replacingOccurrences(of: "$", with: "&#36;")
            .replacingOccurrences(of: "\\", with: "&#92;")
            .replacingOccurrences(of: "\n", with: "&#10;")
            .replacingOccurrences(of: "\r", with: "&#13;")
    }

    private static func safeID(_ value: String, fallback: String) -> String {
        let identifier = #/[A-Za-z0-9_.-]+/#
        let id = value.matches(of: identifier).map { String($0.output) }.joined(separator: "-")
        return id.isEmpty ? fallback : id
    }

    private static func nonempty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func fitTransform(_ box: LayerRect, width: Double, height: Double) -> AffineMatrix2D {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return .identity }
        let scale = min(width / box.width, height / box.height)
        let tx = width / 2 - box.pivotX * scale
        let ty = height / 2 - box.pivotY * scale
        guard scale.isFinite, tx.isFinite, ty.isFinite else { return .identity }
        return AffineMatrix2D(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
    }

    private static func matrixValues(_ m: AffineMatrix2D) -> [Double] { [m.a, m.b, m.c, m.d, m.tx, m.ty] }

    public static func matrixString(_ matrix: AffineMatrix2D) -> String {
        let values = matrixValues(matrix).map { value -> String in
            if value == 0 { return "0" }
            let value = String(value)
            return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
        }
        return "matrix(\(values.joined(separator: " ")))"
    }

    private typealias Token = (value: Double, unit: String)

    private static func tokens(_ source: String) -> [Token]? {
        var cursor = source.startIndex
        var result: [Token] = []
        let numericToken = #/([+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)([a-zA-Z%]*)/#
        for match in source.matches(of: numericToken) {
            let gap = source[cursor..<match.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard gap.isEmpty || (!result.isEmpty && gap == ","), let value = Double(match.1), value.isFinite else { return nil }
            result.append((value, match.2.lowercased()))
            cursor = match.range.upperBound
        }
        return source[cursor...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? result : nil
    }

    private static func numbers(_ source: String) -> [Double]? {
        guard let parsed = tokens(source), parsed.allSatisfy({ $0.unit.isEmpty }) else { return nil }
        return parsed.map(\.value)
    }

    static func absoluteLength(_ source: String) -> Double? {
        guard let values = tokens(source), values.count == 1 else { return nil }
        return length(values[0])
    }

    private static func length(_ token: Token) -> Double? {
        let factors: [String: Double] = ["": 1, "px": 1, "in": 96, "cm": 96 / 2.54, "mm": 96 / 25.4,
                                           "q": 96 / 101.6, "pt": 96 / 72, "pc": 16]
        return factors[token.unit].map { token.value * $0 }.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func opacity(_ source: String) -> Double? {
        guard let values = tokens(source), values.count == 1, ["", "%"].contains(values[0].unit) else { return nil }
        return min(1, max(0, values[0].value / (values[0].unit == "%" ? 100 : 1)))
    }

    private static func angle(_ token: Token) -> Double? {
        let factors: [String: Double] = ["": .pi / 180, "deg": .pi / 180, "grad": .pi / 200, "rad": 1, "turn": 2 * .pi]
        return factors[token.unit].map { token.value * $0 }
    }

    private static func transform(_ name: String, _ args: [Token]) -> AffineMatrix2D? {
        switch name {
        case "translate" where (1...2).contains(args.count):
            let offsets = args.compactMap(length)
            guard offsets.count == args.count else { return nil }
            return .translation(dx: offsets[0], dy: offsets.count == 2 ? offsets[1] : 0)
        case "scale" where (1...2).contains(args.count) && args.allSatisfy({ $0.unit.isEmpty }):
            let x = args[0].value
            return .scale(sx: x, sy: args.count == 2 ? args[1].value : x)
        case "rotate" where args.count == 1 || args.count == 3:
            guard let radians = angle(args[0]) else { return nil }
            let rotation = AffineMatrix2D.rotation(radians)
            if args.count == 1 { return rotation }
            guard let x = length(args[1]), let y = length(args[2]) else { return nil }
            return AffineMatrix2D.translation(dx: x, dy: y).multiplied(by: rotation)
                .multiplied(by: .translation(dx: -x, dy: -y))
        case "skewX", "skewY":
            guard args.count == 1, let radians = angle(args[0]) else { return nil }
            let offset = tan(radians)
            return AffineMatrix2D(a: 1, b: name == "skewY" ? offset : 0, c: name == "skewX" ? offset : 0, d: 1, tx: 0, ty: 0)
        case "matrix" where args.count == 6:
            guard args.prefix(4).allSatisfy({ $0.unit.isEmpty }), let x = length(args[4]), let y = length(args[5]) else { return nil }
            return AffineMatrix2D(a: args[0].value, b: args[1].value, c: args[2].value, d: args[3].value, tx: x, ty: y)
        default:
            return nil
        }
    }

    private struct UniqueIDs {
        var taken: Set<String> = []
        var next: [String: Int] = [:]

        mutating func claim(_ base: String) -> String {
            if taken.insert(base).inserted { return base }
            var suffix = next[base, default: 2]
            while !taken.insert("\(base)-\(suffix)").inserted { suffix += 1 }
            next[base] = suffix + 1
            return "\(base)-\(suffix)"
        }
    }
}

fileprivate struct SVGImportElement: Sendable, Equatable {
    enum Content: Sendable, Equatable {
        case element(SVGImportElement)
        case text(String)
    }

    let tag: String
    var attributes: [String: String]
    var content: [Content]
    let isLayer: Bool

    var children: [Self] {
        content.compactMap { if case .element(let child) = $0 { child } else { nil } }
    }

    var text: String {
        content.map {
            switch $0 {
            case .text(let text): return text
            case .element(let child): return child.text
            }
        }.joined()
    }
}

private final class SVGImportXMLReader: NSObject, XMLParserDelegate {
    final class Element {
        enum Content {
            case element(Element)
            case text(String)
        }

        let tag: String
        let isSVG: Bool
        let attributes: [String: String]
        var content: [Content] = []

        init(tag: String, namespaceURI: String?, attributes: [String: String]) {
            self.tag = tag
            self.isSVG = namespaceURI == nil || namespaceURI == "" || namespaceURI == "http://www.w3.org/2000/svg"
            self.attributes = attributes
        }

    }

    private var stack: [Element] = []
    private(set) var root: Element?
    private var namespaceDeclarations: [String: String] = [:]

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        namespaceDeclarations[prefix.isEmpty ? "xmlns" : "xmlns:" + prefix] = namespaceURI
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let element = Element(tag: elementName, namespaceURI: namespaceURI, attributes: attributeDict.merging(namespaceDeclarations) { source, _ in source })
        namespaceDeclarations.removeAll()
        if let parent = stack.last { parent.content.append(.element(element)) } else { root = element }
        stack.append(element)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.content.append(.text(string)) }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { stack.last?.content.append(.text(text)) }
    }
}
