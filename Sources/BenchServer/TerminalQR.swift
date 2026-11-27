import Foundation
import QRCodeGenerator

/// A QR code drawn with text, two rows to a line with half blocks, dark on
/// light with a quiet zone around it, for the phone to scan off a terminal.
public enum TerminalQR {
    public static func render(_ text: String) throws -> String {
        let code = try QRCode.encode(text: text, ecl: .medium)
        let margin = 2
        let size = code.size + 2 * margin
        // Light around the code: the quiet zone scanners need.
        func dark(_ x: Int, _ y: Int) -> Bool {
            let (cx, cy) = (x - margin, y - margin)
            guard (0..<code.size).contains(cx), (0..<code.size).contains(cy) else { return false }
            return code.getModule(x: cx, y: cy)
        }
        var lines: [String] = []
        for y in stride(from: 0, to: size, by: 2) {
            var line = ""
            for x in 0..<size {
                // Light modules are drawn in white on a black background,
                // so the code looks the same on light and dark themes.
                switch (dark(x, y), y + 1 < size && dark(x, y + 1)) {
                case (false, false): line += "█"
                case (true, true): line += " "
                case (false, true): line += "▀"
                case (true, false): line += "▄"
                }
            }
            // White foreground on black background, so it scans on any theme.
            lines.append("\u{1B}[97;40m" + line + "\u{1B}[0m")
        }
        return lines.joined(separator: "\n")
    }
}
