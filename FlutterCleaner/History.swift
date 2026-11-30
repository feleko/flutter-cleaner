import Foundation
import UserNotifications

/// One completed cleanup. Only items that were actually removed are counted,
/// so repeating an operation cannot inflate the totals.
struct CleanupSession: Codable, Identifiable, Hashable {
    struct Item: Codable, Hashable {
        let name: String
        let path: String
        let bytes: Int64
        let category: Category
    }
    struct Skip: Codable, Hashable {
        let name: String
        let path: String
        let reason: String
        var detail: String?
    }
    struct Volume: Codable, Hashable {
        let name: String
        let freeBefore: Int64
        let freeAfter: Int64
        var change: Int64 { freeAfter - freeBefore }
    }
    var id = UUID()
    var date = Date()
    var moved: [Item] = []
    var skipped: [Skip] = []
    var volumes: [Volume] = []
    /// Whether items went to the Trash. Sessions saved before permanent deletion existed have no value and used the Trash.
    var trashed: Bool? = nil
    var wentToTrash: Bool { trashed ?? true }
    var movedBytes: Int64 { moved.reduce(0) { $0 + $1.bytes } }
}

@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var sessions: [CleanupSession]
    private let defaults: UserDefaults
    private let key = "cleanupHistory.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sessions = (try? JSONDecoder().decode([CleanupSession].self, from: defaults.data(forKey: key) ?? Data())) ?? []
    }
    var totalBytes: Int64 { sessions.reduce(0) { $0 + $1.movedBytes } }
    var lastSession: CleanupSession? { sessions.first }

    func add(_ session: CleanupSession) {
        guard !session.moved.isEmpty, !sessions.contains(where: { $0.id == session.id }) else { return }
        sessions.insert(session, at: 0)
        if sessions.count > 500 { sessions.removeLast(sessions.count - 500) }
        if let data = try? JSONEncoder().encode(sessions) { defaults.set(data, forKey: key) }
    }
    func bytes(inMonthOf date: Date, calendar: Calendar = .current) -> Int64 {
        sessions.filter { calendar.isDate($0.date, equalTo: date, toGranularity: .month) }.reduce(0) { $0 + $1.movedBytes }
    }
    /// Last `months` calendar months, oldest first, including empty ones.
    func monthly(_ months: Int = 6, calendar: Calendar = .current) -> [(month: Date, bytes: Int64)] {
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
        return (0..<months).reversed().compactMap { offset in
            guard let month = calendar.date(byAdding: .month, value: -offset, to: start) else { return nil }
            return (month, bytes(inMonthOf: month, calendar: calendar))
        }
    }
}

/// Free space per volume, keyed by the volume's mount point.
enum VolumeSnapshot {
    static func capture(_ urls: [URL]) -> [String: (name: String, free: Int64)] {
        var result: [String: (name: String, free: Int64)] = [:]
        for url in urls {
            let probe = url.deletingLastPathComponent()
            guard let values = try? probe.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]),
                  let volume = values.volume?.path, result[volume] == nil else { continue }
            let free = values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)
            result[volume] = (values.volumeName ?? volume, free)
        }
        return result
    }
    static func changes(before: [String: (name: String, free: Int64)], after: [String: (name: String, free: Int64)]) -> [CleanupSession.Volume] {
        before.keys.sorted().compactMap { key in
            guard let a = before[key] else { return nil }
            let b = after[key]?.free ?? a.free
            return CleanupSession.Volume(name: a.name, freeBefore: a.free, freeAfter: b)
        }
    }
}

enum ReminderInterval: String, CaseIterable, Identifiable {
    case off, weekly, monthly
    var id: String { rawValue }
}

/// Local, repeating reminder that opens a new scan of the saved locations.
enum Reminders {
    static let identifier = "flutterCleaner.scanReminder"
    static let category = "SCAN_REMINDER"

    /// Asks for permission only when the user turns reminders on.
    static func apply(_ interval: ReminderInterval, l: L10n, total: Int64) async -> Bool {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        guard interval != .off else { return true }
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { return false }
        let content = UNMutableNotificationContent()
        content.title = l("Time to free up disk space", "Czas zwolnić miejsce na dysku")
        content.body = total > 0
            ? l("You have cleaned ", "Do tej pory wyczyszczono ") + l.bytes(total) + l(" so far. Scan your Flutter projects again?", ". Przeskanować projekty Flutter ponownie?")
            : l("Scan your Flutter projects and SDKs to see what can be removed.", "Przeskanuj projekty i SDK Flutter, aby sprawdzić, co można usunąć.")
        content.sound = .default
        content.categoryIdentifier = category
        var when = DateComponents()
        when.hour = 10
        if interval == .weekly { when.weekday = 2 } else { when.day = 1 }
        let request = UNNotificationRequest(identifier: identifier, content: content,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: true))
        do { try await center.add(request) } catch { return false }
        return true
    }

    static func authorizationDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }
}

extension Notification.Name {
    static let scanRequested = Notification.Name("flutterCleaner.scanRequested")
}
