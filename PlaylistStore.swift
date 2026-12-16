import AppKit
import Foundation

struct QuickPlaylist: Equatable {
    let id: String
    var uri: String { "spotify:playlist:\(id)" }
    var name: String
    var imageURL: String?
    var playCount: Int
}

/// Reads the user's top 6 most-listened / recent playlists directly from Spotify's local cache.
/// Zero OAuth, zero polling — runs lazily on a background queue only when the popover opens.
final class SpotifyPlaylistStore {
    static let shared = SpotifyPlaylistStore()

    private let queue = DispatchQueue(label: "com.local.spotmenulite.playlists", qos: .utility)
    private let coverCache = NSCache<NSString, NSImage>()
    private var inFlightCovers = Set<String>()
    private var cachedPlaylists: [QuickPlaylist] = []
    private var lastCacheStamp: String = ""

    private init() {
        coverCache.countLimit = 24
    }

    func cachedCover(for id: String) -> NSImage? {
        coverCache.object(forKey: id as NSString)
    }

    func loadTopPlaylists(limit: Int = 6, completion: @escaping ([QuickPlaylist]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let userDir = self.findSpotifyUserCacheDir() else {
                DispatchQueue.main.async { completion(self.cachedPlaylists) }
                return
            }

            let stamp = self.computeStamp(userDir: userDir)
            if !self.cachedPlaylists.isEmpty && stamp == self.lastCacheStamp {
                DispatchQueue.main.async { completion(self.cachedPlaylists) }
                return
            }

            let playlists = self.scanPlaylists(userDir: userDir, limit: limit)
            if !playlists.isEmpty {
                self.cachedPlaylists = playlists
                self.lastCacheStamp = stamp
            }
            let result = self.cachedPlaylists
            DispatchQueue.main.async { completion(result) }
        }
    }

    func fetchCover(for playlist: QuickPlaylist, completion: @escaping (String, NSImage?, String?) -> Void) {
        if let cached = coverCache.object(forKey: playlist.id as NSString) {
            completion(playlist.id, cached, nil)
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            if self.inFlightCovers.contains(playlist.id) { return }
            self.inFlightCovers.insert(playlist.id)

            if let urlStr = playlist.imageURL, let url = URL(string: urlStr) {
                self.downloadImage(from: url, id: playlist.id) { img in
                    if let img {
                        DispatchQueue.main.async {
                            self.queue.async { self.inFlightCovers.remove(playlist.id) }
                            completion(playlist.id, img, nil)
                        }
                    } else {
                        self.fetchViaOEmbed(id: playlist.id, completion: completion)
                    }
                }
            } else {
                self.fetchViaOEmbed(id: playlist.id, completion: completion)
            }
        }
    }

