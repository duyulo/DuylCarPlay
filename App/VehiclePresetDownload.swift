import CryptoKit
import Foundation

enum VehiclePresetDownload {
    struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let size: Int
            let digest: String?
        }
        let assets: [Asset]
        var draft: Bool?
        var prerelease: Bool?
    }

    struct Candidate {
        let asset: Release.Asset
        let source: String
        var id: String { String(asset.name.dropLast(".cwprofile".count)) }
    }

    private enum HTTPFailure: Error { case notFound }

    static func fetch(_ link: String, matching id: String? = nil,
                      using read: (URL, Int) async throws -> Data = read) async throws -> (VehiclePreset, String) {
        guard let candidate = try await candidates(link, matching: id, using: read).first else {
            throw VehiclePreset.Failure.invalid
        }
        let package = try await download(candidate, using: read)
        guard package.groupName == nil else { throw VehiclePreset.Failure.incompatible }
        return (package.profiles[0], candidate.source)
    }

    static func candidates(_ link: String, matching id: String? = nil,
                           using read: (URL, Int) async throws -> Data = read) async throws -> [Candidate] {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased().hasPrefix("github.com/") ? "https://" + trimmed : trimmed
        guard let url = URL(string: normalized),
              url.scheme == "https", url.host?.lowercased() == "github.com", url.port == nil,
              url.user == nil, url.password == nil else { throw VehiclePreset.Failure.invalid }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts.prefix(2).allSatisfy({
            $0.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil &&
                $0 != "." && $0 != ".."
        }) else { throw VehiclePreset.Failure.invalid }
        let repository = parts.prefix(2).joined(separator: "/").lowercased()
        let source = "https://github.com/" + repository
        let endpoint = URL(string: "https://api.github.com/repos/\(repository)/releases")!

        func assets(in release: Release) -> [Candidate] {
            release.assets.compactMap { asset in
                guard asset.name.hasSuffix(".cwprofile"), (1...VehiclePreset.maximumBytes).contains(asset.size),
                      asset.browser_download_url.absoluteString.lowercased().hasPrefix(source + "/releases/download/"),
                      asset.digest != nil, id.map({ asset.name == $0 + ".cwprofile" }) ?? true else { return nil }
                return Candidate(asset: asset, source: source)
            }
        }

        let decoder = JSONDecoder()
        switch Array(parts.dropFirst(2)) {
        case [], ["releases"], ["releases", "latest"]:
            do {
                let data = try await read(endpoint.appendingPathComponent("latest"), 512 * 1024)
                let latest = assets(in: try decoder.decode(Release.self, from: data))
                if !latest.isEmpty { return latest }
            } catch HTTPFailure.notFound {}
            var list = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            list.queryItems = [URLQueryItem(name: "per_page", value: "15")]
            let data = try await read(list.url!, 2 * 1024 * 1024)
            let releases = try decoder.decode([Release].self, from: data)
            for release in releases where release.draft != true && release.prerelease != true {
                let found = assets(in: release)
                if !found.isEmpty { return found }
            }
            return []
        case let suffix where suffix.count == 3 && suffix[0] == "releases" && suffix[1] == "tag"
            && suffix[2] != "." && suffix[2] != "..":
            let url = endpoint.appendingPathComponent("tags").appendingPathComponent(suffix[2])
            return assets(in: try decoder.decode(Release.self, from: await read(url, 512 * 1024)))
        default: throw VehiclePreset.Failure.invalid
        }
    }

    static func download(_ candidate: Candidate,
                         using read: (URL, Int) async throws -> Data = read) async throws -> VehiclePresetPackage {
        let asset = candidate.asset
        let data = try await read(asset.browser_download_url, VehiclePreset.maximumBytes)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == asset.size, asset.digest == "sha256:" + hash else { throw VehiclePreset.Failure.invalid }
        let package = try VehiclePresetPackage.decode(data)
        guard candidate.id == package.id else { throw VehiclePreset.Failure.incompatible }
        return package
    }

    private static func read(_ url: URL, limit: Int) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.bytes(for: URLRequest(url: url, timeoutInterval: 20))
        if (response as? HTTPURLResponse)?.statusCode == 404 { throw HTTPFailure.notFound }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength <= limit else { throw VehiclePreset.Failure.invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw VehiclePreset.Failure.invalid }
            data.append(byte)
        }
        return data
    }
}
