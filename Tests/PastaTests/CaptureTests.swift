import XCTest
import AppKit
@testable import Pasta

final class CaptureTests: XCTestCase {
    func testPrivacyFiltersAndRichText() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func read(_ remote: Bool = true, _ source: String? = nil) -> (UInt32, String?, Data?)? {
            var result: (UInt32, String?, Data?)?
            Capture.read(board, source: source, ignoreRemote: remote, ignored: ["com.demo.ignored"]) {
                result = ($0, $1, $2)
            }
            return result
        }
        let rich = Data([0,42,255])
        board.setString("合成文本", forType: .string)
        board.setData(rich, forType: .rtf)
        XCTAssertEqual(read()?.0, 0)
        XCTAssertEqual(read()?.1, "合成文本")
        XCTAssertEqual(read()?.2, rich)
        XCTAssertNil(read(true, "COM.1PASSWORD.1PASSWORD.helper"))
        XCTAssertNil(read(true, "COM.DEMO.IGNORED"))
        board.setData(Data(), forType: .init("com.apple.is-remote-clipboard"))
        XCTAssertNil(read())
        XCTAssertEqual(read(false)?.1, "合成文本")
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            board.clearContents()
            board.setString("synthetic private", forType: .string)
            board.setData(Data(), forType: .init(type))
            XCTAssertNil(read(false))
        }
    }
    func testZeroWidthSpaceDoesNotMaskImage() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("\u{200B}", forType: .string)
        var kinds: [UInt32] = []
        func capture() {
            Capture.read(board, source: nil, ignoreRemote: true, ignored: []) { kind, _, _ in
                kinds.append(kind)
            }
        }
        capture()
        XCTAssertTrue(kinds.isEmpty)
        board.setData(Data([1, 2, 3]), forType: .png)
        capture()
        XCTAssertEqual(kinds, [2])
    }

    func testFileWinsOverText() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([NSURL(fileURLWithPath: "/tmp/pasta-example.pdf")])
        board.setString("pasta-example.pdf", forType: .string)
        var path: String?
        Capture.read(board, source: nil, ignoreRemote: true, ignored: []) { kind, text, _ in
            XCTAssertEqual(kind, 1)
            path = text
        }
        XCTAssertEqual(path, "/tmp/pasta-example.pdf")
    }
}
