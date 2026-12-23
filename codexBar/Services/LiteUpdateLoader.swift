import Foundation

/// The static manifest is authoritative. The API is only queried if the manifest cannot be used.
struct LiteUpdateLoader: AppUpdateReleaseLoading {
    static let feedURL = URL(string: "https://raw.githubusercontent.com/Alukardo/codexBarLite/main/release-feed/stable.json")!
    static let apiURL = URL(string: "https://api.github.com/repos/Alukardo/codexBarLite/releases")!
    private static let releases = "https://github.com/Alukardo/codexBarLite/releases"
    let environment: AppUpdateEnvironmentProviding
    var session: URLSession = .shared

    func loadLatestRelease() async throws -> AppUpdateRelease {
        try Task.checkCancellation()
        do {
            var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == Self.feedURL, data.count <= 512 * 1024 else { throw AppUpdateError.invalidResponse }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let feed = try decoder.decode(AppUpdateFeed.self, from: data)
            guard feed.schemaVersion == 1, feed.channel == "stable" else { throw AppUpdateError.invalidResponse }
            return try validate(feed.release)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            guard environment.githubReleasesURL == Self.apiURL else { throw AppUpdateError.missingReleasesURL }
            let api = LiveGitHubReleasesUpdateLoader(environment: environment, session: session)
            return try validate(await api.loadLatestRelease())
        }
    }

    private func validate(_ release: AppUpdateRelease) throws -> AppUpdateRelease {
        guard release.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              release.deliveryMode == .guidedDownload else { throw AppUpdateError.invalidResponse }
        let tag = "v" + release.version
        let page = Self.releases + "/tag/" + tag
        let prefix = Self.releases + "/download/" + tag + "/"
        guard release.downloadPageURL.absoluteString == page, release.releaseNotesURL.absoluteString == page,
              release.artifacts.allSatisfy({ artifact in
                  let name = artifact.downloadURL.lastPathComponent
                  return artifact.downloadURL.absoluteString == prefix + name &&
                      name.lowercased().hasSuffix("." + artifact.format.rawValue) &&
                      artifact.sha256?.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
              }) else { throw AppUpdateError.invalidResponse }
        _ = try AppUpdateArtifactSelector.selectArtifact(for: environment.architecture, artifacts: release.artifacts)
        return release
    }
}
