import SwiftUI
import AppKit

struct Location: Codable, Identifiable, Hashable {
    let id: UUID
    var path: String
    let kind: RootKind
    var bookmark: Data
    /// Set once the user granted write access, so cleanup needs no further panels.
    var writable: Bool? = nil
}

enum LocationHealth { case ok, missing, denied }

/// A well-known folder offered during setup. The path is only a starting point for the open panel.
struct SuggestedLocation: Identifiable, Hashable {
    let kind: RootKind
    let url: URL
    var id: String { kind.rawValue + url.path }
}

@MainActor
final class ScanModel: ObservableObject {
    @Published private(set) var locations: [Location]
    @Published private(set) var health: [UUID: LocationHealth] = [:]
    @Published var report: Report?
    @Published var progress: ScanProgress?
    @Published var running = false
    @Published private(set) var cleaning = false
    @Published private(set) var verifyingSDKs = false
    /// Background size refresh after a cleanup (hard links shared between items change sizes).
    @Published private(set) var refreshing = false
    @Published var error: String?
    /// Result of the latest cleanup; the UI presents it as a sheet.
    @Published var lastCleanup: CleanupSession?
    let history: HistoryStore
    /// Injected in tests so no panel is shown.
    var requestWriteAccess: ((Location) -> URL?)?
    /// Injected in tests so nothing is really deleted. When nil, the "useTrash" setting picks Trash or permanent deletion.
    var trashItem: TrashOperation?
    /// Permanent deletion is the default; Settings can switch cleanup to the Trash.
    var usesTrash: Bool { defaults.bool(forKey: "useTrash") }
    /// Test hook: called on the main actor when a cleanup phase has started and can be cancelled.
    var onCleanupPhase: ((CleanupPhase) -> Void)?
    /// Test hook: awaited by each scan worker before it reads the disk (`true` for quiet refreshes).
    var scanGate: (@Sendable (Bool) async -> Void)?
    enum CleanupPhase { case verifyingSDKs }

    private var task: Task<Report, Error>?
    private var quietWorker: Task<Report, Error>?
    private var generation = 0
    /// Set by Cancel during a cleanup; every later phase (move, access prompts, retry) checks it.
    private var cleanupCancelled = false
    private let storage = "scanLocations.v1"
    private let homeStorage = "homeBookmark.v1"
    /// Read access to the home folder, used only for the asdf/mise global version files.
    @Published private(set) var homeShared = false
    private let defaults: UserDefaults
    private var l: L10n { L10n(language: defaults.string(forKey: "language") ?? "en") }

    init(defaults: UserDefaults = .standard, history: HistoryStore? = nil) {
        self.defaults = defaults
        self.history = history ?? HistoryStore(defaults: defaults)
        locations = (try? JSONDecoder().decode([Location].self, from: defaults.data(forKey: storage) ?? Data())) ?? []
        homeShared = defaults.data(forKey: homeStorage) != nil
    }
    private func save() {
        if let data = try? JSONEncoder().encode(locations) { defaults.set(data, forKey: storage) }
    }

    // MARK: Locations

    static var suggestions: [SuggestedLocation] {
        [(RootKind.pub, ".pub-cache"), (.fvm, "fvm"), (.puro, ".puro"), (.asdf, ".asdf"), (.mise, ".local/share/mise")]
            .map { SuggestedLocation(kind: $0.0, url: userHome.appendingPathComponent($0.1)) }
    }
    var openSuggestions: [SuggestedLocation] {
        Self.suggestions.filter { s in !locations.contains { $0.kind == s.kind } }
    }

    private func purpose(_ kind: RootKind) -> String {
        switch kind {
        case .projects:
            return l("Choose the folder that contains your Flutter projects. Flutter Cleaner reads it to find build outputs and can remove the ones you select.",
                     "Wskaż folder z projektami Flutter. Flutter Cleaner odczyta go, aby znaleźć wyniki kompilacji, i usunie tylko te, które zaznaczysz.")
        case .pub:
            return l("Choose your pub cache (~/.pub-cache or PUB_CACHE). Selected package versions can be removed.",
                     "Wskaż cache pub (~/.pub-cache lub PUB_CACHE). Zaznaczone wersje pakietów będzie można usunąć.")
        default:
            return l("Choose the \(kind.rawValue) folder. Flutter Cleaner checks which projects use each Flutter version and protects them.",
                     "Wskaż folder \(kind.rawValue). Flutter Cleaner sprawdzi, które projekty używają każdej wersji Flutter, i je ochroni.")
        }
    }

