import Foundation
import Darwin

struct FlutterSDK {
    let directory: URL
    let kind: RootKind
    let device: dev_t
    let inode: ino_t
    let changed: timespec
    let version: String?
    var projects: [URL] = []
    var uncertain = false
    var incomplete = false
    var aliases: [String] = []
    /// asdf/mise only: the global version file (~/.tool-versions, ~/.config/mise/config.toml) could not be read.
    var globalUnchecked = false
    var selectable: Bool { projects.isEmpty && !uncertain && !incomplete && !globalUnchecked && aliases.isEmpty }
    var store: URL { directory.deletingLastPathComponent() }
    var sdkRoot: URL { kind == .puro ? directory.appendingPathComponent("flutter") : directory }

    static func inspect(_ directory: URL, kind: RootKind) -> Self? {
        let sdk = kind == .puro ? directory.appendingPathComponent("flutter") : directory
        let marker = sdk.appendingPathComponent("bin/flutter")
        var metadata = stat()
        var launcher = stat()
        guard !kind.storeSuffix.isEmpty, directory.deletingLastPathComponent().path.hasSuffix("/" + kind.storeSuffix),
              lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              marker.path == marker.resolvingSymlinksInPath().standardizedFileURL.path,
              lstat(marker.path, &launcher) == 0, launcher.st_mode & S_IFMT == S_IFREG,
              FileManager.default.fileExists(atPath: sdk.appendingPathComponent("packages/flutter/pubspec.yaml").path)
        else { return nil }
        let cache = sdk.appendingPathComponent("bin/cache/flutter.version.json")
        let json = (try? Data(contentsOf: cache)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let version = json?["frameworkVersion"] as? String ?? (try? String(contentsOf: sdk.appendingPathComponent("version"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        var value = Self(directory: directory, kind: kind, device: metadata.st_dev, inode: metadata.st_ino, changed: metadata.st_ctimespec, version: version)
        // mise creates runtime symlinks (`3`, `3.24`, `latest`) next to every install; they are not a user's
        // global selection. Its global version comes from the config files read in `applyGlobalPins`.
        var links = kind == .mise ? [] : (try? FileManager.default.contentsOfDirectory(at: value.store, includingPropertiesForKeys: nil)) ?? []
        if kind == .fvm { links.append(value.store.deletingLastPathComponent().appendingPathComponent("default")) }
        value.aliases = links.filter { link in
            (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil &&
            link.resolvingSymlinksInPath().standardizedFileURL.path == directory.path
        }.map(\.lastPathComponent)
        if kind == .puro, directory.lastPathComponent == puroDefaultEnvironment(store: value.store) { value.aliases.append("default") }
        return value
    }

    /// Puro keeps the global default in prefs.json next to `envs/`; without it the default is "stable".
    private static func puroDefaultEnvironment(store: URL) -> String {
        let prefs = store.deletingLastPathComponent().appendingPathComponent("prefs.json")
        guard let data = try? Data(contentsOf: prefs),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = json["defaultEnvironment"] as? String, !name.isEmpty else { return "stable" }
        return name
    }

    func moveToTrash(approved: URL, verified: FlutterSDK, trash: TrashOperation = systemTrash) throws {
        guard approved.standardizedFileURL.path == store.path, selectable else { throw CleanupSkip.protected }
        guard verified.directory.path == directory.path, verified.kind == kind else { throw CleanupSkip.changed }
        guard verified.projects.isEmpty else { throw CleanupSkip.inUse }
        guard verified.selectable else { throw CleanupSkip.unverified }
        guard let live = Self.inspect(directory, kind: kind), live.aliases.isEmpty,
              live.device == device, live.inode == inode, live.version == version,
              live.changed.tv_sec == changed.tv_sec, live.changed.tv_nsec == changed.tv_nsec
        else { throw CleanupSkip.changed }
        try trash(directory)
    }

    /// Full-cleanup mode: ignores project references and global selection; the manager can reinstall it.
    /// Still requires the approved store and the same directory identity as at scan time.
    func forceMoveToTrash(approved: URL, trash: TrashOperation = systemTrash) throws {
        guard approved.standardizedFileURL.path == store.path else { throw CleanupSkip.protected }
        guard let live = Self.inspect(directory, kind: kind),
              live.device == device, live.inode == inode, live.version == version,
              live.changed.tv_sec == changed.tv_sec, live.changed.tv_nsec == changed.tv_nsec
        else { throw CleanupSkip.changed }
        try trash(directory)
    }
}

// Cache repository-level settings once even when a workspace contains many packages.
struct SDKReferences {
    struct Pins {
        var names: [RootKind: Set<String>] = [:]
        var unknown = Set<RootKind>()
        var paths = Set<String>()
    }
    private var cache: [String: Pins] = [:]
    let roots: Set<String>
    init(roots: [URL]) { self.roots = Set(roots.map(\.path)) }

    /// The outermost granted projects root that contains `project`. Pins between nested roots are still read.
    private func boundary(of project: URL) -> String? {
        roots.filter { project.path == $0 || project.path.hasPrefix($0 + "/") }.min { $0.count < $1.count }
    }

    mutating func record(_ project: URL, in sdks: inout [FlutterSDK]) {
        var dir = project
        var settings: [Pins] = []
        let stop = boundary(of: project)
        while true {
            if cache[dir.path] == nil { cache[dir.path] = Self.read(dir) }
            if let pins = cache[dir.path] { settings.append(pins) }
            if dir.path == stop || dir.path == "/" { break }
            dir = dir.deletingLastPathComponent()
        }
        for i in sdks.indices {
            let sdk = sdks[i]
            let names = [sdk.directory.lastPathComponent, sdk.version].compactMap { $0 } + sdk.aliases
            let usedByPath = settings.contains { $0.paths.contains(sdk.sdkRoot.path) }
            let nearest = settings.first { $0.names[sdk.kind] != nil || $0.unknown.contains(sdk.kind) }
            let requested = nearest?.names[sdk.kind] ?? []
            let used = usedByPath || !requested.isDisjoint(with: names)
            if nearest?.unknown.contains(sdk.kind) == true { sdks[i].uncertain = true }
            // Named Puro environments resolve literally. Other managers also accept
            // aliases, channels, prefixes and ranges that may change over time.
            if sdk.kind != .puro && requested.contains(where: { request in
                if names.contains(request) { return false }
                if request.range(of: #"^\d+\.\d+\.\d+([-+][A-Za-z0-9.+-]+)?$"#, options: .regularExpression) != nil { return false }
                return true
            }) { sdks[i].uncertain = true }
            if used { sdks[i].projects.append(project) }
        }
    }

    /// asdf and mise keep the global Flutter version in the home folder, outside the scanned projects.
    /// A version selected there is protected; if the files cannot be read, asdf/mise installs stay protected.
    static func applyGlobalPins(home: URL?, to sdks: inout [FlutterSDK]) {
        let managed: [RootKind] = [.asdf, .mise]
        guard sdks.contains(where: { managed.contains($0.kind) }) else { return }
        let pins = home.map(read) ?? Pins(unknown: Set(managed))
        for i in sdks.indices where managed.contains(sdks[i].kind) {
            let sdk = sdks[i]
            if pins.unknown.contains(sdk.kind) { sdks[i].globalUnchecked = true; continue }
            let names = [sdk.directory.lastPathComponent, sdk.version].compactMap { $0 }
            let requested = pins.names[sdk.kind] ?? []
            if !requested.isDisjoint(with: names) || pins.paths.contains(sdk.sdkRoot.path) { sdks[i].aliases.append("global") }
            // Aliases such as `latest`, `stable` or `ref:…` may point to any install.
            if requested.contains(where: { !names.contains($0) && $0.range(of: #"^\d+\.\d+\.\d+([-+][A-Za-z0-9.+-]+)?$"#, options: .regularExpression) == nil }) {
                sdks[i].uncertain = true
            }
        }
    }

    private static func read(_ dir: URL) -> Pins {
        var pins = Pins()
        func readFile(_ path: String, kinds: [RootKind], parse: (Data) throws -> Void) {
            let url = dir.appendingPathComponent(path)
            var st = stat()
            guard lstat(url.path, &st) == 0 else {
                if errno != ENOENT && errno != ENOTDIR { pins.unknown.formUnion(kinds) }
                return
            }
            do {
                guard st.st_size <= 16_777_216, st.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
                try parse(Data(contentsOf: url))
            } catch { pins.unknown.formUnion(kinds) }
        }
        for (path, kind, key) in [(".fvmrc", RootKind.fvm, "flutter"), (".fvm/fvm_config.json", .fvm, "flutterSdkVersion"), (".puro.json", .puro, "env")] {
            readFile(path, kinds: [kind]) { data in
                guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let name = config[key] as? String else { throw CocoaError(.fileReadCorruptFile) }
                pins.names[kind, default: []].insert(name)
                if let flavors = config["flavors"] as? [String: String] { pins.names[kind, default: []].formUnion(flavors.values) }
            }
        }
        let link = dir.appendingPathComponent(".fvm/flutter_sdk")
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil {
            pins.paths.insert(link.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        readFile(".tool-versions", kinds: [.asdf, .mise]) { data in
            for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
                let words = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
                if words.first == "flutter" {
                    for kind in [RootKind.asdf, .mise] { pins.names[kind, default: []].formUnion(words.dropFirst().map(String.init)) }
                }
            }
        }
        for path in ["mise.toml", ".mise.toml", "mise.local.toml", ".mise.local.toml", ".config/mise/config.toml"] {
            readFile(path, kinds: [.mise]) { data in
                var tools = false
                for raw in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
                    let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix("[") { tools = line == "[tools]" }
                    guard line.contains("flutter") else { continue }
                    let pair = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
                    if tools, pair.count == 2, pair[0] == "flutter", let quote = pair[1].first,
                       ["\"", "'"].contains(quote), pair[1].last == quote, pair[1].count > 2 {
                        pins.names[.mise, default: []].insert(String(pair[1].dropFirst().dropLast()))
                    } else { pins.unknown.insert(.mise) }
                }
            }
        }
        readFile(".dart_tool/package_config.json", kinds: [.fvm,.puro,.asdf,.mise]) { data in
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let packages = json["packages"] as? [[String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
            let base = dir.appendingPathComponent(".dart_tool", isDirectory: true)
            for p in packages where p["name"] as? String == "flutter" {
                guard let uri = p["rootUri"] as? String, let url = URL(string: uri, relativeTo: base)?.absoluteURL, url.isFileURL else { throw CocoaError(.fileReadCorruptFile) }
                pins.paths.insert(url.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().path)
            }
        }
        return pins
    }
}
