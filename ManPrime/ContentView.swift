import SwiftUI
import StoreKit
import WebKit
import AVFoundation
import UIKit
import UserNotifications
private let manprimeURL = URL(string: "https://manprime.mtrapos3.workers.dev/")!
private let manprimeHost = "manprime.mtrapos3.workers.dev"
struct ContentView: View {
    @StateObject private var storeManager = StoreKitManager()
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            WebViewContainer(url: manprimeURL, storeManager: storeManager)
                .edgesIgnoringSafeArea(.all)
        }
        .background(Color.black)
    }
}
struct WebViewContainer: UIViewRepresentable {
    let url: URL
    let storeManager: StoreKitManager
    func makeCoordinator() -> Coordinator {
        Coordinator(storeManager: storeManager)
    }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let controller = WKUserContentController()
        // Valores do aparelho ficam disponiveis de forma sincrona para o site,
        // injetados direto no script (o JS nao consegue esperar o Swift).
        let deviceLanguages = Locale.preferredLanguages.joined(separator: ",")
        let deviceID = UIDevice.current.identifierForVendor?.uuidString ?? "unknown_device"
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        // Injetado no inicio para que o site encontre AndroidPayment no iOS.
        // Nao depende de document.documentElement existir neste momento.
        let script = """
        (function() {
            function setBlackBackground() {
                if (!document.documentElement) return;
                var style = document.createElement('style');
                style.textContent = 'html, body { background: #000 !important; }';
                document.documentElement.appendChild(style);
            }
            if (document.documentElement) {
                setBlackBackground();
            } else {
                document.addEventListener('DOMContentLoaded', setBlackBackground, { once: true });
            }
            window.__iosBillingInFlight = false;
            // Sinaliza ao site que este app novo suporta o funil completo.
            window.__manprimeIOS = { funnel: 1, appVersion: "\(appVersion)", build: "\(buildNumber)" };
            try {
                window.dispatchEvent(new CustomEvent('iosCapabilities', {
                    detail: { funnel: 1, appVersion: "\(appVersion)", build: "\(buildNumber)" }
                }));
            } catch (error) {}
            window.AndroidPayment = window.AndroidPayment || {};
            function postToIOS(payload) {
                try {
                    if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.iosHandler) {
                        console.error('[iOS Billing] ponte nativa indisponivel');
                        return false;
                    }
                    window.webkit.messageHandlers.iosHandler.postMessage(payload);
                    return true;
                } catch (error) {
                    console.error('[iOS Billing] falha ao contatar iOS:', error);
                    return false;
                }
            }
            window.AndroidPayment.launchBillingFlow = function(productId) {
                if (window.__iosBillingInFlight) {
                    console.log('[iOS Billing] compra ja em andamento');
                    return;
                }
                var id = (typeof productId === 'string' && productId) ? productId : 'manprime_pro';
                window.__iosBillingInFlight = true;
                var active = document.activeElement;
                if (active && ('disabled' in active) && !active.disabled) {
                    active.setAttribute('data-ios-disabled-during-purchase', 'true');
                    active.disabled = true;
                }
                if (!postToIOS({action: 'launchBillingFlow', productId: id})) {
                    window.__iosBillingInFlight = false;
                    if (active && active.hasAttribute('data-ios-disabled-during-purchase')) {
                        active.disabled = false;
                        active.removeAttribute('data-ios-disabled-during-purchase');
                    }
                    window.dispatchEvent(new CustomEvent('iosPurchaseCancelled'));
                }
            };
            window.AndroidPayment.checkSubscriptionStatus = function() {
                postToIOS({action: 'checkSubscriptionStatus'});
            };
            window.AndroidPayment.restorePurchases = function() {
                postToIOS({action: 'restorePurchases'});
            };
            window.AndroidPayment.syncProStatus = function() {
                postToIOS({action: 'syncProStatus'});
            };
            window.AndroidPayment.getProductPrice = function(productId) {
                return (window.iosProductPrices && window.iosProductPrices[productId]) || null;
            };
            window.AndroidPayment.shareImage = function(base64, message) {
                postToIOS({action: 'shareImage', base64: base64 || '', message: message || ''});
            };
            window.AndroidPayment.getDeviceLanguages = function() {
                return "\(deviceLanguages)";
            };
            window.AndroidPayment.getDeviceId = function() {
                return "\(deviceID)";
            };
        })();
        """
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        controller.add(context.coordinator, name: "iosHandler")
        controller.add(context.coordinator, name: "haptics")
        controller.add(context.coordinator, name: "review")
        controller.add(context.coordinator, name: "notifications")
        configuration.userContentController = controller
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isOpaque = false
        webView.scrollView.backgroundColor = .black
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        if #available(iOS 15.0, *) {
            webView.underPageBackgroundColor = .black
        }
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        context.coordinator.webView = webView
        let bridge = NativeBridge(storeManager: storeManager)
        bridge.webView = webView
        context.coordinator.bridge = bridge
        context.coordinator.observeEntitlements()
        context.coordinator.installOfflineOverlay(on: webView)
        // Quando o token FCM chegar/mudar (apos o Firebase ser configurado),
        // o estado de push e reinjetado e o site e avisado.
        NotificationManager.shared.tokenUpdateHandler = { [weak bridge] token in
            Task { @MainActor in bridge?.onFCMTokenUpdated(token) }
        }
        webView.load(URLRequest(url: url))
        return webView
    }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        var bridge: NativeBridge?
        private let storeManager: StoreKitManager
        private let hapticsManager = HapticsManager()
        private var isBillingFlowLocked = false
        private var entitlementObserver: NSObjectProtocol?
        private weak var offlineOverlay: UIView?
        init(storeManager: StoreKitManager) {
            self.storeManager = storeManager
            super.init()
        }
        deinit {
            if let entitlementObserver {
                NotificationCenter.default.removeObserver(entitlementObserver)
            }
        }
        func observeEntitlements() {
            guard entitlementObserver == nil else { return }
            entitlementObserver = NotificationCenter.default.addObserver(
                forName: .manPrimeEntitlementsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Durante a compra, o retorno especifico da compra controla a tela.
                    guard !self.storeManager.isPurchaseInProgress && !self.isBillingFlowLocked else { return }
                    self.bridge?.injectAvailablePrices()
                    self.bridge?.sendProStatus(force: true)
                }
            }
        }

        // MARK: - Tela offline

        func installOfflineOverlay(on webView: WKWebView) {
            let overlay = UIView()
            overlay.translatesAutoresizingMaskIntoConstraints = false
            overlay.backgroundColor = .black
            overlay.isHidden = true

            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.text = "Sem conexão"
            label.textColor = .white
            label.font = .systemFont(ofSize: 20, weight: .semibold)
            label.textAlignment = .center

            let button = UIButton(type: .system)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setTitle("Tentar de novo", for: .normal)
            button.setTitleColor(.white, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 17, weight: .medium)
            button.backgroundColor = UIColor(white: 0.2, alpha: 1.0)
            button.layer.cornerRadius = 10
            button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 24, bottom: 12, right: 24)
            button.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

            overlay.addSubview(label)
            overlay.addSubview(button)
            webView.addSubview(overlay)

            NSLayoutConstraint.activate([
                overlay.topAnchor.constraint(equalTo: webView.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
                overlay.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
                label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: overlay.centerYAnchor, constant: -24),
                button.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                button.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 20)
            ])

            offlineOverlay = overlay
        }
        @objc private func retryTapped() {
            setOffline(false)
            webView?.load(URLRequest(url: manprimeURL))
        }
        private func setOffline(_ visible: Bool) {
            guard let overlay = offlineOverlay else { return }
            overlay.superview?.bringSubviewToFront(overlay)
            overlay.isHidden = !visible
        }
        private func isNetworkError(_ error: Error) -> Bool {
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { return false }
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorTimedOut,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorDataNotAllowed:
                return true
            default:
                return false
            }
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            print("WebView: iniciou carregamento: \(webView.url?.absoluteString ?? "sem URL")")
            setOffline(false)
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            print("WebView: comecou a renderizar")
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            print("WebView: carregou: \(webView.url?.absoluteString ?? "sem URL")")
            setOffline(false)
            bridge?.injectAvailablePrices()
            bridge?.refreshAndSendSubscriptionStatus(force: true)
            bridge?.injectPushState()
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            print("WebView: falha: \(error.localizedDescription)")
            if isNetworkError(error) { setOffline(true) }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            print("WebView: falha provisional: \(error.localizedDescription)")
            if isNetworkError(error) { setOffline(true) }
        }

        // MARK: - Links externos

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                // Apenas o dominio do ManPrime fica dentro do app.
                if url.host == manprimeHost {
                    decisionHandler(.allow)
                } else {
                    UIApplication.shared.open(url)
                    decisionHandler(.cancel)
                }
            } else {
                // whatsapp:, mailto:, tel:, itms-apps:, etc. abrem fora do app.
                if UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url)
                }
                decisionHandler(.cancel)
            }
        }
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // Links com target="_blank": manter o dominio dentro, o resto abre fora.
            if let url = navigationAction.request.url {
                if url.host == manprimeHost {
                    webView.load(navigationAction.request)
                } else {
                    UIApplication.shared.open(url)
                }
            }
            return nil
        }
        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            // Libera a permissao somente para o dominio do ManPrime.
            guard origin.host == manprimeHost else {
                decisionHandler(.deny)
                return
            }
            guard needsCameraPermission(type) else {
                decisionHandler(.grant)
                return
            }
            guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
                print("Camera: NSCameraUsageDescription ausente no Info.plist")
                decisionHandler(.deny)
                return
            }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                decisionHandler(.grant)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async {
                        decisionHandler(granted ? .grant : .deny)
                    }
                }
            case .denied, .restricted:
                decisionHandler(.deny)
            @unknown default:
                decisionHandler(.deny)
            }
        }
        private func needsCameraPermission(_ type: WKMediaCaptureType) -> Bool {
            switch type {
            case .camera, .cameraAndMicrophone: return true
            default: return false
            }
        }

        // MARK: - Avaliacao e compartilhamento

        private func requestAppReview() {
            guard let scene = webView?.window?.windowScene else {
                print("Review: windowScene indisponivel")
                return
            }
            AppStore.requestReview(in: scene)
        }
        private func presentShare(base64: String, message: String) {
            // Aceita com ou sem o prefixo "data:image/png;base64,".
            var encoded = base64
            if let range = encoded.range(of: "base64,") {
                encoded = String(encoded[range.upperBound...])
            }
            encoded = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  let image = UIImage(data: data) else {
                print("Share: base64 invalido")
                return
            }
            var items: [Any] = [image]
            if !message.isEmpty { items.append(message) }
            let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
            guard let webView,
                  var presenter = webView.window?.rootViewController else {
                print("Share: nenhum controlador para apresentar")
                return
            }
            // No iPad a folha precisa de uma ancora.
            if let popover = activityVC.popoverPresentationController {
                popover.sourceView = webView
                popover.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            presenter.present(activityVC, animated: true)
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "haptics":
                let type = (message.body as? [String: Any])?["type"] as? String
                    ?? (message.body as? String)
                if let type { hapticsManager.trigger(type) }
                return
            case "review":
                requestAppReview()
                return
            case "notifications":
                let action = (message.body as? [String: Any])?["action"] as? String
                if action == "requestPermission" {
                    bridge?.requestNotificationPermission()
                } else {
                    bridge?.injectPushState()
                }
                return
            default:
                break
            }
            guard let body = message.body as? [String: Any],
                  let action = body["action"] as? String else {
                print("NativeBridge: mensagem invalida")
                return
            }
            switch action {
            case "launchBillingFlow":
                guard message.frameInfo.isMainFrame,
                      let productID = body["productId"] as? String else {
                    bridge?.sendPurchaseCancelled()
                    return
                }
                guard !isBillingFlowLocked && !storeManager.isPurchaseInProgress else {
                    print("NativeBridge: compra ja em andamento")
                    bridge?.sendBillingInProgress()
                    return
                }
                isBillingFlowLocked = true
                Task { @MainActor in
                    defer { self.isBillingFlowLocked = false }
                    if storeManager.products.isEmpty {
                        await storeManager.loadProducts()
                    }
                    // productID vem com o ID do site (ex.: "anualroleta"); mapeia
                    // para o ID real da App Store ("anualroleta_ios").
                    guard let product = storeManager.product(forSiteID: productID) else {
                        print("NativeBridge: produto nao encontrado: \(productID)")
                        bridge?.sendPurchaseCancelled()
                        return
                    }
                    do {
                        let outcome = try await storeManager.purchase(product)
                        switch outcome {
                        case .success(let transactionID, let originalTransactionID):
                            bridge?.sendPurchaseResult(
                                success: true,
                                product: product,
                                transactionID: transactionID,
                                originalTransactionID: originalTransactionID
                            )
                        case .cancelled:
                            bridge?.sendPurchaseCancelled()
                        case .pending:
                            bridge?.sendPurchasePending()
                        }
                    } catch {
                        print("NativeBridge: erro na compra: \(error.localizedDescription)")
                        bridge?.sendPurchaseCancelled()
                    }
                    bridge?.injectAvailablePrices()
                }
            case "checkSubscriptionStatus", "restorePurchases", "syncProStatus":
                // Consulta silenciosa; nunca chama AppStore.sync() (nao pede senha).
                if storeManager.isPurchaseInProgress {
                    bridge?.sendBillingInProgress()
                } else {
                    bridge?.refreshAndSendSubscriptionStatus(force: true)
                }
            case "restore":
                // Botao "Restaurar" do app novo: AppStore.sync() + status garantido.
                bridge?.restoreViaAppStoreSync()
            case "shareImage":
                let base64 = body["base64"] as? String ?? ""
                let shareMessage = body["message"] as? String ?? ""
                presentShare(base64: base64, message: shareMessage)
            case "saveDailyTasks":
                print("NativeBridge: saveDailyTasks recebido")
            default:
                print("NativeBridge: acao desconhecida: \(action)")
            }
        }
    }
}

