import XCTest
@testable import FlutterCleaner

final class ScanRegressionTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    /// Stand-in for the user's Trash: tests never touch the real one.
    private var trashDir: URL!
    private var fakeTrash: TrashOperation {
        { [trashDir] url in try FileManager.default.moveItem(at: url, to: trashDir!.appendingPathComponent(UUID().uuidString)) }
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        trashDir = fm.temporaryDirectory.appendingPathComponent("trash-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
        try fm.removeItem(at: trashDir)
    }

    @discardableResult private func write(_ path: String, _ text: String) throws -> URL {
        let file = root.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
    private func scan(_ kind: RootKind) throws -> Report {
        try Scanner(progress: { _ in }).scan([ScanRoot(url: root, kind: kind)])
    }
    private func onlyPackage() throws -> PubPackage {
        let found = try scan(.pub).findings
        XCTAssertEqual(found.count, 1)
        return try XCTUnwrap(found.first?.package)
    }

    func testMismatchedIdentityAndRevalidationOnTrash() throws {
        let path = "hosted/pub.dev/example-1.0.0-beta.1/pubspec.yaml"
        try write(path, "name: example\nversion: '1.0.0-beta.1'")
        let snapshot = try onlyPackage()
        XCTAssertNil(snapshot.blockReason)
        for invalid in ["name: other\nversion: 1.0.0-beta.1", "name: example\nversion: 2.0.0", "name: ["] {
            try write(path, invalid)
            XCTAssertEqual(try onlyPackage().blockReason, .invalidManifest)
            XCTAssertThrowsError(try snapshot.moveToTrash(in: root))
            XCTAssertTrue(fm.fileExists(atPath: snapshot.directory.path))
        }
    }

    func testFinderMetadataAndGlobalActivation() throws {
        try write("hosted/pub.dev/shared-1.0.0/pubspec.yaml", "name: shared\nversion: 1.0.0")
        try write("global_packages/.DS_Store", "")
        let snapshot = try onlyPackage()
        XCTAssertNil(snapshot.blockReason)
        let config = "global_packages/cli/.dart_tool/package_config.json"
        try write(config, #"{"configVersion":2,"packages":[{"rootUri":"../../../hosted/pub.dev/shared-1.0.0"}]}"#)
        XCTAssertEqual(try onlyPackage().blockReason, .globalDependency)
        XCTAssertThrowsError(try snapshot.moveToTrash(in: root))
        try write(config, "{}")
        XCTAssertEqual(try onlyPackage().blockReason, .unresolvedActivation("cli"))
        XCTAssertThrowsError(try snapshot.moveToTrash(in: root))
    }

    func testStructuredDependenciesAndStoreBoundaries() throws {
        let flutter = "dependencies: {flutter: {sdk: flutter}}"
        try write("apps/example/pubspec.yaml", flutter)
        try write("apps/with_tests/pubspec.yaml", "dev_dependencies:\n  flutter_test:\n    sdk: flutter")
        try write("plain/pubspec.yaml", "description: |\n  sdk: flutter")
        try write(".pub-cache/hosted/pub.dev/one-1.0.0/pubspec.yaml", flutter)
        try write("custom/hosted/pub.dev/two-2.0.0/pubspec.yaml", flutter)
        try write("flutter/bin/flutter", "")
        try write("flutter/packages/flutter_tools/pubspec.yaml", flutter)
        try write("flutter/examples/nested/pubspec.yaml", flutter)
        let found = try scan(.projects)
        XCTAssertEqual(Set(found.projects.map(\.lastPathComponent)), ["example", "with_tests"])
        XCTAssertEqual(found.issueCount, 0)
    }

    @MainActor func testRecountAfterMovingOneOfTwoLinkedPackages() async throws {
        let a = try write("hosted/pub.dev/alpha-1.0.0/pubspec.yaml", "name: alpha\nversion: 1.0.0").deletingLastPathComponent()
        let b = try write("hosted/pub.dev/beta-1.0.0/pubspec.yaml", "name: beta\nversion: 1.0.0").deletingLastPathComponent()
        let data = a.appendingPathComponent("data")
        try Data(repeating: 3, count: 65536).write(to: data)
        try fm.linkItem(at: data, to: b.appendingPathComponent("data"))
        let before = try scan(.pub)
        let charged = try XCTUnwrap(before.findings.first)
        let staleTotal = before.pubBytes - charged.bytes
        let suite = "FlutterCleanerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmark = try root.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let location = Location(id: UUID(), path: root.path, kind: .pub, bookmark: bookmark)
        defaults.set(try JSONEncoder().encode([location]), forKey: "scanLocations.v1")
        let model = ScanModel(defaults: defaults)
        model.report = before
        model.trash([charged]) { package, _ in
            try self.fm.moveItem(at: package.directory, to: self.root.appendingPathComponent("moved"))
        }
        XCTAssertNil(model.error)
        let deadline = ContinuousClock.now + .seconds(5)
        while (model.running || model.refreshing) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.running)
        let after = try XCTUnwrap(model.report)
        XCTAssertGreaterThan(after.pubBytes, staleTotal)
        XCTAssertEqual(after.findings.count, 1)
    }
}

extension ScanRegressionTests {
    @MainActor func testMixedBatchRefreshesAfterPartialSuccess() async throws {
        for name in ["alpha", "beta"] {
            try write("hosted/pub.dev/\(name)-1.0.0/pubspec.yaml", "name: \(name)\nversion: 1.0.0")
        }
        let suite = "FlutterCleanerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmark = try root.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let location = Location(id: UUID(), path: root.path, kind: .pub, bookmark: bookmark)
        defaults.set(try JSONEncoder().encode([location]), forKey: "scanLocations.v1")
        let model = ScanModel(defaults: defaults)
        model.requestWriteAccess = { _ in nil }
        let before = try scan(.pub)
        model.report = before
        model.trash(before.findings) { package, _ in
            if package.directory.lastPathComponent == "alpha-1.0.0" { throw CocoaError(.fileWriteNoPermission) }
            try self.fm.moveItem(at: package.directory, to: self.root.appendingPathComponent("moved"))
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while model.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.report?.findings.map(\.name), ["alpha-1.0.0"])
        XCTAssertEqual(model.lastCleanup?.skipped.map(\.name), ["alpha-1.0.0"])
        XCTAssertEqual(model.lastCleanup?.moved.map(\.name), ["beta-1.0.0"])
        XCTAssertEqual(model.history.sessions.count, 1)
    }
}

import SwiftUI

extension ScanRegressionTests {
    @MainActor func testPolishResultsPreview() throws {
        let project = root.appendingPathComponent("sklep")
        var report = Report()
        report.elapsed = 0.72
        report.projects = [project]
        report.findings = [
            Finding(url: project.appendingPathComponent("build"), kind: .projects, name: "sklep / build", bytes: 4800000000),
            Finding(url: root.appendingPathComponent("pub"), kind: .pub, name: "analyzer-9.0.0", bytes: 58000000),
            Finding(url: root.appendingPathComponent("flutter"), kind: .fvm, name: "3.29.3", bytes: 3200000000)
        ]
        let view = ScanResultsView(report: report, language: "pl", rescan: {}, trash: { _, _ in })
            .frame(width: 740, height: 360)
            .environment(\.locale, Locale(identifier: "pl"))
            .environment(\.colorScheme, .dark)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "wyniki-skanu"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension ScanRegressionTests {
    func testBuildCleanupRequiresFlutterManifestAndOutputMarker() throws {
        let project = try write("app/pubspec.yaml", "name: shop\ndependencies: {flutter: {sdk: flutter}}").deletingLastPathComponent()
        let build = try write("app/build/personal.txt", "keep").deletingLastPathComponent()
        XCTAssertNil(ProjectBuild.inspect(build))
        try write("app/build/web/flutter_bootstrap.js", "generated")
        let candidate = try XCTUnwrap(ProjectBuild.inspect(build))
        XCTAssertThrowsError(try candidate.moveToTrash(in: fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        try write("app/build/pubspec.yaml", "name: nested")
        XCTAssertThrowsError(try candidate.moveToTrash(in: project))
        XCTAssertTrue(fm.fileExists(atPath: build.path))
    }
}

extension ScanRegressionTests {
    private func install(_ manager: RootKind, _ name: String) throws -> URL {
        let base = manager.rawValue + "/" + manager.storeSuffix + "/" + name
        let sdk = manager == .puro ? base + "/flutter" : base
        try write(sdk + "/packages/flutter/pubspec.yaml", "name: flutter")
        try write(sdk + "/bin/flutter", "#!/bin/sh")
        return root.appendingPathComponent(base)
    }

    func testManagerPinsAndMonorepoProjects() throws {
        let managers: [RootKind] = [.fvm, .puro, .asdf, .mise]
        for kind in managers {
            _ = try install(kind, "3.29.3")
            _ = try install(kind, "3.10.0")
        }
        for n in 0..<30 {
            try write("apps/repo/app-\(n)/pubspec.yaml", "dependencies: {flutter: {sdk: flutter}}")
        }
        try write("apps/repo/.fvmrc", #"{"flutter":"3.29.3"}"#)
        try write("apps/repo/.tool-versions", "flutter 3.29.3")
        try write("apps/repo/.puro.json", #"{"env":"3.29.3"}"#)
        try write("apps/repo/mise.toml", "[tools]\nflutter = \"3.10.0\"")
        let roots = managers.map { ScanRoot(url: root.appendingPathComponent($0.rawValue), kind: $0) }
            + [ScanRoot(url: root.appendingPathComponent("apps"), kind: .projects)]
        // An empty home folder: no global asdf/mise version is set.
        let findings = try Scanner(home: root.appendingPathComponent("home")) { _ in }.scan(roots).findings
        XCTAssertEqual(findings.count, 8)
        for finding in findings {
            let used = finding.name == "3.29.3" || finding.kind == .mise
            XCTAssertEqual(try XCTUnwrap(finding.sdk).projects.count, used ? 30 : 0)
            XCTAssertEqual(finding.selectable, !used)
        }
    }

    func testSDKRevalidationProtectsNewPinAliasAndPartialScope() throws {
        let directory = try install(.fvm, "3.29.3")
        let store = ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm)
        try write("app/pubspec.yaml", "dependencies: {flutter: {sdk: flutter}}")
        let projects = ScanRoot(url: root.appendingPathComponent("app"), kind: .projects)
        func snapshot(_ roots: [ScanRoot]) throws -> FlutterSDK {
            try XCTUnwrap(Scanner { _ in }.scan(roots, verifySDKsOnly: true).findings.first?.sdk)
        }
        XCTAssertFalse(try snapshot([store]).selectable)
        let old = try snapshot([store, projects])
        XCTAssertTrue(old.selectable)
        try write("app/.fvmrc", #"{"flutter":"3.29.3"}"#)
        let fresh = try snapshot([store, projects])
        XCTAssertThrowsError(try old.moveToTrash(approved: old.store, verified: fresh))
        try fm.createSymbolicLink(at: store.url.appendingPathComponent("default"), withDestinationURL: directory)
        XCTAssertThrowsError(try old.moveToTrash(approved: old.store, verified: old))
        XCTAssertTrue(fm.fileExists(atPath: directory.path))
    }
}

extension ScanRegressionTests {
    func testSDKPathReferencesAndNestedOverrides() throws {
        let old = try install(.fvm, "3.29.3")
        _ = try install(.fvm, "3.30.0")
        let sdkPackage = old.appendingPathComponent("packages/flutter")
        let config = ["packages": [["name": "flutter", "rootUri": sdkPackage.absoluteString]]]
        try write("repo/.fvmrc", #"{"flutter":"3.29.3"}"#)
        try write("repo/mobile/.fvmrc", #"{"flutter":"3.30.0"}"#)
        for name in ["mobile", "desktop"] {
            try write("repo/" + name + "/pubspec.yaml", "dependencies: {flutter: {sdk: flutter}}")
        }
        let roots = [ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm),
                     ScanRoot(url: root.appendingPathComponent("repo"), kind: .projects)]
        func users() throws -> [String] {
            let report = try Scanner { _ in }.scan(roots)
            return try XCTUnwrap(report.findings.first { $0.name == "3.29.3" }?.sdk).projects.map(\.lastPathComponent)
        }
        XCTAssertEqual(try users(), ["desktop"])
        try write("repo/mobile/.dart_tool/package_config.json",
                  String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self))
        XCTAssertEqual(try users(), ["desktop", "mobile"])
    }
}

extension ScanRegressionTests {
    func testDartToolIsCleanableOnlyWithGeneratedMarkers() throws {
        try write("app/pubspec.yaml", "name: shop\ndependencies: {flutter: {sdk: flutter}}")
        let tool = try write("app/.dart_tool/notes.txt", "keep").deletingLastPathComponent()
        XCTAssertNil(ProjectBuild.inspect(tool))
        try write("app/.dart_tool/package_config.json", #"{"configVersion":2,"packages":[]}"#)
        let candidate = try XCTUnwrap(ProjectBuild.inspect(tool))
        XCTAssertTrue(candidate.isDartTool)
        let report = try scan(.projects)
        let finding = try XCTUnwrap(report.findings.first { $0.url.lastPathComponent == ".dart_tool" })
        XCTAssertTrue(finding.selectable)
        XCTAssertEqual(finding.category, .dartTool)
        XCTAssertEqual(report.reclaimableBytes, finding.bytes)
        try candidate.moveToTrash(in: root, trash: fakeTrash)
        XCTAssertFalse(fm.fileExists(atPath: tool.path))
    }

    func testPuroDefaultEnvironmentIsProtected() throws {
        _ = try install(.puro, "stable")
        _ = try install(.puro, "beta")
        _ = try install(.puro, "old")
        try write("Puro/prefs.json", #"{"defaultEnvironment":"beta"}"#)
        let found = try Scanner(progress: { _ in }).scan([ScanRoot(url: root.appendingPathComponent("Puro"), kind: .puro), ScanRoot(url: root.appendingPathComponent("apps"), kind: .projects)])
        let byName = Dictionary(uniqueKeysWithValues: found.findings.compactMap { f in f.sdk.map { (f.name, $0) } })
        XCTAssertEqual(byName["beta"]?.aliases, ["default"])
        XCTAssertTrue(byName["stable"]?.aliases.isEmpty == true)
    }

    func testPolishPluralsAndLocalizedButton() {
        let pl = L10n(language: "pl"), en = L10n(language: "en")
        XCTAssertEqual(pl.folders(1), "1 katalog")
        XCTAssertEqual(pl.folders(3), "3 katalogi")
        XCTAssertEqual(pl.folders(5), "5 katalogów")
        XCTAssertEqual(pl.folders(12), "12 katalogów")
        XCTAssertEqual(pl.folders(22), "22 katalogi")
        XCTAssertEqual(pl.apps(30), "30 aplikacji")
        XCTAssertEqual(en.folders(1), "1 folder")
        XCTAssertEqual(en.apps(30), "30 apps")
    }

    @MainActor func testHistoryCountsOnlyMovedItemsOnce() throws {
        let suite = "FlutterCleanerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HistoryStore(defaults: defaults)
        var session = CleanupSession()
        session.moved = [.init(name: "a", path: "/a", bytes: 1_000, category: .build)]
        session.skipped = [.init(name: "b", path: "/b", reason: "changed")]
        store.add(session)
        store.add(session)
        store.add(CleanupSession())
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.totalBytes, 1_000)
        XCTAssertEqual(HistoryStore(defaults: defaults).totalBytes, 1_000)
        XCTAssertEqual(store.monthly(3).last?.bytes, 1_000)
    }
}

extension ScanRegressionTests {
    func testFullCleanupUnlocksRegenerableItemsButKeepsIdentityChecks() throws {
        // Build folder without Flutter markers: locked by default, movable only when forced.
        try write("apps/app/pubspec.yaml", "name: shop\ndependencies: {flutter: {sdk: flutter}}")
        let build = try write("apps/app/build/leftover.txt", "old").deletingLastPathComponent()
        let directory = try install(.fvm, "3.29.3")
        try write("apps/app/.fvmrc", #"{"flutter":"3.29.3"}"#)
        let roots = [ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm),
                     ScanRoot(url: root.appendingPathComponent("apps"), kind: .projects)]
        let report = try Scanner { _ in }.scan(roots)
        let buildFinding = try XCTUnwrap(report.findings.first { $0.url.lastPathComponent == "build" })
        let sdkFinding = try XCTUnwrap(report.findings.first { $0.sdk != nil })
        for finding in [buildFinding, sdkFinding] {
            XCTAssertFalse(finding.selectable)
            XCTAssertTrue(finding.forcedOnly)
        }
        XCTAssertEqual(report.reclaimable(force: true), report.reclaimable(force: false) + buildFinding.bytes + sdkFinding.bytes)

        let candidate = try XCTUnwrap(buildFinding.build)
        let projects = root.appendingPathComponent("apps")
        XCTAssertThrowsError(try candidate.moveToTrash(in: projects))
        XCTAssertThrowsError(try candidate.moveToTrash(in: fm.temporaryDirectory.appendingPathComponent(UUID().uuidString), force: true))
        try candidate.moveToTrash(in: projects, force: true, trash: fakeTrash)
        XCTAssertFalse(fm.fileExists(atPath: build.path))

        let sdk = try XCTUnwrap(sdkFinding.sdk)
        XCTAssertThrowsError(try sdk.forceMoveToTrash(approved: root))
        try sdk.forceMoveToTrash(approved: sdk.store, trash: fakeTrash)
        XCTAssertFalse(fm.fileExists(atPath: directory.path))
    }

    func testFullCleanupMovesProtectedPubPackage() throws {
        let manifest = try write("hosted/pub.dev/broken-1.0.0/pubspec.yaml", "name: other\nversion: 2.0.0")
        let package = try onlyPackage()
        XCTAssertEqual(package.blockReason, .invalidManifest)
        XCTAssertThrowsError(try package.moveToTrash(in: root))
        try package.moveToTrash(in: root, force: true, trash: fakeTrash)
        XCTAssertFalse(fm.fileExists(atPath: manifest.deletingLastPathComponent().path))
    }
}

// MARK: - Review fixes

/// Thread-safe counter for closures that run on cleanup worker threads.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult func increment() -> Int { lock.withLock { count += 1; return count } }
}

/// Suspends a scan until the test opens it, so overlapping refreshes happen in a fixed order.
private actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

extension ScanRegressionTests {
    private var cancelled: String { CleanupSkip.cancelled.rawValue }

    @MainActor private func model(_ locations: [(RootKind, URL)], writable: Bool? = true) throws -> ScanModel {
        let suite = "FlutterCleanerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let saved = try locations.map { kind, url in
            Location(id: UUID(), path: url.path, kind: kind,
                     bookmark: try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
                     writable: writable)
        }
        defaults.set(try JSONEncoder().encode(saved), forKey: "scanLocations.v1")
        let model = ScanModel(defaults: defaults)
        model.trashItem = fakeTrash
        model.requestWriteAccess = { _ in nil }
        return model
    }
    @MainActor private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "timed out")
    }
    private func packages(_ names: [String]) throws {
        for name in names { try write("hosted/pub.dev/\(name)-1.0.0/pubspec.yaml", "name: \(name)\nversion: 1.0.0") }
    }

    // Fix 1: Cancel ends the whole cleanup.

    @MainActor func testCancelDuringSDKVerificationMovesNothing() async throws {
        let sdkDir = try install(.fvm, "3.10.0")
        try packages(["alpha"])
        let code = root.appendingPathComponent("code")
        try fm.createDirectory(at: code, withIntermediateDirectories: true)
        let fvm = root.appendingPathComponent("FVM")
        let model = try model([(.pub, root), (.fvm, fvm), (.projects, code)])
        let report = try Scanner { _ in }.scan([ScanRoot(url: root, kind: .pub), ScanRoot(url: fvm, kind: .fvm), ScanRoot(url: code, kind: .projects)])
        XCTAssertEqual(report.findings.filter(\.selectable).count, 2)
        model.report = report
        var phases: [ScanModel.CleanupPhase] = []
        model.onCleanupPhase = { phase in phases.append(phase); model.cancel() }
        model.trash(report.findings)
        try await waitUntil { !model.running }
        XCTAssertEqual(phases, [.verifyingSDKs])
        XCTAssertEqual(model.lastCleanup?.moved.count, 0)
        XCTAssertEqual(Set(model.lastCleanup?.skipped.map(\.reason) ?? []), [cancelled])
        XCTAssertTrue(fm.fileExists(atPath: sdkDir.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("hosted/pub.dev/alpha-1.0.0").path))
    }

    @MainActor func testCancelDuringAccessPromptSkipsRetry() async throws {
        try packages(["alpha"])
        let model = try model([(.pub, root)], writable: nil)
        let attempts = Counter()
        model.requestWriteAccess = { [root] _ in model.cancel(); return root }
        let before = try scan(.pub)
        model.report = before
        model.trash(before.findings) { _, _ in
            attempts.increment()
            throw CocoaError(.fileWriteNoPermission)
        }
        try await waitUntil { !model.running }
        XCTAssertEqual(attempts.value, 1, "the retry must not run after Cancel")
        XCTAssertEqual(model.lastCleanup?.skipped.map(\.reason), [cancelled])
    }

    @MainActor func testCancelDuringMoveStopsRemainingItems() async throws {
        try packages(["alpha", "beta", "gamma"])
        let model = try model([(.pub, root)])
        let attempts = Counter()
        let before = try scan(.pub)
        model.report = before
        model.trash(before.findings) { package, _ in
            attempts.increment()
            DispatchQueue.main.sync { MainActor.assumeIsolated { model.cancel() } }
            try FileManager.default.removeItem(at: package.directory)
        }
        try await waitUntil { !model.running }
        XCTAssertEqual(attempts.value, 1)
        XCTAssertEqual(model.lastCleanup?.moved.count, 1)
        XCTAssertEqual(model.lastCleanup?.skipped.map(\.reason), [cancelled, cancelled])
    }

    // Fix 2: re-sharing keeps the location scope.

    @MainActor func testRegrantRejectsSubfolder() throws {
        let sub = root.appendingPathComponent("app_a")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let model = try model([(.projects, root)], writable: nil)
        let location = try XCTUnwrap(model.locations.first)
        XCTAssertNil(model.applyRegrant(location, url: sub))
        XCTAssertEqual(model.locations.first?.path, root.path)
        XCTAssertNotEqual(model.locations.first?.writable, true)
        XCTAssertNotNil(model.error)
    }

    @MainActor func testRegrantAcceptsSameFolder() throws {
        let model = try model([(.projects, root)], writable: nil)
        let location = try XCTUnwrap(model.locations.first)
        XCTAssertNotNil(model.applyRegrant(location, url: root))
        XCTAssertEqual(model.locations.first?.path, root.path)
        XCTAssertEqual(model.locations.first?.writable, true)
    }

    // Fix 3: pure Dart packages pin SDKs too.

    func testPureDartPackagePinProtectsSDK() throws {
        _ = try install(.fvm, "3.16.0")
        try write("code/cli/pubspec.yaml", "name: cli\nenvironment: {sdk: ^3.2.0}")
        try write("code/cli/.fvmrc", #"{"flutter":"3.16.0"}"#)
        let report = try Scanner { _ in }.scan([ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm),
                                               ScanRoot(url: root.appendingPathComponent("code"), kind: .projects)])
        XCTAssertTrue(report.projects.isEmpty, "a Dart package is not listed as a Flutter project")
        let sdk = try XCTUnwrap(report.findings.first?.sdk)
        XCTAssertEqual(sdk.projects.map(\.lastPathComponent), ["cli"])
        XCTAssertFalse(sdk.selectable)
    }

    // Fix 4: nested project roots.

    func testNestedProjectRootsStillReadPinsBetweenThem() throws {
        _ = try install(.fvm, "3.19.0")
        try write("code/acme/.fvmrc", #"{"flutter":"3.19.0"}"#)
        try write("code/acme/apps/shop/pubspec.yaml", "dependencies: {flutter: {sdk: flutter}}")
        let report = try Scanner { _ in }.scan([ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm),
                                               ScanRoot(url: root.appendingPathComponent("code/acme/apps"), kind: .projects),
                                               ScanRoot(url: root.appendingPathComponent("code"), kind: .projects)])
        let sdk = try XCTUnwrap(report.findings.first { $0.sdk != nil }?.sdk)
        XCTAssertEqual(sdk.projects.map(\.lastPathComponent), ["shop"])
        XCTAssertFalse(sdk.selectable)
    }

    // Fix 5 and 7: asdf/mise global versions; mise runtime symlinks.

    private func globalSDKs(_ kind: RootKind, home: URL?) throws -> [String: FlutterSDK] {
        try fm.createDirectory(at: root.appendingPathComponent("code"), withIntermediateDirectories: true)
        let findings = try Scanner(home: home) { _ in }.scan([ScanRoot(url: root.appendingPathComponent(kind.rawValue), kind: kind),
                                                              ScanRoot(url: root.appendingPathComponent("code"), kind: .projects)]).findings
        return Dictionary(uniqueKeysWithValues: findings.compactMap { f in f.sdk.map { (f.name, $0) } })
    }
    private var home: URL { root.appendingPathComponent("home") }

    func testAsdfGlobalVersionIsProtected() throws {
        _ = try install(.asdf, "3.10.0")
        _ = try install(.asdf, "3.29.3")
        try write("home/.tool-versions", "flutter 3.10.0\n")
        let sdks = try globalSDKs(.asdf, home: home)
        XCTAssertEqual(sdks["3.10.0"]?.aliases, ["global"])
        XCTAssertEqual(sdks["3.29.3"]?.selectable, true)
    }

    func testMiseGlobalVersionIsProtected() throws {
        _ = try install(.mise, "3.10.0")
        _ = try install(.mise, "3.29.3")
        try write("home/.config/mise/config.toml", "[tools]\nflutter = \"3.29.3\"\n")
        let sdks = try globalSDKs(.mise, home: home)
        XCTAssertEqual(sdks["3.29.3"]?.aliases, ["global"])
        XCTAssertEqual(sdks["3.10.0"]?.selectable, true)
    }

    func testMiseRuntimeSymlinksAreNotAGlobalSelection() throws {
        let latest = try install(.mise, "3.24.5-stable")
        for link in ["latest", "3", "3.24"] {
            try fm.createSymbolicLink(at: latest.deletingLastPathComponent().appendingPathComponent(link), withDestinationURL: latest)
        }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let sdk = try XCTUnwrap(try globalSDKs(.mise, home: home)["3.24.5-stable"])
        XCTAssertEqual(sdk.aliases, [])
        XCTAssertTrue(sdk.selectable)
    }

    func testUnreadableGlobalConfigKeepsSDKsProtected() throws {
        _ = try install(.asdf, "3.10.0")
        let config = try write("home/.tool-versions", "flutter 3.29.3\n")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: config.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path) }
        let sdk = try XCTUnwrap(try globalSDKs(.asdf, home: home)["3.10.0"])
        XCTAssertTrue(sdk.globalUnchecked)
        XCTAssertFalse(sdk.selectable)
    }

    func testNoHomeAccessKeepsSDKsProtected() throws {
        _ = try install(.mise, "3.10.0")
        let sdk = try XCTUnwrap(try globalSDKs(.mise, home: nil)["3.10.0"])
        XCTAssertTrue(sdk.globalUnchecked)
        XCTAssertFalse(sdk.selectable)
    }

    // Fix 6: measurement errors only affect sizes.

    func testUnreadableFileInBuildDoesNotBlockSDKs() throws {
        _ = try install(.fvm, "3.10.0")
        try write("code/app/pubspec.yaml", "dependencies: {flutter: {sdk: flutter}}")
        try write("code/app/build/web/flutter.js", "")
        let locked = try write("code/app/build/secret/file", "x").deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let report = try Scanner { _ in }.scan([ScanRoot(url: root.appendingPathComponent("FVM"), kind: .fvm),
                                               ScanRoot(url: root.appendingPathComponent("code"), kind: .projects)])
        XCTAssertGreaterThan(report.issueCount, 0, "the partial scan is still reported")
        XCTAssertEqual(report.referenceIssueCount, 0)
        XCTAssertEqual(report.findings.first { $0.sdk != nil }?.selectable, true)
    }

    // Fix 8: a cleanup during a running size refresh still gets a fresh refresh.

    @MainActor func testCleanupDuringRefreshRestartsRefresh() async throws {
        try packages(["alpha", "beta"])
        let model = try model([(.pub, root)])
        model.report = try scan(.pub)
        let gate = Gate()
        let scans = Counter()
        model.scanGate = { _ in if scans.increment() == 1 { await gate.wait() } }
        model.start(quiet: true)
        XCTAssertTrue(model.refreshing)
        try packages(["gamma"])
        let alpha = try XCTUnwrap(model.report?.findings.first { $0.name == "alpha-1.0.0" })
        model.trash([alpha])
        try await waitUntil { !model.running && !model.refreshing }
        await gate.release()
        XCTAssertEqual(scans.value, 2, "the stale refresh is replaced, not skipped")
        XCTAssertEqual(Set(model.report?.findings.map(\.name) ?? []), ["beta-1.0.0", "gamma-1.0.0"])
    }

    // Fix 9: the retry keeps the real reason.

    @MainActor func testRetryKeepsRealSkipReason() async throws {
        try packages(["alpha"])
        let model = try model([(.pub, root)], writable: nil)
        model.requestWriteAccess = { [root] _ in root }
        let attempts = Counter()
        let before = try scan(.pub)
        model.report = before
        model.trash(before.findings) { _, _ in
            if attempts.increment() == 1 { throw CocoaError(.fileWriteNoPermission) }
            throw CleanupSkip.changed
        }
        try await waitUntil { !model.running }
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(model.lastCleanup?.skipped.map(\.reason), [CleanupSkip.changed.rawValue])
    }

    // Fix 10: SDKs move only from the store the user authorized.

    @MainActor func testSDKOutsideAuthorizedStoreIsRejected() async throws {
        _ = try install(.fvm, "3.29.3")
        let nested = try write("FVM/nested/versions/3.10.0/bin/flutter", "#!/bin/sh").deletingLastPathComponent().deletingLastPathComponent()
        try write("FVM/nested/versions/3.10.0/packages/flutter/pubspec.yaml", "name: flutter")
        let report = try Scanner { _ in }.scan([ScanRoot(url: root.appendingPathComponent("FVM/nested"), kind: .fvm)])
        let finding = try XCTUnwrap(report.findings.first)
        let model = try model([(.fvm, root.appendingPathComponent("FVM"))])
        model.report = report
        model.trash([finding], force: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.lastCleanup?.skipped.map(\.reason), [CleanupSkip.protected.rawValue])
        XCTAssertTrue(fm.fileExists(atPath: nested.path))
    }

    @MainActor func testSDKInAuthorizedStoreIsMoved() async throws {
        let directory = try install(.fvm, "3.10.0")
        let store = root.appendingPathComponent("FVM")
        let report = try Scanner { _ in }.scan([ScanRoot(url: store, kind: .fvm)])
        let model = try model([(.fvm, store)])
        model.report = report
        model.trash(report.findings, force: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.lastCleanup?.moved.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: directory.path))
    }

    // Permanent deletion is the default; the Trash is opt-in.

    func testSystemDeleteRemovesFolderWithoutLeftovers() throws {
        let file = try write("project/build/app/outputs/flutter-apk/app.apk", "apk")
        let build = root.appendingPathComponent("project/build")
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        try systemDelete(build)
        XCTAssertFalse(fm.fileExists(atPath: build.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("project").path), [])
    }

    @MainActor func testCleanupDeletesPermanentlyByDefault() async throws {
        let directory = try install(.fvm, "3.10.0")
        let store = root.appendingPathComponent("FVM")
        let report = try Scanner { _ in }.scan([ScanRoot(url: store, kind: .fvm)])
        let model = try model([(.fvm, store)])
        XCTAssertFalse(model.usesTrash)
        model.trashItem = nil
        model.report = report
        model.trash(report.findings, force: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.lastCleanup?.moved.count, 1)
        XCTAssertEqual(model.lastCleanup?.trashed, false)
        XCTAssertEqual(model.history.lastSession?.wentToTrash, false)
        XCTAssertFalse(fm.fileExists(atPath: directory.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trashDir.path), [], "nothing should go to the Trash")
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path).contains { $0.hasPrefix(".flutter-cleaner-deleting-") })
    }

    func testOldSessionsWithoutModeCountAsTrash() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":0,"moved":[],"skipped":[],"volumes":[]}"#
        let session = try JSONDecoder().decode(CleanupSession.self, from: Data(json.utf8))
        XCTAssertTrue(session.wentToTrash)
    }
}
