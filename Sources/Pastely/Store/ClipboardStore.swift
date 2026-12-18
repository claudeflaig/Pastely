import AppKit
import Observation

extension Notification.Name {
    static let pastelyStoreDidSave = Notification.Name("PastelyStoreDidSave")
}

enum BarSource: Hashable {
    case history
    case pinboard(UUID)
    /// CleanShot X's capture history: read-only, owned by CleanShot.
    case cleanShot
    /// Whispy's dictation history: read-only, owned by Whispy.
    case whispy
    /// A folder's contents, such as Downloads, newest first: read-only.
    case folder(String)
    /// All pinboards in a pinboard folder together.
    case group(UUID)
}

/// Whether keyboard focus currently belongs to the native search field or
/// to the clip strip. Lets the key monitor and the search field agree on
/// who owns a given keystroke without probing AppKit's first-responder
/// chain from every call site.
enum BarInputMode: Equatable {
    case cards
    case search
}

@Observable
@MainActor
final class ClipboardStore {
    static let shared = ClipboardStore()

    private(set) var history: [ClipItem] = []
    private(set) var pinboards: [Pinboard] = []
    private(set) var groups: [PinboardGroup] = []
    /// Clips pinned as small tiles at the start of Clipboard, each its own copy.
    private(set) var favorites: [ClipItem] = []

    private var undoStack = ClipUndoStack()
    /// True while a deletion can still be undone; drives the bar's Undo button.
    private(set) var hasUndoableDeletion = false
    private var undoExpirationWorkItem: DispatchWorkItem?

    var source: BarSource = .history {
        didSet { if source != oldValue { clearMultiSelection() } }
    }
    /// The search's filter chips; they narrow whichever source is shown.
    var filter = ClipFilter() {
        didSet { if filter != oldValue { selectFirst() } }
    }
    var barInputMode: BarInputMode = .cards {
        // Searching brings the filters along, unless they were put away
        // during this search.
        didSet {
            if barInputMode == .search, oldValue != .search, !filterBarDismissed { showsFilterBar = true }
        }
    }
    /// Whether the filter row shows. Only the Filter button hides it again,
    /// until the search is cleared.
    var showsFilterBar = false
    private(set) var filterBarDismissed = false

    func toggleFilterBar() {
        showsFilterBar.toggle()
        filterBarDismissed = !showsFilterBar
    }

    /// Clearing the search puts the filter row away and forgets that it was
    /// dismissed, so the next search shows it again.
    func resetFilterBar() {
        showsFilterBar = false
        filterBarDismissed = false
    }
    var searchText: String = "" {
        didSet { if searchText != oldValue { clearMultiSelection() } }
    }
    var selectedID: UUID?
    private(set) var multiSelectedIDs: Set<UUID> = []
    private var selectionAnchorID: UUID?

    /// Bumped every time the bar is about to present. The hosting view is
    /// built once and cached, so the strip keeps its scroll offset across
    /// hide/show; selection alone cannot reset it because the newest clip is
    /// usually already selected and `onChange` never fires for equal values.
    private(set) var barPresentationToken = 0

    var historyLimit: Int {
        get { Settings.shared.historyLimit }
        set { Settings.shared.historyLimit = newValue; trimHistory() }
    }

    private var storeURL: URL
    private var imagesDir: URL
    private var baseDir: URL
    private var saveWorkItem: DispatchWorkItem?

    private var fileWatch: DispatchSourceFileSystemObject?
    private var ignoreWatchUntil: Date = .distantPast

