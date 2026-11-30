import SwiftUI
import Charts

/// Shown right after a cleanup: what moved, what was skipped and why, and how free space changed.
struct CleanupResultView: View {
    let session: CleanupSession
    let lifetime: Int64
    let l: L10n
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Int64 = 0
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: session.moved.isEmpty ? "exclamationmark.circle.fill" : "checkmark.seal.fill")
                    .font(.system(size: 46))
                    .symbolEffect(.bounce, value: appeared)
                Text(session.moved.isEmpty ? l("Nothing was removed", "Nic nie zostało usunięte")
                     : session.wentToTrash ? l("Moved to Trash", "Przeniesiono do Kosza") : l("Deleted", "Usunięto"))
                    .font(.title3.weight(.semibold))
                Text(l.bytes(shown))
                    .font(.system(size: 48, weight: .bold, design: .rounded)).monospacedDigit()
                    .contentTransition(.numericText(value: Double(shown)))
                Text(l.folders(session.moved.count)).opacity(0.9)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(session.moved.isEmpty ? AnyShapeStyle(Color.gray.gradient) : AnyShapeStyle(Palette.successGradient), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .combine)

            if !session.volumes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l("Free space change", "Zmiana wolnego miejsca")).font(.headline)
                    ForEach(session.volumes, id: \.self) { volume in
                        HStack {
                            Image(systemName: "internaldrive").foregroundStyle(.secondary)
                            Text(volume.name)
                            Spacer()
                            Text(l.bytes(volume.freeBefore) + " → " + l.bytes(volume.freeAfter)).monospacedDigit().foregroundStyle(.secondary)
                            Text((volume.change >= 0 ? "+" : "−") + l.bytes(abs(volume.change))).monospacedDigit().fontWeight(.semibold)
                        }
                    }
                    Label(session.wentToTrash
                          ? l("The Trash on the same disk still uses this space. Empty it in Finder when you are sure. Other apps can also change free space.",
                              "Kosz na tym samym dysku nadal zajmuje to miejsce. Opróżnij go w Finderze, gdy będziesz mieć pewność. Na wolne miejsce wpływają też inne aplikacje.")
                          : l("Other apps can also change free space, and APFS may release some of it with a short delay.",
                              "Na wolne miejsce wpływają też inne aplikacje, a APFS może zwolnić część z niewielkim opóźnieniem."),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if !session.skipped.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l("Skipped", "Pominięto") + " · " + l.items(session.skipped.count)).font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(session.skipped, id: \.self) { skip in
                                HStack(alignment: .top) {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(skip.name)
                                        Text(l.skipReason(skip.reason) + (skip.detail.map { " · " + $0 } ?? ""))
                                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 130)
                }
            }

            HStack {
                Image(systemName: "sparkles").foregroundStyle(Palette.reclaimed)
                Text(l("Total cleaned with Flutter Cleaner: ", "Łącznie wyczyszczono z Flutter Cleaner: ") + l.bytes(lifetime))
                    .fontWeight(.medium)
                Spacer()
                Button(l("Done", "Gotowe"), action: done).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Palette.flutterBlue)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear {
            appeared = true
            if reduceMotion { shown = session.movedBytes }
            else { withAnimation(.easeOut(duration: 0.9)) { shown = session.movedBytes } }
        }
    }
}

