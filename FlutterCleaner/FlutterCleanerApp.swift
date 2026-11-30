import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var tipUpdates: Task<Void, Never>?
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        tipUpdates = TipTransactions.listen()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
    /// A reminder click opens the app and starts a scan of the saved locations.
    @MainActor func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .scanRequested, object: nil)
    }
}

@main
struct FlutterCleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = ScanModel()

    var body: some Scene {
        Window("Flutter Cleaner", id: "main") { ContentView(model: model) }
            .defaultSize(width: 1000, height: 720)
            .commands {
                CommandGroup(replacing: .help) { HelpMenuItem() }
                CommandGroup(after: .newItem) {
                    Button(UserDefaults.standard.string(forKey: "language") == "pl" ? "Skanuj lokalizacje" : "Scan Locations") {
                        NotificationCenter.default.post(name: .scanRequested, object: nil)
                    }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.running)
                }
            }
        Window(UserDefaults.standard.string(forKey: "language") == "pl" ? "Pomoc" : "Help", id: "help") { HelpView() }
            .defaultSize(width: 620, height: 640)
            .windowResizability(.contentMinSize)
    }
}

/// Replaces the default "Help isn't available" item with the app's own guide.
private struct HelpMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(UserDefaults.standard.string(forKey: "language") == "pl" ? "Pomoc Flutter Cleaner" : "Flutter Cleaner Help") {
            openWindow(id: "help")
        }
        .keyboardShortcut("?", modifiers: .command)
    }
}

/// Options used only when rendering store screenshots offscreen (vibrancy is not captured there).
struct ScreenshotOptions {
    var opaqueSidebar = false
    var expandSDKs = false
}
private struct ScreenshotKey: EnvironmentKey { static let defaultValue = ScreenshotOptions() }
extension EnvironmentValues {
    var screenshot: ScreenshotOptions {
        get { self[ScreenshotKey.self] }
        set { self[ScreenshotKey.self] = newValue }
    }
}
enum Page: Hashable { case overview, locations, history, settings }

struct ContentView: View {
    @ObservedObject var model: ScanModel
    @AppStorage("language") private var language = "en"
    @AppStorage("scanTimings") private var timingsData = Data()
    @AppStorage("reminder") private var reminder = ReminderInterval.off.rawValue
    /// Off by default: cleanup deletes permanently.
    @AppStorage("useTrash") private var useTrash = false
    @State private var page: Page?
    @Environment(\.screenshot) private var screenshot
    init(model: ScanModel, page: Page = .overview) {
        self.model = model
        _page = State(initialValue: page)
    }
    @State private var notificationsDenied = false
    private var l: L10n { L10n(language: language) }
    private var timings: [ScanTiming] { (try? JSONDecoder().decode([ScanTiming].self, from: timingsData)) ?? [] }

    private func title(_ page: Page) -> String {
        switch page {
        case .overview: return l("Overview", "Przegląd")
        case .locations: return l("Locations", "Lokalizacje")
        case .history: return l("History", "Historia")
        case .settings: return l("Settings", "Ustawienia")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if screenshot.opaqueSidebar {
                HStack(spacing: 0) { staticSidebar; Divider(); detail }
            } else {
            NavigationSplitView {
                List(selection: $page) {
                    Label(title(.overview), systemImage: "sparkles.rectangle.stack").tag(Page.overview)
                    Label(title(.locations), systemImage: "folder.badge.gearshape")
                        .badge(model.health.values.filter { $0 != .ok }.count)
                        .tag(Page.locations)
                    Label(title(.history), systemImage: "clock.arrow.circlepath").tag(Page.history)
                    Label(title(.settings), systemImage: "gearshape").tag(Page.settings)
                }
                .navigationTitle("Flutter Cleaner")
                .safeAreaInset(edge: .bottom) {
                    Picker(l("Language", "Język"), selection: $language) {
                        Text("English").tag("en")
                        Text("Polski").tag("pl")
                    }.labelsHidden().padding()
                }
                .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            } detail: { detail }
            }
            Divider()
            SupportBar(language: language, totalCleaned: model.history.totalBytes)
        }
        .frame(minWidth: 780, minHeight: 540)
        .tint(Palette.flutterBlue)
        .environment(\.locale, l.locale)
        .alert(l("Flutter Cleaner", "Flutter Cleaner"), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(item: $model.lastCleanup) { session in
            CleanupResultView(session: session, lifetime: model.history.totalBytes, l: l) { model.lastCleanup = nil }
        }
        .onChange(of: model.report?.finished) {
            guard let r = model.report else { return }
            let item = ScanTiming(date: r.finished, seconds: r.elapsed, entries: r.visited, projects: r.projects.count, issues: r.issueCount)
            timingsData = (try? JSONEncoder().encode(Array(([item] + timings).prefix(50)))) ?? timingsData
        }
        .onReceive(NotificationCenter.default.publisher(for: .scanRequested)) { _ in
            page = .overview
            model.start()
        }
        .onAppear { model.refreshHealth() }
        .onChange(of: model.lastCleanup?.id) {
            // Keep the reminder text's running total current.
            if reminder != ReminderInterval.off.rawValue { applyReminder() }
        }
    }

    @ViewBuilder private var detail: some View {
        if (page ?? .overview) == .overview, !model.running, let report = model.report {
            ScanResultsView(report: report, language: language, refreshing: model.refreshing,
                            rescan: { model.start() }, trash: { model.trash($0, force: $1) },
                            shareHome: model.homeShared ? nil : { model.shareHome() })
                .navigationTitle(title(.overview))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch page ?? .overview {
                    case .overview: overview
                    case .locations: locations
                    case .history: HistoryView(history: model.history, timings: timings, l: l)
                    case .settings: settings
                    }
                }.padding(24).frame(maxWidth: 860, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page ?? .overview)
            .navigationTitle(title(page ?? .overview))
        }
    }

