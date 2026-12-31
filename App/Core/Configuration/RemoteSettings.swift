import Foundation
import Observation

/// Mirrors `SettingsService`'s getters and their exact fallback values
/// (`lib/services/settings_service.dart`) — `freeTrialPeriod` (45),
/// `adsEnabled` (true), `showSubscription` (false), `cdnUrl` (an
/// environment-specific CloudFront URL).
///
/// Populated by `AppDataSync` (the port of `DataService.getInitData()`), which
/// calls `RemoteSettings.apply(settings:)` with the `settings` map of every
/// `/dashboard/init` response. On the dev branch `SettingsService.init()` IS
/// called from `main()` — `RemoteSettings.restore()` is its counterpart,
/// called from `HallelujahApp.init()` — so the last-known values are live
/// from the first frame and the hardcoded fallbacks only apply on a first
/// launch with no cached payload.
///
/// Getters that are hardcoded constants in Dart regardless of remote data
/// (`showVideoAds`, `minSecondsPlayedForAds`, `nativeAdsSegment`, …) aren't
/// modeled here — they aren't settings, they're Ads-milestone constants, and
/// belong wherever that milestone actually needs them.
struct RemoteSettings: Sendable, Equatable {
    var freeTrialPeriod: Int
    var adsEnabled: Bool
    var showSubscription: Bool
    /// A full URL string (Dart's `cdnUrl`), not a bare host — see
    /// `ArtworkURLResolver`, the one consumer, for why.
    var cdnUrl: String
    /// Version of the server's CDN answer (`settings.cdn.version`); 0 = none.
    /// An `app.cdn.changed` push with a version at or below this is ignored.
    var cdnVersion: Int = 0
    /// Encrypt a download as soon as it finishes (`OfflineMediaVault`).
    /// Remote switch from the admin panel (`offlineEncryptDownloads`), so a
    /// bad build can be paused without a release. Playback of files already
    /// encrypted never depends on it.
    var offlineEncryptDownloads: Bool = true
    /// Encrypt downloads saved before encryption existed, in the background
    /// (`offlineEncryptMigrate`). Same remote switch idea.
    var offlineEncryptMigrate: Bool = true

    /// `configuration.cdnHost` is already the same per-environment
    /// CloudFront host Dart's own fallback ternary resolves to (see the
    /// T15 Production.xcconfig fix note) — reusing it here keeps that host
    /// defined in exactly one place instead of re-hardcoding it.
    static func defaults(configuration: AppConfiguration = .current) -> RemoteSettings {
        RemoteSettings(
            freeTrialPeriod: 45,
            adsEnabled: true,
            showSubscription: false,
            cdnUrl: "https://\(configuration.cdnHost)"
        )
    }
}

extension RemoteSettings {
    /// Applies the `settings` map of a `/dashboard/init` response the way
    /// `SettingsService`'s getters read it (`settings_service.dart`):
    /// `adsEnabled` / `showSubscription` are parsed with `bool.tryParse
    /// ('${data[key]}')` — so a JSON bool or the strings "true"/"false" count
    /// and anything else falls back to the default — and `cdnUrl` is used when
    /// present, else the per-environment default. `freeTrialPeriod` has no
    /// remote source in Dart (`SettingsService` has no such getter) and keeps
    /// its default.
    static func resolved(from settings: [String: Any], configuration: AppConfiguration = .current) -> RemoteSettings {
        var result = RemoteSettings.defaults(configuration: configuration)
        result.adsEnabled = parseBool(settings["adsEnabled"]) ?? true
        result.showSubscription = parseBool(settings["showSubscription"]) ?? false
        result.offlineEncryptDownloads = parseBool(settings["offlineEncryptDownloads"]) ?? true
        result.offlineEncryptMigrate = parseBool(settings["offlineEncryptMigrate"]) ?? true
        if let cdn = settings["cdn"] as? [String: Any], let url = activeCDNURL(cdn) {
            // The admin can switch media between CloudFront and Bunny CDN
            // (backend docs/features/cdn-switching.md). The server sends both
            // hosts and which one is active; the app uses the active one.
            result.cdnUrl = url
            result.cdnVersion = (cdn["version"] as? Int) ?? Int("\(cdn["version"] ?? "")") ?? 0
        } else if let cdnUrl = settings["cdnUrl"] as? String, !cdnUrl.isEmpty {
            result.cdnUrl = cdnUrl
        }
        return result
    }

