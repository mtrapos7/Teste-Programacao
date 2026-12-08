
import UIKit
import AppTrackingTransparency
import FBSDKCoreKit
import UserNotifications
import FirebaseCore
import FirebaseMessaging

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {

        // MARK: - Firebase
        FirebaseApp.configure()
        Messaging.messaging().delegate = self

        // Mostra as notificacoes tambem com o app aberto.
        UNUserNotificationCenter.current().delegate = self

        // MARK: - Diagnostico Meta SDK
        // Ativo somente durante testes no Xcode.
        #if DEBUG
        Settings.shared.loggingBehaviors.insert(.appEvents)
        Settings.shared.loggingBehaviors.insert(.graphAPIDebugInfo)
        print("Meta SDK: logs de diagnostico ativados")
        #endif

        // MARK: - Inicializacao Meta SDK

        ApplicationDelegate.shared.application(
            application,
            didFinishLaunchingWithOptions: launchOptions
        )

        Settings.shared.isAutoLogAppEventsEnabled = true

        // Nunca coletar o identificador de publicidade
        // antes do consentimento do usuario.
        if #available(iOS 14.0, *) {
            Settings.shared.isAdvertiserIDCollectionEnabled =
                ATTrackingManager.trackingAuthorizationStatus == .authorized
        } else {
            Settings.shared.isAdvertiserIDCollectionEnabled = true
        }

        print("Meta SDK: inicializado")

        return true
    }

    // MARK: - Ciclo de vida

    func applicationDidBecomeActive(_ application: UIApplication) {
        requestTrackingPermissionIfNeeded()
    }

    // MARK: - Notificacoes push (APNs)
    // O token APNs e repassado ao Firebase Messaging quando ele estiver
    // configurado (ver passos pendentes). Sem o Firebase, apenas registramos.

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        // Repassa o token APNs ao Firebase Messaging.
        Messaging.messaging().apnsToken = deviceToken
        print("Push: token APNs repassado ao Firebase")
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("Push: falha ao registrar APNs: \(error.localizedDescription)")
    }

    // Mostra a notificacao mesmo com o app em primeiro plano.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Permissao de rastreamento

    private func requestTrackingPermissionIfNeeded() {

        guard #available(iOS 14.0, *) else {
            return
        }

        guard Bundle.main.object(
            forInfoDictionaryKey: "NSUserTrackingUsageDescription"
        ) != nil else {

            print("ATT: NSUserTrackingUsageDescription nao configurado no Info.plist")

            Settings.shared.isAdvertiserIDCollectionEnabled = false

            return
        }

        let status = ATTrackingManager.trackingAuthorizationStatus

        if status == .notDetermined {

            ATTrackingManager.requestTrackingAuthorization {
                [weak self] newStatus in

                DispatchQueue.main.async {
                    self?.applyTrackingStatus(newStatus)
                }
            }

        } else {
            applyTrackingStatus(status)
        }
    }

    // MARK: - Aplicar status ATT

    private func applyTrackingStatus(
        _ status: ATTrackingManager.AuthorizationStatus
    ) {

        let authorized = (status == .authorized)

        Settings.shared.isAdvertiserIDCollectionEnabled = authorized

        if #available(iOS 17.0, *) {
            // O SDK consulta o status ATT no sistema.
        } else {
            Settings.shared.isAdvertiserTrackingEnabled = authorized
        }

        print(
            "ATT status: \(status.rawValue); IDFA permitido: \(authorized)"
        )
    }
}

// MARK: - Firebase Messaging

extension AppDelegate: MessagingDelegate {
    func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        guard let fcmToken else { return }
        print("Push: token FCM recebido")
        Task { @MainActor in
            NotificationManager.shared.updateFCMToken(fcmToken)
        }
    }
}