    /// Sidebar drawn with plain SwiftUI for offscreen screenshot rendering (the system sidebar is not captured).
    private var staticSidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([(Page.overview, "sparkles.rectangle.stack"), (.locations, "folder.badge.gearshape"), (.history, "clock.arrow.circlepath"), (.settings, "gearshape")], id: \.0) { item, icon in
                Label(title(item), systemImage: icon)
                    .foregroundStyle((page ?? .overview) == item ? Color.white : Color.primary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((page ?? .overview) == item ? Palette.flutterBlue : .clear, in: RoundedRectangle(cornerRadius: 7))
            }
            Spacer()
        }
        .padding(10).padding(.top, 8)
        .frame(width: 190)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    // MARK: Overview

    @ViewBuilder private var overview: some View {
        if model.running { progress } else { welcome }
    }

    private var progress: some View {
        Card(padding: 28) {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.cleaning ? (model.verifyingSDKs ? l("Checking SDK usage…", "Sprawdzanie powiązań SDK…") : (useTrash ? l("Moving to Trash…", "Przenoszenie do Kosza…") : l("Deleting…", "Usuwanie…")))
                     : l("Scanning…", "Skanowanie…")).font(.largeTitle.bold())
                if model.cleaning, !model.verifyingSDKs, let c = model.cleanupProgress, c.total > 0 {
                    ProgressView(value: Double(c.done), total: Double(c.total)).progressViewStyle(.linear)
                    Text(c.current.isEmpty ? l("Finishing…", "Kończenie…") : c.current)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 24) {
                        Label(l.number(c.done) + " / " + l.number(c.total), systemImage: "folder")
                        Label(l.bytes(c.bytes) + " / " + l.bytes(c.totalBytes), systemImage: "sparkles")
                    }.monospacedDigit()
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text(model.progress?.path ?? l("Starting…", "Rozpoczynanie…"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if let p = model.progress {
                        HStack(spacing: 24) {
                            Label(l.projects(p.projects), systemImage: "folder")
                            Label(l("Entries: ", "Wpisy: ") + l.number(p.entries), systemImage: "doc.on.doc")
                        }.monospacedDigit()
                    }
                }
                Button(l("Cancel", "Anuluj")) { model.cancel() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    @ViewBuilder private var welcome: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "wind").font(.system(size: 34, weight: .semibold))
            Text(l("Free up space taken by Flutter", "Odzyskaj miejsce zajęte przez Fluttera")).font(.system(size: 30, weight: .bold, design: .rounded))
            Text(l("Find build outputs, Dart tool caches, unused pub packages and Flutter SDKs no project needs. SDKs in use stay protected, and every item is checked again right before it is removed.",
                   "Znajdź wyniki kompilacji, cache .dart_tool, nieużywane pakiety pub i wersje Flutter, których nie potrzebuje żaden projekt. Używane SDK pozostają chronione, a każda pozycja jest ponownie sprawdzana tuż przed usunięciem."))
                .opacity(0.9).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button { model.start() } label: {
                    Label(l("Scan locations", "Skanuj lokalizacje"), systemImage: "magnifyingglass")
                        .font(.headline).foregroundStyle(Palette.navy)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(.white, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                if model.locations.isEmpty {
                    Text(l("You'll be asked to choose your projects folder.", "Najpierw wskażesz folder projektów.")).font(.callout).opacity(0.85)
                } else {
                    Text(l.locations(model.locations.count)).font(.callout).opacity(0.85)
                }
            }.padding(.top, 6)
        }
        .padding(28).frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background(Palette.heroGradient, in: RoundedRectangle(cornerRadius: 16))

        if let last = model.history.lastSession {
            Card {
                HStack(spacing: 14) {
                    Image(systemName: "sparkles").font(.title).foregroundStyle(Palette.reclaimed)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l("You have cleaned ", "Łącznie wyczyszczono ") + l.bytes(model.history.totalBytes) + l(" so far", "")).font(.headline)
                        Text(l("Last cleanup ", "Ostatnie czyszczenie ") + l.date(last.date) + " · " + l.bytes(last.movedBytes)).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(l("History", "Historia")) { page = .history }
                }
            }
        }

        if model.locations.isEmpty || !model.openSuggestions.isEmpty {
            Text(l("Get set up", "Pierwsze kroki")).font(.title2.bold()).padding(.top, 4)
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    step(1, l("Choose your projects folder, e.g. ~/code", "Wskaż folder projektów, np. ~/code"), done: model.locations.contains { $0.kind == .projects }) {
                        model.add(.projects)
                    }
                    step(2, l("Share the SDK stores and pub cache you use", "Udostępnij używane magazyny SDK i cache pub"), done: model.locations.contains { $0.kind != .projects }) {
                        page = .locations
                    }
                    step(3, useTrash ? l("Scan, select and move to Trash", "Przeskanuj, zaznacz i przenieś do Kosza") : l("Scan, select and delete", "Przeskanuj, zaznacz i usuń"), done: !model.history.sessions.isEmpty) {
                        model.start()
                    }
                }
            }
        }
    }

    private func step(_ n: Int, _ text: String, done: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(done ? Palette.reclaimed : Palette.flutterBlue.opacity(0.15)).frame(width: 28, height: 28)
                if done { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) }
                else { Text("\(n)").font(.callout.bold()).foregroundStyle(Palette.flutterBlue) }
            }.accessibilityHidden(true)
            Text(text).strikethrough(done, color: .secondary).foregroundStyle(done ? .secondary : .primary)
            Spacer()
            if !done { Button(l("Start", "Zacznij"), action: action) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? l("Done", "Gotowe") : "")
    }

    // MARK: Locations

    private var locations: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title(.locations)).font(.largeTitle.bold())
            Text(l("Flutter Cleaner only sees folders you share. Access is remembered separately for each folder, so cleanup needs no further prompts.",
                   "Flutter Cleaner widzi tylko udostępnione foldery. Zgoda jest zapamiętywana osobno dla każdego folderu, więc czyszczenie nie wymaga kolejnych pytań."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Menu {
                    ForEach(RootKind.allCases, id: \.self) { kind in Button(l.kindName(kind)) { model.add(kind) } }
                } label: { Label(l("Add folder…", "Dodaj folder…"), systemImage: "plus") }
                    .fixedSize().disabled(model.running)
                Spacer()
            }
            Card(padding: 0) {
                VStack(spacing: 0) {
                    if model.locations.isEmpty {
                        Text(l("No folders yet. Add your projects folder first.", "Brak folderów. Zacznij od folderu projektów."))
                            .foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(model.locations) { location in
                        locationRow(location)
                        if location.id != model.locations.last?.id { Divider() }
                    }
                }
            }
            if !model.openSuggestions.isEmpty {
                Text(l("Suggested", "Sugerowane")).font(.title3.bold()).padding(.top, 6)
                Text(l("Default places used by the Flutter tools. The panel opens at the folder; choose it to share it.",
                       "Domyślne miejsca narzędzi Flutter. Panel otworzy się w tym folderze; wybierz go, aby go udostępnić."))
                    .font(.callout).foregroundStyle(.secondary)
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(model.openSuggestions) { s in
                            HStack {
                                Image(systemName: s.kind == .pub ? "shippingbox" : "square.3.layers.3d").frame(width: 22).foregroundStyle(Palette.flutterBlue)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(l.kindName(s.kind))
                                    Text(s.url.path.replacingOccurrences(of: userHome.path, with: "~")).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(l("Share…", "Udostępnij…")) { model.add(s.kind, suggested: s.url) }.disabled(model.running)
                            }.padding(12)
                            if s.id != model.openSuggestions.last?.id { Divider() }
                        }
                    }
                }
            }
        }
    }

    private func locationRow(_ location: Location) -> some View {
        let health = model.health[location.id] ?? .ok
        return HStack(spacing: 12) {
            Image(systemName: location.kind == .projects ? "folder.fill" : location.kind == .pub ? "shippingbox.fill" : "square.3.layers.3d")
                .frame(width: 22).foregroundStyle(Palette.flutterBlue)
            VStack(alignment: .leading, spacing: 2) {
                Text(l.kindName(location.kind)).fontWeight(.medium)
                Text(location.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                switch health {
                case .ok: EmptyView()
                case .missing:
                    Label(l("Not found — the drive may be disconnected. It is skipped during scans.", "Nie znaleziono — dysk może być odłączony. Skan go pominie."), systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption).foregroundStyle(.orange)
                case .denied:
                    Label(l("Access was revoked. It is skipped during scans.", "Zgoda została cofnięta. Skan go pominie."), systemImage: "lock.trianglebadge.exclamationmark")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if health != .ok || location.writable != true {
                Button(l("Share again…", "Udostępnij ponownie…")) { model.regrant(location) }
                    .help(l("Allows scanning and removing selected items", "Pozwala skanować i usuwać zaznaczone pozycje"))
            }
            Button { model.remove(location.id) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help(l("Remove from scan", "Usuń z zakresu skanu"))
                .accessibilityLabel(l("Remove ", "Usuń ") + location.path)
                .disabled(model.running)
        }.padding(12)
    }

    // MARK: Settings

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title(.settings)).font(.largeTitle.bold())
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Label(l("Cleanup reminders", "Przypomnienia o czyszczeniu"), systemImage: "bell.badge").font(.headline)
                    Text(l("Get a notification that opens a new scan of your saved locations. Flutter Cleaner asks for notification permission when you turn this on.",
                           "Otrzymasz powiadomienie, które otworzy nowy skan zapisanych lokalizacji. Flutter Cleaner poprosi o zgodę na powiadomienia przy włączaniu tej funkcji."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Picker(l("Remind me", "Przypominaj"), selection: $reminder) {
                        Text(l("Never", "Nigdy")).tag(ReminderInterval.off.rawValue)
                        Text(l("Weekly (Monday 10:00)", "Co tydzień (poniedziałek 10:00)")).tag(ReminderInterval.weekly.rawValue)
                        Text(l("Monthly (1st, 10:00)", "Co miesiąc (1. dnia, 10:00)")).tag(ReminderInterval.monthly.rawValue)
                    }
                    .pickerStyle(.radioGroup)
                    .onChange(of: reminder) { applyReminder() }
                    if notificationsDenied {
                        HStack {
                            Label(l("Notifications are turned off for Flutter Cleaner.", "Powiadomienia dla Flutter Cleaner są wyłączone."), systemImage: "bell.slash").foregroundStyle(.orange)
                            Button(l("Open System Settings", "Otwórz Ustawienia systemowe")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                            }
                        }.font(.callout)
                    }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Label(l("Removing items", "Usuwanie pozycji"), systemImage: "trash").font(.headline)
                    Toggle(l("Move to Trash instead of deleting", "Przenoś do Kosza zamiast usuwać"), isOn: $useTrash)
                    Text(useTrash
                         ? l("Items can be restored from the Trash, but they keep using disk space until you empty it in Finder.",
                             "Pozycje można przywrócić z Kosza, ale zajmują miejsce, dopóki nie opróżnisz go w Finderze.")
                         : l("Items are deleted permanently and the space is freed right away. Build folders and packages can be generated or downloaded again.",
                             "Pozycje są usuwane na stałe, a miejsce zwalnia się od razu. Katalogi build i pakiety da się ponownie wygenerować lub pobrać."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Label(l("Language", "Język"), systemImage: "globe").font(.headline)
                    Picker(l("Language", "Język"), selection: $language) {
                        Text("English").tag("en")
                        Text("Polski").tag("pl")
                    }.pickerStyle(.segmented).fixedSize().labelsHidden()
                }
            }
        }
        .task {
            let denied = await Reminders.authorizationDenied()
            notificationsDenied = reminder != ReminderInterval.off.rawValue && denied
        }
    }

    private func applyReminder() {
        let interval = ReminderInterval(rawValue: reminder) ?? .off
        Task {
            let ok = await Reminders.apply(interval, l: l, total: model.history.totalBytes)
            notificationsDenied = !ok && interval != .off
        }
    }
}


/// In-app guide shown from the Help menu (⌘?).
struct HelpView: View {
    @AppStorage("language") private var language = "en"
    @AppStorage("useTrash") private var useTrash = false
    private var l: L10n { L10n(language: language) }

    private func topic(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Palette.flutterBlue).frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(l("Flutter Cleaner Help", "Pomoc Flutter Cleaner")).font(.largeTitle.bold())
                topic("folder.badge.plus", l("1. Share folders", "1. Udostępnij foldery"),
                      l("Open Locations and add your projects folder (e.g. ~/code), then the pub cache (~/.pub-cache) and the SDK stores you use: ~/fvm, ~/.puro, ~/.asdf, ~/.local/share/mise. The app only sees folders you share.",
                        "Otwórz Lokalizacje i dodaj folder projektów (np. ~/code), a potem cache pub (~/.pub-cache) i używane magazyny SDK: ~/fvm, ~/.puro, ~/.asdf, ~/.local/share/mise. Aplikacja widzi tylko udostępnione foldery."))
                topic("magnifyingglass", l("2. Scan (⌘R)", "2. Skanuj (⌘R)"),
                      l("The scan only reads files. It finds build/ and .dart_tool in Flutter projects, pub package versions and Flutter SDK installs, and checks which projects use each SDK.",
                        "Skan tylko odczytuje pliki. Znajduje build/ i .dart_tool w projektach Flutter, wersje pakietów pub i instalacje Flutter SDK oraz sprawdza, które projekty używają której wersji."))
                topic("checkmark.square", l("3. Select", "3. Zaznacz"),
                      l("Tick items or whole groups, or use Select all (⇧⌘A). Under each item you see what it costs to get it back. A padlock means the item is protected, and the reason is shown below its name.",
                        "Zaznacz pozycje lub całe grupy albo użyj „Zaznacz wszystko” (⇧⌘A). Pod każdą pozycją widać, ile kosztuje jej odtworzenie. Kłódka oznacza pozycję chronioną, a powód jest podany pod nazwą."))
                topic("lock.open", l("Unlock everything", "Odblokuj wszystko"),
                      l("Turn this on to also select protected items: Flutter versions used by projects, your global version and pub packages of global tools. Everything can be downloaded again, but affected projects need fvm install / puro create / flutter pub get first. Use at your own risk.",
                        "Włącz, aby zaznaczać także pozycje chronione: wersje Flutter używane przez projekty, wersję globalną i pakiety narzędzi globalnych. Wszystko da się pobrać ponownie, ale projekty, których to dotyczy, będą najpierw wymagały fvm install / puro create / flutter pub get. Na własne ryzyko."))
                topic("trash", useTrash ? l("4. Move to Trash (⌘⌫)", "4. Przenieś do Kosza (⌘⌫)") : l("4. Delete (⌘⌫)", "4. Usuń (⌘⌫)"),
                      l("Each item is verified again right before it is removed. Items changed since the scan are skipped and listed in the report. By default items are deleted permanently and the space is freed at once. In Settings you can move them to the Trash instead, so they can be restored until you empty it.",
                        "Każda pozycja jest ponownie sprawdzana tuż przed usunięciem. Pozycje zmienione po skanie są pomijane i wymienione w raporcie. Domyślnie pozycje są usuwane na stałe, a miejsce zwalnia się od razu. W Ustawieniach możesz zamiast tego przenosić je do Kosza, aby dało się je przywrócić do czasu jego opróżnienia."))
                topic("clock.arrow.circlepath", l("History and reminders", "Historia i przypomnienia"),
                      l("History shows how much you have cleaned in total and per month. In Settings you can turn on a weekly or monthly reminder to scan again.",
                        "Historia pokazuje, ile łącznie i w każdym miesiącu wyczyszczono. W Ustawieniach możesz włączyć cotygodniowe lub comiesięczne przypomnienie o skanie."))
                topic("exclamationmark.triangle", l("Troubleshooting", "Rozwiązywanie problemów"),
                      l("If a location shows a warning, choose Share again in Locations. If an SDK stays protected as unverified, make sure all locations were scanned without skipped paths.",
                        "Gdy lokalizacja ma ostrzeżenie, wybierz „Udostępnij ponownie” w Lokalizacjach. Gdy SDK pozostaje chronione jako niesprawdzone, upewnij się, że wszystkie lokalizacje zostały przeskanowane bez pominiętych ścieżek."))
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 480, minHeight: 400)
        .environment(\.locale, l.locale)
    }
}
