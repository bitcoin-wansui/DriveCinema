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

struct DrivePermission: Decodable, Equatable, Sendable {
    let id: String
    let type: String
    let role: String
    var allowFileDiscovery: Bool?
    var permissionDetails: [Detail]?
    struct Detail: Decodable, Equatable, Sendable { var inherited: Bool? }
    var isPublic: Bool { type == "anyone" && ["reader", "commenter", "writer"].contains(role) }
    var isInherited: Bool { permissionDetails?.contains { $0.inherited == true } == true }
}

struct DriveSharingState: Sendable {
    let file: DriveFile
    let permissions: [DrivePermission]
    var isPublic: Bool { permissions.contains(where: \.isPublic) }
    var link: SharedDriveLink? { try? SharedDriveLink(fileID: file.id, resourceKey: file.resourceKey) }
    var canPublish: Bool { file.isVideo && file.ownedByMe == true && file.capabilities?.canShare == true }

    func adding(_ permission: DrivePermission) -> DriveSharingState {
        var next = permissions
        if let index = next.firstIndex(where: { $0.id == permission.id }) {
            next[index] = permission
        } else {
            next.append(permission)
        }
        return DriveSharingState(file: file, permissions: next)
    }

    func removing(permissionID: String) -> DriveSharingState {
        DriveSharingState(file: file, permissions: permissions.filter { $0.id != permissionID })
    }
}

extension DriveClient {
    func sharingState(id: String, resourceKey: String? = nil) async throws -> DriveSharingState {
        let file = try await file(id: id, resourceKey: resourceKey)
        guard file.isVideo else { throw CinemaError.configuration("只能分享单个视频，不能公开文件夹。") }
        var permissions: [DrivePermission] = []
        var next: String?
        var seen: Set<String> = []
        repeat {
            var query = [URLQueryItem(name: "fields", value: "nextPageToken,permissions(id,type,role,allowFileDiscovery,permissionDetails(inherited))"), URLQueryItem(name: "pageSize", value: "100")]
            if let next { query.append(URLQueryItem(name: "pageToken", value: next)) }
            let (data, _) = try await perform(path: "files/\(id)/permissions", query: query, resourceKey: file.resourceKey)
            let page = try JSONDecoder().decode(PermissionPage.self, from: data)
            permissions += page.permissions; next = page.nextPageToken
            if let next, !seen.insert(next).inserted { throw CinemaError.invalidResponse }
        } while next != nil
        return DriveSharingState(file: file, permissions: permissions)
    }

    /// Returns nil when already public. The caller records only a permission actually created here.
    func publishVideo(id: String, resourceKey: String? = nil) async throws -> DrivePermission? {
        let state = try await sharingState(id: id, resourceKey: resourceKey)
        return try await publishVideo(using: state)
    }

    /// Publishes in a single POST using an already-loaded sharing state.
    func publishVideo(using state: DriveSharingState) async throws -> DrivePermission? {
        guard state.canPublish else { throw CinemaError.configuration("只能公开你拥有且允许分享的视频，请到 Google Drive 检查共享设置。") }
        if state.isPublic { return nil }
        guard state.file.copyRequiresWriterPermission != true else {
            throw CinemaError.configuration("此视频禁止查看者下载，无法在 App 播放。请先在 Google Drive 允许查看者下载，再公开。")
        }
        let body = Data(#"{"type":"anyone","role":"reader","allowFileDiscovery":false}"#.utf8)
        let (data, _) = try await perform(path: "files/\(state.file.id)/permissions",
                                          query: [URLQueryItem(name: "fields", value: "id,type,role,allowFileDiscovery")],
                                          resourceKey: state.file.resourceKey, method: "POST", body: body)
        let permission = try JSONDecoder().decode(DrivePermission.self, from: data)
        guard permission.isPublic, permission.role == "reader" else { throw CinemaError.invalidResponse }
        return permission
    }

    /// Only a locally recorded creation receipt may be passed here. Never remove pre-existing grants.
    func revokePublishedVideo(id: String, permissionID: String, resourceKey: String? = nil) async throws {
        guard SharedDriveLink.isValidComponent(permissionID) else { throw CinemaError.invalidResponse }
        let state = try await sharingState(id: id, resourceKey: resourceKey)
        try await revokePublishedVideo(using: state, permissionID: permissionID)
    }

    /// Revokes in a single DELETE using an already-loaded sharing state.
    func revokePublishedVideo(using state: DriveSharingState, permissionID: String) async throws {
        guard SharedDriveLink.isValidComponent(permissionID) else { throw CinemaError.invalidResponse }
        guard state.canPublish else { throw CinemaError.configuration("当前账号无法管理此视频的共享权限。") }
        guard let permission = state.permissions.first(where: { $0.id == permissionID }) else { return }
        guard permission.isPublic, permission.role == "reader", !permission.isInherited else {
            throw CinemaError.configuration("共享权限已改变或来自父目录，请到 Google Drive 管理。")
        }
        do {
            _ = try await perform(path: "files/\(state.file.id)/permissions/\(permissionID)", query: [],
                                  resourceKey: state.file.resourceKey, method: "DELETE")
        } catch CinemaError.http(404) {
            // Permission is already gone on Drive.
        }
    }
}

private struct PermissionPage: Decodable {
    let permissions: [DrivePermission]
    let nextPageToken: String?
}
