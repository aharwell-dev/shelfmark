import Foundation
import SwiftData
import CryptoKit
import UIKit

/// Keeps the catalog in step with a Shelfmark server, which the web companion reads and edits.
///
/// How it works: every record (bookcase, shelf, photo, book) has a stable `uid`. On each sync the
/// app serializes every record and compares it with a fingerprint of what the server last had;
/// anything different is sent, anything gone is sent as a deletion. The server answers with
/// everything changed since this device's cursor, which is applied locally. Conflicts resolve
/// to the most recent edit. Shelf photos are uploaded once, and downloaded if missing.
@MainActor
@Observable
final class SyncManager {
    static let shared = SyncManager()

    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?

    var serverURL: String {
        get { UserDefaults.standard.string(forKey: "syncServerURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "syncServerURL") }
    }
    var libraryName: String {
        get { UserDefaults.standard.string(forKey: "syncLibraryName") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "syncLibraryName") }
    }
    private var token: String {
        get { KeychainStore.get("sync-token") ?? "" }
        set { KeychainStore.set(newValue, for: "sync-token") }
    }
    private var cursor: Int {
        get { UserDefaults.standard.integer(forKey: "syncCursor") }
        set { UserDefaults.standard.set(newValue, forKey: "syncCursor") }
    }
    var isConnected: Bool { !token.isEmpty && !serverURL.isEmpty }

    // Fingerprints of what the server holds, and which photos it has.
    private struct State: Codable { var hashes: [String: String] = [:]; var uploadedPhotos: Set<String> = [] }
    private var state = State()
    private let stateURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sync-state.json")
    }()

    private var autoTask: Task<Void, Never>?
    private var saveObserver: NSObjectProtocol?
    private var pendingKick: Task<Void, Never>?

    private init() {
        if let data = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode(State.self, from: data) { state = s }
    }

    private func saveState() {
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }

    // MARK: Connecting

    struct ServerError: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// Creates a library on the server for this iPhone and uploads the whole catalog.
    func connect(server: String, signupCode: String, name: String, context: ModelContext) async throws {
        let base = Self.normalize(server)
        guard URL(string: base) != nil else { throw ServerError(message: "That server address isn't valid.") }
        var body: [String: Any] = ["name": name.isEmpty ? "My library" : name]
        if !signupCode.isEmpty { body["signupCode"] = signupCode }
        let res = try await request(base: base, path: "/api/libraries", method: "POST", json: body, auth: false)
        guard let newToken = res["token"] as? String else { throw ServerError(message: "The server didn't return a token.") }
        serverURL = base
        libraryName = name.isEmpty ? "My library" : name
        token = newToken
        cursor = 0
        state = State()
        saveState()
        await sync(context: context)
        startAutoSync(context: context)
    }

    func disconnect() {
        autoTask?.cancel()
        autoTask = nil
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        saveObserver = nil
        token = ""
        cursor = 0
        state = State()
        saveState()
        lastSync = nil
        lastError = nil
    }

    /// A six-digit code (valid ten minutes) and link that sign a browser in to this library.
    func browserSignIn() async throws -> (code: String, url: URL?, expires: Date) {
        let res = try await request(path: "/api/login-codes", method: "POST", json: [:])
        let code = res["code"] as? String ?? ""
        let url = (res["url"] as? String).flatMap(URL.init(string:))
        let expires = Date(timeIntervalSince1970: ((res["expiresAt"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        return (code, url, expires)
    }

    private static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") {
            // A server on the home network (a Mac's ".local" name or an IP address) runs plain HTTP;
            // anything else is assumed to be a hosted server with HTTPS.
            let host = t.split(separator: "/").first.map(String.init)?.split(separator: ":").first.map(String.init) ?? t
            let isLocal = host.lowercased().hasSuffix(".local") || host == "localhost"
                || host.allSatisfy { $0.isNumber || $0 == "." }
            t = (isLocal ? "http://" : "https://") + t
        }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    // MARK: Automatic sync

    /// Syncs now, then every minute while the app is open, and shortly after any local save.
    func startAutoSync(context: ModelContext) {
        guard isConnected, autoTask == nil || autoTask?.isCancelled == true else { return }
        autoTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync(context: context)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.kick(context: context) }
        }
    }

    /// Debounced sync after local edits.
    func kick(context: ModelContext, delay: Double = 3) {
        guard isConnected, !applyingRemote else { return }
        pendingKick?.cancel()
        pendingKick = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.sync(context: context)
        }
    }