// MARK: - Vibracao

final class HapticsManager {
    private let selectionGenerator = UISelectionFeedbackGenerator()
    private let notificationGenerator = UINotificationFeedbackGenerator()
    private let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let heavyGenerator = UIImpactFeedbackGenerator(style: .heavy)
    private let tickGenerator = UIImpactFeedbackGenerator(style: .soft)

    func trigger(_ type: String) {
        switch type {
        case "tick":
            tickGenerator.prepare()
            tickGenerator.impactOccurred(intensity: 0.5)
        case "selection":
            selectionGenerator.prepare()
            selectionGenerator.selectionChanged()
        case "light":
            lightGenerator.prepare()
            lightGenerator.impactOccurred()
        case "medium":
            mediumGenerator.prepare()
            mediumGenerator.impactOccurred()
        case "heavy":
            heavyGenerator.prepare()
            heavyGenerator.impactOccurred()
        case "success":
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.success)
        case "warning":
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.warning)
        case "error":
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.error)
        default:
            print("Haptics: tipo desconhecido: \(type)")
        }
    }
}
// MARK: - Notificacoes push (permissao e estado)

/// Camada de permissao/estado que ja compila sem o Firebase.
/// O token FCM so e preenchido depois que o Firebase Messaging for configurado
/// (ver passos para o Murilo). Enquanto isso, token = nil e o site mostra a UI
/// de push sem id ate o token chegar.
@MainActor
final class NotificationManager: NSObject {
    static let shared = NotificationManager()

