import Foundation
import QRCodeGenerator
import Testing
@testable import BenchServer

struct TerminalQRTests {
    /// Reads the drawing back into modules and compares with the code.
    @Test func theDrawingIsTheCode() throws {
        let text = "bench://pair?host=bench.example.com&token=not-a-real-token-0123456789abcdef"
        let code = try QRCode.encode(text: text, ecl: .medium)
        let lines = try TerminalQR.render(text).components(separatedBy: "\n").map {
            Array($0.replacingOccurrences(of: "\u{1B}[97;40m", with: "").replacingOccurrences(of: "\u{1B}[0m", with: ""))
        }
        let margin = 2, size = code.size + 4
        #expect(lines.count == (size + 1) / 2)
        #expect(lines.allSatisfy { $0.count == size })
        for y in 0..<size {
            for x in 0..<size {
                let cell = lines[y / 2][x]
                let light = y % 2 == 0 ? (cell == "█" || cell == "▀") : (cell == "█" || cell == "▄")
                let (cx, cy) = (x - margin, y - margin)
                let dark = (0..<code.size).contains(cx) && (0..<code.size).contains(cy) && code.getModule(x: cx, y: cy)
                #expect(light == !dark, "module \(x),\(y)")
            }
        }
        // The top-left finder pattern's dark corner sits inside the quiet zone.
        #expect(code.getModule(x: 0, y: 0) && code.getModule(x: 6, y: 6) && !code.getModule(x: 7, y: 7))
    }
}
