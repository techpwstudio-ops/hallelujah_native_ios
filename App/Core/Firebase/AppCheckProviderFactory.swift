import DeviceCheck
import FirebaseAppCheck
import FirebaseCore

/// Release builds attest with App Attest (Apple's stronger check; the
/// entitlement is in Hallelujah.entitlements), and with DeviceCheck on devices
/// that can't do App Attest. Same choice as the Flutter app's
/// `AppleAppAttestWithDeviceCheckFallbackProvider` (`main.dart`). Needs the
/// App Attest provider registered for the iOS app in the Firebase console,
/// next to DeviceCheck. Debug builds use the debug provider.
final class HallelujahAppCheckProviderFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> (any AppCheckProvider)? {
        #if DEBUG
        return AppCheckDebugProvider(app: app)
        #else
        if DCAppAttestService.shared.isSupported, let appAttest = AppAttestProvider(app: app) {
            return appAttest
        }
        return DeviceCheckProvider(app: app)
        #endif
    }
}
