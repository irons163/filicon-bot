import CoreGraphics
import Foundation
import Vision

/// Check actual pixels without providing the expected text to Vision. Each
/// marker must appear in one recognition result; attempts are never stitched.
enum ApprovalCardOCR {
    static func missingMarkers(in image: CGImage, markers: [String]) throws -> Set<String> {
        var missing = Set(markers.map { $0.filter { !$0.isWhitespace } })
        for factor in [1.0, 0.5] where !missing.isEmpty {
            let width = max(1, Int((Double(image.width) * factor).rounded()))
            let height = max(1, Int((Double(image.height) * factor).rounded()))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw OCRFailure.imageCreation
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { throw OCRFailure.imageCreation }
            for languages in [["en-US"], ["zh-Hant", "en-US"]] where !missing.isEmpty {
                for divisions in [1, 2, 4] where !missing.isEmpty {
                    for index in 0..<divisions where !missing.isEmpty {
                        let start = max(0, CGFloat(index * height) / CGFloat(divisions) - 0.08 * CGFloat(height))
                        let end = min(CGFloat(height), CGFloat((index + 1) * height) / CGFloat(divisions) + 0.08 * CGFloat(height))
                        guard let crop = scaled.cropping(to: CGRect(x: 0, y: start.rounded(.down), width: CGFloat(width),
                            height: (end - start).rounded(.up))) else { throw OCRFailure.imageCreation }
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.recognitionLanguages = languages
                        request.usesLanguageCorrection = false
                        try VNImageRequestHandler(cgImage: crop).perform([request])
                        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                            .joined(separator: "\n").filter { !$0.isWhitespace }
                        missing = missing.filter { !text.contains($0) }
                    }
                }
            }
        }
        return missing
    }

    private enum OCRFailure: Error { case imageCreation }
}
