import StoreKit
import Combine
import FBSDKCoreKit

enum ProductID: String, CaseIterable {
    case pro = "manprime_pro"
    case semanal = "semanal_pro"
    case anual = "anual_pro"
    case anualRoleta = "anualroleta_ios"
    case anualPosRoleta = "anualposroleta_ios"

    /// ID que o site usa (o site nao conhece o sufixo _ios da roleta).
    var siteID: String {
        switch self {
        case .anualRoleta: return "anualroleta"
        case .anualPosRoleta: return "anualposroleta"
        default: return rawValue
        }
    }

    /// Converte o ID que o site usa no ID real da App Store.
    static func appStoreID(forSiteID siteID: String) -> String {
        allCases.first(where: { $0.siteID == siteID })?.rawValue ?? siteID
    }

    /// Converte o ID da App Store no ID que o site espera.
    static func siteID(forAppStoreID appStoreID: String) -> String {
        ProductID(rawValue: appStoreID)?.siteID ?? appStoreID
    }
}

enum ManPrimePurchaseOutcome {
    case success(transactionID: UInt64, originalTransactionID: UInt64)
    case cancelled
    case pending
}

extension Notification.Name {
    static let manPrimeEntitlementsDidChange = Notification.Name("manprime.entitlementsDidChange")
}

@MainActor
final class StoreKitManager: ObservableObject {
    @Published private(set) var products: [Product] = []
    @Published private(set) var purchasedProductIDs: Set<String> = []
    @Published private(set) var isPurchaseInProgress = false

    private var updateListenerTask: Task<Void, Never>?
    private let loggedTransactionsKey = "manprime_meta_logged_subscribe_transaction_ids_v2"

    init() {
        updateListenerTask = listenForTransactions()
        Task {
            await loadProducts()
            await updatePurchasedProducts()
        }
    }

    deinit {
        updateListenerTask?.cancel()
    }

    // MARK: - Produtos

    func loadProducts() async {
        do {
            let ids = ProductID.allCases.map(\.rawValue)
            products = try await Product.products(for: ids)
            print("StoreKit: \(products.count) produtos carregados")
        } catch {
            print("StoreKit: falha ao carregar produtos: \(error.localizedDescription)")
        }
    }

    // MARK: - Compra

