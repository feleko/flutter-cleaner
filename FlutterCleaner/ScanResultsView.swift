import SwiftUI

struct ScanResultsView: View {
    let report: Report
    let language: String
    var refreshing = false
    let rescan: () -> Void
    /// Selected findings and whether full-cleanup mode (protections off) is on.
    let trash: ([Finding], Bool) -> Void
    /// Grants read access to the home folder for the asdf/mise global version check.
    var shareHome: (() -> Void)? = nil

    private enum Group: CaseIterable { case projects, pub, sdk }
    private enum Sort: Hashable { case size, name }
    @State private var expanded: Set<Group> = [.projects]
    @Environment(\.screenshot) private var screenshot
    @State private var openProjects = Set<URL>()
    @State private var selected = Set<URL>()
    @State private var reviewing = false
    @State private var issues = false
    @State private var manager: RootKind?
    @State private var sort = Sort.size
    @State private var askingForce = false
    /// Full-cleanup mode: unlocks everything that tools regenerate or download again.
    @AppStorage("fullCleanup") private var force = false
    /// Off by default: selected items are deleted permanently.
    @AppStorage("useTrash") private var useTrash = false

    private var l: L10n { L10n(language: language) }

    // Derived once per report instead of on every selection change.
    private let grouped: [Group: [Finding]]
    private let artifacts: [String: [Finding]]
    private let byCategory: [(Category, Int64)]

    init(report: Report, language: String, refreshing: Bool = false, rescan: @escaping () -> Void, trash: @escaping ([Finding], Bool) -> Void, shareHome: (() -> Void)? = nil) {
        self.shareHome = shareHome
        self.report = report
        self.language = language
        self.refreshing = refreshing
        self.rescan = rescan
        self.trash = trash
        grouped = Dictionary(grouping: report.findings) { item in
            switch item.kind {
            case .projects: return Group.projects
            case .pub: return Group.pub
            default: return Group.sdk
            }
        }
        artifacts = Dictionary(grouping: report.findings.filter { $0.kind == .projects }) { $0.url.deletingLastPathComponent().path }
        var sums: [Category: Int64] = [:]
        for f in report.findings { sums[f.category, default: 0] += f.bytes }
        byCategory = Category.allCases.map { ($0, sums[$0] ?? 0) }
    }

    private func title(_ group: Group) -> String {
        switch group {
        case .projects: return l("Projects", "Projekty")
        case .pub: return l("Pub packages", "Pakiety pub")
        case .sdk: return l("Flutter versions", "Wersje Flutter")
        }
    }
    private func icon(_ group: Group) -> String {
        switch group {
        case .projects: return "folder"
        case .pub: return "shippingbox"
        case .sdk: return "square.3.layers.3d"
        }
    }
    private func eligible(_ item: Finding) -> Bool { item.cleanable(force: force) }
    private func protection(_ reason: PubPackage.BlockReason) -> String {
        switch reason {
        case .invalidManifest: return l("Invalid or mismatched manifest", "Niepoprawny lub niezgodny manifest")
        case .globalDependency: return l("Global tool dependency", "Zależność narzędzia globalnego")
        case .unresolvedActivation(let name): return l("Unverified activation: ", "Niezweryfikowana aktywacja: ") + name
        }
    }
    private func ordered(_ items: [Finding]) -> [Finding] {
        sort == .size ? items.sorted { $0.bytes > $1.bytes }
                      : items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private func checkbox(_ items: [Finding], label: String) -> some View {
        let eligible = items.filter(eligible)
        return Toggle(label, isOn: Binding(
            get: { !eligible.isEmpty && eligible.allSatisfy { selected.contains($0.id) } },
            set: { on in
                if on { selected.formUnion(eligible.map(\.id)) } else { selected.subtract(eligible.map(\.id)) }
            }))
            .toggleStyle(.checkbox).labelsHidden()
            .disabled(eligible.isEmpty)
            .opacity(eligible.isEmpty ? 0.35 : 1)
            .accessibilityLabel(label)
    }

    var body: some View {
        let chosen = report.findings.filter { selected.contains($0.id) && eligible($0) }
        let sum = chosen.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 14) {
            summary
            toolbar(grouped[.sdk] ?? [])
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Group.allCases, id: \.self) { group in
                        section(group, items: grouped[group] ?? [])
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
            footer(chosen: chosen, sum: sum)
        }
        .padding(20)
        .sheet(isPresented: $reviewing) { confirmation(chosen: chosen, sum: sum) }
        .alert(l("Unlock everything?", "Odblokować wszystko?"), isPresented: $askingForce) {
            Button(l("Unlock at my own risk", "Odblokuj na moje ryzyko"), role: .destructive) { force = true }
            Button(l("Cancel", "Anuluj"), role: .cancel) { }
        } message: {
            Text(l("Flutter versions used by projects, your global version, pub packages of global tools and build folders without Flutter markers become selectable. All of them can be downloaded or generated again, but affected projects will need fvm install / puro create / flutter pub get first.",
                   "Do wyboru staną się wersje Flutter używane przez projekty, Twoja wersja globalna, pakiety pub narzędzi globalnych i katalogi build bez znaczników Fluttera. Wszystko da się ponownie pobrać lub wygenerować, ale projekty, których to dotyczy, będą najpierw wymagały fvm install / puro create / flutter pub get."))
        }
        .onAppear { if screenshot.expandSDKs { expanded = [.sdk] } }
        .onChange(of: force) { _, on in
            if !on { selected = selected.filter { url in report.findings.first { $0.id == url }?.selectable == true } }
        }
    }

