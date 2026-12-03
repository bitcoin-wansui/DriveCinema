import Foundation

/// Only file IDs and link resource keys travel between accounts. OAuth tokens never enter a link.
struct SharedDriveLink: Equatable, Sendable {
    let fileID: String
    let resourceKey: String?

    static func isValidComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    init(fileID: String, resourceKey: String? = nil) throws {
        guard Self.isValidComponent(fileID), resourceKey.map(Self.isValidComponent) ?? true else {
            throw CinemaError.configuration("视频链接无效，请使用 Google Drive 视频分享链接。")
        }
        self.fileID = fileID; self.resourceKey = resourceKey
    }

    init(_ text: String) throws {
        guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else {
            throw CinemaError.configuration("视频链接无效。")
        }
        let items = url.queryItems ?? []
        func value(_ name: String) throws -> String? {
            let matches = items.filter { $0.name.lowercased() == name }
            guard matches.count <= 1 else { throw CinemaError.configuration("视频链接包含重复参数。") }
            return matches.first?.value
        }
        let id: String?
        if url.scheme?.lowercased() == "drivecinema", url.host?.lowercased() == "watch", url.path.isEmpty {
            id = try value("file")
        } else if url.scheme?.lowercased() == "https", url.host?.lowercased() == "drive.google.com" {
            let parts = url.path.split(separator: "/")
            if parts.count >= 3, parts[0] == "file", parts[1] == "d",
               parts.count == 3 || (parts.count == 4 && ["view", "preview", "edit"].contains(String(parts[3]))) {
                id = String(parts[2])
            } else if ["/open", "/uc"].contains(url.path) { id = try value("id") }
            else { id = nil }
        } else { id = nil }
        try self.init(fileID: id ?? "", resourceKey: try value("resourcekey"))
    }

    var appURL: URL { makeURL("drivecinema://watch", query: [URLQueryItem(name: "file", value: fileID)]) }
    var driveURL: URL { makeURL("https://drive.google.com/file/d/\(fileID)/view", query: []) }
    private func makeURL(_ base: String, query: [URLQueryItem]) -> URL {
        var parts = URLComponents(string: base)!
        let items = query + (resourceKey.map { [URLQueryItem(name: "resourcekey", value: $0)] } ?? [])
        if !items.isEmpty { parts.queryItems = items }
        return parts.url!
    }
}
