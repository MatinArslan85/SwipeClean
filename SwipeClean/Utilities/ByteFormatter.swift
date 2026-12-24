import Foundation

/// Formats raw byte counts into clean, human-readable storage strings (KB / MB / GB).
enum ByteFormatter {
    private static func makeFormatter() -> ByteCountFormatter {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        formatter.includesUnit = true
        return formatter
    }

    static func string(from bytes: Int64, zeroAsMB: Bool = true) -> String {
        guard bytes > 0 else {
            return zeroAsMB ? "0 MB" : "0 B"
        }
        return makeFormatter().string(fromByteCount: bytes)
    }
}
