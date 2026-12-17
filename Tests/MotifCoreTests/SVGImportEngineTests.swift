import CoreGraphics
import Testing
@testable import MotifCore

@Suite("Stage 2 SVG import")
struct SVGImportEngineTests {
    @Test func resolvesFileDependenciesWithoutChangingLocalFragments() throws {
        let document = try SVGImportEngine.parse("""
        <svg xmlns="http://www.w3.org/2000/svg"><defs><path id="p"/></defs>
          <use href="#p"/><image href="local.png"/><style>image{mask:url(local.png)}</style>
        </svg>
        """) { path in
            #expect(path == "local.png")
            return "../assets/linked.png"
        }
        let result = SVGImportEngine.generateSourceMarkup(document: document, groupId: "test", label: "x", existingIds: [])
        #expect(result.markup.contains("href=\"#p\""))
        #expect(result.markup.contains("href=\"../assets/linked.png\""))
        #expect(result.markup.contains("url(../assets/linked.png)"))
    }

    @Test func preservesHierarchyAndInheritedPaint() throws {
        let document = try SVGImportEngine.parse("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="10 20 100 80">
          <g id="outer" data-label="Outer &amp; edits" fill="#123456" opacity="0.5">
            <g id="inner" transform="translate(3 4)" opacity="inherit">
              <rect id="same" width="20" height="10" fill="green"
                    style="fill: blue; stroke: #010203; stroke-width: 2px; fill-opacity: 75%; stroke-linecap: round"/>
              <circle id="same" cx="5" r="2"/>
              <text id="caption">Hello <tspan>wide</tspan> world &lt;3</text>
            </g>
          </g>
        </svg>
        """)
        #expect(document.viewBox == LayerRect(x: 10, y: 20, width: 100, height: 80, pivotX: 60, pivotY: 60))
        let outer = try #require(document.rootNodes.first)
        let inner = try #require(outer.children.first)
        #expect((outer.tag, outer.id, outer.label) == ("g", "outer", "Outer & edits"))
        #expect((inner.tag, inner.id) == ("g", "inner"))
        #expect(inner.transform == "matrix(1 0 0 1 3 4)")
        #expect(inner.appearance.opacity == 0.5)
        #expect(inner.children.map(\.id) == ["same", "same-2", "caption"])
        #expect(inner.children[0].appearance.fill == "blue")
        #expect(inner.children[0].appearance.stroke == "#010203")
        #expect(inner.children[0].appearance.strokeWidth == 2)
        #expect(inner.children[0].appearance.fillOpacity == 0.75)
        #expect(inner.children[0].appearance.strokeLineCap == "round")
        #expect(inner.children[1].appearance.fill == "#123456")
        #expect(inner.children[1].appearance.opacity == 1)
        #expect(inner.children[1].appearance.stroke == "none")
        #expect(inner.children[2].textContent == "Hello wide world <3")
    }

    @Test func normalizesTransformsAndFitsCanvas() throws {
        let transform = try #require(SVGImportEngine.parseTransform("translate(12,-4) scale(2 3) rotate(90 1 2) skewX(45) skewY(-45) matrix(1 0 0 1 5 6)"))
        let point = transform.apply(point: CGPoint(x: 2, y: 3))
        #expect(abs(point.x - 14) < 1e-12)
        #expect(abs(point.y - 26) < 1e-12)
        #expect(SVGImportEngine.parseTransform("translate(1) bad(2)") == nil)
        #expect(SVGImportEngine.parseTransform("rotate(4 5)") == nil)
        let document = try SVGImportEngine.parse(#"<svg viewBox="10 20 100 50"><rect id="art" width="100" height="50"/></svg>"#)
        let result = SVGImportEngine.generateSourceMarkup(
            document: document, groupId: "art", label: "Drawing", existingIds: ["art", "art-2"],
            fitToCanvas: (width: 200, height: 200)
        )
        #expect(result.markup.contains(#"transform="matrix(2 0 0 2 0 50)""#))
        #expect(result.markup.contains(#"viewBox="10 20 100 50""#))
        #expect(result.markup.contains(#"id="art-3""#))
        #expect(result.markup.contains(#"id="art-4""#))
        #expect(!result.markup.contains("data-layer=") && !result.markup.contains("data-group="))
        #expect(!result.markup.contains(#"fill="black""#))
        #expect(!result.markup.contains(#"stroke="none""#))
        #expect(result.markup.contains(#"height="50""#))
        #expect(result.createdLayerIds == ["art-4"])
    }

    @Test func fittedResponsiveArtworkKeepsItsOwnViewport() throws {
        let source = #"<svg viewBox="0 0 100 50" width="100%" height="100%"><rect width="75%" height="50%"/></svg>"#
        let original = try SVGImportEngine.parse(source)
        let placed = SVGImportEngine.generateSourceMarkup(document: original, groupId: "badge", label: "Badge",
            existingIds: [], fitToCanvas: (50, 25), canvasToParent: .translation(dx: 7, dy: 11))
        #expect(placed.markup.contains(#"transform="matrix(0.5 0 0 0.5 7 11)""#))
        #expect(placed.markup.contains(#"width="100%""#) && placed.markup.contains(#"height="100%""#))
        #expect(placed.markup.contains(#"width="75%""#))
        #expect(placed.markup.matches(of: #/<svg\s/#).count == 2)
        let loose = SVGImportEngine.generateSourceMarkup(document: original, groupId: "badge", label: "Badge", existingIds: [])
        #expect(loose.markup.matches(of: #/<svg\s/#).count == 1)
        #expect(!loose.markup.contains("transform="))
    }

    @Test func reusableSVGResolvesEachFragmentWithinItsPlacement() throws {
        let document = try SVGImportEngine.parse("""
        <svg id="seal" viewBox="0 0 20 10">
          <style>#panel { fill:url(#color) } [id="panel"], [id=panel], [href='#panel'], [data-id="panel"] { opacity:.8 }</style>
          <defs><linearGradient id="color"><stop stop-color="#999"/></linearGradient></defs>
          <title id="label">Seal</title>
          <rect id="panel" width="10" height="10" aria-labelledby="label"/>
          <use href="#panel" x="10"><animate begin="panel.click" attributeName="x" dur="1s" to="3"/></use>
        </svg>
        """)
        let copies = ["seal", "seal-v2", "seal.v2"].map {
            SVGImportEngine.generateSourceMarkup(document: document, groupId: $0, label: "Seal",
                existingIds: [], namespaceIDs: true)
        }
        #expect(copies.map(\.groupId) == ["seal", "seal-v2", "seal.v2"])
        var all = Set<String>()
        for copy in copies {
            let markup = copy.markup
            let ids = markup.matches(of: #/\sid="([^"]+)"/#).map { String($0.1) }
            #expect(ids.count == 5 && all.isDisjoint(with: ids))
            all.formUnion(ids)
            let panel = try #require(copy.createdLayerIds.first)
            #expect(markup.contains("href=\"#\(panel)\""))
            #expect(markup.contains("begin=\"\(panel).click\""))
            #expect(markup.contains("#\(panel) { fill:url(#\(ids[2])) }"))
            #expect(markup.contains("aria-labelledby=\"\(ids[3])\""))
            #expect(markup.contains("[id=\"\(panel)\"], [id=\(panel)], [href='#\(panel)'], [data-id=\"panel\"]"))
        }
    }

    @Test func sanitizesAndRelinksDefinitionReferences() throws {
        let document = try SVGImportEngine.parse("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="2in" height="100px" onclick="root()">
          <defs>
            <linearGradient id="paint"><stop offset="0" style="stop-color:red" onload="stop()"/></linearGradient>
            <linearGradient id="overlay" xlink:href="#paint"/>
            <clipPath id="clip"><rect id="shape" width="100" height="10"/><script>defsScript()</script></clipPath>
            <mask id="mask"><use href="#shape"/><use href="https://example.org/remote.svg#shape"/></mask>
          </defs>
          <script><rect id="hidden"/></script>
          <p><img src="https://example.org/escape.png"/></p>
          <style>} #outside { color: red; }</style>
          <set attributeName="href" to="https://example.org/unsafe.svg"/>
          <foreignObject><text id="hidden2">Don't import</text></foreignObject>
          <g id="branch" clip-path="url( '#clip' )" class="edit" onpointerdown="group()">
            <rect id="shape" mask="url(#mask)" style="fill:url(#overlay); stroke:url(https://example.org/x.svg#paint)" onpointerover="leaf()"/>
            <text id="line" style="fill: u\\72l(https://example.org/x.svg)">&lt;script&gt; &amp; safe</text>
          </g>
        </svg>
        """, idPrefix: "asset")
        #expect(document.viewBox.width == 192 && document.viewBox.height == 100)
        #expect(document.rootNodes.map(\.id) == ["branch"])
        let definitions = try #require(document.defsMarkup)
        #expect(definitions.contains(#"id="asset-paint""#))
        #expect(definitions.contains(##"href="#asset-paint""##))
        #expect(definitions.contains(##"href="#asset-shape""##))
        let generated = SVGImportEngine.generateSourceMarkup(
            document: document, groupId: "import", label: "import <&>",
            existingIds: ["branch", "asset-paint"], fitToCanvas: nil
        )
        #expect(generated.defsMarkup == nil)
        #expect(generated.markup.contains(#"id="asset-paint-2""#))
        #expect(generated.markup.contains(##"href="#asset-paint-2""##))
        #expect(generated.createdLayerIds == ["branch-2", "shape", "line"])
        #expect(generated.markup.contains(#"data-label="import &lt;&amp;&gt;""#))
        #expect(generated.markup.contains(#"id="branch-2""#))
        #expect(generated.markup.contains(#"class="edit""#))
        #expect(!generated.markup.contains("data-group=") && !generated.markup.contains("data-layer="))
        #expect(generated.markup.contains(#"clip-path="url(#asset-clip)""#))
        #expect(generated.markup.contains("fill:url(#asset-overlay)"))
        #expect(generated.markup.contains(#"mask="url(#asset-mask)""#))
        #expect(generated.markup.contains("&lt;script&gt; &amp; safe"))
        let emitted = generated.markup
        for forbidden in ["<script", "<foreignObject", "onclick=", "onload=", "onpointer", "https://", "defsScript()", "hidden2", "#outside", "<set", "<img"] {
            #expect(!emitted.contains(forbidden))
        }
    }