    /// `--demo` keeps its sample clips in a folder of their own, so trying
    /// the demo never mixes them into someone's real history.
    static var localBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CommandLine.arguments.contains("--demo") ? "Pastely Demo" : "Pastely",
                                    isDirectory: true)
    }

    static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    static var iCloudBase: URL? {
        guard !isSandboxed else { return nil }
        let p = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: p.path) else { return nil }
        return p.appendingPathComponent("Pastely", isDirectory: true)
    }

    var iCloudAvailable: Bool { ClipboardStore.iCloudBase != nil }

    /// The on-disk store root (history JSON plus saved images), exposed so
    /// Settings can report how much space history actually uses.
    var dataDirectory: URL { baseDir }

    private convenience init() {
        let base = (Settings.shared.iCloudSync ? ClipboardStore.iCloudBase : nil) ?? ClipboardStore.localBase
        self.init(baseDirectory: base)
        if Settings.shared.iCloudSync { startWatching() }
    }

    /// A store kept in a folder of its own; tests use it so they never
    /// touch the real history.
    init(baseDirectory base: URL) {
        baseDir = base
        imagesDir = base.appendingPathComponent("images", isDirectory: true)
        storeURL = base.appendingPathComponent("store.json")
        prepareDirectories()
        load()
    }

    private func prepareDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: imagesDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir.path)
    }

    /// Every clip a tab holds, before search and filters.
    func items(in source: BarSource) -> [ClipItem] {
        switch source {
        case .history:
            history
        case .pinboard(let id):
            pinboards.first(where: { $0.id == id })?.items ?? []
        case .cleanShot:
            CleanShotLibrary.shared.items
        case .whispy:
            WhispyLibrary.shared.items
        case .folder(let path):
            FolderLibrary.shared.items(in: path)
        case .group(let id):
            pinboards(in: id).flatMap(\.items)
        }
    }

    var visibleItems: [ClipItem] {
        let base = items(in: source)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filter = self.filter
        let filtered = filter.isActive ? base.filter { filter.matches($0) } : base
        guard !q.isEmpty else { return filtered }
        return filtered.filter {
            $0.searchableText.contains(q) || (ImageTextIndex.text(for: $0)?.contains(q) ?? false)
        }
    }

    var selectedItem: ClipItem? {
        guard let id = selectedID else { return nil }
        return visibleItems.first(where: { $0.id == id })
    }

    /// Returns the clip as history keeps it: a copy of something already
    /// there brings that clip back to the top, whose image file stays while
    /// the new one is deleted, so callers go on with the returned clip.
    @discardableResult
    func addCaptured(_ item: ClipItem) -> ClipItem {
        if let idx = history.firstIndex(where: { $0.sameContent(as: item) }) {
            if item.imageFileName != history[idx].imageFileName { deleteImageFile(item) }
            var existing = history.remove(at: idx)
            existing.createdAt = item.createdAt
            history.insert(existing, at: 0)
            if source == .history && searchText.isEmpty && multiSelectedIDs.isEmpty {
                selectedID = existing.id
                selectionAnchorID = existing.id
            }
            scheduleSave()
            return existing
        }
        history.insert(item, at: 0)
        trimHistory()
        if source == .history && searchText.isEmpty && multiSelectedIDs.isEmpty {
            selectedID = item.id
            selectionAnchorID = item.id
        }
        scheduleSave()
        return item
    }

    /// A Copy from the Paste Bar is an intentional use of an existing clip.
    /// Promote it explicitly because the clipboard monitor correctly ignores
    /// Pastely's own pasteboard writes, so a plain re-copy would otherwise leave
    /// the clip sitting wherever it already was in history.
    func promoteCopiedItem(_ item: ClipItem, at date: Date = .now) {
        if history.contains(where: { $0.sameContent(as: item) }) {
            var copied = item
            copied.createdAt = date
            addCaptured(copied)
            return
        }
        // A Pinboard card with no history twin: history gets its own copy, as
        // it would from any other app's copy, never the pinboard's UUID.
        addCaptured(independentCopy(of: item, createdAt: date))
    }

    func applyRetentionPolicy() { trimHistory(); scheduleSave() }

    func retentionRemovalCount(mode: HistoryRetentionMode, limit: Int, days: Int) -> Int {
        switch mode {
        case .itemCount:
            return max(0, history.count - max(20, limit))
        case .timeInterval:
            // days == 0 means "forever" - no age-based cutoff, just the safety cap.
            guard let cutoff = Self.retentionCutoff(daysAgo: days) else {
                return max(0, history.count - Self.timeRetentionSafetyCap)
            }
            let byAge = history.filter { $0.createdAt < cutoff }.count
            return byAge + max(0, (history.count - byAge) - Self.timeRetentionSafetyCap)
        }
    }

    private static let timeRetentionSafetyCap = 5000

    private static func retentionCutoff(daysAgo days: Int) -> Date? {
        guard days > 0 else { return nil }
        return Date().addingTimeInterval(-TimeInterval(days) * 86_400)
    }

    private(set) var retentionPrunedRecordNames: Set<String> = []

    func isRetentionPruned(_ recordName: String) -> Bool {
        retentionPrunedRecordNames.contains(recordName)
    }

    private func trimHistory() {
        var removed: [ClipItem] = []
        switch Settings.shared.historyRetentionMode {
        case .itemCount:
            if history.count > historyLimit {
                removed = Array(history[historyLimit...])
                history.removeLast(history.count - historyLimit)
            }
        case .timeInterval:
            // days == 0 means "forever" - skip the age cutoff, keep the safety cap.
            if let cutoff = Self.retentionCutoff(daysAgo: Settings.shared.historyRetentionDays) {
                let old = history.filter { $0.createdAt < cutoff }
                if !old.isEmpty {
                    removed += old
                    history.removeAll { $0.createdAt < cutoff }
                }
            }
            if history.count > Self.timeRetentionSafetyCap {
                removed += Array(history[Self.timeRetentionSafetyCap...])
                history.removeLast(history.count - Self.timeRetentionSafetyCap)
            }
        }
        guard !removed.isEmpty else { return }
        for item in removed { deleteImageFile(item) }
        markRetentionPruned(removed)
        if let sel = selectedID, removed.contains(where: { $0.id == sel }) { selectFirst() }
        reconcileMultiSelection()
    }

    private func markRetentionPruned(_ items: [ClipItem]) {
        let names = items.map { $0.id.uuidString }
        retentionPrunedRecordNames.formUnion(names)
        #if MAS
        CloudSyncService.shared.retainRemoteRecords(named: names)
        #endif
    }

    /// Deletes a clip from the collection currently on screen only. A Pinboard
    /// is an independently saved collection: deleting a card from history must
    /// not erase saved copies, and deleting a pinboard copy must not touch
    /// history or other pinboards, even for legacy clips that share an id.
    /// Deleting exactly what was removed also closes an image-file leak: the
    /// old cross-container removal deleted entries under two file names but
    /// cleaned up only one of them.
    func delete(_ item: ClipItem, permanently: Bool = false) {
        delete(items: [item], permanently: permanently)
    }

    /// A deletion stays undoable for five minutes unless `permanently` is
    /// set for this one (Option was held) or the setting says so for all.
    func delete(items: [ClipItem], permanently: Bool = false) {
        let ids = Set(items.map(\.id))
        guard !ids.isEmpty else { return }
        // Captured before removal so repeated deletes walk down the list
        // instead of snapping back to the newest clip every time.
        let deletedIndex = visibleItems.firstIndex(where: { ids.contains($0.id) })
        let selectionDeleted = selectedID.map { ids.contains($0) } ?? false
        let placements: [ClipPlacement]
        switch source {
        case .history:
            placements = Self.placements(of: ids, in: history, container: .history)
            history.removeAll { ids.contains($0.id) }
        case .pinboard(let boardID):
            guard let boardIndex = pinboards.firstIndex(where: { $0.id == boardID }) else { return }
            placements = Self.placements(of: ids, in: pinboards[boardIndex].items, container: source)
            pinboards[boardIndex].items.removeAll { ids.contains($0.id) }
        case .group(let groupID):
            // Each clip goes back to its own pinboard on undo.
            var found: [ClipPlacement] = []
            for i in pinboards.indices where pinboards[i].groupID == groupID {
                found += Self.placements(of: ids, in: pinboards[i].items, container: .pinboard(pinboards[i].id))
                pinboards[i].items.removeAll { ids.contains($0.id) }
            }
            placements = found
        case .cleanShot, .whispy, .folder:
            // Captures, dictations and folder files are owned by CleanShot,
            // Whispy and Finder.
            return
        }
        if permanently || Settings.shared.deletePermanently {
            for placement in placements { deleteImageFile(placement.item) }
        } else {
            undoStack.push(placements, at: Date())
            refreshUndoState()
        }
        multiSelectedIDs.subtract(ids)
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        if selectionDeleted {
            let remaining = visibleItems
            if let index = deletedIndex, !remaining.isEmpty {
                selectedID = remaining[min(index, remaining.count - 1)].id
            } else {
                selectFirst()
            }
            selectionAnchorID = selectedID
        }
        reconcileMultiSelection()
        scheduleSave()
    }

    func clearHistory() {
        let old = history
        history.removeAll()
        selectedID = nil
        forgetDeletions()
        for item in old { deleteImageFile(item) }
        reconcileMultiSelection()
        scheduleSave()
    }

    private static func placements(of ids: Set<UUID>, in items: [ClipItem],
                                   container: BarSource) -> [ClipPlacement] {
        items.indices.compactMap { index in
            guard ids.contains(items[index].id) else { return nil }
            return ClipPlacement(container: container,
                                 index: index,
                                 item: items[index],
                                 predecessorID: index > 0 ? items[index - 1].id : nil,
                                 successorID: index + 1 < items.count ? items[index + 1].id : nil)
        }
    }

    /// Puts the newest deletion back where it was, every clip of a bulk
    /// delete at once, while its five-minute window is open.
    @discardableResult
    func undoLastDelete() -> Bool {
        refreshUndoState()
        guard let deletion = undoStack.pop(at: Date()) else { return false }
        var restored: [UUID] = []
        for placement in deletion.placements.sorted(by: { $0.index < $1.index }) {
            switch placement.container {
            case .history:
                if restore(placement, into: &history) { restored.append(placement.item.id) }
            case .pinboard(let boardID):
                guard let i = pinboards.firstIndex(where: { $0.id == boardID }) else {
                    deleteImageFile(placement.item)
                    continue
                }
                if restore(placement, into: &pinboards[i].items) { restored.append(placement.item.id) }
            case .cleanShot, .whispy, .folder, .group:
                continue
            }
        }
        refreshUndoState()
        if let id = restored.first(where: { id in visibleItems.contains(where: { $0.id == id }) }) {
            selectedID = id
            selectionAnchorID = id
        }
        reconcileMultiSelection()
        scheduleSave()
        return true
    }

    /// A clip that came back by other means in the meantime (copied again,
    /// or synced in) is left as it is rather than doubled.
    private func restore(_ placement: ClipPlacement, into items: inout [ClipItem]) -> Bool {
        let item = placement.item
        if items.contains(where: { $0.id == item.id || $0.sameContent(as: item) }) {
            deleteImageFile(item)
            return false
        }
        items.insert(item, at: placement.restorationIndex(in: items))
        return true
    }

    /// Drops deletions whose window has closed, releasing the image files
    /// they kept, and arms a timer for the next one so the Undo button
    /// retires on time.
    private func refreshUndoState() {
        let now = Date()
        for deletion in undoStack.removeExpired(at: now) {
            for placement in deletion.placements { deleteImageFile(placement.item) }
        }
        hasUndoableDeletion = !undoStack.isEmpty
        undoExpirationWorkItem?.cancel()
        undoExpirationWorkItem = nil
        guard let expiration = undoStack.nextExpiration else { return }
        let work = DispatchWorkItem { [weak self] in self?.refreshUndoState() }
        undoExpirationWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, expiration.timeIntervalSince(now)),
                                      execute: work)
    }

    /// Clear History and removing a Pinboard are the moments deleted content
    /// is expected to be gone for good, so nothing stays restorable. Quitting
    /// forgets as well, since the stack does not outlive the process and the
    /// image files it kept would otherwise be orphaned.
    func forgetDeletions() {
        for deletion in undoStack.removeAll() {
            for placement in deletion.placements { deleteImageFile(placement.item) }
        }
        refreshUndoState()
    }

    /// Paste's pinboard dot colors, handed out in turn to new boards.
    static let pinboardColors = ["#FF5F57", "#FEBC2E", "#28C840", "#2F80ED",
                                 "#A259FF", "#FF8A00", "#FF4FA0", "#19B5C6"]

    @discardableResult
    func addPinboard(name: String, colorHex: String? = nil) -> Pinboard {
        let next = Self.pinboardColors[pinboards.count % Self.pinboardColors.count]
        let b = Pinboard(name: name, colorHex: colorHex ?? next)
        pinboards.append(b)
        scheduleSave()
        return b
    }

    func renamePinboard(_ id: UUID, to name: String) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].name = name
        scheduleSave()
    }

    /// The tabs after Clipboard, in the order they were dragged into:
    /// pinboards outside folders, pinboard folders, CleanShot, Whispy's
    /// dictations and folders from Finder. Tab and the arrow keys follow it too.
    var barTabs: [BarSource] {
        let sources: [BarSource] = pinboards.filter { group(of: $0) == nil }.map { .pinboard($0.id) }
            + groups.map { .group($0.id) }
            + (CleanShotLibrary.shared.isAvailable ? [.cleanShot] : [])
            + (WhispyLibrary.shared.isAvailable ? [.whispy] : [])
            + FolderLibrary.shared.folders.map { .folder($0) }
        return TabOrder.sorted(sources, by: Settings.shared.tabOrder)
    }

    /// Puts a tab where another top-level tab is. A pinboard dragged out of
    /// a folder's row leaves the folder.
    func moveTab(_ source: BarSource, onto target: BarSource) {
        if case .pinboard(let id) = source, let i = pinboards.firstIndex(where: { $0.id == id }),
           pinboards[i].groupID != nil {
            pinboards[i].groupID = nil
            scheduleSave()
        }
        let moved = TabOrder.moving(source, onto: target, in: barTabs)
        // Keep tabs that are hidden right now (CleanShot not installed, a
        // missing folder) in the stored order, after the visible ones.
        let keys = moved.compactMap(TabOrder.key)
        Settings.shared.tabOrder = keys + Settings.shared.tabOrder.filter { !keys.contains($0) }
        // Pinboards keep the same order among themselves, for export and sync.
        let rank = Dictionary(moved.enumerated().compactMap { offset, tab -> (UUID, Int)? in
            if case .pinboard(let id) = tab { return (id, offset) } else { return nil }
        }, uniquingKeysWith: { a, _ in a })
        let reordered = pinboards.enumerated()
            .sorted { a, b in
                let ra = rank[a.element.id] ?? Int.max, rb = rank[b.element.id] ?? Int.max
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
        if reordered.map(\.id) != pinboards.map(\.id) {
            pinboards = reordered
            scheduleSave()
        }
    }

    func moveTab(_ source: BarSource, by offset: Int) {
        let tabs = barTabs
        guard let from = tabs.firstIndex(of: source), tabs.indices.contains(from + offset) else { return }
        moveTab(source, onto: tabs[from + offset])
    }

    // MARK: - Pinboard folders

    func pinboards(in groupID: UUID) -> [Pinboard] {
        pinboards.filter { $0.groupID == groupID }
    }

    /// The folder a pinboard sits in, ignoring a folder that no longer exists.
    func group(of board: Pinboard) -> PinboardGroup? {
        guard let id = board.groupID else { return nil }
        return groups.first { $0.id == id }
    }

    /// The folder whose second row belongs to a tab: the folder itself, or
    /// the folder of a pinboard inside it.
    func group(for source: BarSource) -> PinboardGroup? {
        switch source {
        case .group(let id): groups.first { $0.id == id }
        case .pinboard(let id): pinboards.first { $0.id == id }.flatMap { group(of: $0) }
        default: nil
        }
    }

    @discardableResult
    func addGroup(name: String) -> PinboardGroup {
        let group = PinboardGroup(name: name)
        groups.append(group)
        scheduleSave()
        return group
    }

    func renameGroup(_ id: UUID, to name: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = name
        scheduleSave()
    }

    /// Removes the folder; its pinboards stay, back in the bar's top row.
    func deleteGroup(_ id: UUID) {
        if group(for: source)?.id == id { source = .history; selectFirst() }
        groups.removeAll { $0.id == id }
        for i in pinboards.indices where pinboards[i].groupID == id { pinboards[i].groupID = nil }
        scheduleSave()
    }

    /// Moves a pinboard into a folder, in front of `targetID` when given and
    /// at the end of the folder otherwise.
    func movePinboard(_ id: UUID, into groupID: UUID, before targetID: UUID? = nil) {
        guard id != targetID, groups.contains(where: { $0.id == groupID }),
              let from = pinboards.firstIndex(where: { $0.id == id }) else { return }
        var board = pinboards.remove(at: from)
        board.groupID = groupID
        let index: Int
        if let targetID, let to = pinboards.firstIndex(where: { $0.id == targetID }) {
            index = to
        } else if let last = pinboards.lastIndex(where: { $0.groupID == groupID }) {
            index = last + 1
        } else {
            index = pinboards.endIndex
        }
        pinboards.insert(board, at: index)
        scheduleSave()
    }

    /// Takes a pinboard out of its folder and puts it at the end of the bar.
    func removeFromGroup(_ id: UUID) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].groupID = nil
        scheduleSave()
    }

    func recolorPinboard(_ id: UUID, to colorHex: String) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].colorHex = colorHex
        scheduleSave()
    }

    func deletePinboard(_ id: UUID) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        if case .pinboard(let cur) = source, cur == id { source = .history }
        let removedItems = pinboards[i].items
        pinboards.remove(at: i)
        forgetDeletions()
        for item in removedItems { deleteImageFile(item) }
        reconcileMultiSelection()
        scheduleSave()
    }

    // MARK: - Favorites

    func isFavorite(_ item: ClipItem) -> Bool {
        favorites.contains { $0.id == item.id || $0.sameContent(as: item) }
    }

    func addFavorite(_ item: ClipItem) {
        guard !isFavorite(item) else { return }
        favorites.append(independentCopy(of: item, createdAt: item.createdAt))
        scheduleSave()
    }

    func removeFavorite(_ item: ClipItem) {
        let removed = favorites.filter { $0.id == item.id || $0.sameContent(as: item) }
        favorites.removeAll { $0.id == item.id || $0.sameContent(as: item) }
        for gone in removed { deleteImageFile(gone) }
        scheduleSave()
    }

    func moveFavorite(_ item: ClipItem, by offset: Int) {
        guard let from = favorites.firstIndex(where: { $0.id == item.id }),
              favorites.indices.contains(from + offset) else { return }
        favorites.swapAt(from, from + offset)
        scheduleSave()
    }

    func saveToPinboard(_ item: ClipItem, boardID: UUID) {
        guard let i = pinboards.firstIndex(where: { $0.id == boardID }) else { return }
        if pinboards[i].items.contains(where: { $0.sameContent(as: item) }) { return }
        pinboards[i].items.insert(independentCopy(of: item, createdAt: item.createdAt), at: 0)
        scheduleSave()
    }

    /// Puts an imported clip in front of a pinboard unless the board already
    /// holds the same content. An image is written to a file of its own only
    /// once it is known to be new, so a repeated import leaves nothing behind.
    @discardableResult
    func insertImportedClip(_ item: ClipItem, imageData: Data?, into boardID: UUID) -> Bool {
        guard let i = pinboards.firstIndex(where: { $0.id == boardID }) else { return false }
        var item = item
        if let imageData {
            item.type = .image
            item.imageHash = ClipboardMonitor.sha256Hex(imageData)
        } else if item.type == .image {
            return false
        }
        if pinboards[i].items.contains(where: { sameImportedContent($0, item) }) { return false }
        if let imageData {
            guard let name = storeImageData(imageData) else { return false }
            item.imageFileName = name
        }
        pinboards[i].items.insert(item, at: 0)
        scheduleSave()
        return true
    }

    /// Like `sameContent`, but an older image clip without a stored hash is
    /// compared by its file's contents.
    private func sameImportedContent(_ existing: ClipItem, _ new: ClipItem) -> Bool {
        if existing.type == .image, new.type == .image, existing.imageHash == nil, let hash = new.imageHash {
            guard let url = imageURL(for: existing), let data = try? Data(contentsOf: url) else { return false }
            return ClipboardMonitor.sha256Hex(data) == hash
        }
        return existing.sameContent(as: new)
    }

    /// A copy with its own UUID and its own image file, so no two containers
    /// ever share an identity (one sync record per container) or a file.
    private func independentCopy(of item: ClipItem, createdAt: Date) -> ClipItem {
        var copy = ClipItem(
            type: item.type,
            text: item.text,
            rtfData: item.rtfData,
            htmlData: item.htmlData,
            imageFileName: item.imageFileName,
            imageHash: item.imageHash,
            fileURLs: item.fileURLs,
            colorHex: item.colorHex,
            sourceBundleID: item.sourceBundleID,
            sourceAppName: item.sourceAppName,
            customTitle: item.customTitle,
            abbreviation: item.abbreviation,
            createdAt: createdAt)
        if let dup = duplicateImageFile(item) { copy.imageFileName = dup }
        return copy
    }

    func item(withID id: UUID) -> ClipItem? {
        if let item = history.first(where: { $0.id == id }) { return item }
        if let item = favorites.first(where: { $0.id == id }) { return item }
        return pinboards.lazy.flatMap(\.items).first(where: { $0.id == id })
    }

    @discardableResult
    func updateTextContent(_ text: String, richTextData: Data? = nil, for item: ClipItem) -> Bool {
        guard [.text, .richText, .link].contains(item.type),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let type: ClipType = richTextData != nil ? .richText : (isWebLink(text) ? .link : .text)
        return updateContent(of: item) { existing in
            var updated = existing
            updated.type = type
            updated.text = text
            updated.rtfData = richTextData
            updated.htmlData = nil
            updated.colorHex = nil
            return updated
        }
    }

    @discardableResult
    func updateColorContent(_ hex: String, for item: ClipItem) -> Bool {
        guard item.type == .color, let color = NSColor(hex: hex) else { return false }
        let normalized = color.hexString
        return updateContent(of: item) { existing in
            var updated = existing
            updated.type = .color
            updated.text = nil
            updated.rtfData = nil
            updated.htmlData = nil
            updated.colorHex = normalized
            return updated
        }
    }

    private func updateContent(of item: ClipItem, transform: (ClipItem) -> ClipItem) -> Bool {
        var changed = false
        let now = Date()

        if let i = history.firstIndex(where: { $0.id == item.id }) {
            var updated = transform(history[i])
            if updated != history[i] {
                updated.createdAt = now
                history.remove(at: i)
                removeContentDuplicates(of: updated, in: &history)
                history.insert(updated, at: 0)
                changed = true
            }
        }

        for b in pinboards.indices {
            guard let i = pinboards[b].items.firstIndex(where: { $0.id == item.id }) else { continue }
            var updated = transform(pinboards[b].items[i])
            if updated != pinboards[b].items[i] {
                updated.createdAt = now
                pinboards[b].items[i] = updated
                removeContentDuplicates(of: updated, in: &pinboards[b].items)
                changed = true
            }
        }

        guard changed else { return false }
        retentionPrunedRecordNames.remove(item.id.uuidString)
        if selectedItem == nil { selectFirst() }
        reconcileMultiSelection()
        scheduleSave()
        return true
    }

    private func removeContentDuplicates(of item: ClipItem, in items: inout [ClipItem]) {
        let key = contentKey(item)
        let duplicates = items.filter { $0.id != item.id && contentKey($0) == key }
        guard !duplicates.isEmpty else { return }
        items.removeAll { $0.id != item.id && contentKey($0) == key }
        for duplicate in duplicates { deleteImageFile(duplicate) }
    }

    private func isWebLink(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains(" "), !value.contains("\n"),
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else { return false }
        return true
    }

    func setTitle(_ title: String, for item: ClipItem) {
        if let i = history.firstIndex(where: { $0.id == item.id }) { history[i].customTitle = title }
        for b in pinboards.indices {
            if let i = pinboards[b].items.firstIndex(where: { $0.id == item.id }) {
                pinboards[b].items[i].customTitle = title
            }
        }
        scheduleSave()
    }

    /// Sets the text that expands into this clip; nil or empty removes it.
    /// An abbreviation belongs to one clip at a time.
    func setAbbreviation(_ abbreviation: String?, for item: ClipItem) {
        let value = abbreviation?.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = value?.isEmpty == false ? value : nil
        for b in pinboards.indices {
            for i in pinboards[b].items.indices {
                if pinboards[b].items[i].id == item.id {
                    pinboards[b].items[i].abbreviation = new
                } else if new != nil, pinboards[b].items[i].abbreviation == new {
                    pinboards[b].items[i].abbreviation = nil
                }
            }
        }
        scheduleSave()
        #if !MAS
        TextExpander.shared.refresh()
        #endif
    }

    /// Every pinned clip that has an abbreviation.
    var abbreviatedClips: [ClipItem] {
        pinboards.flatMap(\.items).filter { $0.abbreviation?.isEmpty == false }
    }

    func selectFirst() { selectedID = visibleItems.first?.id }

    var effectiveSelectionIDs: Set<UUID> {
        if !multiSelectedIDs.isEmpty { return multiSelectedIDs }
        return selectedID.map { [$0] } ?? []
    }

    func isSelected(_ id: UUID) -> Bool {
        if multiSelectedIDs.isEmpty { return selectedID == id }
        return multiSelectedIDs.contains(id)
    }

    func select(_ id: UUID) {
        selectedID = id
        selectionAnchorID = id
        multiSelectedIDs = []
    }

    func toggleSelection(_ id: UUID) {
        guard visibleItems.contains(where: { $0.id == id }) else { return }
        if multiSelectedIDs.isEmpty, let sel = selectedID, sel != id,
           visibleItems.contains(where: { $0.id == sel }) {
            multiSelectedIDs = [sel]
        }
        if multiSelectedIDs.contains(id) {
            multiSelectedIDs.remove(id)
            if selectedID == id { selectedID = multiSelectedIDs.first ?? visibleItems.first?.id }
            if selectionAnchorID == id { selectionAnchorID = selectedID }
            if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        } else {
            multiSelectedIDs.insert(id)
            selectedID = id
            if selectionAnchorID == nil { selectionAnchorID = id }
            if multiSelectedIDs.count == 1 { multiSelectedIDs = [] }
        }
    }

    func extendSelection(to id: UUID) {
        let items = visibleItems
        guard let targetIndex = items.firstIndex(where: { $0.id == id }) else { return }
        guard let anchor = selectionAnchorID ?? selectedID,
              let anchorIndex = items.firstIndex(where: { $0.id == anchor }) else {
            select(id)
            return
        }
        let range = items[min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)]
        multiSelectedIDs = Set(range.map(\.id))
        selectedID = id
        selectionAnchorID = anchor
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
    }

    func clearMultiSelection() {
        multiSelectedIDs = []
        selectionAnchorID = selectedID
    }

    private func reconcileMultiSelection() {
        guard !multiSelectedIDs.isEmpty else { return }
        let visible = Set(visibleItems.map(\.id))
        multiSelectedIDs.formIntersection(visible)
        if multiSelectedIDs.count <= 1 { multiSelectedIDs = [] }
        if let anchor = selectionAnchorID, !visible.contains(anchor) {
            selectionAnchorID = selectedID
        }
        if let sel = selectedID, !visible.contains(sel) {
            selectedID = multiSelectedIDs.first ?? visibleItems.first?.id
        }
    }

    func prepareForBarPresentation() {
        applyRetentionPolicy()
        clearMultiSelection()
        barPresentationToken &+= 1
        selectFirst()
    }

    func moveSelection(by delta: Int) {
        clearMultiSelection()
        let items = visibleItems
        guard !items.isEmpty else { return }
        guard let id = selectedID, let idx = items.firstIndex(where: { $0.id == id }) else {
            selectedID = items.first?.id; return
        }
        let next = max(0, min(items.count - 1, idx + delta))
        selectedID = items[next].id
        selectionAnchorID = selectedID
    }

    func imageURL(for item: ClipItem) -> URL? {
        guard let name = item.imageFileName else { return nil }
        return imagesDir.appendingPathComponent(name)
    }

    func loadImage(for item: ClipItem) -> NSImage? {
        guard let url = imageURL(for: item) else { return nil }
        return NSImage(contentsOf: url)
    }

    func storeImageData(_ data: Data) -> String? {
        let name = "\(UUID().uuidString).png"
        let url = imagesDir.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return name
        } catch { return nil }
    }

    private func duplicateImageFile(_ item: ClipItem) -> String? {
        guard let src = imageURL(for: item), FileManager.default.fileExists(atPath: src.path) else { return nil }
        let name = "\(UUID().uuidString).png"
        let dst = imagesDir.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            return name
        } catch {
            return nil
        }
    }

    private func deleteImageFile(_ item: ClipItem) {
        guard let name = item.imageFileName else { return }
        let stillUsed = history.contains { $0.imageFileName == name }
            || pinboards.contains { $0.items.contains { $0.imageFileName == name } }
            || favorites.contains { $0.imageFileName == name }
            || undoStack.retainsImageFile(named: name)
        if stillUsed { return }
        if let url = imageURL(for: item) { try? FileManager.default.removeItem(at: url) }
    }

    private struct Snapshot: Codable {
        var history: [ClipItem]
        var pinboards: [Pinboard]
        /// Missing in stores written before pinboard folders.
        var groups: [PinboardGroup]?
        /// Missing in stores written before favorites.
        var favorites: [ClipItem]?
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        // Hex codes saved as text before colors were recognized in text.
        history = snap.history.map { $0.recognizingHexColor() }
        pinboards = snap.pinboards.map { board in
            var board = board
            board.items = board.items.map { $0.recognizingHexColor() }
            return board
        }
        groups = snap.groups ?? []
        favorites = (snap.favorites ?? []).map { $0.recognizingHexColor() }
        selectFirst()
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func saveNow() {
        let snap = Snapshot(history: history, pinboards: pinboards, groups: groups, favorites: favorites)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        ignoreWatchUntil = Date().addingTimeInterval(1.5)
        try? data.write(to: storeURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
        NotificationCenter.default.post(name: .pastelyStoreDidSave, object: nil)
    }

    // MARK: - Remote (CloudKit) apply

    /// Applies decoded CloudKit clips. Dedupe by contentKey keeps the newer
    /// createdAt; insertion stays newest-first. Callers update their own
    /// last-synced bookkeeping so these changes do not loop back into sync.
    func applyRemote(clips: [(ClipItem, container: String, imageSourceURL: URL?)]) {
        guard !clips.isEmpty else { return }
        for entry in clips {
            let item = entry.0
            // The per-app exclusion list is local to each Mac and is not synced, so a
            // clip from an ignored app copied on another device would otherwise arrive
            // here and land in history anyway. A privacy filter that leaks across
            // devices is not a privacy filter.
            guard !Settings.shared.isIgnoringSourceApp(item.sourceBundleID) else { continue }
            if let src = entry.imageSourceURL, let name = item.imageFileName {
                let dst = imagesDir.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: dst)
                try? FileManager.default.copyItem(at: src, to: dst)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
            }
            if entry.container == "history" {
                applyRemoteToHistory(item)
            } else if let boardID = UUID(uuidString: entry.container) {
                applyRemoteToPinboard(item, boardID: boardID)
            }
        }
        trimHistory()
        if selectedID == nil { selectFirst() }
        reconcileMultiSelection()
        scheduleSave()
    }

    func applyRemoteDeletes(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let set = Set(ids)
        let removedHistory = history.filter { set.contains($0.id) }
        history.removeAll { set.contains($0.id) }
        var removedPinned: [ClipItem] = []
        for i in pinboards.indices {
            removedPinned += pinboards[i].items.filter { set.contains($0.id) }
            pinboards[i].items.removeAll { set.contains($0.id) }
        }
        let removedBoards = pinboards.filter { set.contains($0.id) }
        pinboards.removeAll { set.contains($0.id) }
        if case .pinboard(let cur) = source, set.contains(cur) { source = .history }
        for item in removedHistory + removedPinned + removedBoards.flatMap(\.items) {
            deleteImageFile(item)
        }
        if let sel = selectedID, set.contains(sel) { selectFirst() }
        reconcileMultiSelection()
        scheduleSave()
    }

    /// Upserts pinboard name/color only; item membership syncs through clip records.
    func applyRemote(pinboards boards: [Pinboard]) {
        guard !boards.isEmpty else { return }
        for b in boards {
            if let i = pinboards.firstIndex(where: { $0.id == b.id }) {
                pinboards[i].name = b.name
                pinboards[i].colorHex = b.colorHex
            } else {
                pinboards.append(Pinboard(id: b.id, name: b.name, colorHex: b.colorHex, items: []))
            }
        }
        scheduleSave()
    }

    private func applyRemoteToHistory(_ item: ClipItem) {
        let replaced = history.filter { $0.id == item.id }
        history.removeAll { $0.id == item.id }
        let key = contentKey(item)
        if let dupIdx = history.firstIndex(where: { contentKey($0) == key }) {
            let dup = history[dupIdx]
            if dup.createdAt >= item.createdAt {
                deleteImageFile(item)
                for old in replaced { deleteImageFile(old) }
                return
            }
            history.remove(at: dupIdx)
            deleteImageFile(dup)
        }
        insertSortedByDate(item, into: &history)
        retentionPrunedRecordNames.remove(item.id.uuidString)
        // Same-id replace: drop the old image file unless something still uses it.
        for old in replaced { deleteImageFile(old) }
    }

    private func applyRemoteToPinboard(_ item: ClipItem, boardID: UUID) {
        // Placeholder board if the clip record arrives before its Pinboard record.
        if !pinboards.contains(where: { $0.id == boardID }) {
            pinboards.append(Pinboard(id: boardID, name: "Pinboard", items: []))
        }
        guard let i = pinboards.firstIndex(where: { $0.id == boardID }) else { return }
        // Legacy shared-id records: a pinboard clip also evicts the same id from history.
        var replaced = history.filter { $0.id == item.id }
        history.removeAll { $0.id == item.id }
        replaced += pinboards[i].items.filter { $0.id == item.id }
        pinboards[i].items.removeAll { $0.id == item.id }
        let key = contentKey(item)
        if let dupIdx = pinboards[i].items.firstIndex(where: { contentKey($0) == key }) {
            let dup = pinboards[i].items[dupIdx]
            if dup.createdAt >= item.createdAt {
                deleteImageFile(item)
                for old in replaced { deleteImageFile(old) }
                return
            }
            pinboards[i].items.remove(at: dupIdx)
            deleteImageFile(dup)
        }
        insertSortedByDate(item, into: &pinboards[i].items)
        retentionPrunedRecordNames.remove(item.id.uuidString)
        // Same-id replace: drop the old image file unless something still uses it.
        for old in replaced { deleteImageFile(old) }
    }

    private func insertSortedByDate(_ item: ClipItem, into items: inout [ClipItem]) {
        let idx = items.firstIndex(where: { $0.createdAt < item.createdAt }) ?? items.endIndex
        items.insert(item, at: idx)
    }

    func setICloudSync(_ enabled: Bool) {
        stopWatching()
        let target = (enabled ? ClipboardStore.iCloudBase : ClipboardStore.localBase) ?? ClipboardStore.localBase
        let newImages = target.appendingPathComponent("images", isDirectory: true)
        let newStore = target.appendingPathComponent("store.json")
        let fm = FileManager.default
        try? fm.createDirectory(at: newImages, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])

        if fm.fileExists(atPath: newStore.path),
           let data = try? Data(contentsOf: newStore),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            copyImages(from: imagesDir, to: newImages)
            baseDir = target; imagesDir = newImages; storeURL = newStore
            mergeExternal(snap)
        } else {
            copyImages(from: imagesDir, to: newImages)
            baseDir = target; imagesDir = newImages; storeURL = newStore
            saveNow()
        }
        prepareDirectories()
        if enabled { startWatching() }
    }

    private func copyImages(from src: URL, to dst: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) else { return }
        for f in files where f.pathExtension == "png" {
            let target = dst.appendingPathComponent(f.lastPathComponent)
            if !fm.fileExists(atPath: target.path) { try? fm.copyItem(at: f, to: target) }
        }
    }

    private func contentKey(_ item: ClipItem) -> String {
        switch item.type {
        case .image: return "img:" + (item.imageHash ?? item.imageFileName ?? item.id.uuidString)
        case .color: return "col:" + (item.colorHex ?? "")
        case .file:  return "file:" + item.fileURLs.joined(separator: "|")
        default:     return "txt:" + (item.text ?? "")
        }
    }

    private func mergeExternal(_ snap: Snapshot) {
        let before = history.count
        var combined = (history + snap.history).sorted { $0.createdAt > $1.createdAt }
        var seen = Set<String>()
        var merged: [ClipItem] = []
        for it in combined where seen.insert(contentKey(it)).inserted { merged.append(it) }
        history = merged
        trimHistory()

        var byID: [UUID: Pinboard] = Dictionary(uniqueKeysWithValues: pinboards.map { ($0.id, $0) })
        for b in snap.pinboards {
            if var existing = byID[b.id] {
                for it in b.items where !existing.items.contains(where: { $0.sameContent(as: it) }) {
                    existing.items.append(it)
                }
                byID[b.id] = existing
            } else {
                byID[b.id] = b
            }
        }
        pinboards = pinboards.map { byID[$0.id] ?? $0 }
            + byID.values.filter { b in !pinboards.contains(where: { $0.id == b.id }) }
        for g in snap.groups ?? [] where !groups.contains(where: { $0.id == g.id }) {
            groups.append(g)
        }
        for f in snap.favorites ?? [] where !favorites.contains(where: { $0.id == f.id || $0.sameContent(as: f) }) {
            favorites.append(f)
        }

        combined.removeAll()
        selectFirst()
        if history.count != before || !snap.history.isEmpty { saveNow() }
    }

    private func startWatching() {
        stopWatching()
        let fd = open(storeURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if Date() < self.ignoreWatchUntil { return }
            if let data = try? Data(contentsOf: self.storeURL),
               let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
                self.mergeExternal(snap)
            }
            self.startWatching()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileWatch = src
    }

    private func stopWatching() {
        fileWatch?.cancel()
        fileWatch = nil
    }
}