struct HistoryView: View {
    @ObservedObject var history: HistoryStore
    let timings: [ScanTiming]
    let l: L10n
    @State private var showTimings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(l("History", "Historia")).font(.largeTitle.bold())
            HStack(spacing: 12) {
                stat(l("Total cleaned", "Łącznie wyczyszczono"), l.bytes(history.totalBytes), "sparkles", Palette.reclaimed)
                stat(l("This month", "W tym miesiącu"), l.bytes(history.bytes(inMonthOf: Date())), "calendar", Palette.flutterBlue)
                stat(l("Cleanups", "Czyszczenia"), l.number(history.sessions.count), "trash", Palette.sky)
            }
            if !history.sessions.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l("Cleaned per month", "Wyczyszczono w kolejnych miesiącach")).font(.headline)
                        Chart(history.monthly(), id: \.month) { entry in
                            BarMark(x: .value(l("Month", "Miesiąc"), entry.month, unit: .month),
                                    y: .value(l("Size", "Rozmiar"), Double(entry.bytes) / 1_000_000_000))
                                .foregroundStyle(Palette.flutterBlue.gradient)
                                .cornerRadius(4)
                                .accessibilityValue(l.bytes(entry.bytes))
                        }
                        .chartYAxisLabel("GB")
                        .chartXAxis {
                            AxisMarks(values: .stride(by: .month)) { value in
                                if let month = value.as(Date.self) {
                                    AxisValueLabel { Text(month.formatted(.dateTime.month(.abbreviated).locale(l.locale))) }
                                }
                            }
                        }
                        .frame(height: 150)
                    }
                }
            }
            Text(l("Cleanups", "Czyszczenia")).font(.title2.bold())
            if history.sessions.isEmpty {
                Card {
                    Label(l("Your cleanups will appear here with the space they cleaned.", "Tutaj pojawią się Twoje czyszczenia i ilość wyczyszczonego miejsca."), systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(history.sessions) { session in
                Card(padding: 12) {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.moved, id: \.self) { item in
                                HStack {
                                    Image(systemName: item.category.icon).foregroundStyle(item.category.color).frame(width: 18)
                                    Text(item.name)
                                    Spacer()
                                    Text(l.bytes(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                                }.font(.callout)
                            }
                            ForEach(session.skipped, id: \.self) { skip in
                                Label(skip.name + " · " + l.skipReason(skip.reason), systemImage: "exclamationmark.triangle")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.top, 6)
                    } label: {
                        HStack {
                            Text(l.date(session.date))
                            if session.wentToTrash {
                                Image(systemName: "trash").foregroundStyle(.secondary)
                                    .help(l("Moved to Trash", "Przeniesiono do Kosza"))
                                    .accessibilityLabel(l("Moved to Trash", "Przeniesiono do Kosza"))
                            }
                            Spacer()
                            if !session.skipped.isEmpty {
                                Text(l("skipped ", "pominięto ") + l.number(session.skipped.count)).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(l.folders(session.moved.count)).foregroundStyle(.secondary)
                            Text(l.bytes(session.movedBytes)).monospacedDigit().fontWeight(.semibold).foregroundStyle(Palette.reclaimed)
                        }
                    }
                }
            }
            DisclosureGroup(isExpanded: $showTimings) {
                VStack(spacing: 0) {
                    if timings.isEmpty { Text(l("Completed scan times will appear here.", "Tutaj pojawią się czasy ukończonych skanów.")).foregroundStyle(.secondary) }
                    ForEach(timings) { item in
                        HStack {
                            Text(l.date(item.date))
                            Spacer()
                            Text(l.projects(item.projects))
                            Text(l("Entries: ", "Wpisy: ") + l.number(item.entries))
                            if item.issues > 0 { Image(systemName: "exclamationmark.triangle").accessibilityLabel(l("Partial scan", "Skan częściowy")) }
                            Text(l.seconds(item.seconds)).monospacedDigit()
                        }.font(.callout).padding(.vertical, 5)
                        Divider()
                    }
                }.padding(.top, 6)
            } label: { Text(l("Scan times", "Czasy skanów")).font(.headline) }
        }
    }

    private func stat(_ title: String, _ value: String, _ icon: String, _ color: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: icon).font(.callout).foregroundStyle(.secondary)
                Text(value).font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit().foregroundStyle(color)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ScanTiming: Codable, Identifiable {
    var id = UUID()
    let date: Date
    let seconds: Double
    let entries: Int
    let projects: Int
    let issues: Int
}