    // MARK: Summary

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(force ? l("Reclaimable with everything unlocked", "Do odzyskania po odblokowaniu wszystkiego") : l("Reclaimable, about", "Możliwe do odzyskania około"))
                        .font(.headline).opacity(0.9)
                    Text(l.bytes(report.reclaimable(force: force)))
                        .font(.system(size: 42, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText())
                    Text([l("Last scan", "Ostatni skan") + " " + l.date(report.finished),
                          l.locations(report.locationCount), l.projects(report.projects.count), l.seconds(report.elapsed)].joined(separator: " · "))
                        .font(.callout).opacity(0.85)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Button(action: rescan) { Label(l("Scan again", "Skanuj ponownie"), systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered).controlSize(.large)
                        .keyboardShortcut("r", modifiers: .command)
                        .help(l("Scan again (⌘R)", "Skanuj ponownie (⌘R)"))
                    if refreshing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small).tint(.white)
                            Text(l("Updating sizes…", "Aktualizowanie rozmiarów…")).font(.caption)
                        }.opacity(0.9)
                    }
                }
            }
            SizeBar(segments: byCategory)
            HStack(spacing: 16) {
                ForEach(byCategory.filter { $0.1 > 0 }, id: \.0) { category, value in
                    HStack(spacing: 6) {
                        Circle().fill(category.barColor).frame(width: 8, height: 8)
                        Text(l.categoryName(category)).font(.caption)
                        Text(l.bytes(value)).font(.caption.weight(.semibold)).monospacedDigit()
                    }
                }
            }
        }
        .padding(20)
        .foregroundStyle(.white)
        .background(Palette.heroGradient, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private func toolbar(_ sdks: [Finding]) -> some View {
        let managers = [RootKind.fvm, .puro, .asdf, .mise].filter { kind in sdks.contains { $0.kind == kind } }
        let all = report.findings.filter(eligible)
        let allSelected = !all.isEmpty && all.allSatisfy { selected.contains($0.id) }
        return HStack(spacing: 12) {
            Button {
                if allSelected { selected.removeAll() } else { selected = Set(all.map(\.id)) }
            } label: {
                Label(allSelected ? l("Deselect all", "Odznacz wszystko") : l("Select all", "Zaznacz wszystko"),
                      systemImage: allSelected ? "checkmark.square" : "square.dashed")
            }
            .disabled(all.isEmpty)
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .help(l("Select every item that can be cleaned (⇧⌘A)", "Zaznacz wszystkie pozycje, które można wyczyścić (⇧⌘A)"))
            Picker(l("Sort", "Sortuj"), selection: $sort) {
                Text(l("Largest first", "Od największych")).tag(Sort.size)
                Text(l("By name", "Wg nazwy")).tag(Sort.name)
            }.pickerStyle(.segmented).fixedSize().labelsHidden()
            if managers.count > 1 {
                Picker(l("Manager", "Menedżer"), selection: $manager) {
                    Text(l("All managers", "Wszystkie menedżery")).tag(RootKind?.none)
                    ForEach(managers, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }.fixedSize().labelsHidden()
            }
            Spacer()
            if report.issueCount > 0 {
                Button { issues = true } label: {
                    Label(l("Partial scan: ", "Skan częściowy: ") + l.number(report.issueCount), systemImage: "exclamationmark.triangle")
                }
                .buttonStyle(.link)
                .popover(isPresented: $issues) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(l("Skipped paths", "Pominięte ścieżki")).font(.headline)
                            ForEach(Array(report.issues.enumerated()), id: \.offset) { Text($0.element).font(.caption).textSelection(.enabled) }
                        }.padding()
                    }.frame(width: 420, height: 200)
                }
            }
            Toggle(isOn: Binding(get: { force }, set: { on in if on { askingForce = true } else { force = false } })) {
                Label(l("Unlock everything", "Odblokuj wszystko"), systemImage: force ? "lock.open.fill" : "lock.fill")
            }
            .toggleStyle(.switch)
            .tint(.orange)
            .help(l("Also allow items that are protected by default, at your own risk. Everything can be downloaded or generated again.",
                    "Pozwala zaznaczyć także pozycje chronione domyślnie, na Twoje ryzyko. Wszystko da się ponownie pobrać lub wygenerować."))
        }
    }

    // MARK: Sections (flat rows so the lazy stack only builds what is visible)

    private func toggle(_ group: Group) {
        if expanded.contains(group) { expanded.remove(group) } else { expanded.insert(group) }
    }

    @ViewBuilder private func section(_ group: Group, items: [Finding]) -> some View {
        let open = expanded.contains(group)
        HStack(spacing: 10) {
            Button { withAnimation(.easeOut(duration: 0.15)) { toggle(group) } } label: {
                Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14)
            }.buttonStyle(.plain).accessibilityLabel(title(group))
            if group != .sdk { checkbox(items, label: title(group)) }
            Image(systemName: icon(group)).frame(width: 22).foregroundStyle(Palette.flutterBlue)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(group)).fontWeight(.semibold)
                Text(group == .projects ? l.projects(report.projects.count) : l.items(items.count))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(l.bytes(items.reduce(0) { $0 + $1.bytes })).monospacedDigit().fontWeight(.semibold)
        }
        .padding(.vertical, 10).padding(.horizontal, 14)
        .contentShape(Rectangle())
        .onTapGesture { toggle(group) }
        if open {
            switch group {
            case .projects: projectRows
            case .pub:
                if items.isEmpty { emptyRow(l("Add your pub cache in Locations to see packages.", "Dodaj cache pub w Lokalizacjach, aby zobaczyć pakiety.")) }
                ForEach(ordered(items)) { itemRow($0).padding(.leading, 30).padding(.trailing, 14) }
            case .sdk:
                let visible = ordered(items.filter { manager == nil || $0.kind == manager })
                if visible.isEmpty { emptyRow(l("Add an FVM, Puro, asdf or mise folder in Locations to see SDKs.", "Dodaj folder FVM, Puro, asdf lub mise w Lokalizacjach, aby zobaczyć SDK.")) }
                ForEach(visible) { sdkRow($0).padding(.leading, 30).padding(.trailing, 14) }
            }
        }
        Divider()
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8).padding(.leading, 44)
    }

    @ViewBuilder private var projectRows: some View {
        let projects = report.projects.map { ($0, artifacts[$0.path] ?? []) }
            .sorted { a, b in
                sort == .size ? a.1.reduce(0) { $0 + $1.bytes } > b.1.reduce(0) { $0 + $1.bytes }
                              : a.0.lastPathComponent.localizedStandardCompare(b.0.lastPathComponent) == .orderedAscending
            }
        if projects.isEmpty { emptyRow(l("No Flutter projects found in the scanned folders.", "W przeskanowanych folderach nie znaleziono projektów Flutter.")) }
        ForEach(projects, id: \.0) { project, items in
            let open = openProjects.contains(project)
            HStack(spacing: 10) {
                Image(systemName: "chevron.right").font(.caption).rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
                    .foregroundStyle(.secondary)
                checkbox(items, label: project.lastPathComponent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.lastPathComponent).fontWeight(.medium)
                    Text(project.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text(l.bytes(items.reduce(0) { $0 + $1.bytes })).monospacedDigit()
            }
            .padding(.vertical, 4).padding(.leading, 30).padding(.trailing, 14)
            .contentShape(Rectangle())
            .onTapGesture { if open { openProjects.remove(project) } else { openProjects.insert(project) } }
            .contextMenu {
                Button(l("Show in Finder", "Pokaż w Finderze")) { NSWorkspace.shared.activateFileViewerSelecting([project]) }
            }
            if open {
                if items.isEmpty { emptyRow(l("Nothing to clean", "Nic do wyczyszczenia")) }
                ForEach(ordered(items)) { itemRow($0).padding(.leading, 52).padding(.trailing, 14) }
            }
        }
    }

    private func choice(_ item: Finding) -> Binding<Bool> {
        Binding(get: { selected.contains(item.id) }, set: { checked in
            if checked { selected.insert(item.id) } else { selected.remove(item.id) }
        })
    }

    private func leading(_ item: Finding) -> some View {
        HStack(spacing: 8) {
            if eligible(item) {
                Toggle(item.name, isOn: choice(item)).toggleStyle(.checkbox).labelsHidden().accessibilityLabel(item.name)
                    .tint(item.forcedOnly ? .orange : nil)
            } else {
                Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    .accessibilityLabel(l("Protected", "Chronione"))
                    .help(l("Protected. Turn on “Unlock everything” to select it at your own risk.", "Chronione. Włącz „Odblokuj wszystko”, aby zaznaczyć na własne ryzyko."))
            }
            RoundedRectangle(cornerRadius: 5).fill(item.category.color.opacity(0.16))
                .frame(width: 26, height: 26)
                .overlay(Image(systemName: item.category.icon).font(.caption).foregroundStyle(item.category.color))
                .accessibilityHidden(true)
        }
    }

    /// Why an item is locked by default.
    private func lockReason(_ item: Finding) -> String {
        if let reason = item.package?.blockReason { return protection(reason) }
        if let sdk = item.sdk {
            if !sdk.projects.isEmpty { return l("Used by ", "Używane przez ") + l.apps(Set(sdk.projects).count) }
            if !sdk.aliases.isEmpty { return l("Selected globally: ", "Wybrane globalnie: ") + sdk.aliases.joined(separator: ", ") }
            if sdk.globalUnchecked { return l("Global version not checked", "Nie sprawdzono wersji globalnej") }
            return l("Usage not fully verified", "Nie w pełni sprawdzone powiązania")
        }
        return l("No Flutter-generated markers", "Brak znaczników wygenerowanych przez Fluttera")
    }

    @ViewBuilder private func unlockedNote(_ item: Finding) -> some View {
        if force && item.forcedOnly {
            Label(l("Unlocked · ", "Odblokowane · ") + lockReason(item), systemImage: "lock.open")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private func itemRow(_ item: Finding) -> some View {
        HStack(alignment: .center, spacing: 8) {
            leading(item)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.kind == .projects ? item.url.lastPathComponent : item.name)
                if item.selectable {
                    Text(l.regenerationCost(item.category)).font(.caption).foregroundStyle(.secondary)
                } else if force {
                    unlockedNote(item)
                } else {
                    Text(lockReason(item)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(l.bytes(item.bytes)).monospacedDigit()
        }
        .padding(.vertical, 5)
        .help(item.url.path)
        .contextMenu {
            Button(l("Show in Finder", "Pokaż w Finderze")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        }
    }

    private func sdkRow(_ item: Finding) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                leading(item)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.kind.rawValue).font(.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Palette.flutterBlue.opacity(0.14), in: Capsule())
                        Text(item.name).fontWeight(.medium)
                        if let version = item.sdk?.version, version != item.name {
                            Text("Flutter " + version).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let sdk = item.sdk { sdkStatus(sdk) }
                    unlockedNote(item)
                    Text(item.url.path).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text(l.bytes(item.bytes)).monospacedDigit()
            }
            if let sdk = item.sdk, !sdk.projects.isEmpty {
                SDKUsage(projects: sdk.projects, l: l).padding(.leading, 58)
            }
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button(l("Show in Finder", "Pokaż w Finderze")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        }
    }

    @ViewBuilder private func sdkStatus(_ sdk: FlutterSDK) -> some View {
        if !sdk.aliases.isEmpty {
            Label(l("Selected globally by the manager: ", "Wybrane globalnie w menedżerze: ") + sdk.aliases.joined(separator: ", "), systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
        }
        if sdk.globalUnchecked {
            HStack(spacing: 8) {
                Label(l("Global \(sdk.kind.rawValue) version not checked (~/.tool-versions), so it stays protected",
                        "Nie sprawdzono globalnej wersji \(sdk.kind.rawValue) (~/.tool-versions), więc pozostaje chronione"), systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                if let shareHome {
                    Button(l("Share home folder…", "Udostępnij folder domowy…"), action: shareHome).controlSize(.mini)
                }
            }
        }
        if sdk.incomplete || sdk.uncertain {
            Label(l("Usage could not be fully verified, so it stays protected", "Nie udało się w pełni sprawdzić powiązań, więc pozostaje chronione"), systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
        }
        if sdk.selectable {
            Label(l("No references in scanned projects · ", "Brak odwołań w przeskanowanych projektach · ") + l.regenerationCost(.sdk), systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(Palette.reclaimed)
        }
    }

    // MARK: Footer & confirmation

    private func actionTitle(_ count: Int, _ sum: Int64) -> String {
        count == 0 ? l("Select items to clean", "Zaznacz pozycje do wyczyszczenia")
                   : useTrash ? l("Move ", "Przenieś ") + l.folders(count) + l(" to Trash · ", " do Kosza · ") + l.bytes(sum)
                   : l("Delete ", "Usuń ") + l.folders(count) + " · " + l.bytes(sum)
    }

    private func footer(chosen: [Finding], sum: Int64) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(l("Selected ", "Wybrano ") + l.bytes(sum)).font(.headline).monospacedDigit()
                Text(useTrash ? l("Items go to the Trash. You decide when to empty it.", "Pozycje trafią do Kosza. Ty decydujesz, kiedy go opróżnić.")
                              : l("Items are deleted permanently. You can switch to the Trash in Settings.", "Pozycje zostaną usunięte na stałe. W Ustawieniach możesz przełączyć na Kosz."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { reviewing = true } label: { Label(actionTitle(chosen.count, sum), systemImage: "trash") }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .tint(chosen.contains(where: \.forcedOnly) ? .orange : Palette.flutterBlue)
                .disabled(chosen.isEmpty)
                .keyboardShortcut(.delete, modifiers: .command)
        }
    }

    private func confirmation(chosen: [Finding], sum: Int64) -> some View {
        let risky = chosen.filter(\.forcedOnly)
        let affected = Set(risky.flatMap { $0.sdk?.projects ?? [] }).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: useTrash ? "trash.circle.fill" : "xmark.bin.circle.fill").font(.system(size: 36)).foregroundStyle(risky.isEmpty ? Palette.flutterBlue : .orange)
                VStack(alignment: .leading) {
                    Text(useTrash ? l("Move to Trash?", "Przenieść do Kosza?") : l("Delete permanently?", "Usunąć na stałe?")).font(.title2.bold())
                    Text(l.folders(chosen.count) + " · " + l.bytes(sum)).font(.headline).foregroundStyle(.secondary)
                }
            }
            if !risky.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label(l("Unlocked items: ", "Odblokowane pozycje: ") + l.items(risky.count) + " · " + l.bytes(risky.reduce(0) { $0 + $1.bytes }),
                          systemImage: "exclamationmark.triangle.fill").font(.headline)
                    if !affected.isEmpty {
                        Text(l("These projects will need their Flutter version installed again (fvm install, puro create, asdf/mise install): ",
                               "Te projekty będą wymagały ponownej instalacji swojej wersji Flutter (fvm install, puro create, asdf/mise install): ")
                             + l.projects(affected.count))
                        Text(affected.prefix(6).map(\.lastPathComponent).joined(separator: ", ") + (affected.count > 6 ? "…" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if risky.contains(where: { $0.package?.blockReason == .globalDependency }) {
                        Text(l("Global tools that used removed packages need dart pub global activate again.",
                               "Narzędzia globalne korzystające z usuniętych pakietów będą wymagały ponownego dart pub global activate."))
                    }
                    Text(l("Checks for project usage are skipped. Location and identity are still verified.",
                           "Sprawdzanie użycia przez projekty zostanie pominięte. Lokalizacja i tożsamość katalogów nadal są weryfikowane."))
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Group.allCases, id: \.self) { group in
                        let items = (grouped[group] ?? []).filter { selected.contains($0.id) && eligible($0) }
                        if !items.isEmpty {
                            Label(title(group) + " · " + l.items(items.count), systemImage: icon(group)).font(.headline)
                            ForEach(items.prefix(200)) { item in
                                HStack(alignment: .top) {
                                    if item.forcedOnly { Image(systemName: "lock.open").foregroundStyle(.orange) }
                                    VStack(alignment: .leading) {
                                        Text(item.sdk == nil ? item.name : item.kind.rawValue + " · " + item.name)
                                        Text(item.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                    Spacer()
                                    Text(l.bytes(item.bytes)).monospacedDigit()
                                }
                            }
                            if items.count > 200 {
                                Text(l("and ", "i ") + l.items(items.count - 200) + l(" more", " więcej")).font(.caption).foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                    }
                }.padding(10)
            }
            .frame(minHeight: 100, maxHeight: 220)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Category.allCases.filter { c in chosen.contains { $0.category == c } }, id: \.self) { c in
                    Label(l.regenerationCost(c), systemImage: c.icon).font(.callout)
                }
                if !force && chosen.contains(where: { $0.sdk != nil }) {
                    Text(l("Before removing SDKs, Flutter Cleaner checks all locations again. Projects outside them, shell settings and CI may still use these versions.",
                           "Przed usunięciem SDK Flutter Cleaner ponownie sprawdzi wszystkie lokalizacje. Projekty spoza nich, ustawienia powłoki i CI mogą nadal używać tych wersji."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(l("Every item is verified again. Changed items are skipped and listed in the report.", "Każda pozycja zostanie ponownie sprawdzona. Zmienione pozycje zostaną pominięte i wymienione w raporcie."))
                    .font(.callout).foregroundStyle(.secondary)
                if !useTrash {
                    Label(l("This can't be undone. To keep a way back, turn on Move to Trash in Settings.",
                            "Tej operacji nie można cofnąć. Jeśli chcesz mieć możliwość przywrócenia, włącz „Przenoś do Kosza” w Ustawieniach."),
                          systemImage: "exclamationmark.triangle").font(.callout)
                }
            }
            HStack {
                Spacer()
                Button(l("Back to results", "Wróć do wyników")) { reviewing = false }.keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    reviewing = false
                    trash(chosen, force)
                } label: { Text(actionTitle(chosen.count, sum)) }
                    .buttonStyle(.borderedProminent).tint(risky.isEmpty ? Palette.flutterBlue : .orange)
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(24).frame(width: 580)
    }
}


/// "Used by N apps" — expands to the unique projects, with search and paging that only affect this list.
private struct SDKUsage: View {
    let projects: [URL]
    let l: L10n
    @State private var open = false
    @State private var query = ""
    @State private var page = 0
    private let pageSize = 20

    var body: some View {
        let unique = Array(Set(projects)).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let filtered = query.isEmpty ? unique : unique.filter { $0.path.localizedCaseInsensitiveContains(query) }
        let pages = max(1, Int((Double(filtered.count) / Double(pageSize)).rounded(.up)))
        let current = min(page, pages - 1)
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeOut(duration: 0.18)) { open.toggle() } } label: {
                Label(l("Used by ", "Używane przez ") + l.apps(unique.count), systemImage: open ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.link)
            .accessibilityHint(l("Shows the projects that use this SDK", "Pokazuje projekty używające tego SDK"))
            if open {
                if unique.count > 8 {
                    TextField(l("Search projects", "Szukaj projektów"), text: $query)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                        .onChange(of: query) { page = 0 }
                }
                ForEach(filtered.dropFirst(current * pageSize).prefix(pageSize), id: \.self) { project in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(project.lastPathComponent).font(.callout)
                        Text(project.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if filtered.isEmpty { Text(l("No matching projects", "Brak pasujących projektów")).font(.caption).foregroundStyle(.secondary) }
                if pages > 1 {
                    HStack(spacing: 8) {
                        Button { page = current - 1 } label: { Image(systemName: "chevron.left") }
                            .disabled(current == 0).accessibilityLabel(l("Previous page", "Poprzednia strona"))
                        Text("\(current + 1) / \(pages)").font(.caption).monospacedDigit()
                        Button { page = current + 1 } label: { Image(systemName: "chevron.right") }
                            .disabled(current >= pages - 1).accessibilityLabel(l("Next page", "Następna strona"))
                    }.controlSize(.small)
                }
            }
        }
    }
}
