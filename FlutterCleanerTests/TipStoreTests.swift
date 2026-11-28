import XCTest
import StoreKit
import StoreKitTest
@testable import FlutterCleaner

final class TipStoreTests: XCTestCase {
    @MainActor func testTipProductsLoadAndPurchaseLocally() async throws {
        let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FlutterCleaner/Tips.storekit")
        let session = try SKTestSession(contentsOf: config)
        session.disableDialogs = true
        session.clearTransactions()
        let ids = ["small", "medium", "large"].map { "com.radagast.fluttercleaner.tip." + $0 }
        let products = try await Product.products(for: ids).sorted { $0.price < $1.price }
        XCTAssertEqual(products.map(\.id), ids)
        XCTAssertTrue(products.allSatisfy { $0.type == .consumable })
        let result = try await products[0].purchase()
        guard case .success(.verified(let transaction)) = result else { return XCTFail("purchase failed: \(result)") }
        XCTAssertEqual(transaction.productID, ids[0])
        await transaction.finish()
    }
}
