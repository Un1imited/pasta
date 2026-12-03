import XCTest
import AppKit
@testable import Pasta

final class OCRTests: XCTestCase {
    func testRecognizesTextFromSyntheticImage() throws {
        let image = NSImage(size: NSSize(width: 900, height: 180))
        image.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: image.size)).fill()
        ("PASTA HISTORY" as NSString).draw(at: NSPoint(x: 30, y: 45), withAttributes: [
            .font: NSFont.systemFont(ofSize: 64), .foregroundColor: NSColor.black
        ])
        image.unlockFocus()
        let data = try XCTUnwrap(image.tiffRepresentation)
        let done = expectation(description: "native Vision result")
        OCRService.recognize(provider: { data }) { result in
            XCTAssertTrue(result?.uppercased().contains("PASTA HISTORY") == true, result ?? "nil")
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
    }
}
