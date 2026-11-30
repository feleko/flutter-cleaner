import Foundation
import Darwin

enum RootKind: String, CaseIterable, Codable {
    case projects, pub, fvm = "FVM", puro = "Puro", asdf, mise
    var storeSuffix: String {
        switch self {
        case .projects, .pub: return ""
        case .fvm: return "versions"
        case .puro: return "envs"
        case .asdf, .mise: return "installs/flutter"
        }
    }
}

struct ScanRoot { let url: URL; let kind: RootKind }
struct Finding: Identifiable {
    let url: URL
    let kind: RootKind
    let name: String
    let bytes: Int64
    var package: PubPackage?
    var build: ProjectBuild?
    var sdk: FlutterSDK?
    /// Safe by default: only items whose protection checks passed.
    var selectable: Bool { cleanable(force: false) }
    /// `force` unlocks everything that tools regenerate or download again (user's own risk).
    func cleanable(force: Bool) -> Bool {
        if let sdk { return force || sdk.selectable }
        if let build { return force || build.generated }
        if let package { return force || !package.protected }
        return false
    }
    /// Locked by default, unlocked only in full-cleanup mode.
    var forcedOnly: Bool { !selectable && cleanable(force: true) }
    var id: URL { url }
}
struct Report {
    var findings: [Finding] = []
    var projects: [URL] = []
    var visited = 0
    var issues: [String] = []
    var issueCount = 0
    /// Issues while finding projects and reading SDK pins. Only these make SDK usage unverified;
    /// unreadable files inside measured folders only affect the displayed sizes.
    var referenceIssueCount = 0
    var elapsed = 0.0
    var firstProject: Double?
    var finished = Date()
    var locationCount = 0
    var projectBytes: Int64 { findings.filter { $0.kind == .projects }.reduce(0) { $0 + $1.bytes } }
    var pubBytes: Int64 { findings.filter { $0.kind == .pub }.reduce(0) { $0 + $1.bytes } }
    var sdkBytes: Int64 { findings.filter { $0.kind != .projects && $0.kind != .pub }.reduce(0) { $0 + $1.bytes } }
    /// Estimated space that can be reclaimed: only items allowed for cleanup.
    var reclaimableBytes: Int64 { reclaimable(force: false) }
    func reclaimable(force: Bool) -> Int64 { findings.filter { $0.cleanable(force: force) }.reduce(0) { $0 + $1.bytes } }
}
struct ScanProgress {
    let path: String
    let entries: Int
    let projects: Int
}
private struct FileKey: Hashable {
    let device: dev_t
    let inode: ino_t
}

// Each scan owns its traversal state on one background task.
final class Scanner {
    private let fm = FileManager.default
    private var report = Report()
    private var directories = Set<String>()
    private var candidates = Set<String>()
    private var linkedFiles = Set<FileKey>()
    private var stores = Set<String>()
    private var pending: [(URL, RootKind, String)] = []
    private var packages: [URL: PubPackage] = [:]
    private var measuring = false
    private var started = 0.0
    private var updated = 0.0
    private let progress: (ScanProgress) -> Void
    /// Home folder with the asdf/mise global version files; readable only after the user shared it.
    private let home: URL?
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    init(home: URL? = nil, progress: @escaping (ScanProgress) -> Void) { self.home = home; self.progress = progress }