    @Test func embedsOriginalSVGWithScopedStylesAndAnimationReferences() throws {
        let document = try SVGImportEngine.parse("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
             viewBox="0 0 60 40" preserveAspectRatio="xMaxYMid meet">
          <style>@import "https://example.org/malicious.css"; #wheel { opacity: .5; fill: url(#paint) }</style>
          <defs>
            <linearGradient id="paint"><stop offset="0" stop-color="red"/></linearGradient>
            <symbol id="star" viewBox="0 0 5 5"><path d="M0 0H5V5Z"/></symbol>
          </defs>
          <use id="wheel" class="hero" xlink:href="#star" width="10" height="10">
            <animate attributeName="opacity" begin="wheel.click" values="0;1" dur="1s"/>
          </use>
          <image href="assets/pixel.png" width="8" height="8"/>
          <text>Hello <tspan fill="cyan">wide</tspan> world!</text>
        </svg>
        """)
        let result = SVGImportEngine.generateSourceMarkup(
            document: document, groupId: "import", label: "Original SVG", existingIds: ["star", "wheel", "paint"]
        )
        let markup = result.markup
        #expect(result.defsMarkup == nil)
        #expect(markup.contains("<svg ") && markup.contains("<defs>"))
        #expect(markup.contains(#"preserveAspectRatio="xMaxYMid meet""#))
        #expect(markup.contains(#"class="hero""#) && markup.contains(##"xlink:href="#star-2""##))
        #expect(markup.contains(#"begin="wheel-2.click""#) && markup.contains(#"values="0;1""#))
        #expect(markup.contains(#"href="assets/pixel.png""#))
        #expect(markup.contains(#"Hello <tspan fill="cyan">wide</tspan> world!"#))
        #expect(markup.contains(#"@scope ([id="import"] > svg)"#))
        #expect(markup.contains("#wheel-2") && markup.contains("url(#paint-2)"))
        #expect(!markup.contains(##" href="#star-2""##))
        #expect(!markup.contains("@import") && !markup.contains("https:"))
    }

    @Test func isolatesMetadataFromAuthoredIDsAndPreservesSelectorsAndViewport() throws {
        let document = try SVGImportEngine.parse("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"
             viewBox="2 4 50 60" width="75%" preserveAspectRatio="xMidYMax slice">
          <style>:root { color: navy } #tile, [data-layer="#tile"] { fill: currentColor }</style>
          <g inkscape:label="Peel" data-group="user" class="cards">
            <rect data-layer="#tile"/><rect/>
            <rect id="rect" data-label="Corner" data-layer="author" data-name="Keep"/>
            <path id="tile" data-layer="tile" aria-labelledby="tile tile-2"/>
            <circle id="tile-2"/><use href="#tile"/>
          </g>
        </svg>
        """)
        let group = try #require(document.rootNodes.first)
        #expect(group.label == "Peel")
        #expect(group.children.count == 6)
        #expect(Set(group.children.map(\.id)).count == 6)
        #expect(group.children[2].id == "rect")
        #expect(group.children[2].label == "Corner")
        #expect(group.children[2].attributes["data-layer"] == "author")
        let result = SVGImportEngine.generateSourceMarkup(
            document: document, groupId: "rect", label: "Imported", existingIds: ["tile"]
        )
        let markup = result.markup
        #expect(result.groupId == "rect-2")
        #expect(result.createdLayerIds == ["rect", "tile-3", "tile-2"])
        #expect(result.layerCount == 7)
        #expect(markup.contains(#"width="75%""#) && !markup.contains("height="))
        #expect(markup.contains(#"viewBox="2 4 50 60""#))
        #expect(markup.contains(#"preserveAspectRatio="xMidYMax slice""#))
        #expect(markup.contains(#"inkscape:label="Peel""#) && markup.contains(#"class="cards""#))
        #expect(markup.contains(#"data-group="user""#) && markup.contains(#"data-name="Keep""#))
        #expect(markup.contains(##"<rect data-layer="#tile"/><rect/>"##))
        #expect(markup.contains(#"data-layer="author""#) && markup.contains(#"data-layer="tile""#))
        #expect(markup.contains(#"aria-labelledby="tile-3 tile-2""#))
        #expect(markup.contains(##"href="#tile-3""##))
        #expect(markup.contains(##"#tile-3, [data-layer="#tile"]"##) && markup.contains(":scope"))
        #expect(markup.matches(of: #/ data-group="/#).count == 1)
        #expect(markup.matches(of: #/ data-layer="/#).count == 3)
        #expect(markup.matches(of: #/ data-label="/#).count == 2)
        #expect(markup.matches(of: #/ id="/#).count == 4)
        let roundTrip = try SVGImportEngine.parse("<svg>\(markup)</svg>")
        #expect(roundTrip.rootNodes.first?.children.first?.children.first?.label == "Peel")
    }

