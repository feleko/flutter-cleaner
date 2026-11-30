import XCTest
import SwiftUI
import StoreKitTest
@testable import FlutterCleaner

/// Renders Mac App Store screenshots (2880×1800) from sample data only: no real paths, projects or history.
/// Run: xcodebuild test -only-testing:FlutterCleanerTests/StoreScreenshots, then export the xcresult attachments.
final class StoreScreenshots: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/dev/code")
    private let gb: Int64 = 1_000_000_000
    private let mb: Int64 = 1_000_000

    // MARK: Sample data

    private func build(_ project: String, _ name: String, _ bytes: Int64) -> Finding {
        let url = home.appendingPathComponent(project).appendingPathComponent(name)
        return Finding(url: url, kind: .projects, name: project + " / " + name, bytes: bytes,
                       build: ProjectBuild(directory: url, device: 1, inode: 1, changed: timespec()))
    }
    private func sdk(_ version: String, _ bytes: Int64, users: [String] = [], global: Bool = false) -> Finding {
        let url = URL(fileURLWithPath: "/Users/dev/fvm/versions/" + version)
        var value = FlutterSDK(directory: url, kind: .fvm, device: 1, inode: 1, changed: timespec(), version: version)
        value.projects = users.map { home.appendingPathComponent($0) }
        if global { value.aliases = ["default"] }
        return Finding(url: url, kind: .fvm, name: version, bytes: bytes, sdk: value)
    }
    private func package(_ name: String, _ bytes: Int64) -> Finding {
        let root = URL(fileURLWithPath: "/Users/dev/.pub-cache")
        let url = root.appendingPathComponent("hosted/pub.dev/" + name)
        return Finding(url: url, kind: .pub, name: name, bytes: bytes,
                       package: PubPackage(root: root, directory: url, device: 1, inode: 1, changed: timespec(), blockReason: nil))
    }

    private var report: Report {
        var r = Report()
        let projects: [(String, Int64, Int64)] = [
            ("shop_app", 6_400, 410), ("fitness_tracker", 4_900, 380), ("weather_app", 3_100, 290),
            ("chat_client", 2_700, 350), ("recipe_book", 1_800, 220), ("travel_planner", 1_200, 260),
            ("admin_dashboard", 950, 180), ("portfolio_web", 420, 120)
        ]
        r.projects = projects.map { home.appendingPathComponent($0.0) }
        r.findings = projects.flatMap { [build($0.0, "build", $0.1 * mb), build($0.0, ".dart_tool", $0.2 * mb)] }
        r.findings += [
            sdk("3.29.3", 2_900 * mb, users: ["shop_app", "fitness_tracker", "weather_app", "chat_client"]),
            sdk("3.32.0", 3_100 * mb, global: true),
            sdk("3.19.6", 2_700 * mb), sdk("3.16.9", 2_600 * mb), sdk("3.10.6", 2_400 * mb)
        ]
        r.findings += [("analyzer-6.4.1", 61), ("firebase_core-2.24.2", 38), ("build_runner-2.4.8", 24),
                       ("flutter_bloc-8.1.3", 12), ("dio-5.4.0", 9), ("intl-0.18.1", 7)].map { package($0.0, $0.1 * mb) }
        r.findings.sort { $0.bytes > $1.bytes }
        r.elapsed = 3.4
        r.locationCount = 3
        r.finished = Date()
        return r
    }

    private func session(_ monthsAgo: Int, _ items: [(String, Int64, FlutterCleaner.Category)]) -> CleanupSession {
        var s = CleanupSession()
        s.trashed = false
        s.date = Calendar.current.date(byAdding: .day, value: -monthsAgo * 30 - 3, to: Date()) ?? Date()
        s.moved = items.map { .init(name: $0.0, path: "/Users/dev/code/" + $0.0, bytes: $0.1, category: $0.2) }
        return s
    }
    @MainActor private func history(_ defaults: UserDefaults) -> HistoryStore {
        let store = HistoryStore(defaults: defaults)
        let sessions = [
            session(5, [("shop_app / build", 5_200 * mb, .build), ("3.7.12", 2_300 * mb, .sdk)]),
            session(4, [("weather_app / build", 2_900 * mb, .build), ("chat_client / build", 2_100 * mb, .build)]),
            session(3, [("3.13.9", 2_500 * mb, .sdk), ("3.10.6", 2_400 * mb, .sdk), ("pub packages", 1_300 * mb, .pub)]),
            session(2, [("fitness_tracker / build", 4_400 * mb, .build)]),
            session(1, [("3.16.9", 2_600 * mb, .sdk), ("recipe_book / build", 1_700 * mb, .build), ("admin_dashboard / .dart_tool", 180 * mb, .dartTool)]),
            session(0, [("shop_app / build", 6_100 * mb, .build), ("3.19.6", 2_700 * mb, .sdk), ("travel_planner / build", 1_150 * mb, .build)])
        ]
        sessions.forEach(store.add)
        return store
    }
    private var lastCleanup: CleanupSession {
        var s = session(0, [("shop_app / build", 6_400 * mb, .build), ("fitness_tracker / build", 4_900 * mb, .build),
                            ("3.19.6", 2_700 * mb, .sdk), ("3.16.9", 2_600 * mb, .sdk), ("weather_app / build", 3_100 * mb, .build),
                            ("chat_client / .dart_tool", 350 * mb, .dartTool), ("analyzer-6.4.1", 61 * mb, .pub)])
        s.volumes = [.init(name: "Macintosh HD", freeBefore: 38 * gb, freeAfter: 58 * gb + 100 * mb)]
        return s
    }

    // MARK: Rendering

    @MainActor private func image<V: View>(_ view: V, size: CGSize, dark: Bool, wait: TimeInterval = 0.8) throws -> NSImage {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(wait))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        window.orderOut(nil)
        let result = NSImage(size: size)
        result.addRepresentation(bitmap)
        return result
    }

    @MainActor private func save(_ name: String, headline: String, sub: String, dark: Bool, @ViewBuilder app: () -> some View) throws {
        let appSize = CGSize(width: 1180, height: 700)
        let shot = try image(app().background(Color(nsColor: .windowBackgroundColor)), size: appSize, dark: dark)
        let frame = ZStack {
            Palette.heroGradient
            VStack(spacing: 14) {
                Text(headline).font(.system(size: 54, weight: .bold, design: .rounded))
                Text(sub).font(.system(size: 24, weight: .medium)).opacity(0.85)
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.79, blue: 0.25)], id: \.self) {
                            Circle().fill($0).frame(width: 13, height: 13)
                        }
                        Spacer()
                        Text("Flutter Cleaner").font(.system(size: 13, weight: .semibold)).foregroundStyle(dark ? .white.opacity(0.7) : .black.opacity(0.6))
                        Spacer().frame(width: 60)
                        Spacer()
                    }
                    .padding(.horizontal, 16).frame(width: appSize.width, height: 34)
                    .background(dark ? Color(white: 0.17) : Color(white: 0.93))
                    Image(nsImage: shot).resizable().frame(width: appSize.width, height: appSize.height)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.black.opacity(0.25), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 30, y: 18)
                .padding(.top, 24)
            }
            .foregroundStyle(.white)
            .padding(.top, 40)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        let final = try image(frame, size: CGSize(width: 1440, height: 900), dark: dark)
        let rep = try XCTUnwrap(final.representations.first as? NSBitmapImageRep)
        let attachment = XCTAttachment(data: try XCTUnwrap(rep.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testRenderStoreScreenshots() throws {
        for language in ["en", "pl"] {
            let l = L10n(language: language)
            let suite = "Screens." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(language, forKey: "language")
            defaults.set(ReminderInterval.weekly.rawValue, forKey: "reminder")
            let store = history(defaults)
            let model = ScanModel(defaults: defaults, history: store)
            model.report = report

            try save("\(language)-1-results",
                     headline: l("See what Flutter left on your disk", "Zobacz, co Flutter zostawił na dysku"),
                     sub: l("Builds, .dart_tool, pub packages and SDK versions in one place", "Buildy, .dart_tool, pakiety pub i wersje SDK w jednym miejscu"),
                     dark: false) {
                ContentView(model: model).defaultAppStorage(defaults).environment(\.locale, l.locale)
                    .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true))
            }
            try save("\(language)-2-cleanup",
                     headline: l("Reclaim gigabytes in one click", "Odzyskaj gigabajty jednym kliknięciem"),
                     sub: l("Every item is checked again before it goes, and the app shows exactly how much you gained", "Każda pozycja jest sprawdzana przed usunięciem, a aplikacja pokazuje, ile miejsca odzyskano"),
                     dark: false) {
                ZStack {
                    ContentView(model: model).defaultAppStorage(defaults).environment(\.locale, l.locale)
                        .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true)).blur(radius: 2)
                    Color.black.opacity(0.25)
                    CleanupResultView(session: lastCleanup, lifetime: store.totalBytes, l: l, done: {})
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                        .shadow(radius: 20)
                }
            }
            try save("\(language)-3-history",
                     headline: l("Track every gigabyte you reclaimed", "Śledź każdy odzyskany gigabajt"),
                     sub: l("Monthly history and a running total", "Historia miesięczna i łączna suma"),
                     dark: true) {
                ContentView(model: model, page: .history).defaultAppStorage(defaults).environment(\.locale, l.locale)
                    .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true))
            }
            try save("\(language)-4-safe",
                     headline: l("Safe by design", "Bezpieczny z założenia"),
                     sub: l("SDKs used by your projects stay protected. You decide what goes.", "Wersje SDK używane przez projekty są chronione. Ty decydujesz, co znika."),
                     dark: false) {
                ContentView(model: model).defaultAppStorage(defaults).environment(\.locale, l.locale)
                    .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true, expandSDKs: true))
            }
            try save("\(language)-5-reminders",
                     headline: l("Never run out of space again", "Nigdy więcej braku miejsca"),
                     sub: l("Weekly or monthly reminders to clean up", "Przypomnienia co tydzień lub co miesiąc"),
                     dark: true) {
                ContentView(model: model, page: .settings).defaultAppStorage(defaults).environment(\.locale, l.locale)
                    .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true))
            }
        }
    }
    /// Review screenshot for the tip in-app purchases: the tip sheet over the app, prices from Tips.storekit.
    @MainActor func testRenderTipReviewScreenshot() throws {
        let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FlutterCleaner/Tips.storekit")
        let session = try SKTestSession(contentsOf: config)
        session.disableDialogs = true
        let ids = ["small", "medium", "large"].map { "com.radagast.fluttercleaner.tip." + $0 }
        for language in ["en", "pl"] {
            let l = L10n(language: language)
            let suite = "Screens." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(language, forKey: "language")
            let model = ScanModel(defaults: defaults, history: history(defaults))
            model.report = report
            let view = ZStack {
                ContentView(model: model).defaultAppStorage(defaults).environment(\.locale, l.locale)
                    .environment(\.screenshot, ScreenshotOptions(opaqueSidebar: true))
                Color.black.opacity(0.25)
                TipJarView(productIDs: ids, language: language)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 20)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            let shot = try image(view, size: CGSize(width: 1440, height: 900), dark: false, wait: 4)
            let rep = try XCTUnwrap(shot.representations.first as? NSBitmapImageRep)
            let attachment = XCTAttachment(data: try XCTUnwrap(rep.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
            attachment.name = "\(language)-tips-review"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