    private func issue(_ path: String) {
        report.issueCount += 1
        if !measuring { report.referenceIssueCount += 1 }
        if report.issues.count < 20 { report.issues.append(path) }
    }
    private func pulse(_ url: URL, force: Bool = false) throws {
        try Task.checkCancellation()
        if force || now - updated >= 0.12 {
            progress(ScanProgress(path: url.path, entries: report.visited, projects: report.projects.count))
            updated = now
        }
    }
    private func info(_ url: URL) -> stat? {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { return nil }
        return value
    }
    private func directory(_ url: URL) -> Bool {
        guard let value = info(url) else { return false }
        return value.st_mode & S_IFMT == S_IFDIR
    }
    // readdir supplies names and types in batches; stat only unknown types during discovery.
    private func entries(_ url: URL, _ visit: (String, UInt8) throws -> Void) throws {
        try pulse(url)
        guard let stream = opendir(url.path) else { issue(url.path); return }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let pointer = readdir(stream) else {
                if errno != 0 { issue(url.path) }
                break
            }
            let name = withUnsafeBytes(of: &pointer.pointee.d_name) { bytes in
                String(cString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            report.visited += 1
            if report.visited.isMultiple(of: 256) { try pulse(url) }
            try visit(name, pointer.pointee.d_type)
        }
    }
    private func enqueue(_ url: URL, _ kind: RootKind, _ name: String) {
        if candidates.insert(url.path).inserted { pending.append((url, kind, name)) }
    }

    func scan(_ roots: [ScanRoot], verifySDKsOnly: Bool = false) throws -> Report {
        started = now
        report.locationCount = roots.count
        for root in roots where root.kind != .projects {
            if root.kind == .pub { try discoverPub(root.url.standardizedFileURL) }
            else { try discoverStore(root) }
        }
        let projectRoots = roots.filter { $0.kind == .projects }.map { $0.url.standardizedFileURL }
        var dartPackages: [URL] = []
        var queue = projectRoots.filter { root in
            !stores.contains { root.path == $0 || root.path.hasPrefix($0 + "/") }
        }
        var index = 0
        while index < queue.count {
            let dir = queue[index]
            index += 1
            guard directories.insert(dir.path).inserted, !stores.contains(dir.path),
                  dir.lastPathComponent != ".pub-cache" else { continue }
            guard directory(dir) else { issue(dir.path); continue }
            var children: [URL] = []
            var manifest = false
            try entries(dir) { name, type in
                if name == "pubspec.yaml" && type != DT_LNK { manifest = true }
                if [".git", "node_modules", ".gradle", "Pods", ".fvm", ".dart_tool"].contains(name) { return }
                if type == DT_DIR || (type == DT_UNKNOWN && directory(dir.appendingPathComponent(name))) {
                    children.append(dir.appendingPathComponent(name))
                }
            }
            let childNames = Set(children.map(\.lastPathComponent))
            if childNames.contains("hosted") &&
                (!childNames.isDisjoint(with: ["hosted-hashes", "global_packages", "active_roots"]) ||
                 directory(dir.appendingPathComponent("hosted/pub.dev"))) { continue }
            if childNames.isSuperset(of: ["bin", "packages"]) &&
                fm.fileExists(atPath: dir.appendingPathComponent("bin/flutter").path) &&
                directory(dir.appendingPathComponent("packages/flutter_tools")) { continue }
            if manifest && isFlutter(dir) {
                report.projects.append(dir)
                if report.firstProject == nil { report.firstProject = now - started }
                for name in ["build", ".dart_tool"] {
                    let target = dir.appendingPathComponent(name)
                    if directory(target) { enqueue(target, .projects, dir.lastPathComponent + " / " + name) }
                }
                children.removeAll { $0.lastPathComponent == "build" }
            } else if manifest {
                // Pure Dart packages run with `fvm dart`, `puro dart` etc. can pin an SDK too.
                dartPackages.append(dir)
            }
            queue.append(contentsOf: children)
        }
        var installs = pending.compactMap { url, kind, _ -> FlutterSDK? in
            guard kind != .pub && kind != .projects else { return nil }
            return FlutterSDK.inspect(url, kind: kind)
        }
        SDKReferences.applyGlobalPins(home: home, to: &installs)
        if !installs.isEmpty {
            var references = SDKReferences(roots: projectRoots)
            for project in (report.projects + dartPackages).sorted(by: { $0.path < $1.path }) {
                try pulse(project)
                references.record(project, in: &installs)
            }
        }
        let sdkByPath = Dictionary(uniqueKeysWithValues: installs.map { ($0.directory.path, $0) })
        for (url, kind, name) in pending {
            if verifySDKsOnly && sdkByPath[url.path] == nil { continue }
            try pulse(url, force: report.findings.isEmpty)
            measuring = true
            let bytes = verifySDKsOnly ? 0 : try measure(url)
            measuring = false
            report.findings.append(Finding(url: url, kind: kind, name: name, bytes: bytes, package: packages[url], build: kind == .projects ? ProjectBuild.inspect(url, requireMarkers: false) : nil, sdk: sdkByPath[url.path]))
        }
        if projectRoots.isEmpty || report.referenceIssueCount > 0 {
            for i in report.findings.indices { report.findings[i].sdk?.incomplete = true }
        }
        report.findings.sort { $0.bytes > $1.bytes }
        report.elapsed = now - started
        report.finished = Date()
        return report
    }

    private func isFlutter(_ dir: URL) -> Bool {
        let file = dir.appendingPathComponent("pubspec.yaml")
        guard let attr = info(file), attr.st_mode & S_IFMT == S_IFREG else { return false }
        do {
            return try Pubspec(at: file).usesFlutter
        } catch { issue(file.path); return false }
    }

    private func discoverPub(_ root: URL) throws {
        stores.insert(root.path)
        let hosted = root.appendingPathComponent("hosted")
        guard directory(hosted) else { issue(hosted.path); return }
        let dependencies = PubPackage.globalDependencies(in: root)
        try entries(hosted) { host, _ in
            let server = hosted.appendingPathComponent(host)
            guard !host.hasPrefix("."), directory(server) else { return }
            try entries(server) { name, _ in
                let version = server.appendingPathComponent(name)
                if let package = PubPackage.inspect(version, in: root, dependencies: dependencies) {
                    packages[version] = package
                    enqueue(version, .pub, name)
                }
            }
        }
    }

    private func discoverStore(_ root: ScanRoot) throws {
        let base = root.url.standardizedFileURL
        let nested = base.appendingPathComponent(root.kind.storeSuffix)
        let container = directory(nested) ? nested : base
        stores.insert(base.path)
        guard directory(container) else { issue(container.path); return }
        try entries(container) { name, type in
            guard !name.hasPrefix("."), type == DT_DIR || type == DT_UNKNOWN else { return }
            let version = container.appendingPathComponent(name)
            guard directory(version) else { return }
            let sdk = root.kind == .puro ? version.appendingPathComponent("flutter") : version
            if fm.fileExists(atPath: sdk.appendingPathComponent("bin/flutter").path) {
                enqueue(version, root.kind, name)
            }
        }
    }

    private func measure(_ root: URL) throws -> Int64 {
        var stack = [root]
        var size: Int64 = 0
        while let dir = stack.popLast() {
            try entries(dir) { name, type in
                let child = dir.appendingPathComponent(name)
                if type == DT_DIR { stack.append(child); return }
                guard type == DT_REG || type == DT_UNKNOWN else { return }
                guard let value = info(child) else { issue(child.path); return }
                if value.st_mode & S_IFMT == S_IFDIR { stack.append(child); return }
                guard value.st_mode & S_IFMT == S_IFREG else { return }
                if value.st_nlink > 1 && !linkedFiles.insert(FileKey(device: value.st_dev, inode: value.st_ino)).inserted { return }
                size += Int64(value.st_blocks) * 512
            }
        }
        return size
    }
}


/// Removes one verified item. Tests inject a replacement so nothing is really deleted or lands in the user's Trash.
typealias TrashOperation = @Sendable (URL) throws -> Void
let systemTrash: TrashOperation = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
/// Deletes permanently. The folder is first renamed next to itself in one atomic step, so tools never
/// see a half-deleted SDK or build folder under its real name if deletion stops partway.
let systemDelete: TrashOperation = { url in
    let staging = url.deletingLastPathComponent().appendingPathComponent(".flutter-cleaner-deleting-" + UUID().uuidString)
    try FileManager.default.moveItem(at: url, to: staging)
    do { try FileManager.default.removeItem(at: staging) }
    catch { throw CleanupError.partiallyDeleted(staging.path, error.localizedDescription) }
}

/// Deletion started but could not finish; the leftover folder is reported so the user can remove it.
enum CleanupError: LocalizedError {
    case partiallyDeleted(String, String)
    var errorDescription: String? {
        switch self { case .partiallyDeleted(let path, let reason): return reason + " · " + path }
    }
}

/// Why a selected item was left in place during cleanup.
enum CleanupSkip: String, Error {
    case changed, protected, inUse, unverified, noAccess, unavailable, cancelled, failed
}

// Only offer whole-directory cleanup for a recognized Flutter build output or Dart tool cache.
struct ProjectBuild {
    let directory: URL
    let device: dev_t
    let inode: ino_t
    let changed: timespec
    /// Contains files Flutter always generates; without them the folder is only unlocked in full-cleanup mode.
    var generated = true
    var project: URL { directory.deletingLastPathComponent() }
    var isDartTool: Bool { directory.lastPathComponent == ".dart_tool" }

