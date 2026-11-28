import Foundation
import Darwin

/// A snapshot of a hosted package, bound to its authorized cache and directory identity.
struct PubPackage {
    let root: URL
    let directory: URL
    let device: dev_t
    let inode: ino_t
    let changed: timespec
    enum BlockReason: Equatable {
        case invalidManifest
        case globalDependency
        case unresolvedActivation(String)
    }
    let blockReason: BlockReason?
    var protected: Bool { blockReason != nil }

    enum GlobalDependencies {
        case known(Set<String>)
        case unresolved(String)
    }

    private struct Config: Decodable {
        let configVersion: Int
        let packages: [Entry]
        struct Entry: Decodable { let rootUri: String }
    }

    static func globalDependencies(in root: URL) -> GlobalDependencies {
        let globals = root.appendingPathComponent("global_packages")
        var metadata = stat()
        if lstat(globals.path, &metadata) != 0 { return errno == ENOENT ? .known([]) : .unresolved(globals.lastPathComponent) }
        guard let tools = try? FileManager.default.contentsOfDirectory(at: globals, includingPropertiesForKeys: nil) else { return .unresolved(globals.lastPathComponent) }
        var paths = Set<String>()
        for tool in tools {
            guard lstat(tool.path, &metadata) == 0 else { return .unresolved(tool.lastPathComponent) }
            if metadata.st_mode & S_IFMT == S_IFREG &&
                (tool.lastPathComponent == ".DS_Store" || tool.lastPathComponent.hasPrefix("._")) { continue }
            let config = tool.appendingPathComponent(".dart_tool/package_config.json")
            guard let data = try? Data(contentsOf: config),
                  let parsed = try? JSONDecoder().decode(Config.self, from: data),
                  parsed.configVersion == 2, !parsed.packages.isEmpty else { return .unresolved(tool.lastPathComponent) }
            for entry in parsed.packages {
                guard !entry.rootUri.isEmpty, let url = URL(string: entry.rootUri, relativeTo: config)?.absoluteURL, url.isFileURL else { return .unresolved(tool.lastPathComponent) }
                paths.insert(url.resolvingSymlinksInPath().standardizedFileURL.path)
            }
        }
        return .known(paths)
    }

    static func inspect(_ directory: URL, in root: URL, dependencies: GlobalDependencies) -> Self? {
        let host = directory.deletingLastPathComponent()
        let hosted = host.deletingLastPathComponent()
        guard hosted.lastPathComponent == "hosted", hosted.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              !host.lastPathComponent.hasPrefix("."),
              directory.lastPathComponent.range(of: #"^[a-z_][a-z0-9_]*-[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.+-]+)?$"#, options: .regularExpression) != nil else { return nil }
        var metadata = stat()
        for part in [root, hosted, host, directory] {
            guard lstat(part.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { return nil }
        }
        let manifestURL = directory.appendingPathComponent("pubspec.yaml")
        var manifest = stat()
        let reason: BlockReason?
        if lstat(manifestURL.path, &manifest) != 0 || manifest.st_mode & S_IFMT != S_IFREG ||
            (try? Pubspec(at: manifestURL).matchesHostedDirectory(directory.lastPathComponent)) != true {
            reason = .invalidManifest
        } else {
            switch dependencies {
            case .known(let paths):
                let path = directory.resolvingSymlinksInPath().standardizedFileURL.path
                reason = paths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) ? .globalDependency : nil
            case .unresolved(let name):
                reason = .unresolvedActivation(name)
            }
        }
        return Self(root: root, directory: directory, device: metadata.st_dev, inode: metadata.st_ino, changed: metadata.st_ctimespec, blockReason: reason)
    }

    /// `dependencies` lets a batch read the global activations once instead of per package.
    /// `force` (full-cleanup mode) skips the protection checks but still verifies location and identity.
    func moveToTrash(in authorizedRoot: URL, dependencies: GlobalDependencies? = nil, force: Bool = false, trash: TrashOperation = systemTrash) throws {
        guard authorizedRoot.standardizedFileURL.path == root.standardizedFileURL.path,
              force || !protected,
              let current = Self.inspect(directory, in: authorizedRoot, dependencies: force ? .known([]) : dependencies ?? Self.globalDependencies(in: authorizedRoot)),
              force || !current.protected, current.device == device, current.inode == inode,
              current.changed.tv_sec == changed.tv_sec, current.changed.tv_nsec == changed.tv_nsec else {
            throw protected && !force ? CleanupSkip.protected : CleanupSkip.changed
        }
        try trash(directory)
    }
}
