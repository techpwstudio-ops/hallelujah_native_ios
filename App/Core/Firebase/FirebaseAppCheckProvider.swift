import FirebaseAppCheck

/// `DioApi.instance.getAppCheckLimitedToken()` (`lib/services/DioService.dart`):
/// `FirebaseAppCheck.instance.getLimitedUseToken()` wrapped in a
/// swallow-every-error-to-`nil` `try`/`catch`. `AppCheck.appCheck()
/// .limitedUseToken()` is the iOS SDK's equivalent — `try?` reproduces the
/// same "never let this fail the sign-in" tolerance.
///
/// Capped at 5 s: sign-in waits on this, the server only observes it on the
/// auth routes (`APP_CHECK_MODE_AUTH=monitor`), and a slow attestation must
/// not hold up the user's login. Same cap as the Flutter app.
struct FirebaseAppCheckProvider: AppCheckProviding {
    static let maxWait: Duration = .seconds(5)

    func limitedUseToken() async -> String? {
        let fetch = Task { (try? await AppCheck.appCheck().limitedUseToken())?.token }
        return await AsyncDeadline.value(of: fetch, within: Self.maxWait) ?? nil
    }
}