    @Test func rejectsInvalidXMLAndDoctypesButAllowsLiteralText() throws {
        #expect(throws: SVGImportError.self) {
            try SVGImportEngine.parse("<!DOCTYPE svg [<!ENTITY payload 'bad'>]><svg><text>&payload;</text></svg>")
        }
        #expect(throws: SVGImportError.self) { try SVGImportEngine.parse("<svg><g></svg>") }
        #expect(throws: SVGImportError.self) { try SVGImportEngine.parse("<html><svg/></html>") }
        let empty = try SVGImportEngine.parse("<svg><!-- <!DOCTYPE svg> --><text><![CDATA[<!DOCTYPE svg>]]></text></svg>")
        #expect(empty.viewBox.width == 1920 && empty.viewBox.height == 1080)
        #expect(empty.rootNodes.first?.textContent == "<!DOCTYPE svg>")
        #expect(empty.defsMarkup == nil)
    }

    @Test func emitsEditableLeafGeometryAndEscapesTemplateDelimiters() throws {
        let document = try SVGImportEngine.parse(#"""
        <svg style="transform: translate(5px, 2px)" transform="scale(9)">
          <path d="M 0 0 L 1 1"/>
          <rect width="10" height="8" ry="2"/>
          <ellipse rx="8" ry="4"/>
          <line x2="18" y2="10"/>
          <polygon points="0,0 5,1 2,3"/>
          <polyline points="0,0 5,1 2,3"/>
          <text>` ${stageValue} \</text>
        </svg>
        """#)
        let result = SVGImportEngine.generateSourceMarkup(
            document: document, groupId: "group", label: "Fixture", existingIds: []
        )
        #expect(result.createdLayerIds.isEmpty)
        #expect(result.layerCount == 7)
        #expect(result.markup.matches(of: #/ id="/#).count == 1)
        #expect(result.markup.matches(of: #/ data-label="/#).count == 1)
        #expect(!result.markup.contains("data-layer=") && !result.markup.contains("data-group="))
        #expect(result.markup.contains(#"<rect height="8" ry="2" width="10"/>"#))
        #expect(document.rootNodes.map(\.tag) == ["path", "rect", "ellipse", "line", "polygon", "polyline", "text"])
        #expect(result.markup.contains(#"style="transform: translate(5px, 2px)""#))
        #expect(result.markup.contains(#"transform="scale(9)""#))
        #expect(result.markup.contains(#"ry="2""#))
        #expect(result.markup.contains("&#96; &#36;{stageValue} &#92;"))
        let roundTrip = try SVGImportEngine.parse("<svg>\(result.markup)</svg>")
        #expect(roundTrip.rootNodes.first?.children.first?.children.last?.textContent == #"` ${stageValue} \"#)
    }
}