    private var applyingRemote = false

    // MARK: Sync

    func sync(context: ModelContext) async {
        guard isConnected, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            ensureUIDs(context)
            let local = snapshot(context)
            let now = Date().timeIntervalSince1970 * 1000

            var changes: [[String: Any]] = []
            var pushed: [String: String] = [:]
            for (key, e) in local where state.hashes[key] != e.hash {
                changes.append(["kind": e.kind, "uid": e.uid, "updatedAt": now, "data": e.data])
                pushed[key] = e.hash
            }
            var removed: [String] = []
            for key in state.hashes.keys where local[key] == nil {
                let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                changes.append(["kind": parts[0], "uid": parts[1], "updatedAt": now, "deleted": true])
                removed.append(key)
            }

            let res = try await request(path: "/api/sync", method: "POST", json: ["since": cursor, "changes": changes])
            let remote = res["changes"] as? [[String: Any]] ?? []

            // Record what the server now holds for what we sent.
            for (k, h) in pushed { state.hashes[k] = h }
            for k in removed { state.hashes.removeValue(forKey: k) }

            if !remote.isEmpty {
                applyingRemote = true
                let appliedKeys = apply(remote, context: context)
                try? context.save()
                applyingRemote = false
                // Fingerprint the applied records as they now stand locally.
                let after = snapshot(context)
                for key in appliedKeys {
                    if let e = after[key] { state.hashes[key] = e.hash } else { state.hashes.removeValue(forKey: key) }
                }
            }
            cursor = (res["cursor"] as? NSNumber)?.intValue ?? cursor
            saveState()

            try await syncPhotos(context: context)
            lastSync = .now
            lastError = nil
        } catch {
            applyingRemote = false
            lastError = error.localizedDescription
        }
    }

    // MARK: Photos

    private func syncPhotos(context: ModelContext) async throws {
        let photos = (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? []
        for photo in photos where !photo.uid.isEmpty {
            if !photo.imageData.isEmpty && !state.uploadedPhotos.contains(photo.uid) {
                _ = try await request(path: "/api/photos/\(photo.uid)", method: "PUT", body: photo.imageData, contentType: "image/jpeg")
                state.uploadedPhotos.insert(photo.uid)
                saveState()
            } else if photo.imageData.isEmpty {
                if let data = try? await download(path: "/api/photos/\(photo.uid)") {
                    photo.imageData = data
                    state.uploadedPhotos.insert(photo.uid)
                }
            }
        }
        try? context.save()
    }

    // MARK: Identifiers

    /// Gives every record a stable uid (older records predate sync) and fixes any duplicates.
    private func ensureUIDs(_ context: ModelContext) {
        var seen = Set<String>()
        func fix(_ uid: inout String) {
            if uid.isEmpty || seen.contains(uid) { uid = UUID().uuidString }
            seen.insert(uid)
        }
        var changed = false
        for x in (try? context.fetch(FetchDescriptor<Room>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Cluster>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Bookcase>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Shelf>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Book>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        if changed {
            applyingRemote = true
            try? context.save()
            applyingRemote = false
        }
    }

    // MARK: Serializing

    private struct Entry { let kind: String; let uid: String; let data: [String: Any]; let hash: String }

    private func snapshot(_ context: ModelContext) -> [String: Entry] {
        var out: [String: Entry] = [:]
        func add(_ kind: String, _ uid: String, _ data: [String: Any]) {
            guard !uid.isEmpty else { return }
            out["\(kind):\(uid)"] = Entry(kind: kind, uid: uid, data: data, hash: Self.fingerprint(data))
        }
        for r in (try? context.fetch(FetchDescriptor<Room>())) ?? [] {
            add("room", r.uid, ["name": r.name, "sortOrder": r.sortOrder, "createdAt": ms(r.createdAt)])
        }
        for k in (try? context.fetch(FetchDescriptor<Cluster>())) ?? [] {
            add("cluster", k.uid, ["roomUid": k.room?.uid ?? "", "name": k.name, "sortOrder": k.sortOrder])
        }
        for c in (try? context.fetch(FetchDescriptor<Bookcase>())) ?? [] {
            add("bookcase", c.uid, ["name": c.name, "code": c.code, "room": c.roomName, "sortOrder": c.sortOrder,
                                    "shelfCount": c.shelfCount, "createdAt": ms(c.createdAt), "clusterUid": c.cluster?.uid ?? ""])
        }
        for s in (try? context.fetch(FetchDescriptor<Shelf>())) ?? [] {
            add("shelf", s.uid, ["bookcaseUid": s.bookcase?.uid ?? "", "number": s.number,
                                 "lastScanned": s.lastScanned.map { ms($0) as Any } ?? NSNull(), "contentsNote": s.contentsNote])
        }
        for p in (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? [] {
            add("photo", p.uid, ["shelfUid": p.shelf?.uid ?? "", "order": p.order, "pixelWidth": p.pixelWidth,
                                 "pixelHeight": p.pixelHeight, "capturedAt": ms(p.capturedAt), "fromVideo": p.fromVideo])
        }
        for b in (try? context.fetch(FetchDescriptor<Book>())) ?? [] {
            add("book", b.uid, bookData(b))
        }
        return out
    }

    private func bookData(_ b: Book) -> [String: Any] {
        [
            "title": b.title, "authorsText": b.authorsText, "spineText": b.spineText, "graphicNotes": b.graphicNotes,
            "colorHex": b.colorHex, "accentColorHex": b.accentColorHex, "confidence": b.confidence,
            "publisher": b.publisher, "year": b.year, "isbn": b.isbn, "lccn": b.lccn, "lcCallNumber": b.lcCallNumber,
            "lcClass": b.lcClass, "subjectsText": b.subjectsText, "catalogSource": b.catalogSource,
            "catalogStatusRaw": b.catalogStatusRaw, "notes": b.notes, "subtitle": b.subtitle, "edition": b.edition,
            "publicationPlace": b.publicationPlace, "authorHeading": b.authorHeading, "callNumberSource": b.callNumberSource,
            "catalogURL": b.catalogURL, "verified": b.verified, "position": b.position,
            "boxX0": b.boxX0, "boxX1": b.boxX1, "boxY0": b.boxY0, "boxY1": b.boxY1, "dateAdded": ms(b.dateAdded),
            "shelfUid": b.shelf?.uid ?? "", "photoUid": b.photo?.uid ?? "",
            "spineTitle": b.spineTitle, "spineAuthors": b.spineAuthors,
            "physicalDescription": b.physicalDescription, "genresText": b.genresText,
            "tableOfContents": b.tableOfContents, "catalogNotes": b.catalogNotes, "addedEntries": b.addedEntries,
            "recordSource": b.recordSource, "oclcNumber": b.oclcNumber, "callNumberLocal": b.callNumberLocal,
            "callNumberBasis": b.callNumberBasis, "noLCRecord": b.noLCRecord
        ]
    }

    /// Book fields added with RDA/MARC detail. While empty they are left out of the fingerprint, so
    /// adding them doesn't make every existing book look changed (and overwrite newer web edits).
    private static let optionalBookKeys: Set<String> = [
        "physicalDescription", "genresText", "tableOfContents", "catalogNotes", "addedEntries",
        "recordSource", "oclcNumber", "callNumberLocal", "callNumberBasis", "noLCRecord"
    ]

    private func ms(_ d: Date) -> Double { (d.timeIntervalSince1970 * 1000).rounded() }

    private static func fingerprint(_ data: [String: Any]) -> String {
        var data = data
        for key in optionalBookKeys {
            if let s = data[key] as? String, s.isEmpty { data.removeValue(forKey: key) }
            else if let b = data[key] as? Bool, !b { data.removeValue(forKey: key) }
        }
        let json = (try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Applying remote changes

    /// Applies server changes, parents before children. Returns the keys touched.
    private func apply(_ changes: [[String: Any]], context: ModelContext) -> [String] {
        let order = ["room": 0, "cluster": 1, "bookcase": 2, "shelf": 3, "photo": 4, "book": 5]
        let sorted = changes.sorted { (order[$0["kind"] as? String ?? ""] ?? 9) < (order[$1["kind"] as? String ?? ""] ?? 9) }

        var rooms = Dictionary(((try? context.fetch(FetchDescriptor<Room>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var clusters = Dictionary(((try? context.fetch(FetchDescriptor<Cluster>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var cases = Dictionary(((try? context.fetch(FetchDescriptor<Bookcase>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var shelves = Dictionary(((try? context.fetch(FetchDescriptor<Shelf>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var photos = Dictionary(((try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var books = Dictionary(((try? context.fetch(FetchDescriptor<Book>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })

        var keys: [String] = []
        for c in sorted {
            guard let kind = c["kind"] as? String, let uid = c["uid"] as? String, !uid.isEmpty else { continue }
            keys.append("\(kind):\(uid)")
            let deleted = c["deleted"] as? Bool ?? false
            let d = c["data"] as? [String: Any] ?? [:]

            switch kind {
            case "room":
                if deleted { if let x = rooms.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = rooms[uid] ?? {
                    let n = Room(name: "", sortOrder: 0); n.uid = uid; context.insert(n); rooms[uid] = n; return n
                }()
                x.name = str(d, "name"); x.sortOrder = int(d, "sortOrder")

            case "cluster":
                if deleted { if let x = clusters.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = clusters[uid] ?? {
                    let n = Cluster(sortOrder: 0); n.uid = uid; context.insert(n); clusters[uid] = n; return n
                }()
                x.name = str(d, "name"); x.sortOrder = int(d, "sortOrder")
                x.room = rooms[str(d, "roomUid")] ?? x.room

            case "bookcase":
                if deleted { if let x = cases.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = cases[uid] ?? {
                    let n = Bookcase(name: "", code: "", sortOrder: 0, shelfCount: 1)
                    n.uid = uid; context.insert(n); cases[uid] = n; return n
                }()
                x.name = str(d, "name"); x.code = str(d, "code"); x.room = str(d, "room")
                x.sortOrder = int(d, "sortOrder"); x.shelfCount = max(int(d, "shelfCount"), 1)
                x.cluster = clusters[str(d, "clusterUid")] ?? x.cluster

            case "shelf":
                if deleted { if let x = shelves.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = shelves[uid] ?? {
                    let n = Shelf(number: int(d, "number")); n.uid = uid; context.insert(n); shelves[uid] = n; return n
                }()
                x.number = int(d, "number")
                x.contentsNote = str(d, "contentsNote")
                if let t = (d["lastScanned"] as? NSNumber)?.doubleValue { x.lastScanned = Date(timeIntervalSince1970: t / 1000) }
                x.bookcase = cases[str(d, "bookcaseUid")] ?? x.bookcase

            case "photo":
                if deleted { if let x = photos.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = photos[uid] ?? {
                    let n = ShelfPhoto(order: int(d, "order"), imageData: Data(),
                                       pixelSize: CGSize(width: dbl(d, "pixelWidth"), height: dbl(d, "pixelHeight")),
                                       fromVideo: d["fromVideo"] as? Bool ?? false)
                    n.uid = uid; context.insert(n); photos[uid] = n; return n
                }()
                x.order = int(d, "order")
                x.pixelWidth = dbl(d, "pixelWidth"); x.pixelHeight = dbl(d, "pixelHeight")
                x.shelf = shelves[str(d, "shelfUid")] ?? x.shelf

            case "book":
                if deleted { if let x = books.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = books[uid] ?? {
                    let n = Book(title: "", authorsText: "", spineText: "", graphicNotes: "", colorHex: "", accentColorHex: "",
                                 confidence: 0, box: .zero, position: 0)
                    n.uid = uid; context.insert(n); books[uid] = n; return n
                }()
                applyBook(d, to: x)
                x.shelf = shelves[str(d, "shelfUid")] ?? x.shelf
                x.photo = photos[str(d, "photoUid")] ?? x.photo

            default:
                break
            }
        }
        return keys
    }

    private func applyBook(_ d: [String: Any], to b: Book) {
        b.title = str(d, "title"); b.authorsText = str(d, "authorsText"); b.spineText = str(d, "spineText")
        b.graphicNotes = str(d, "graphicNotes"); b.colorHex = str(d, "colorHex"); b.accentColorHex = str(d, "accentColorHex")
        b.confidence = dbl(d, "confidence"); b.publisher = str(d, "publisher"); b.year = str(d, "year")
        b.isbn = str(d, "isbn"); b.lccn = str(d, "lccn"); b.lcCallNumber = str(d, "lcCallNumber"); b.lcClass = str(d, "lcClass")
        b.subjectsText = str(d, "subjectsText"); b.catalogSource = str(d, "catalogSource")
        b.catalogStatusRaw = str(d, "catalogStatusRaw").isEmpty ? CatalogStatus.pending.rawValue : str(d, "catalogStatusRaw")
        b.notes = str(d, "notes"); b.subtitle = str(d, "subtitle"); b.edition = str(d, "edition")
        b.publicationPlace = str(d, "publicationPlace"); b.authorHeading = str(d, "authorHeading")
        b.callNumberSource = str(d, "callNumberSource"); b.catalogURL = str(d, "catalogURL")
        b.verified = d["verified"] as? Bool ?? false
        b.spineTitle = str(d, "spineTitle"); b.spineAuthors = str(d, "spineAuthors")
        // Newer fields: only when the server sends them, so an older server can't blank them.
        if let v = d["physicalDescription"] as? String { b.physicalDescription = v }
        if let v = d["genresText"] as? String { b.genresText = v }
        if let v = d["tableOfContents"] as? String { b.tableOfContents = v }
        if let v = d["catalogNotes"] as? String { b.catalogNotes = v }
        if let v = d["addedEntries"] as? String { b.addedEntries = v }
        if let v = d["recordSource"] as? String { b.recordSource = v }
        if let v = d["oclcNumber"] as? String { b.oclcNumber = v }
        if let v = d["callNumberBasis"] as? String { b.callNumberBasis = v }
        if let v = d["callNumberLocal"] as? Bool { b.callNumberLocal = v }
        if let v = d["noLCRecord"] as? Bool { b.noLCRecord = v }
        b.position = int(d, "position")
        b.boxX0 = dbl(d, "boxX0"); b.boxX1 = dbl(d, "boxX1"); b.boxY0 = dbl(d, "boxY0"); b.boxY1 = dbl(d, "boxY1")
        if let t = (d["dateAdded"] as? NSNumber)?.doubleValue, t > 0 { b.dateAdded = Date(timeIntervalSince1970: t / 1000) }
    }

    private func str(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
    private func int(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
    private func dbl(_ d: [String: Any], _ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }

    // MARK: HTTP

    private func request(base: String? = nil, path: String, method: String, json: [String: Any]? = nil,
                         body: Data? = nil, contentType: String? = nil, auth: Bool = true) async throws -> [String: Any] {
        guard let url = URL(string: (base ?? serverURL) + path) else { throw ServerError(message: "Invalid server address.") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 60
        if auth { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let body {
            req.setValue(contentType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            throw ServerError(message: obj["error"] as? String ?? "The server returned an error (\(status)).")
        }
        return obj
    }

    private func download(path: String) async throws -> Data {
        guard let url = URL(string: serverURL + path) else { throw ServerError(message: "Invalid server address.") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ServerError(message: "Photo not on server") }
        return data
    }
}
