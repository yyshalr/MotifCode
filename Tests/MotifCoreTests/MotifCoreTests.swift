import Foundation
import Testing
import MotifCore

@Test func coreVersionExists() {
    #expect(!MotifCoreVersion.current.isEmpty)
}

@Test func sharedModelsRoundTripPublicValues() throws {
    let source = MotifCore.SourceLocation(file: "shot.js", start: 11, end: 23, line: 2, column: 4)
    let mapping = SourceMapping(
        status: .exact, precision: .exact, fallbackTier: .tagOrExpression, locatable: true, callsite: source
    )
    let layer = MotifLayer(
        id: "circle", permanentId: "abc", hierarchyAddress: "S01-01", label: "Circle",
        kind: .standalone, stability: .explicit, mapping: mapping
    )
    let request = ExportRequest(
        format: .movProRes4444, width: 1920, height: 1080, fps: .fps29_97, rangeMode: .inOut,
        inTime: 1, outTime: 2, outputURL: URL(fileURLWithPath: "/tmp/review.mov"), includeAlpha: true
    )
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    #expect(try decoder.decode(MotifLayer.self, from: encoder.encode(layer)) == layer)
    let locations = try #require(JSONSerialization.jsonObject(with: encoder.encode(mapping)) as? [String: Any])
    #expect(locations["editable"] == nil && locations["callsite"] != nil)
    #expect(try decoder.decode(ExportRequest.self, from: encoder.encode(request)) == request)
    #expect(request.format.supportsAlpha && request.format.isVideo)
    #expect(ExportFormat.htmlReviewDir.isHTML)
    #expect(ExportFormat.mp4H264.fileExtension == "mp4")
    #expect(FallbackTier.verifiedFile.rawValue == 5)
}
