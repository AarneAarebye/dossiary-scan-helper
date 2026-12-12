import CoreGraphics
import Foundation

/// Button scans from a Pi come without text since scanix500 0.13.0 (`ocr: skipped`): ocrmypdf took minutes there and
/// the pickup waited for it. The helper adds the text layer with Vision before it saves the PDF (0.10.0), so the file
/// in the Scans folder is searchable as before, only sooner. Each page is drawn as it came, with the recognised lines
/// as invisible text over it (`PdfBuilder.drawInvisible`); nothing of the page itself is changed.
public enum ButtonScanText {
    /// The resolution pages are rendered at for recognition only (the saved PDF keeps the scanned page).
    static let recognitionDPI: CGFloat = 300
    /// A page rendered larger than this is not recognised (it stays without text): A4 at 600 dpi is 35 megapixels.
    static let maxPixels = 100_000_000
    /// The languages of a button scan (the Pi's defaults for the 8800F's buttons).
    public static let languages = ["deu", "eng"]

    private static let workQueue = DispatchQueue(label: "dossiary-scan-helper.button-scan-text", qos: .utility)

    /// `pdf` with its text, recognised by Vision off the cooperative pool. Throws when the PDF can't be read or no
    /// page could be recognised; the caller then keeps the PDF as it came.
    public static func searchable(_ pdf: Data, languages: [String] = ButtonScanText.languages) async throws -> Data {
        let visionLanguages = OcrLanguages.visionLanguages(for: languages)
        return try await withCheckedThrowingContinuation { continuation in
            workQueue.async {
                continuation.resume(with: Result {
                    try addText(to: pdf, languages: visionLanguages,
                                recognize: { try VisionOcrEngine.recognize($0, languages: $1) })
                })
            }
        }
    }

    /// The pages of `pdf`, each with the lines `recognize` finds on it drawn invisibly over it. A page that can't be
    /// recognised stays without text; when none can, this throws.
    static func addText(to pdf: Data, languages: [String],
                        recognize: (CGImage, [String]) throws -> [OcrLine]) throws -> Data {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              document.numberOfPages > 0 else {
            throw ProtocolError(500, "The button scan isn't a readable PDF.")
        }
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw ProtocolError(500, "Couldn't create the PDF.")
        }
        var failures = 0
        for index in 1...document.numberOfPages {
            guard let page = document.page(at: index) else { throw ProtocolError(500, "A page of the button scan is missing.") }
            var box = page.getBoxRect(.mediaBox)
            let lines: [OcrLine]? = autoreleasepool {
                guard let image = render(page, box: box) else { return nil }
                return try? recognize(image, languages)
            }
            if lines == nil { failures += 1 }
            context.beginPage(mediaBox: &box)
            context.drawPDFPage(page)
            if let lines, !lines.isEmpty {
                context.saveGState()
                context.translateBy(x: box.minX, y: box.minY)
                PdfBuilder.drawInvisible(lines, in: CGRect(origin: .zero, size: box.size), context: context)
                context.restoreGState()
            }
            context.endPage()
        }
        context.closePDF()
        if failures == document.numberOfPages { throw ProtocolError(500, "Text recognition failed on every page.") }
        return output as Data
    }

    /// The page as a gray image at `recognitionDPI`, white behind it; nil for an empty or too large page.
    static func render(_ page: CGPDFPage, box: CGRect) -> CGImage? {
        let scale = recognitionDPI / 72
        let width = Int((box.width * scale).rounded()), height = Int((box.height * scale).rounded())
        guard width > 0, height > 0, width * height <= maxPixels,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
        return context.makeImage()
    }
}