    /// `urls[active]`, else `activeUrl`. Nil when neither is a usable string.
    static func activeCDNURL(_ cdn: [String: Any]) -> String? {
        if let active = cdn["active"] as? String,
           let urls = cdn["urls"] as? [String: Any],
           let url = urls[active] as? String, !url.isEmpty {
            return url
        }
        if let url = cdn["activeUrl"] as? String, !url.isEmpty { return url }
        return nil
    }

    /// `bool.tryParse('$value')`: exactly `true` / `false` (case-sensitive).
    static func parseBool(_ value: Any?) -> Bool? {
        switch value {
        case let bool as Bool: return bool
        case let text as String:
            if text == "true" { return true }
            if text == "false" { return false }
            return nil
        default: return nil
        }
    }

    private static let persistenceKey = "remoteSettings"

    /// `SettingsService.set(settings)`: replaces the whole map (a key the
    /// server stopped sending reverts to its default) and persists it so the
    /// next cold start already has it.
    @MainActor
    static func apply(settings: [String: Any], store: any KeyValueStoring = UserDefaultsKeyValueStore()) {
        current = resolved(from: settings)
        if let data = try? JSONSerialization.data(withJSONObject: settings) {
            store.setData(data, forKey: persistenceKey)
        }
    }

    /// `SettingsService.applyCdn`: puts `GET /config/cdn`'s answer into the
    /// persisted settings map (keeping every other key) and re-applies it, so
    /// artwork switches host at once and the next cold start keeps it.
    @MainActor
    static func applyCDN(_ cdn: [String: Any], store: any KeyValueStoring = UserDefaultsKeyValueStore()) {
        var settings: [String: Any] = [:]
        if let data = store.data(forKey: persistenceKey),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            settings = saved
        }
        settings["cdn"] = cdn
        if let url = activeCDNURL(cdn) { settings["cdnUrl"] = url }
        apply(settings: settings, store: store)
    }

    /// `SettingsService.init()` (called from `main()`): restore the last
    /// known map before the first frame, so a launch with no signal does not
    /// run on defaults (which hides the premium button).
    @MainActor
    static func restore(store: any KeyValueStoring = UserDefaultsKeyValueStore()) {
        guard let data = store.data(forKey: persistenceKey),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        current = resolved(from: settings)
    }

    nonisolated(unsafe) private static var storage = RemoteSettings.defaults()

    /// The running app's one shared settings value, following
    /// `DependencyContainer.current`'s precedent for "the thing the app
    /// actually reads from" — settings are read from call sites all over
    /// the app (same as Dart's `SettingsService.instance`), not resolved
    /// per-use through DI.
    ///
    /// Reading it from a SwiftUI `body` registers an observation on
    /// `RemoteSettingsRevision`, so a view that gates on `showSubscription`
    /// re-renders when `/dashboard/init` lands — what Dart's
    /// `settingsProvider` / `revision` notifier is for.
    static var current: RemoteSettings {
        get {
            _ = RemoteSettingsRevision.shared.value
            return storage
        }
        set {
            storage = newValue
            RemoteSettingsRevision.shared.value += 1
        }
    }
}

/// `SettingsService.revision` — bumped every time the settings change.
@Observable
final class RemoteSettingsRevision: @unchecked Sendable {
    static let shared = RemoteSettingsRevision()
    var value = 0
    private init() {}
}
