import AppKit
import Testing

@Suite("Approval card pixel OCR", .serialized)
@MainActor struct ApprovalCardOCRTests {
    @Test(arguments: ["complete", "missing", "wrong", "clipped"])
    func exactMarkersCannotBeInventedByRetries(mode: String) throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 850, pixelsHigh: 250,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 850, height: 250).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 45), .foregroundColor: NSColor.black]
        NSAttributedString(string: "BEGIN CAPTION", attributes: attributes).draw(at: NSPoint(x: 40, y: 160))
        if mode != "missing" {
            NSGraphicsContext.saveGraphicsState()
            if mode == "clipped" { NSBezierPath(rect: NSRect(x: 40, y: 70, width: 155, height: 80)).addClip() }
            NSAttributedString(string: mode == "wrong" ? "END CAPTIOM" : "END CAPTION", attributes: attributes)
                .draw(at: NSPoint(x: 40, y: 80))
            NSGraphicsContext.restoreGraphicsState()
        }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let missing = try ApprovalCardOCR.missingMarkers(in: try #require(bitmap.cgImage), markers: ["BEGIN CAPTION", "END CAPTION"])
        #expect(missing == (mode == "complete" ? [] : ["ENDCAPTION"]))
    }
}
