import SwiftUI
import StoreKit

/// The tip jar's in-app purchases: consumable, so the same tip can be given again.
///
/// The first products (`app.lumivault.tip.*`, sold up to 1.2.1) were set up in App
/// Store Connect as non-consumable: one of each per Apple Account, ever, and a second
/// tap of the same tip completed without a charge but still said thank you. A
/// product's type can't be changed and its ID can't be reused, so these are new
/// products; the old ones are taken off sale once a build selling these is out.
enum TipJar {
    static let productIDs = [
        "app.lumivault.tips.small",
        "app.lumivault.tips.medium",
        "app.lumivault.tips.large",
        "app.lumivault.tips.generous"
    ]

    /// The non-consumable products 1.2.1 and earlier sold.
    static let legacyProductIDs: Set<String> = [
        "app.lumivault.tip.small",
        "app.lumivault.tip.medium",
        "app.lumivault.tip.large",
        "app.lumivault.tip.generous"
    ]

    static func isTip(_ productID: String) -> Bool {
        productIDs.contains(productID) || legacyProductIDs.contains(productID)
    }

    /// Finishes tips that complete outside the purchase sheet: one approved later
    /// (Ask to Buy, or a purchase pending when the sheet returned), or one whose
    /// app quit before finishing it. Started at launch, when the App Store also
    /// delivers here any transaction left unfinished. An unfinished consumable is
    /// delivered again on every launch. Unverified transactions are left alone.
    static func listenForTransactions() -> Task<Void, Never> {
        Task {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result, isTip(transaction.productID) {
                    await transaction.finish()
                }
            }
        }
    }
}

struct SupportSettingsView: View {
    @State private var products: [Product] = []
    @State private var isLoading = true
    @State private var purchaseError: String?
    @State private var thankYou = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Header
                VStack(spacing: 8) {
                    Image(systemName: "cup.and.saucer.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Constants.Design.accentColor)

                    Text("Support LumiVault")
                        .font(Constants.Design.monoHeadline)

                    Text("LumiVault is built with care as an independent app. If you find it useful for protecting your photo library, consider leaving a tip to support ongoing development.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .padding(.top, 8)

                if thankYou {
                    Label("Thank you for your support!", systemImage: "heart.fill")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.pink)
                        .padding(.vertical, 4)
                }

                Divider()
                    .padding(.horizontal, 40)

                // Tip options
                if isLoading {
                    ProgressView()
                        .padding()
                } else if products.isEmpty {
                    // Fallback when products aren't configured in App Store Connect yet
                    VStack(spacing: 12) {
                        Text("Tip jar coming soon")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                        Text("In-app purchase products are being set up. Check back in a future update.")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }
                    .padding()
                } else {
                    VStack(spacing: 0) {
                        ForEach(products.sorted(by: { $0.price < $1.price })) { product in
                            TipRow(product: product) {
                                await purchase(product)
                            }
                            if product.id != products.sorted(by: { $0.price < $1.price }).last?.id {
                                Divider()
                                    .padding(.horizontal, 16)
                            }
                        }
                    }
                    .background(.background.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 20)
                }

                if let error = purchaseError {
                    Text(error)
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 20)
                }

                Spacer(minLength: 8)
            }
            .padding(.vertical, 8)
        }
        .task { await loadProducts() }
    }

    private func loadProducts() async {
        isLoading = true
        do {
            products = try await Product.products(for: TipJar.productIDs)
        } catch {
            purchaseError = "Could not load products: \(error.localizedDescription)"
        }
        isLoading = false
    }

    private func purchase(_ product: Product) async {
        purchaseError = nil
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    thankYou = true
                case .unverified:
                    purchaseError = "Purchase could not be verified."
                }
            case .userCancelled:
                break
            case .pending:
                // Finished at approval by `TipJar.listenForTransactions`.
                purchaseError = "Purchase is pending approval."
            @unknown default:
                break
            }
        } catch {
            purchaseError = "Purchase failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Tip Row

private struct TipRow: View {
    let product: Product
    let onPurchase: () async -> Void
    @State private var isPurchasing = false

    private var icon: String {
        switch product.id {
        case "app.lumivault.tips.small": "cup.and.saucer"
        case "app.lumivault.tips.medium": "mug"
        case "app.lumivault.tips.large": "takeoutbag.and.cup.and.straw"
        case "app.lumivault.tips.generous": "star.circle"
        default: "heart"
        }
    }

    private var subtitle: String {
        switch product.id {
        case "app.lumivault.tips.small": "A small token of appreciation"
        case "app.lumivault.tips.medium": "Fuel for late-night coding sessions"
        case "app.lumivault.tips.large": "Keeps the backups flowing"
        case "app.lumivault.tips.generous": "Above and beyond — thank you!"
        default: "Thank you for your support"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Constants.Design.accentColor)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(product.displayName)
                    .font(Constants.Design.monoBody)
                Text(subtitle)
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                isPurchasing = true
                Task {
                    await onPurchase()
                    isPurchasing = false
                }
            } label: {
                if isPurchasing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 60)
                } else {
                    Text(product.displayPrice)
                        .font(Constants.Design.monoCaption)
                        .fontWeight(.medium)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Constants.Design.accentColor.opacity(0.15))
                        .foregroundStyle(Constants.Design.accentColor)
                        .clipShape(Capsule())
                }
            }
            .buttonStyle(.plain)
            .disabled(isPurchasing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
