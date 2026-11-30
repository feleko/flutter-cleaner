import SwiftUI
import StoreKit

struct SupportBar: View {
    let language: String
    var totalCleaned: Int64 = 0
    @Environment(\.openURL) private var openURL
    @State private var message: String?
    @State private var tipJar = false
    private let publisher: [String: String] = {
        guard let file = Bundle.main.url(forResource: "Publisher", withExtension: "plist"),
              let data = try? Data(contentsOf: file) else { return [:] }
        return (try? PropertyListDecoder().decode([String: String].self, from: data)) ?? [:]
    }()

    private func t(_ en: String, _ pl: String) -> String { language == "pl" ? pl : en }
    private func url(_ key: String) -> URL? {
        guard let value = publisher[key], let url = URL(string: value),
              url.scheme == "https", url.host != nil else { return nil }
        return url
    }
    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(Palette.reclaimed)
                Text(t("Cleaned: ", "Wyczyszczono: ") + totalCleaned.formatted(.byteCount(style: .file).locale(Locale(identifier: language))))
                    .monospacedDigit().fontWeight(.medium)
            }
            .help(t("Total of completed cleanups. Items moved to the Trash free space once you empty it.", "Suma zakończonych czyszczeń. Pozycje przeniesione do Kosza zwolnią miejsce po jego opróżnieniu."))
            .accessibilityElement(children: .combine)
            Spacer()
            if tipsAvailable {
                Button { Task { await tip() } } label: { Label(t("Tip", "Napiwek"), systemImage: "cup.and.saucer") }
            }
            ShareLink(item: t("I use Flutter Cleaner to free up disk space taken by Flutter builds and SDKs on my Mac.", "Używam Flutter Cleaner, żeby odzyskiwać miejsce zajęte przez buildy i SDK Fluttera na Macu.") + (url("Website").map { " " + $0.absoluteString } ?? "")) {
                Label(t("Share", "Udostępnij"), systemImage: "square.and.arrow.up")
            }
            if let link = reviewURL {
                Button { openURL(link) } label: { Label(t("Review", "Oceń"), systemImage: "star") }
            }
        }.controlSize(.small).padding(.horizontal, 16).padding(.vertical, 8)
        .alert("Flutter Cleaner", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
        .sheet(isPresented: $tipJar) { TipJarView(productIDs: tipProductIDs, language: language) }
    }
    /// App Store / TestFlight builds carry a receipt; Debug runs use the local StoreKit configuration.
    /// Only those builds use Apple payments. Other builds (DMG) open the external tip page instead,
    /// so an App Store build never shows an outside payment link (guideline 3.1.1).
    private var usesAppStorePayments: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.appStoreReceiptURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        #endif
    }
    /// Buttons without a configured destination are hidden rather than showing a dead end.
    private var tipsAvailable: Bool { (usesAppStorePayments && !tipProductIDs.isEmpty) || url("TipURL") != nil }
    private var reviewURL: URL? {
        guard let id = publisher["AppStoreID"], !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return URL(string: "https://apps.apple.com/app/id" + id + "?action=write-review")
    }
    private var tipProductIDs: [String] {
        (publisher["TipProductIDs"] ?? publisher["TipProductID"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    @MainActor private func tip() async {
        if usesAppStorePayments && !tipProductIDs.isEmpty { tipJar = true }
        else if let link = url("TipURL") { openURL(link) }
        else { message = t("Tips are not configured for this build yet.", "Napiwki nie są jeszcze skonfigurowane dla tego wydania.") }
    }
}

/// Finishes consumable tip transactions that complete outside the tip sheet (Ask to Buy, interrupted purchases).
enum TipTransactions {
    static func listen() -> Task<Void, Never> {
        Task.detached {
            for await update in Transaction.updates {
                if case .verified(let transaction) = update { await transaction.finish() }
            }
        }
    }
}

/// Tip jar with prices loaded from the App Store in the user's currency.
struct TipJarView: View {
    let productIDs: [String]
    let language: String
    @Environment(\.dismiss) private var dismiss
    @State private var products: [Product] = []
    @State private var loading = true
    @State private var purchasing: String?
    @State private var status: String?
    @State private var thanked = false
    private func t(_ en: String, _ pl: String) -> String { language == "pl" ? pl : en }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: thanked ? "heart.fill" : "cup.and.saucer.fill")
                .font(.system(size: 40)).foregroundStyle(thanked ? Color.pink : Palette.flutterBlue)
                .symbolEffect(.bounce, value: thanked)
            Text(thanked ? t("Thank you!", "Dziękuję!") : t("Support Flutter Cleaner", "Wesprzyj Flutter Cleaner")).font(.title2.bold())
            Text(thanked ? t("Your tip keeps the app free and maintained.", "Twój napiwek pomaga utrzymać i rozwijać aplikację.")
                         : t("Flutter Cleaner is free. If it saved you some gigabytes, you can buy me a coffee. Tips are one-time and unlock nothing extra.",
                             "Flutter Cleaner jest darmowy. Jeśli odzyskał Ci trochę gigabajtów, możesz postawić mi kawę. Napiwek jest jednorazowy i niczego dodatkowo nie odblokowuje."))
                .multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView().padding()
            } else if products.isEmpty {
                Text(t("Tips are not available right now. Try again later.", "Napiwki są teraz niedostępne. Spróbuj później."))
                    .foregroundStyle(.secondary).padding()
            } else if !thanked {
                VStack(spacing: 8) {
                    ForEach(products, id: \.id) { product in
                        Button { Task { await buy(product) } } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(product.displayName).fontWeight(.semibold)
                                    if !product.description.isEmpty { Text(product.description).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                if purchasing == product.id { ProgressView().controlSize(.small) }
                                else { Text(product.displayPrice).fontWeight(.semibold).monospacedDigit() }
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .background(Palette.flutterBlue.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(purchasing != nil)
                    }
                }
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            Button(thanked ? t("Close", "Zamknij") : t("Not now", "Nie teraz")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 400)
        .task {
            let loaded = (try? await Product.products(for: productIDs)) ?? []
            products = loaded.sorted { $0.price < $1.price }
            loading = false
        }
    }

    @MainActor private func buy(_ product: Product) async {
        purchasing = product.id
        status = nil
        defer { purchasing = nil }
        do {
            switch try await product.purchase() {
            case .success(.verified(let transaction)):
                await transaction.finish()
                withAnimation { thanked = true }
            case .success(.unverified(_, let error)): status = error.localizedDescription
            case .pending: status = t("Purchase pending approval.", "Zakup oczekuje na zatwierdzenie.")
            case .userCancelled: break
            @unknown default: break
            }
        } catch { status = error.localizedDescription }
    }
}