    private static let buildMarkers = ["app/outputs/flutter-apk", "app/outputs/bundle", "ios/iphoneos/Runner.app", "ios/iphonesimulator/Runner.app", "ios/archive/Runner.xcarchive", "web/flutter.js", "web/flutter_bootstrap.js", "macos/Build/Products", "linux/x64/release/bundle/data/flutter_assets", "windows/x64/runner/Release/data/flutter_assets", "flutter_assets/AssetManifest.bin"]
    // Files that `flutter pub get` / `flutter build` always regenerate.
    private static let dartToolMarkers = ["package_config.json", "flutter_build", "package_config_subset"]

    static func inspect(_ directory: URL, requireMarkers: Bool = true) -> Self? {
        let name = directory.lastPathComponent
        guard name == "build" || name == ".dart_tool" else { return nil }
        let project = directory.deletingLastPathComponent()
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path,
              !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path),
              !FileManager.default.fileExists(atPath: directory.appendingPathComponent("pubspec.yaml").path)
        else { return nil }
        let manifest = project.appendingPathComponent("pubspec.yaml")
        var file = stat()
        guard lstat(manifest.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              (try? Pubspec(at: manifest).usesFlutter) == true else { return nil }
        let markers = name == "build" ? buildMarkers : dartToolMarkers
        let generated = markers.contains(where: { marker in
            let child = directory.appendingPathComponent(marker)
            return child.standardizedFileURL.path == child.resolvingSymlinksInPath().standardizedFileURL.path &&
                FileManager.default.fileExists(atPath: child.path)
        })
        guard generated || !requireMarkers else { return nil }
        return Self(directory: directory, device: metadata.st_dev, inode: metadata.st_ino, changed: metadata.st_ctimespec, generated: generated)
    }

    /// `allowed` is the authorized location: the project folder itself or one of its ancestors.
    func moveToTrash(in allowed: URL, force: Bool = false, trash: TrashOperation = systemTrash) throws {
        let scope = allowed.standardizedFileURL.path
        let path = project.standardizedFileURL.path
        guard path == scope || path.hasPrefix(scope.hasSuffix("/") ? scope : scope + "/") else { throw CleanupSkip.noAccess }
        guard generated || force else { throw CleanupSkip.protected }
        guard let fresh = Self.inspect(directory, requireMarkers: !force), fresh.device == device, fresh.inode == inode,
              fresh.changed.tv_sec == changed.tv_sec, fresh.changed.tv_nsec == changed.tv_nsec
        else { throw CleanupSkip.changed }
        try trash(directory)
    }
}
