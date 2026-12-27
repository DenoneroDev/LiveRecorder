import Foundation

struct DriveFileMeta {
    var id: String
    var md5: String?
    var size: Int64?
    var trashed: Bool
}

/// Kleine Drive-v3-Hülle (Ordner, Metadaten, Download, resumable-Session).
final class DriveAPI {
    let auth: DriveAuth
    private let session = URLSession(configuration: .default)
    private let folders = FolderResolver()

    init(auth: DriveAuth) { self.auth = auth }

    private func authorized(_ url: URL, method: String = "GET") async throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(try await auth.validAccessToken())", forHTTPHeaderField: "Authorization")
        return req
    }

    private func check(_ data: Data, _ resp: URLResponse) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw DriveError.http(code, String(data: data, encoding: .utf8)?.prefix(300).description ?? "") }
    }

    func folderID(for components: [String]) async throws -> String {
        try await folders.ensure(components) { name, parent in
            try await self.findOrCreateFolder(name: name, parent: parent)
        }
    }

    func resetFolderCache() async { await folders.reset() }

    private func findOrCreateFolder(name: String, parent: String) async throws -> String {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [
            .init(name: "q", value: "name = '\(escaped)' and '\(parent)' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false"),
            .init(name: "fields", value: "files(id,name)"),
            .init(name: "spaces", value: "drive"),
            .init(name: "pageSize", value: "5"),
        ]
        let (d, r) = try await session.data(for: try await authorized(c.url!))
        try check(d, r)
        if let files = (try JSONSerialization.jsonObject(with: d) as? [String: Any])?["files"] as? [[String: Any]],
           let id = files.first?["id"] as? String { return id }

        var req = try await authorized(URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": name, "mimeType": "application/vnd.google-apps.folder", "parents": [parent],
        ])
        let (d2, r2) = try await session.data(for: req)
        try check(d2, r2)
        guard let id = (try JSONSerialization.jsonObject(with: d2) as? [String: Any])?["id"] as? String else { throw DriveError.invalid("Ordner-ID fehlt") }
        return id
    }

    /// Startet eine resumable-Upload-Session und liefert die Session-URI.
    func startUploadSession(name: String, parent: String, existingID: String?, mime: String, size: Int64) async throws -> String {
        var c = URLComponents(string: "https://www.googleapis.com/upload/drive/v3/files" + (existingID.map { "/\($0)" } ?? ""))!
        c.queryItems = [.init(name: "uploadType", value: "resumable"), .init(name: "fields", value: "id,md5Checksum,size")]
        var req = try await authorized(c.url!, method: existingID == nil ? "POST" : "PATCH")
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue(mime, forHTTPHeaderField: "X-Upload-Content-Type")
        req.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        req.httpBody = try JSONSerialization.data(withJSONObject: existingID == nil ? ["name": name, "parents": [parent]] : [:])
        let (d, r) = try await session.data(for: req)
        try check(d, r)
        guard let loc = (r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") else { throw DriveError.invalid("Upload-Session fehlt") }
        return loc
    }

    func metadata(id: String) async throws -> DriveFileMeta {
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(id)")!
        c.queryItems = [.init(name: "fields", value: "id,md5Checksum,size,trashed")]
        let (d, r) = try await session.data(for: try await authorized(c.url!))
        try check(d, r)
        let j = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        return DriveFileMeta(id: id, md5: j["md5Checksum"] as? String, size: (j["size"] as? String).flatMap(Int64.init), trashed: j["trashed"] as? Bool ?? false)
    }

    func download(id: String, to dest: URL) async throws {
        let req = try await authorized(URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!)
        let (tmp, resp) = try await session.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw DriveError.http(code, "Download") }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }
}

actor FolderResolver {
    private var cache: [String: String] = [:]
    private var inflight: [String: Task<String, Error>] = [:]

    func reset() { cache = [:]; inflight = [:] }

    func ensure(_ components: [String], create: @escaping (String, String) async throws -> String) async throws -> String {
        var parent = "root"
        var key = ""
        for c in components {
            key += "/" + c
            if let id = cache[key] { parent = id; continue }
            let task: Task<String, Error>
            if let t = inflight[key] { task = t } else {
                let p = parent
                task = Task { try await create(c, p) }
                inflight[key] = task
            }
            do {
                let id = try await task.value
                cache[key] = id
                inflight[key] = nil
                parent = id
            } catch {
                inflight[key] = nil
                throw error
            }
        }
        return parent
    }
}