    func purchase(_ product: Product) async throws -> ManPrimePurchaseOutcome {
        guard !isPurchaseInProgress else {
            print("StoreKit: outra compra ja esta em andamento")
            return .cancelled
        }

        isPurchaseInProgress = true
        defer { isPurchaseInProgress = false }

        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            switch verification {
            case .verified(let transaction):
                guard isKnownProduct(transaction.productID) else {
                    print("StoreKit: produto inesperado: \(transaction.productID)")
                    await transaction.finish()
                    return .cancelled
                }

                print("StoreKit: compra verificada: \(transaction.productID), transacao \(transaction.id)")
                purchasedProductIDs.insert(transaction.productID)
                notifyEntitlementsChanged()

                // Compra iniciada pelo usuario: um Subscribe por transacao
                // verificada, com deduplicacao pelo ID da transacao.
                logMetaSubscribeIfNeeded(transaction: transaction, product: product)

                let transactionID = transaction.id
                let originalTransactionID = transaction.originalID

                // Finalizar a transacao verificada apos disponibilizar o acesso.
                await transaction.finish()
                return .success(transactionID: transactionID, originalTransactionID: originalTransactionID)

            case .unverified(_, let error):
                print("StoreKit: compra nao verificada: \(error.localizedDescription)")
                // Uma transacao nao verificada nunca libera acesso.
                return .cancelled
            }

        case .userCancelled:
            print("StoreKit: usuario cancelou")
            return .cancelled

        case .pending:
            print("StoreKit: compra pendente; aguardando autorizacao da App Store")
            return .pending

        @unknown default:
            print("StoreKit: resultado desconhecido")
            return .cancelled
        }
    }

    // MARK: - Atualizacoes externas (Ask to Buy, outro dispositivo, etc.)

    private func listenForTransactions() -> Task<Void, Never> {
        Task { [weak self] in
            for await verification in Transaction.updates {
                guard let self, !Task.isCancelled else { return }

                switch verification {
                case .verified(let transaction):
                    guard self.isKnownProduct(transaction.productID) else { continue }
                    self.purchasedProductIDs.insert(transaction.productID)
                    self.notifyEntitlementsChanged()

                    if transaction.id == transaction.originalID {
                        if let product = self.products.first(where: { $0.id == transaction.productID }) {
                            self.logMetaSubscribeIfNeeded(transaction: transaction, product: product)
                        } else {
                            // Recupera o preco se a transacao chegar antes do carregamento inicial.
                            do {
                                if let product = try await Product.products(for: [transaction.productID]).first {
                                    self.logMetaSubscribeIfNeeded(transaction: transaction, product: product)
                                }
                            } catch {
                                print("Meta: nao foi possivel consultar produto: \(error.localizedDescription)")
                            }
                        }
                    }

                    await transaction.finish()
                    await self.updatePurchasedProducts()

                case .unverified(_, let error):
                    print("StoreKit: atualizacao nao verificada: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Assinaturas ativas

    func updatePurchasedProducts() async {
        var active: Set<String> = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  isKnownProduct(transaction.productID) else { continue }
            active.insert(transaction.productID)
        }

        let changed = active != purchasedProductIDs
        purchasedProductIDs = active
        if changed { notifyEntitlementsChanged() }
        print("StoreKit: assinaturas ativas: \(purchasedProductIDs)")
    }

    func restorePurchases() async {
        // Consulta silenciosa; nao abre uma janela de login da Conta Apple.
        await updatePurchasedProducts()
    }

    var isPro: Bool {
        !purchasedProductIDs.isEmpty
    }

    private func isKnownProduct(_ productID: String) -> Bool {
        ProductID.allCases.contains { $0.rawValue == productID }
    }

    /// Procura um produto carregado a partir do ID que o site usa
    /// (mapeia, por exemplo, "anualroleta" -> "anualroleta_ios").
    func product(forSiteID siteID: String) -> Product? {
        let appStoreID = ProductID.appStoreID(forSiteID: siteID)
        return products.first(where: { $0.id == appStoreID })
    }

    private func notifyEntitlementsChanged() {
        NotificationCenter.default.post(name: .manPrimeEntitlementsDidChange, object: nil)
    }

    // MARK: - Meta App Events (um unico canal de Subscribe)

    private func logMetaSubscribeIfNeeded(transaction: Transaction, product: Product) {
        // O id 0 pode ocorrer em testes do StoreKit. Nunca usamos apenas "0"
        // para deduplicar: isso bloquearia outras compras de teste.
        // A data de compra vem da transacao verificada (e permanece igual
        // quando a mesma transacao reaparece em purchase/updates/restore).
        // Mantemos os IDs numericos anteriores para compatibilidade com
        // os eventos que o app ja gravou em UserDefaults.
        let transactionKey: String
        if transaction.id == 0 {
            transactionKey = "local-zero:\(transaction.productID):\(transaction.purchaseDate.timeIntervalSince1970.bitPattern)"
            print("Meta: transacao id 0; deduplicacao alternativa: \(transactionKey)")
        } else {
            transactionKey = String(transaction.id)
        }

        var loggedIDs = UserDefaults.standard.stringArray(forKey: loggedTransactionsKey) ?? []
        guard !loggedIDs.contains(transactionKey) else {
            print("Meta: Subscribe ja registrado localmente para \(transactionKey)")
            return
        }

        let amount = Double(truncating: product.price as NSDecimalNumber)
        let currency = product.priceFormatStyle.currencyCode

        AppEvents.shared.logEvent(
            .subscribe,
            valueToSum: amount,
            parameters: [
                .currency: currency,
                .contentID: product.id,
                .contentType: "subscription"
            ]
        )
        AppEvents.shared.flush()

        // Marca a transacao apos registrar na fila do SDK. A entrega na Meta
        // precisa ser confirmada no Gerenciador de Eventos.
        loggedIDs.append(transactionKey)
        if loggedIDs.count > 200 {
            loggedIDs = Array(loggedIDs.suffix(200))
        }
        UserDefaults.standard.set(loggedIDs, forKey: loggedTransactionsKey)
        print("Meta SDK: Subscribe registrado na fila, produto=\(product.id), valor=\(amount), moeda=\(currency)")
    }
}