    @discardableResult func add(_ kind: RootKind, suggested: URL? = nil) -> Bool {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = purpose(kind)
        panel.prompt = l("Allow access", "Zezwól na dostęp")
        if let suggested { panel.directoryURL = suggested }
        guard panel.runModal() == .OK else { return false }
        for url in panel.urls where !locations.contains(where: { $0.path == url.path && $0.kind == kind }) {
            do {
                let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                locations.append(Location(id: UUID(), path: url.path, kind: kind, bookmark: bookmark, writable: true))
            } catch { self.error = error.localizedDescription }
        }
        save()
        refreshHealth()
        report = nil
        return !locations.isEmpty
    }
    func remove(_ id: UUID) { locations.removeAll { $0.id == id }; health[id] = nil; report = nil; save() }

    private func resolve(_ location: Location) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: location.bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let i = locations.firstIndex(where: { $0.id == location.id }) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let options: URL.BookmarkCreationOptions = location.writable == true || location.kind == .pub ? [.withSecurityScope] : [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            if let fresh = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) {
                locations[i].bookmark = fresh
                locations[i].path = url.path
                save()
            }
        }
        return url
    }

    /// Detects revoked access and disconnected drives so the UI can offer to share the folder again.
    func refreshHealth() {
        var result: [UUID: LocationHealth] = [:]
        for location in locations {
            guard let url = resolve(location) else { result[location.id] = .denied; continue }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) || !isDir.boolValue { result[location.id] = .missing }
            else { result[location.id] = accessed ? .ok : .denied }
        }
        health = result
    }

    /// Opens the panel at the saved path and replaces the bookmark with a writable one.
    @discardableResult func regrant(_ location: Location) -> URL? {
        if let requestWriteAccess { return requestWriteAccess(location).flatMap { applyRegrant(location, url: $0) } }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: location.path)
        panel.message = l("Select this folder again to allow Flutter Cleaner to scan it and remove selected items:\n", "Wskaż ten folder ponownie, aby Flutter Cleaner mógł go skanować i usuwać zaznaczone pozycje:\n") + location.path
        panel.prompt = l("Allow", "Zezwól")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return applyRegrant(location, url: url)
    }

    /// Stores the new grant only for the same folder, so a click on a subfolder never narrows the location.
    func applyRegrant(_ location: Location, url: URL) -> URL? {
        func canonical(_ u: URL) -> String { u.resolvingSymlinksInPath().standardizedFileURL.path }
        guard canonical(url) == canonical(URL(fileURLWithPath: location.path)) else {
            error = l("Choose the same folder as before: ", "Wskaż ten sam folder co wcześniej: ") + location.path
            return nil
        }
        guard let i = locations.firstIndex(where: { $0.id == location.id }),
              let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return nil }
        locations[i].bookmark = bookmark
        locations[i].path = url.path
        locations[i].writable = true
        save()
        refreshHealth()
        return url
    }

    /// Lets the scanner read ~/.tool-versions and ~/.config/mise/config.toml to protect the global asdf/mise version.
    func shareHome() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = userHome
        panel.message = l("Select your home folder so Flutter Cleaner can read the global asdf/mise Flutter version (~/.tool-versions, ~/.config/mise/config.toml). Nothing else in it is scanned.",
                          "Wskaż folder domowy, aby Flutter Cleaner mógł odczytać globalną wersję Flutter z asdf/mise (~/.tool-versions, ~/.config/mise/config.toml). Nic innego nie jest w nim skanowane.")
        panel.prompt = l("Allow", "Zezwól")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.standardizedFileURL.path == userHome.standardizedFileURL.path else {
            error = l("Choose your home folder: ", "Wskaż folder domowy: ") + userHome.path
            return
        }
        guard let bookmark = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        defaults.set(bookmark, forKey: homeStorage)
        homeShared = true
        start()
    }
    private func resolveHome() -> URL? {
        var stale = false
        guard let data = defaults.data(forKey: homeStorage),
              let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        return url.startAccessingSecurityScopedResource() ? url : nil
    }

    // MARK: Scanning

    func cancel() {
        if cleaning { cleanupCancelled = true }
        task?.cancel()
        cancelCleanup?()
    }

    /// `quiet` refreshes sizes after a cleanup without replacing the results screen with a progress view.
    func start(quiet: Bool = false) {
        guard !running else { return }
        // A newer cleanup makes the running size refresh stale: restart it instead of skipping.
        if quiet && refreshing { quietWorker?.cancel() }
        if locations.isEmpty && !add(.projects) { return }
        var roots: [ScanRoot] = []
        var held: [URL] = []
        var failures: [String] = []
        for location in locations {
            guard let url = resolve(location), url.startAccessingSecurityScopedResource() else { failures.append(location.path); continue }
            held.append(url)
            roots.append(ScanRoot(url: url, kind: location.kind))
        }
        let home = resolveHome()
        if let home { held.append(home) }
        if quiet { refreshing = true } else { running = true; task?.cancel() }
        generation += 1
        let gen = generation
        progress = nil
        let gate = scanGate
        let worker = Task.detached(priority: quiet ? .utility : .userInitiated) {
            await gate?(quiet)
            try Task.checkCancellation()
            defer { held.forEach { $0.stopAccessingSecurityScopedResource() } }
            let scanner = Scanner(home: home ?? userHome) { value in if !quiet { Task { @MainActor in self.progress = value } } }
            var result = try scanner.scan(roots)
            if !failures.isEmpty {
                for i in result.findings.indices { result.findings[i].sdk?.incomplete = true }
            }
            result.issueCount += failures.count
            result.referenceIssueCount += failures.count
            result.issues.append(contentsOf: failures.prefix(20))
            return result
        }
        task = worker
        if quiet { quietWorker = worker }
        Task {
            defer {
                if quiet { if quietWorker == worker { refreshing = false; quietWorker = nil } }
                else { running = false; progress = nil }
                if task == worker { task = nil }
            }
            do {
                let result = try await worker.value
                // A newer scan or cleanup makes this result stale.
                if !worker.isCancelled && gen == generation { report = result }
            }
            catch is CancellationError { }
            catch { if !quiet { self.error = error.localizedDescription } }
            refreshHealth()
        }
    }

    // MARK: Cleanup

    struct CleanupProgress {
        var done = 0
        var total = 0
        var bytes: Int64 = 0
        var totalBytes: Int64 = 0
        var current = ""
    }
    @Published private(set) var cleanupProgress: CleanupProgress?

    private enum Attempt { case moved, skip(CleanupSkip, String?), needsAccess }
    private struct Job { let finding: Finding; let location: Location?; var root: URL? }

    /// Re-verifies every selected item, deletes the eligible ones (or moves them to Trash, per Settings) and records a report.
    /// `force` is full-cleanup mode: protections are skipped, location and identity checks stay.
    /// `move` replaces the pub-package trash operation in tests.
    func trash(_ findings: [Finding], force: Bool = false, move: ((PubPackage, URL) throws -> Void)? = nil) {
        guard !running, !findings.isEmpty else { return }
        running = true
        cleaning = true
        cleanupCancelled = false
        generation += 1
        Task { await performCleanup(findings, force: force, move: move) }
    }

    /// Runs the file operations off the main thread so the window stays responsive for large batches.
    private nonisolated static func work(_ jobs: [Job], force: Bool, fresh: [String: FlutterSDK], sdkBlocked: CleanupSkip?,
                                         move: ((PubPackage, URL) throws -> Void)?, trash: @escaping TrashOperation,
                                         report: @escaping (Int, Int64, String) -> Void) -> [Attempt] {
        var globals: [String: PubPackage.GlobalDependencies] = [:]
        var bytes: Int64 = 0
        var last = 0.0
        var results: [Attempt] = []
        results.reserveCapacity(jobs.count)
        for (index, job) in jobs.enumerated() {
            let f = job.finding
            let now = ProcessInfo.processInfo.systemUptime
            if now - last > 0.08 { report(index, bytes, f.name); last = now }
            if Task.isCancelled { results.append(.skip(.cancelled, nil)); continue }
            guard let root = job.root?.standardizedFileURL, let loc = job.location else { results.append(.skip(.unavailable, nil)); continue }
            do {
                if let build = f.build { try build.moveToTrash(in: root, force: force, trash: trash) }
                else if let package = f.package {
                    if let move { try move(package, root) }
                    else {
                        let deps = force ? nil : globals[root.path] ?? PubPackage.globalDependencies(in: root)
                        if let deps { globals[root.path] = deps }
                        try package.moveToTrash(in: root, dependencies: deps, force: force, trash: trash)
                    }
                } else if let sdk = f.sdk {
                    // The store the user authorized: the location itself or its versions/envs/installs folder.
                    let nested = root.appendingPathComponent(sdk.kind.storeSuffix)
                    var isDir: ObjCBool = false
                    let approved = FileManager.default.fileExists(atPath: nested.path, isDirectory: &isDir) && isDir.boolValue ? nested : root
                    if force { try sdk.forceMoveToTrash(approved: approved, trash: trash) }
                    else {
                        if let sdkBlocked { throw sdkBlocked }
                        guard let current = fresh[sdk.directory.path] else { throw CleanupSkip.changed }
                        try sdk.moveToTrash(approved: approved, verified: current, trash: trash)
                    }
                } else { throw CleanupSkip.protected }
                bytes += f.bytes
                results.append(.moved)
            } catch let reason as CleanupSkip {
                results.append(reason == .noAccess ? .needsAccess : .skip(reason, nil))
            } catch {
                if isPermission(error) { results.append(loc.writable != true ? .needsAccess : .skip(.noAccess, error.localizedDescription)) }
                else { results.append(.skip(.failed, error.localizedDescription)) }
            }
        }
        report(jobs.count, bytes, "")
        return results
    }

    private func performCleanup(_ findings: [Finding], force: Bool, move: ((PubPackage, URL) throws -> Void)?) async {
        var held: [URL] = []
        var resolved: [UUID: URL] = [:]
        defer { held.forEach { $0.stopAccessingSecurityScopedResource() } }
        for location in locations {
            guard let url = resolve(location), url.startAccessingSecurityScopedResource() else { continue }
            held.append(url)
            resolved[location.id] = url
        }
        var session = CleanupSession()
        session.trashed = usesTrash
        let remove = trashItem ?? (usesTrash ? systemTrash : systemDelete)
        func skip(_ f: Finding, _ reason: CleanupSkip, _ detail: String? = nil) -> CleanupSession.Skip {
            .init(name: f.name, path: f.url.path, reason: reason.rawValue, detail: detail)
        }
        let totalBytes = findings.reduce(Int64(0)) { $0 + $1.bytes }
        cleanupProgress = CleanupProgress(total: findings.count, totalBytes: totalBytes)

        // SDKs: unless forced, a fresh reference check across all locations must pass before anything moves.
        var fresh: [String: FlutterSDK] = [:]
        var sdkBlocked: CleanupSkip?
        if !force && findings.contains(where: { $0.sdk != nil }) {
            if (report?.referenceIssueCount ?? 1) > 0 || resolved.count < locations.count { sdkBlocked = .unverified }
            else {
                verifyingSDKs = true
                let roots = locations.compactMap { loc in resolved[loc.id].map { ScanRoot(url: $0, kind: loc.kind) } }
                let home = resolveHome()
                if let home { held.append(home) }
                let worker = Task.detached(priority: .userInitiated) {
                    try Scanner(home: home ?? userHome) { value in Task { @MainActor in self.progress = value } }.scan(roots, verifySDKsOnly: true)
                }
                task = worker
                onCleanupPhase?(.verifyingSDKs)
                do {
                    let check = try await worker.value
                    if worker.isCancelled { sdkBlocked = .cancelled }
                    else if check.referenceIssueCount > 0 { sdkBlocked = .unverified }
                    else { for f in check.findings { if let sdk = f.sdk { fresh[f.url.path] = sdk } } }
                } catch { sdkBlocked = worker.isCancelled ? .cancelled : .unverified }
                verifyingSDKs = false
                progress = nil
                task = nil
            }
        }

        let before = VolumeSnapshot.capture(findings.map(\.url))
        func location(for f: Finding) -> Location? {
            let path = f.url.standardizedFileURL.path
            func root(_ loc: Location) -> String { (resolved[loc.id] ?? URL(fileURLWithPath: loc.path)).standardizedFileURL.path }
            return locations.filter { loc in
                let matchesKind = f.package != nil ? loc.kind == .pub : f.sdk != nil ? loc.kind == f.sdk?.kind : loc.kind == .projects
                return matchesKind && (path == root(loc) || path.hasPrefix(root(loc) + "/"))
            }.max { root($0).count < root($1).count }
        }
        func run(_ jobs: [Job], offset: Int, baseBytes: Int64) async -> [Attempt] {
            if cleanupCancelled { return jobs.map { _ in .skip(.cancelled, nil) } }
            let worker = Task.detached(priority: .userInitiated) { [fresh, sdkBlocked, trashItem = remove] in
                Self.work(jobs, force: force, fresh: fresh, sdkBlocked: sdkBlocked, move: move, trash: trashItem) { done, bytes, name in
                    Task { @MainActor in
                        self.cleanupProgress?.done = offset + done
                        self.cleanupProgress?.bytes = baseBytes + bytes
                        if !name.isEmpty { self.cleanupProgress?.current = name }
                    }
                }
            }
            cancelCleanup = { worker.cancel() }
            defer { cancelCleanup = nil }
            return await worker.value
        }
        func record(_ f: Finding) { session.moved.append(.init(name: f.name, path: f.url.path, bytes: f.bytes, category: f.category)) }

        let jobs = findings.map { f -> Job in
            let loc = location(for: f)
            return Job(finding: f, location: loc, root: loc.flatMap { resolved[$0.id] })
        }
        var retry: [Job] = []
        for (job, result) in zip(jobs, await run(jobs, offset: 0, baseBytes: 0)) {
            switch result {
            case .moved: record(job.finding)
            case .skip(let reason, let detail): session.skipped.append(skip(job.finding, reason, detail))
            case .needsAccess: retry.append(job)
            }
        }
        // Older read-only grants: ask once per location, then retry.
        if !retry.isEmpty {
            var asked = Set<UUID>()
            for job in retry { guard !cleanupCancelled, let loc = job.location, asked.insert(loc.id).inserted else { continue }
                if let url = regrant(loc), url.startAccessingSecurityScopedResource() {
                    held.append(url)
                    resolved[loc.id] = url
                }
            }
            let again = retry.map { job in Job(finding: job.finding, location: job.location, root: job.location.flatMap { resolved[$0.id] }) }
            let done = jobs.count - retry.count
            for (job, result) in zip(again, await run(again, offset: done, baseBytes: session.movedBytes)) {
                switch result {
                case .moved: record(job.finding)
                case .skip(let reason, let detail): session.skipped.append(skip(job.finding, reason, detail))
                case .needsAccess: session.skipped.append(skip(job.finding, .noAccess, job.location?.path))
                }
            }
        }

        session.volumes = VolumeSnapshot.changes(before: before, after: VolumeSnapshot.capture(findings.map(\.url)))
        history.add(session)
        // Drop moved items from the current results instead of rescanning everything.
        let moved = Set(session.moved.map(\.path))
        if !moved.isEmpty { report?.findings.removeAll { moved.contains($0.url.path) } }
        cleanupProgress = nil
        cleaning = false
        running = false
        lastCleanup = session
        if !moved.isEmpty { start(quiet: true) }
    }

    private var cancelCleanup: (() -> Void)?

    private nonisolated static func isPermission(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == CocoaError.fileWriteNoPermission.rawValue || ns.code == CocoaError.fileReadNoPermission.rawValue) { return true }
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError) ?? ns
        return posix.domain == NSPOSIXErrorDomain && (posix.code == Int(EPERM) || posix.code == Int(EACCES))
    }
}
