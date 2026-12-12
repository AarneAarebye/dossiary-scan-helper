import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import HelperCore

/// A plain scanned-looking PDF without text: `pages` white A4 pages at 150 dpi, each with a black bar.
private func scannedPdf(pages: Int = 2) throws -> Data {
    let width = 1240, height = 1754
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(CGRect(x: 100, y: 1500, width: 600, height: 40))
    let page = PageImage(data: try ImageEncoding.jpeg(context.makeImage()!, quality: 0.9), dpi: 150)
    return try PdfBuilder.makePdf(Array(repeating: page, count: pages))
}

private let line = OcrLine(text: "Rechnung 4711", box: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.03))

@Test func theTextIsAddedOverTheUnchangedPages() throws {
    let original = try scannedPdf()
    let sizes = LockedBox<[CGSize]>([])
    let out = try ButtonScanText.addText(to: original, languages: ["de-DE"], recognize: { image, languages in
        #expect(languages == ["de-DE"])
        sizes.value.append(CGSize(width: image.width, height: image.height))
        return [line]
    })
    let document = try #require(PDFDocument(data: out))
    let before = try #require(PDFDocument(data: original))
    #expect(document.pageCount == 2)
    #expect(document.page(at: 0)?.string?.contains("Rechnung 4711") == true)
    #expect(document.page(at: 1)?.string?.contains("Rechnung 4711") == true)
    #expect(document.page(at: 0)?.bounds(for: .mediaBox) == before.page(at: 0)?.bounds(for: .mediaBox), "the page keeps its size")
    // Rendered for recognition at 300 dpi: an A4 page drawn at 150 dpi is 595 x 842 points.
    #expect(sizes.value.count == 2 && abs(sizes.value[0].width - 2480) <= 2 && abs(sizes.value[0].height - 3508) <= 2)
}

@Test func aPageThatCantBeRecognisedStaysWithoutTextAndAllFailingThrows() throws {
    let original = try scannedPdf()
    let calls = LockedBox(0)
    let out = try ButtonScanText.addText(to: original, languages: [], recognize: { _, _ in
        calls.value += 1
        if calls.value == 1 { throw ProtocolError(500, "no") }
        return [line]
    })
    let document = try #require(PDFDocument(data: out))
    #expect(document.pageCount == 2)
    let firstText: String = document.page(at: 0)?.string ?? ""
    #expect(firstText.isEmpty)
    #expect(document.page(at: 1)?.string?.contains("Rechnung 4711") == true)
    #expect(throws: ProtocolError.self) {
        try ButtonScanText.addText(to: original, languages: [], recognize: { _, _ in throw ProtocolError(500, "no") })
    }
}

@Test func somethingThatIsntAPdfThrows() {
    #expect(throws: ProtocolError.self) {
        try ButtonScanText.addText(to: Data("%PDF-1.4 x".utf8), languages: [], recognize: { _, _ in [line] })
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
