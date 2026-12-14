import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Sends periodic playback heartbeat pulses (every ~10s while playing, plus pause/stop/complete)
/// to the standalone Nuvio Companion backend so watch history, episode position, and series
/// "Up Next" stay synchronized across multiple Apple TVs.
final class CompanionHeartbeatClient: @unchecked Sendable {
    static let shared = CompanionHeartbeatClient()

    /// UserDefaults key allowing the companion backend URL to be customized per device.
    static let baseURLDefaultsKey = "companion_backend_base_url"
    static let defaultBaseURL = "http://192.168.1.237:7080"

    private let session: URLSession
    private let lock = NSLock()
    private var lastSentAt: Date = .distantPast
    private var lastSentContentKey: String = ""

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        self.session = URLSession(configuration: config)
    }

    var baseURLString: String {
        let stored = UserDefaults.standard.string(forKey: Self.baseURLDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored, !stored.isEmpty {
            return stored.hasSuffix("/") ? String(stored.dropLast()) : stored
        }
        return Self.defaultBaseURL
    }

    private var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return "Apple TV"
        #endif
    }

    func sendHeartbeat(
        profileId: String?,
        contentId: String,
        contentType: String,
        title: String,
        poster: String?,
        season: Int?,
        episode: Int?,
        episodeTitle: String?,
        nextSeason: Int?,
        nextEpisode: Int?,
        positionSec: Double,
        durationSec: Double,
        state: String,
        force: Bool = false
    ) {
        guard !contentId.isEmpty,
              let url = URL(string: "\(baseURLString)/api/playback/heartbeat") else {
            return
        }

        let contentKey = "\(contentId):S\(season ?? 0)E\(episode ?? 0):\(state)"
        let now = Date()
        lock.lock()
        let elapsed = now.timeIntervalSince(lastSentAt)
        let sameKey = (contentKey == lastSentContentKey)
        if !force && sameKey && elapsed < 8.0 {
            lock.unlock()
            return
        }
        lastSentAt = now
        lastSentContentKey = contentKey
        lock.unlock()

        var payload: [String: Any] = [
            "profileId": (profileId?.isEmpty == false ? profileId! : "default"),
            "contentId": contentId,
            "contentType": (season ?? 0) > 0 || (episode ?? 0) > 0 ? "series" : contentType,
            "title": title,
            "poster": poster ?? "",
            "season": season ?? 0,
            "episode": episode ?? 0,
            "episodeTitle": episodeTitle ?? "",
            "nextSeason": nextSeason ?? 0,
            "nextEpisode": nextEpisode ?? 0,
            "positionSec": max(0, positionSec),
            "durationSec": max(0, durationSec),
            "state": state,
            "deviceName": deviceName,
        ]
        if let nextSeason, nextSeason > 0, let nextEpisode, nextEpisode > 0 {
            payload["nextSeason"] = nextSeason
            payload["nextEpisode"] = nextEpisode
        }

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        session.dataTask(with: request) { _, _, _ in
            // Best-effort LAN pulse; never block or disrupt Apple TV playback.
        }.resume()
    }

    struct CompanionResumeInfo: Sendable {
        let positionSec: Double
        let durationSec: Double
        let completed: Bool
        let season: Int
        let episode: Int
    }

    /// Queries the companion backend for saved cross-Apple-TV resume position.
    /// Uses a short timeout so playback startup is never delayed if the LAN backend is unreachable.
    func fetchResumePosition(
        profileId: String?,
        contentId: String,
        season: Int?,
        episode: Int?
    ) async -> CompanionResumeInfo? {
        guard !contentId.isEmpty,
              let encodedId = contentId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        let resolvedProfile = (profileId?.isEmpty == false ? profileId! : "default")
        var components = URLComponents(string: "\(baseURLString)/api/progress/\(encodedId)")
        components?.queryItems = [
            URLQueryItem(name: "profileId", value: resolvedProfile),
            URLQueryItem(name: "season", value: String(season ?? 0)),
            URLQueryItem(name: "episode", value: String(episode ?? 0)),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let pos = (json["position_sec"] as? NSNumber)?.doubleValue ?? 0
            let dur = (json["duration_sec"] as? NSNumber)?.doubleValue ?? 0
            let completedInt = (json["completed"] as? NSNumber)?.intValue ?? 0
            let completedBool = (json["completed"] as? Bool) ?? (completedInt != 0)
            let s = (json["season"] as? NSNumber)?.intValue ?? (season ?? 0)
            let e = (json["episode"] as? NSNumber)?.intValue ?? (episode ?? 0)
            return CompanionResumeInfo(
                positionSec: pos,
                durationSec: dur,
                completed: completedBool,
                season: s,
                episode: e
            )
        } catch {
            return nil
        }
    }

    /// Pre-seeds the local companion addon manifest URL on first boot so Apple TV clients
    /// immediately surface the companion catalogs and stream provider without manual entry.
    static let seededAddonFlagKey = "nuvio.tv.companion.seededDefaultAddon.v1"

    func seedDefaultAddonIfNeeded() {
        let flagDefaults = UserDefaults.standard
        guard !flagDefaults.bool(forKey: Self.seededAddonFlagKey) else { return }
        flagDefaults.set(true, forKey: Self.seededAddonFlagKey)

        let manifestURLString = "\(baseURLString)/manifest.json"
        var prefs = CinemetaCatalogRepository.configuredStreamAddonPreferences(in: ProfileSettings.current)
        let alreadyConfigured = prefs.contains {
            $0.url.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(manifestURLString) == .orderedSame
        }
        if !alreadyConfigured {
            prefs.insert(StreamAddonPreference(url: manifestURLString, enabled: true, name: "Nuvio Companion"), at: 0)
            CinemetaCatalogRepository.setConfiguredStreamAddonPreferences(
                prefs,
                in: ProfileSettings.current,
                isLocalEdit: false
            )
        }
    }
}