    /// Token FCM atual. Preenchido pelo Firebase quando configurado.
    private(set) var fcmToken: String?

    /// Fechamento disparado quando o token FCM chega/muda (ligado na WebView).
    var tokenUpdateHandler: ((String) -> Void)?

    private override init() { super.init() }

    func currentStatusString() async -> String {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return "granted"
        case .denied: return "denied"
        case .notDetermined: return "not_determined"
        @unknown default: return "not_determined"
        }
    }

    func requestPermission() async -> String {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            if granted {
                UIApplication.shared.registerForRemoteNotifications()
            }
        } catch {
            print("Push: erro ao pedir permissao: \(error.localizedDescription)")
        }
        return await currentStatusString()
    }

    /// Chamado pelo Firebase Messaging quando o token FCM chega/muda.
    func updateFCMToken(_ token: String) {
        fcmToken = token
        tokenUpdateHandler?(token)
    }
}

final class NativeBridge {
    weak var webView: WKWebView?
    private let storeManager: StoreKitManager
    private var lastSentProStatus: Bool?
    private var statusRefreshTask: Task<Void, Never>?
    init(storeManager: StoreKitManager) {
        self.storeManager = storeManager
    }
    func injectAvailablePrices() {
        Task { @MainActor in
            // As chaves usam o ID do site (ex.: "anualroleta"), nao o "_ios".
            let prices = Dictionary(uniqueKeysWithValues: storeManager.products.map {
                (ProductID.siteID(forAppStoreID: $0.id), $0.displayPrice)
            })
            guard let json = jsonString(prices) else { return }
            let isPro = storeManager.isPro ? "true" : "false"
            evaluate("""
            window.iosProductPrices = \(json);
            window.isNativePro = \(isPro);
            window.dispatchEvent(new CustomEvent('iosStoreKitReady', {
                detail: { prices: window.iosProductPrices, isPro: window.isNativePro }
            }));
            """)
        }
    }
    func refreshAndSendSubscriptionStatus(force: Bool = false) {
        statusRefreshTask?.cancel()
        statusRefreshTask = Task { @MainActor in
            await storeManager.restorePurchases()
            guard !Task.isCancelled else { return }
            injectAvailablePrices()
            sendProStatus(force: force)
        }
    }
    /// Acao "restore" do app novo: sincroniza com a App Store (pode pedir senha)
    /// e SEMPRE responde iosSubscriptionStatus, mesmo sem assinatura ou com erro.
    func restoreViaAppStoreSync() {
        statusRefreshTask?.cancel()
        statusRefreshTask = Task { @MainActor in
            do {
                try await AppStore.sync()
            } catch {
                print("NativeBridge: AppStore.sync falhou: \(error.localizedDescription)")
            }
            await storeManager.updatePurchasedProducts()
            guard !Task.isCancelled else { return }
            injectAvailablePrices()
            sendProStatus(force: true)
        }
    }
    func sendBillingInProgress() {
        evaluate("""
        window.dispatchEvent(new CustomEvent('iosBillingInProgress'));
        """)
    }
    func sendPurchasePending() {
        print("NativeBridge: compra pendente")
        evaluate("""
        window.__iosBillingInFlight = false;
        window.dispatchEvent(new CustomEvent('iosPurchasePending'));
        \(unlockInteractionScript)
        """)
    }
    func sendPurchaseCancelled() {
        print("NativeBridge: compra cancelada ou nao verificada")
        evaluate("""
        window.__iosBillingInFlight = false;
        window.dispatchEvent(new CustomEvent('iosPurchaseCancelled'));
        \(unlockInteractionScript)
        """)
    }
    func sendPurchaseResult(
        success: Bool,
        product: Product?,
        transactionID: UInt64? = nil,
        originalTransactionID: UInt64? = nil
    ) {
        print("NativeBridge: enviando resultado: \(success)")
        let isProJS = success ? "true" : "false"
        // O site espera o ID do site (ex.: "anualroleta"), nao o "_ios".
        let siteProductID = product.map { ProductID.siteID(forAppStoreID: $0.id) } ?? ""
        let productJSON = jsonString(siteProductID) ?? "null"
        let transactionJSON = transactionID.map { "\"\($0)\"" } ?? "null"
        let originalTransactionJSON = originalTransactionID.map { "\"\($0)\"" } ?? "null"
        lastSentProStatus = success
        // Nao recarregar a WebView; a propria aplicacao React deve atualizar o estado.
        webView?.isUserInteractionEnabled = true
        webView?.scrollView.isScrollEnabled = true
        evaluate("""
        window.__iosBillingInFlight = false;
        window.isNativePro = \(isProJS);
        try {
            localStorage.setItem('manprime_is_pro', '\(isProJS)');
        } catch (error) {
            console.log('[iOS Billing] falha localStorage:', error);
        }
        \(unlockInteractionScript)
        try {
            window.dispatchEvent(new CustomEvent('iosPurchaseResult', {
                detail: { success: \(isProJS), productId: \(productJSON), transactionId: \(transactionJSON), originalTransactionId: \(originalTransactionJSON) }
            }));
            window.dispatchEvent(new CustomEvent('iosSubscriptionStatus', {
                detail: { isPro: \(isProJS) }
            }));
        } catch (error) {
            console.error('[iOS Billing] erro nos eventos:', error);
        }
        setTimeout(function() {
            try {
                if (typeof window.handleAndroidPurchaseResult === 'function') {
                    window.handleAndroidPurchaseResult(\(isProJS));
                }
            } catch (error) {
                console.error('[iOS Billing] erro no callback do site:', error);
            }
        }, 0);
        """)
    }
    private var unlockInteractionScript: String {
        """
        (function() {
            window.__iosBillingInFlight = false;
            document.querySelectorAll('[data-ios-disabled-during-purchase]').forEach(function(element) {
                element.disabled = false;
                element.removeAttribute('data-ios-disabled-during-purchase');
            });
            window.dispatchEvent(new CustomEvent('iosBillingUnlocked'));
        })();
        """
    }
    func sendProStatus(force: Bool = false) {
        Task { @MainActor in
            let isPro = storeManager.isPro
            guard force || lastSentProStatus != isPro else { return }
            lastSentProStatus = isPro
            let jsValue = isPro ? "true" : "false"
            evaluate("""
            window.isNativePro = \(jsValue);
            window.dispatchEvent(new CustomEvent('iosSubscriptionStatus', {
                detail: { isPro: \(jsValue) }
            }));
            // Status da assinatura nao e resultado de uma compra.
            // O React recebe apenas iosSubscriptionStatus acima.
            """)
        }
    }
    // MARK: - Notificacoes push