    private func fetchViaOEmbed(id: String, completion: @escaping (String, NSImage?, String?) -> Void) {
        let openURL = "https://open.spotify.com/playlist/\(id)"
        guard let encoded = openURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://open.spotify.com/oembed?url=\(encoded)") else {
            queue.async { self.inFlightCovers.remove(id) }
            DispatchQueue.main.async { completion(id, nil, nil) }
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            if let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let title = json["title"] as? String
                if let title, !title.isEmpty {
                    self.queue.async {
                        for idx in self.cachedPlaylists.indices where self.cachedPlaylists[idx].id == id {
                            if self.cachedPlaylists[idx].name == "Playlist" {
                                self.cachedPlaylists[idx].name = title
                            }
                        }
                    }
                }
                if let thumb = json["thumbnail_url"] as? String, let imgURL = URL(string: thumb) {
                    self.downloadImage(from: imgURL, id: id) { img in
                        self.queue.async { self.inFlightCovers.remove(id) }
                        DispatchQueue.main.async { completion(id, img, title) }
                    }
                    return
                }
                self.queue.async { self.inFlightCovers.remove(id) }
                DispatchQueue.main.async { completion(id, nil, title) }
                return
            }
            self.queue.async { self.inFlightCovers.remove(id) }
            DispatchQueue.main.async { completion(id, nil, nil) }
        }.resume()
    }

    private func downloadImage(from url: URL, id: String, completion: @escaping (NSImage?) -> Void) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let img = ok ? data.flatMap { NSImage(data: $0) } : nil
            if let img {
                self?.coverCache.setObject(img, forKey: id as NSString)
            }
            completion(img)
        }.resume()
    }

    // MARK: - Local Spotify Cache Discovery

    private func findSpotifyUserCacheDir() -> URL? {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Spotify/PersistentCache/Users", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let userDirs = items.filter { $0.lastPathComponent.hasSuffix("-user") }
        return userDirs.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }

    private func computeStamp(userDir: URL) -> String {
        let fm = FileManager.default
        let histURL = userDir.appendingPathComponent("list_player_play_history")
        let ldbURL = userDir.appendingPathComponent("primary.ldb")
        let hMod = (try? fm.attributesOfItem(atPath: histURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let lMod = (try? fm.attributesOfItem(atPath: ldbURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(Int(hMod))-\(Int(lMod))"
    }

    private func scanPlaylists(userDir: URL, limit: Int) -> [QuickPlaylist] {
        let fm = FileManager.default
        let histURL = userDir.appendingPathComponent("list_player_play_history")
        let ldbDir = userDir.appendingPathComponent("primary.ldb")

        // 1) Play counts from list_player_play_history
        var histCounts: [String: Int] = [:]
        if let histData = try? Data(contentsOf: histURL) {
            for pid in Self.extractPlaylistIDs(from: histData) {
                histCounts[pid, default: 0] += 1
            }
        }

        // 2) Scan primary.ldb (.ldb sorted oldest->newest, then .log WAL)
        var meta: [String: (name: String, img: String?)] = [:]
        var recentsOrder: [String] = []
        var rootlistOrder: [String] = []

        if let files = try? fm.contentsOfDirectory(
            at: ldbDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let ldbFiles = files
                .filter { $0.pathExtension == "ldb" }
                .sorted { a, b in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return da < db
                }

            for fileURL in ldbFiles {
                guard let data = try? Data(contentsOf: fileURL) else { continue }
                Self.forEachLDBEntry(in: data) { key, val in
                    if Self.hasPrefix(key, ascii: "!pl#attr#"),
                       let pid = Self.extractPlaylistIDs(from: key).first {
                        let parsed = Self.parsePlaylistAttr(val)
                        if !parsed.name.isEmpty || parsed.img != nil {
                            let prev = meta[pid]
                            meta[pid] = (
                                name: !parsed.name.isEmpty ? parsed.name : (prev?.name ?? ""),
                                img: parsed.img ?? prev?.img
                            )
                        }
                    } else if Self.containsASCII(key, "spotify:list:recents:main"),
                              Self.containsASCII(key, "slc") {
                        let ids = Self.extractPlaylistIDs(from: val)
                        if !ids.isEmpty {
                            recentsOrder = Self.dedupe(ids)
                        }
                    } else if Self.containsASCII(key, "rootlist"),
                              Self.containsASCII(key, "slc") {
                        for pid in Self.extractPlaylistIDs(from: val) where !rootlistOrder.contains(pid) {
                            rootlistOrder.append(pid)
                        }
                    }
                }
            }

            // Scan uncompressed WAL .log files for freshest updates
            let logFiles = files
                .filter { $0.pathExtension == "log" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            let attrMarker = Array("!pl#attr#'spotify:playlist:".utf8)
            for logURL in logFiles {
                guard let data = try? Data(contentsOf: logURL) else { continue }
                let bytes = [UInt8](data)
                var pos = 0
                while let found = Self.indexOf(attrMarker, in: bytes, from: pos) {
                    let idStart = found + attrMarker.count
                    pos = idStart + 22
                    guard idStart + 22 <= bytes.count else { break }
                    let idSlice = Array(bytes[idStart..<(idStart + 22)])
                    guard Self.isBase62(idSlice), let pid = String(bytes: idSlice, encoding: .ascii) else {
                        continue
                    }
                    let valStart = min(bytes.count, idStart + 23)
                    let valEnd = min(bytes.count, idStart + 520)
                    let parsed = Self.parsePlaylistAttr(Data(bytes[valStart..<valEnd]))
                    if !parsed.name.isEmpty || parsed.img != nil {
                        let prev = meta[pid]
                        meta[pid] = (
                            name: !parsed.name.isEmpty ? parsed.name : (prev?.name ?? ""),
                            img: parsed.img ?? prev?.img
                        )
                    }
                }
                // Check if WAL has a fresher recents:main entry
                let recMarker = Array("spotify:list:recents:main#".utf8)
                var rPos = 0
                while let found = Self.indexOf(recMarker, in: bytes, from: rPos) {
                    rPos = found + recMarker.count
                    let end = min(bytes.count, rPos + 1200)
                    let ids = Self.extractPlaylistIDs(from: Data(bytes[rPos..<end]))
                    if !ids.isEmpty {
                        recentsOrder = Self.dedupe(ids)
                    }
                }
            }
        }

        // 3) Rank: history play-count descending -> Spotify recents order -> rootlist order
        var orderedIDs: [String] = []
        let byHistory = histCounts
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                let ia = recentsOrder.firstIndex(of: a.key) ?? Int.max
                let ib = recentsOrder.firstIndex(of: b.key) ?? Int.max
                return ia < ib
            }
            .map { $0.key }

        for pid in byHistory + recentsOrder + rootlistOrder {
            if !orderedIDs.contains(pid) {
                orderedIDs.append(pid)
            }
            if orderedIDs.count >= limit { break }
        }

        return orderedIDs.prefix(limit).map { pid in
            let info = meta[pid]
            let displayName = (info?.name.isEmpty == false) ? info!.name : "Playlist"
            return QuickPlaylist(
                id: pid,
                name: displayName,
                imageURL: info?.img,
                playCount: histCounts[pid] ?? 0
            )
        }
    }

    // MARK: - Protobuf Attribute Parsing

    private static func parsePlaylistAttr(_ data: Data) -> (name: String, img: String?) {
        let bytes = [UInt8](data)
        var name = ""
        let scanLimit = min(32, max(0, bytes.count - 2))
        for off in 0..<scanLimit {
            if bytes[off] == 0x0a {
                let len = Int(bytes[off + 1])
                if len >= 1 && len <= 100 && off + 2 + len <= bytes.count {
                    let slice = bytes[(off + 2)..<(off + 2 + len)]
                    if let s = String(bytes: slice, encoding: .utf8),
                       !s.isEmpty,
                       s.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                        name = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        break
                    }
                }
            }
        }

        var imgURL: String? = nil

        // 1) spotify:mosaic:<40hex>:<40hex>:<40hex>:<40hex>
        let mosaicPrefix = Array("spotify:mosaic:".utf8)
        if let mPos = indexOf(mosaicPrefix, in: bytes, from: 0) {
            let start = mPos + mosaicPrefix.count
            var hashes: [String] = []
            var cursor = start
            while hashes.count < 4 && cursor + 40 <= bytes.count {
                let seg = Array(bytes[cursor..<(cursor + 40)])
                if isHex(seg), let h = String(bytes: seg, encoding: .ascii) {
                    hashes.append(h)
                    cursor += 40
                    if cursor < bytes.count && bytes[cursor] == 0x3a { // ':'
                        cursor += 1
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            if hashes.count == 4 {
                imgURL = "https://mosaic.scdn.co/300/" + hashes.joined()
            } else if let first = hashes.first {
                imgURL = "https://i.scdn.co/image/" + first
            }
        }

        // 2) spotify:image:<40hex>
        if imgURL == nil {
            let imgPrefix = Array("spotify:image:".utf8)
            if let iPos = indexOf(imgPrefix, in: bytes, from: 0) {
                let start = iPos + imgPrefix.count
                if start + 40 <= bytes.count {
                    let seg = Array(bytes[start..<(start + 40)])
                    if isHex(seg), let h = String(bytes: seg, encoding: .ascii) {
                        imgURL = "https://i.scdn.co/image/" + h
                    }
                }
            }
        }

        // 3) Direct https://...scdn.co or spotifycdn.com URL
        if imgURL == nil {
            let httpsPrefix = Array("https://".utf8)
            if let hPos = indexOf(httpsPrefix, in: bytes, from: 0) {
                var end = hPos
                while end < bytes.count && isURLChar(bytes[end]) {
                    end += 1
                }
                if let urlStr = String(bytes: bytes[hPos..<end], encoding: .ascii),
                   (urlStr.contains("scdn.co") || urlStr.contains("spotifycdn.com")) {
                    imgURL = urlStr
                }
            }
        }

        return (name, imgURL)
    }

    // MARK: - Minimal LevelDB + Snappy Reader

    private static func forEachLDBEntry(in data: Data, body: (Data, Data) -> Void) {
        let bytes = [UInt8](data)
        let n = bytes.count
        guard n >= 48 else { return }
        // LevelDB table magic (little-endian 0xdb4775248b80fb57)
        let magic: [UInt8] = [0x57, 0xfb, 0x80, 0x8b, 0x24, 0x75, 0x47, 0xdb]
        for i in 0..<8 where bytes[n - 8 + i] != magic[i] { return }

        var pos = n - 48
        guard readVarint(bytes, &pos) != nil, // metaindex offset
              readVarint(bytes, &pos) != nil, // metaindex size
              let idxOff = readVarint(bytes, &pos),
              let idxSize = readVarint(bytes, &pos),
              let idxBlock = readLDBBlock(bytes, offset: Int(idxOff), size: Int(idxSize)) else {
            return
        }

        forEachBlockEntry(in: idxBlock) { _, handleVal in
            let hBytes = [UInt8](handleVal)
            var hp = 0
            guard let bOff = readVarint(hBytes, &hp),
                  let bSize = readVarint(hBytes, &hp),
                  let dataBlock = readLDBBlock(bytes, offset: Int(bOff), size: Int(bSize)) else {
                return
            }
            forEachBlockEntry(in: dataBlock) { fullKey, val in
                guard fullKey.count >= 8 else { return }
                let userKey = fullKey.subdata(in: 0..<(fullKey.count - 8))
                body(userKey, val)
            }
        }
    }

    private static func readLDBBlock(_ file: [UInt8], offset: Int, size: Int) -> [UInt8]? {
        guard offset >= 0, size > 0, offset + size + 5 <= file.count else { return nil }
        let comp = file[offset + size]
        if comp == 0 {
            return Array(file[offset..<(offset + size)])
        } else if comp == 1 {
            return unsnappy(file, start: offset, count: size)
        }
        return nil
    }

    private static func forEachBlockEntry(in blk: [UInt8], body: (Data, Data) -> Void) {
        guard blk.count >= 4 else { return }
        let n = blk.count
        let numRestarts = Int(UInt32(blk[n - 4]) | (UInt32(blk[n - 3]) << 8) | (UInt32(blk[n - 2]) << 16) | (UInt32(blk[n - 1]) << 24))
        let limit = n - 4 * (numRestarts + 1)
        guard limit > 0 && limit <= n else { return }

        var p = 0
        var prevKey: [UInt8] = []
        while p < limit {
            guard let sharedU = readVarint(blk, &p),
                  let nonSharedU = readVarint(blk, &p),
                  let valLenU = readVarint(blk, &p) else { break }
            let shared = Int(sharedU)
            let nonShared = Int(nonSharedU)
            let valLen = Int(valLenU)
            guard shared <= prevKey.count, p + nonShared + valLen <= limit else { break }

            var key = Array(prevKey.prefix(shared))
            key.append(contentsOf: blk[p..<(p + nonShared)])
            p += nonShared
            let val = Data(blk[p..<(p + valLen)])
            p += valLen
            prevKey = key
            body(Data(key), val)
        }
    }

    private static func unsnappy(_ src: [UInt8], start: Int, count: Int) -> [UInt8]? {
        let end = start + count
        var i = start
        guard let ulenU = readVarint(src, &i, limit: end) else { return nil }
        let ulen = Int(ulenU)
        guard ulen >= 0 && ulen <= 4_000_000 else { return nil }

        var out: [UInt8] = []
        out.reserveCapacity(ulen)

        while i < end {
            let tag = Int(src[i]); i += 1
            let tt = tag & 3
            if tt == 0 {
                var length = tag >> 2
                if length < 60 {
                    length += 1
                } else {
                    let nb = length - 59
                    guard i + nb <= end else { return nil }
                    var acc = 0
                    for b in 0..<nb { acc |= Int(src[i + b]) << (8 * b) }
                    length = acc + 1
                    i += nb
                }
                guard i + length <= end else { return nil }
                out.append(contentsOf: src[i..<(i + length)])
                i += length
            } else {
                let length: Int
                let offset: Int
                if tt == 1 {
                    length = ((tag >> 2) & 7) + 4
                    guard i < end else { return nil }
                    offset = ((tag & 0xe0) << 3) | Int(src[i])
                    i += 1
                } else if tt == 2 {
                    length = (tag >> 2) + 1
                    guard i + 2 <= end else { return nil }
                    offset = Int(src[i]) | (Int(src[i + 1]) << 8)
                    i += 2
                } else {
                    length = (tag >> 2) + 1
                    guard i + 4 <= end else { return nil }
                    offset = Int(src[i]) | (Int(src[i + 1]) << 8) | (Int(src[i + 2]) << 16) | (Int(src[i + 3]) << 24)
                    i += 4
                }
                guard offset > 0 && offset <= out.count else { return nil }
                for _ in 0..<length {
                    out.append(out[out.count - offset])
                }
            }
        }
        return out.count == ulen ? out : nil
    }

    private static func readVarint(_ buf: [UInt8], _ pos: inout Int, limit: Int? = nil) -> UInt64? {
        let maxPos = limit ?? buf.count
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while pos < maxPos && shift < 64 {
            let b = buf[pos]; pos += 1
            result |= UInt64(b & 0x7f) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
        }
        return nil
    }

    // MARK: - Byte Helpers

    private static let playlistPrefixBytes = Array("spotify:playlist:".utf8)

    private static func extractPlaylistIDs(from data: Data) -> [String] {
        let bytes = [UInt8](data)
        var results: [String] = []
        var pos = 0
        while let found = indexOf(playlistPrefixBytes, in: bytes, from: pos) {
            let idStart = found + playlistPrefixBytes.count
            pos = idStart
            guard idStart + 22 <= bytes.count else { break }
            let slice = Array(bytes[idStart..<(idStart + 22)])
            if isBase62(slice), let pid = String(bytes: slice, encoding: .ascii) {
                results.append(pid)
                pos = idStart + 22
            }
        }
        return results
    }

    private static func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for x in items where seen.insert(x).inserted {
            out.append(x)
        }
        return out
    }

    private static func hasPrefix(_ data: Data, ascii: String) -> Bool {
        let prefix = Array(ascii.utf8)
        guard data.count >= prefix.count else { return false }
        for i in 0..<prefix.count where data[i] != prefix[i] { return false }
        return true
    }

    private static func containsASCII(_ data: Data, _ needle: String) -> Bool {
        indexOf(Array(needle.utf8), in: [UInt8](data), from: 0) != nil
    }

    private static func indexOf(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        let nLen = needle.count
        guard nLen > 0, start >= 0, haystack.count >= start + nLen else { return nil }
        let first = needle[0]
        let lastStart = haystack.count - nLen
        var i = start
        while i <= lastStart {
            if haystack[i] == first {
                var matched = true
                for j in 1..<nLen where haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func isBase62(_ bytes: [UInt8]) -> Bool {
        for b in bytes {
            let ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            if !ok { return false }
        }
        return true
    }

    private static func isHex(_ bytes: [UInt8]) -> Bool {
        for b in bytes {
            let ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
            if !ok { return false }
        }
        return true
    }

    private static func isURLChar(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            || b == 45 || b == 46 || b == 47 || b == 58 || b == 95
    }
}
