import Foundation
import OSLog

/// Bounded, thread-safe diagnostics shared by the HTTP adapter and VLC's worker threads.
/// VLC calls `record` synchronously on its decoder and audio output threads, so the caller only
/// enqueues the raw message; redaction and formatting run on a private queue. Doing that work
/// inline stalled audio output during the log bursts VLC emits when switching tracks.
final class PlaybackDiagnostics: @unchecked Sendable {
    static let shared = PlaybackDiagnostics()
    private let queue = DispatchQueue(label: "DriveCinema.playback-diagnostics", qos: .utility)
    private var lines: [String] = []
    private let capacity: Int
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DriveCinema", category: "PlaybackDiagnostic")

    init(capacity: Int = 600) { self.capacity = max(1, capacity) }

    func beginSession() {
        queue.async { self.lines.removeAll(keepingCapacity: true) }
        record("Playback", "Session started")
    }

    func record(_ category: String, _ message: String) {
        let date = Date()
        queue.async {
            let line = "[\(category)] \(Self.redact(message))"
            self.lines.append("\(date.ISO8601Format()) \(line)")
            if self.lines.count > self.capacity { self.lines.removeFirst(self.lines.count - self.capacity) }
            self.logger.notice("\(line, privacy: .public)")
        }
    }

    var report: String {
        queue.sync { "DriveCinema 播放诊断\n" + lines.joined(separator: "\n") }
    }

    private static let redactions: [(NSRegularExpression, String)] = [
        (#"(?i)\b(?:Bearer\s+)[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
        (#"(?i)\b(?:access_token|refresh_token|id_token|authorization|password)\s*[:=]\s*[^\s,;]+"#, "credential=<redacted>"),
        (#"[A-Za-z][A-Za-z0-9+.-]*://[^\s\"'<>]+"#, "<url>"),
        (#"/(?:private/)?(?:var|Users|home)/[^\s\"'<>]+"#, "<local-path>"),
        (#"\b[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\b"#, "<session>")
    ].map { pattern, replacement in
        // Literal patterns; a failure here is a programming error.
        (try! NSRegularExpression(pattern: pattern), NSRegularExpression.escapedTemplate(for: replacement))
    }

    static func redact(_ message: String) -> String {
        let value = NSMutableString(string: message)
        for (expression, template) in redactions {
            expression.replaceMatches(in: value, range: NSRange(location: 0, length: value.length), withTemplate: template)
        }
        return String((value as String).prefix(2_000))
    }
}
