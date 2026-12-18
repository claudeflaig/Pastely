import Foundation
import Observation

/// Whispy's dictation history, shown as a read-only pinboard. Whispy keeps
/// its latest dictations in its settings file and records the app each one
/// was dictated into, so the cards get that app's color and icon like copied
/// clips do.
@Observable
@MainActor
final class WhispyLibrary {
    static let shared = WhispyLibrary()

    static let bundleID = "app.claudeflaig.whispy"

    private(set) var items: [ClipItem] = []

    /// The sandboxed App Store build cannot read another app's files.
    var isAvailable: Bool {
        #if MAS
        return false
        #else
        return Settings.shared.showWhispyHistory && Self.historyURL != nil
        #endif
    }

    /// Whispy's settings file, or the one it had under its former name.
    private static var historyURL: URL? {
        let home = getpwuid(getuid()).map { URL(fileURLWithPath: String(cString: $0.pointee.pw_dir)) }
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return ["Whispy", "Blitztext"]
            .map { support.appendingPathComponent("\($0)/settings.json") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private struct Container: Decodable {
        let history: [Entry]?
    }

    private struct Entry: Decodable {
        let id: UUID?
        let createdAt: Date?
        let bundleIdentifier: String?
        let appName: String?
        let originalText: String?
        let finalText: String?
    }

    /// The file's date when it was last read, so an unchanged file is not
    /// decoded again each time the bar opens.
    @ObservationIgnored private var readDate: Date?

    func refresh() {
        guard isAvailable, let url = Self.historyURL else {
            if !items.isEmpty { items = [] }
            readDate = nil
            return
        }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let modified, modified == readDate { return }
        readDate = modified
        let fresh = Self.read(url)
        if fresh != items { items = fresh }
    }

    /// Newest first, as Whispy lists them. Each dictation keeps Whispy's id,
    /// so the selection survives a reload.
    private static func read(_ url: URL) -> [ClipItem] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode(Container.self, from: data).history
        else { return [] }
        return entries
            .compactMap { entry -> ClipItem? in
                let text = entry.finalText?.isEmpty == false ? entry.finalText : entry.originalText
                guard let text, !text.isEmpty else { return nil }
                return ClipItem(id: entry.id ?? UUID(),
                                type: .text,
                                text: text,
                                sourceBundleID: entry.bundleIdentifier ?? bundleID,
                                sourceAppName: entry.appName ?? "Whispy",
                                createdAt: entry.createdAt ?? .distantPast)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
