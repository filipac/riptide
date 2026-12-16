import Foundation

/// User limits in bytes per second. Zero means unlimited. The keys match existing webapi.json files.
public struct SpeedLimits: Codable, Equatable, Sendable {
    // libtorrent reserves INT_MAX for unlimited. Larger inputs must never wrap or turn a limit off.
    public static let maximum = Int(Int32.max) - 1
    public let download: Int
    public let upload: Int

    public init(download: Int = 0, upload: Int = 0) {
        self.download = min(Self.maximum, max(0, download))
        self.upload = min(Self.maximum, max(0, upload))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(download: c.decode(Int.self, forKey: .download), upload: c.decode(Int.self, forKey: .upload))
    }

    public static func bytesPerSecond(kbps: Int) -> Int {
        min(max(0, kbps), maximum / 1024) * 1024
    }

    /// The API and multi-selection editor can change either direction independently.
    public func updating(download: Int?, upload: Int?) -> Self {
        Self(download: download ?? self.download, upload: upload ?? self.upload)
    }

    public func applying(uploadCap: Int?) -> Self {
        Self(download: download, upload: UploadPriority.combined(own: upload, cap: uploadCap))
    }
}

/// One direction in the speed editor. A mixed selection starts in the unchanged state.
public struct SpeedLimitDraft: Equatable, Sendable {
    public enum Mode: Sendable { case unchanged, unlimited, limited }
    public var mode: Mode
    public var text: String
    public let original: Int?

    public init(_ values: [Int]) {
        original = values.first.flatMap { first in values.allSatisfy { $0 == first } ? first : nil }
        mode = original.map { $0 == 0 ? .unlimited : .limited } ?? .unchanged
        text = Self.display(original ?? 0)
    }

    /// Four decimal places give less than 0.052 bytes/s of error. Rounding back to
    /// whole bytes preserves the exact rate, even for values set by remote clients.
    public static func display(_ bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        return (Double(bytes) / 1024).formatted(.number.grouping(.never).precision(.fractionLength(0...4)))
    }

    public var isValid: Bool { mode != .limited || value != nil }

    /// nil leaves the latest value alone, even if a remote edit arrived while the sheet was open.
    public var change: Int? { value == original ? nil : value }

    private var value: Int? {
        switch mode {
        case .unchanged: return nil
        case .unlimited: return 0
        case .limited:
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var number = ""
            for c in input {
                if c == "." || c == "," || String(c) == Locale.current.decimalSeparator { number.append(".") }
                else if let digit = c.wholeNumberValue, digit < 10 { number += String(digit) }
                else { return nil }
            }
            guard let kbps = Double(number), kbps.isFinite else { return nil }
            let bytes = (kbps * 1024).rounded()
            guard bytes >= 1, bytes <= Double(SpeedLimits.maximum) else { return nil }
            return Int(bytes)
        }
    }
}
