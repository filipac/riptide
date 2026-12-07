#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import SwiftUI

// Shared with the iPad app (iPad/project.yml lists this file).

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        n <= 0 ? "–" : ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func speed(_ bps: Int) -> String {
        bps < 512 ? "" : ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
    }

    static func speedAlways(_ bps: Int) -> String {
        // ByteCountFormatter spells zero out ("Zero KB"), which reads oddly next to numbers.
        bps <= 0 ? "0 KB/s" : ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
    }

    /// Release names wrap at their dots and underscores (zero-width spaces after them) instead of being hyphenated
    /// mid-word ("Bat-tle"). Display only: copying the text would copy the invisible spaces too.
    static func wrappable(_ name: String) -> String {
        var out = ""
        out.reserveCapacity(name.count + name.count / 6)
        for c in name {
            out.append(c)
            if c == "." || c == "_" { out.append("\u{200B}") }
        }
        return out
    }

    static func eta(_ seconds: Int?) -> String {
        guard let s = seconds, s != Int.max, s >= 0 else { return "" }
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d \(s % 86400 / 3600)h"
    }

    static func duration(_ seconds: Int64) -> String {
        seconds <= 0 ? "–" : eta(Int(seconds))
    }

    static func ratio(_ r: Double) -> String {
        r.isInfinite ? "∞" : String(format: "%.2f", r)
    }

    static func percent(_ p: Double) -> String {
        p >= 1 ? "100%" : String(format: "%.1f%%", p * 100)
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "never" }
        return date.formatted(.relative(presentation: .named))
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        let v = UInt32(s, radix: 16) ?? 0x8E8E93
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }

    var hex: String {
        #if canImport(AppKit)
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return "#8E8E93" }
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#8E8E93" }
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
        #endif
    }
}

/// Monospaced, selectable command block with a Copy button.
struct CommandBlock: View {
    let text: String
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Button("Copy") {
                #if canImport(AppKit)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #else
                UIPasteboard.general.string = text
                #endif
            }
            .controlSize(.small)
        }
    }
}