    /// Mantem window.__manprimeIOSPush = { status, token } atualizado no site.
    func injectPushState() {
        Task { @MainActor in
            let status = await NotificationManager.shared.currentStatusString()
            updatePushGlobal(status: status, token: NotificationManager.shared.fcmToken)
        }
    }
    func requestNotificationPermission() {
        Task { @MainActor in
            let status = await NotificationManager.shared.requestPermission()
            updatePushGlobal(status: status, token: NotificationManager.shared.fcmToken)
            let statusJSON = jsonString(status) ?? "\"not_determined\""
            evaluate("""
            window.dispatchEvent(new CustomEvent('notification-permission-result', {
                detail: { status: \(statusJSON) }
            }));
            """)
        }
    }
    /// Chamado quando o Firebase entregar/atualizar o token FCM.
    func onFCMTokenUpdated(_ token: String) {
        Task { @MainActor in
            let status = await NotificationManager.shared.currentStatusString()
            updatePushGlobal(status: status, token: token)
            evaluate("""
            window.dispatchEvent(new Event('manprime-push-id-ready'));
            """)
        }
    }
    private func updatePushGlobal(status: String, token: String?) {
        let statusJSON = jsonString(status) ?? "\"not_determined\""
        let tokenJSON = token.flatMap { jsonString($0) } ?? "null"
        evaluate("""
        window.__manprimeIOSPush = { status: \(statusJSON), token: \(tokenJSON) };
        """)
    }

    private func jsonString(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let string = String(data: data, encoding: .utf8) else { return nil }
        return string
    }
    private func evaluate(_ script: String) {
        webView?.evaluateJavaScript(script) { _, error in
            if let error {
                print("NativeBridge: JS falhou: \(error.localizedDescription)")
            }
        }
    }
}
