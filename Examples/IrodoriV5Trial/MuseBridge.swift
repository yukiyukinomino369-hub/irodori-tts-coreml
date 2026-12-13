import Foundation
import Network
import SwiftUI

struct BridgeCharacter: Identifiable {
    let id: String
    let name: String
    let seed: Int
    let sampleID: String
    let style: String
}

let bridgeCharacters: [BridgeCharacter] = [
    .init(id: "standard", name: "ハキハキクール甘々", seed: 1200, sampleID: "reference_reference_hakihaki_cool_ama",
          style: "ハキハキした明るい声で、クールに甘く、感情豊かに話す。"),
    .init(id: "moe", name: "萌え・囁き", seed: 77, sampleID: "moe_cute_whisper_greeting",
          style: "高く甘い萌え声で、囁き近接、息混じりに甘える。"),
    .init(id: "seri", name: "夜凪セリ（同居魔女）", seed: 321, sampleID: "character_seri_signature",
          style: "丁寧で芝居がかった語り口、独占欲のある甘さで話す。"),
    .init(id: "rinne", name: "氷室凛音（幼馴染）", seed: 311, sampleID: "character_rinne_signature",
          style: "凛とした中高音、鋭く言い切る。照れると甘さが漏れる。"),
    .init(id: "yue", name: "神楽坂ユエ（年上恋人）", seed: 331, sampleID: "character_yue_signature",
          style: "お嬢様気質の年上女性、からかい上手で上品に甘やかす。"),
]

struct BundledSample: Identifiable, Codable {
    let id: String
    let title: String
    let category: String
    let file: String
    let reference: Bool
    let character: String
    var source: String? = nil
    var ext: String? = nil
    var isUploaded: Bool { source == "uploaded" }
    var json: [String: Any] {
        ["id": id, "title": title, "category": category, "reference": reference,
         "character": character, "source": source ?? "bundled", "ext": ext ?? "mp3"]
    }
}

enum SampleLibrary {
    static var uploadedDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MuseSamples", isDirectory: true)
    }
    private static var manifestURL: URL { uploadedDir.appendingPathComponent("manifest.json") }

    static func bundled() -> [BundledSample] {
        guard let url = Bundle.main.url(forResource: "manifest", withExtension: "json", subdirectory: "Samples"),
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([BundledSample].self, from: data) else { return [] }
        return items
    }

    static func uploaded() -> [BundledSample] {
        guard let data = try? Data(contentsOf: manifestURL),
              let items = try? JSONDecoder().decode([BundledSample].self, from: data) else { return [] }
        return items.filter { FileManager.default.fileExists(atPath: uploadedDir.appendingPathComponent($0.file).path) }
    }

    // アップロード分が同IDの同梱分を上書きする
    static func all() -> [BundledSample] {
        var byID: [String: BundledSample] = [:]
        for item in bundled() { byID[item.id] = item }
        for item in uploaded() { byID[item.id] = item }
        return byID.values.sorted { $0.id < $1.id }
    }

    private static func saveManifest(_ items: [BundledSample]) throws {
        try FileManager.default.createDirectory(at: uploadedDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(items)
        try data.write(to: manifestURL, options: .atomic)
    }

    @discardableResult
    static func saveUploaded(id: String, title: String, category: String, character: String,
                             reference: Bool, ext: String, data: Data) throws -> BundledSample {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw NSError(domain: "MuseBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "idは英数字・_・-のみです"])
        }
        guard ["mp3", "wav", "m4a"].contains(ext) else {
            throw NSError(domain: "MuseBridge", code: 3, userInfo: [NSLocalizedDescriptionKey: "extはmp3/wav/m4aのみです"])
        }
        guard data.count > 0, data.count <= 20 * 1024 * 1024 else {
            throw NSError(domain: "MuseBridge", code: 4, userInfo: [NSLocalizedDescriptionKey: "音声は20MB以内です"])
        }
        try FileManager.default.createDirectory(at: uploadedDir, withIntermediateDirectories: true)
        let file = id + "." + ext
        var items = uploaded()
        if let old = items.first(where: { $0.id == id }), old.file != file {
            try? FileManager.default.removeItem(at: uploadedDir.appendingPathComponent(old.file))
        }
        try data.write(to: uploadedDir.appendingPathComponent(file), options: .atomic)
        let sample = BundledSample(id: id, title: title.isEmpty ? id : title,
                                   category: category.isEmpty ? "uploaded" : category,
                                   file: file, reference: reference, character: character,
                                   source: "uploaded", ext: ext)
        items.removeAll { $0.id == id }
        items.append(sample)
        try saveManifest(items)
        return sample
    }

    @discardableResult
    static func deleteUploaded(id: String) throws -> Bool {
        var items = uploaded()
        guard let old = items.first(where: { $0.id == id }) else { return false }
        try? FileManager.default.removeItem(at: uploadedDir.appendingPathComponent(old.file))
        items.removeAll { $0.id == id }
        try saveManifest(items)
        return true
    }

    static func decodedURL(_ sample: BundledSample) throws -> URL {
        if sample.isUploaded {
            let url = uploadedDir.appendingPathComponent(sample.file)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            throw NSError(domain: "MuseBridge", code: 5, userInfo: [NSLocalizedDescriptionKey: "アップロード済みサンプルがありません: \(sample.id)"])
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BundledSamples", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(sample.id + ".mp3")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let name = (sample.file as NSString).deletingPathExtension
        guard let src = Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "Samples"),
              let text = try? String(contentsOf: src, encoding: .utf8),
              let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw NSError(domain: "MuseBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "サンプルを読み込めません: \(sample.id)"])
        }
        try data.write(to: out, options: .atomic)
        return out
    }
}

struct BridgeLine {
    var speaker: String
    var text: String
    var style: String?
    var seed: Int?
}

final class MuseBridgeServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "muse.bridge")
    private var chain: Task<Void, Never>?
    var token: String = ""
    var onSpeakLines: (([BridgeLine]) async throws -> [[String: Any]])!
    var onHealth: (() async -> [String: Any])!
    var onStop: (() async -> Void)!
    var onSamplesChanged: ((String) async -> Void)?
    var onSetReference: ((String, String?) async throws -> [String: Any])?
    var onPlaySample: ((String) async throws -> Void)?

    func start(port: UInt16 = 18090) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener?.service = NWListener.Service(name: "irodori", type: "_irodori._tcp")
        listener?.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener?.start(queue: queue)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1048576) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = Self.parse(buf) {
                self.route(conn, request)
            } else if isComplete || error != nil || buf.count > 33_554_432 {
                self.respond(conn, status: 400, json: ["ok": false, "error": "bad request"])
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private struct Request { let method: String; let path: String; let headers: [String: String]; let body: Data }

    private static func parse(_ data: Data) -> Request? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[split.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(parts[0]), path: String(parts[1]),
                       headers: headers, body: Data(body.prefix(length)))
    }

    private func route(_ conn: NWConnection, _ req: Request) {
        guard req.headers["x-irodori-token"] == token, !token.isEmpty else {
            respond(conn, status: 401, json: ["ok": false, "error": "bad token"]); return
        }
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path
        switch (req.method, path) {
        case ("GET", "/health"):
            Task { respond(conn, status: 200, json: await onHealth()) }
        case ("GET", "/characters"):
            respond(conn, status: 200, json: ["ok": true, "characters": bridgeCharacters.map {
                ["id": $0.id, "name": $0.name, "seed": $0.seed] }])
        case ("GET", "/samples"):
            let all = SampleLibrary.all()
            respond(conn, status: 200, json: ["ok": true, "count": all.count,
                    "uploaded": all.filter(\.isUploaded).count, "samples": all.map(\.json)])
        case ("POST", "/samples"):
            // {"id","title","category","character","reference","ext","dataBase64"} 同IDは上書き更新
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let id = obj["id"] as? String,
                  let b64 = (obj["dataBase64"] as? String) ?? (obj["data"] as? String),
                  let data = Data(base64Encoded: b64) else {
                respond(conn, status: 400, json: ["ok": false, "error": "id and dataBase64 required"]); return
            }
            do {
                let sample = try SampleLibrary.saveUploaded(
                    id: id, title: obj["title"] as? String ?? id,
                    category: obj["category"] as? String ?? "uploaded",
                    character: obj["character"] as? String ?? "",
                    reference: obj["reference"] as? Bool ?? false,
                    ext: (obj["ext"] as? String ?? "mp3").lowercased(), data: data)
                Task { await onSamplesChanged?(id) }
                respond(conn, status: 200, json: ["ok": true, "sample": sample.json, "bytes": data.count])
            } catch {
                respond(conn, status: 400, json: ["ok": false, "error": error.localizedDescription])
            }
        case ("POST", "/reference"):
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let sampleID = (obj["sampleId"] as? String) ?? (obj["id"] as? String) else {
                respond(conn, status: 400, json: ["ok": false, "error": "sampleId required"]); return
            }
            setReference(conn, sampleID: sampleID, character: obj["character"] as? String)
        case ("POST", "/stop"):
            Task { await onStop(); respond(conn, status: 200, json: ["ok": true]) }
        case ("POST", "/speak"):
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                respond(conn, status: 400, json: ["ok": false, "error": "json required"]); return
            }
            var lines: [BridgeLine] = []
            if let raw = obj["lines"] as? [[String: Any]] {
                lines = raw.compactMap { item in
                    guard let text = item["text"] as? String, !text.isEmpty else { return nil }
                    return BridgeLine(speaker: item["speaker"] as? String ?? "standard", text: text,
                                      style: item["style"] as? String, seed: item["seed"] as? Int)
                }
            } else if let text = obj["text"] as? String, !text.isEmpty {
                lines = [BridgeLine(speaker: obj["speaker"] as? String ?? "standard", text: text,
                                    style: obj["style"] as? String, seed: obj["seed"] as? Int)]
            }
            guard !lines.isEmpty else {
                respond(conn, status: 400, json: ["ok": false, "error": "text required"]); return
            }
            // 直列キュー: 前の発話が終わるまで次を待たせる
            let previous = chain
            let task = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                do {
                    let results = try await self.onSpeakLines(lines)
                    self.respond(conn, status: 200, json: ["ok": true, "results": results])
                } catch {
                    self.respond(conn, status: 500, json: ["ok": false, "error": error.localizedDescription])
                }
            }
            chain = task
        default:
            // /samples/{id} 系
            let parts = path.split(separator: "/").map(String.init)
            if parts.count >= 2, parts[0] == "samples" {
                let id = parts[1].removingPercentEncoding ?? parts[1]
                if req.method == "GET", parts.count == 2 {
                    if let sample = SampleLibrary.all().first(where: { $0.id == id }) {
                        respond(conn, status: 200, json: ["ok": true, "sample": sample.json])
                    } else { respond(conn, status: 404, json: ["ok": false, "error": "sample not found"]) }
                    return
                }
                if req.method == "DELETE", parts.count == 2 {
                    deleteSample(conn, id: id); return
                }
                if req.method == "POST", parts.count == 3, parts[2] == "delete" {
                    deleteSample(conn, id: id); return
                }
                if req.method == "POST", parts.count == 3, parts[2] == "reference" {
                    let obj = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
                    setReference(conn, sampleID: id, character: obj["character"] as? String); return
                }
                if req.method == "POST", parts.count == 3, parts[2] == "play" {
                    Task {
                        do { try await onPlaySample?(id); respond(conn, status: 200, json: ["ok": true]) }
                        catch { respond(conn, status: 500, json: ["ok": false, "error": error.localizedDescription]) }
                    }
                    return
                }
            }
            respond(conn, status: 404, json: ["ok": false, "error": "not found"])
        }
    }

    private func deleteSample(_ conn: NWConnection, id: String) {
        do {
            if try SampleLibrary.deleteUploaded(id: id) {
                Task { await onSamplesChanged?(id) }
                respond(conn, status: 200, json: ["ok": true, "deleted": id])
            } else if SampleLibrary.bundled().contains(where: { $0.id == id }) {
                respond(conn, status: 403, json: ["ok": false, "error": "同梱サンプルは削除できません（同IDで上書きは可）"])
            } else {
                respond(conn, status: 404, json: ["ok": false, "error": "sample not found"])
            }
        } catch {
            respond(conn, status: 500, json: ["ok": false, "error": error.localizedDescription])
        }
    }

    private func setReference(_ conn: NWConnection, sampleID: String, character: String?) {
        Task {
            do {
                let result = try await onSetReference?(sampleID, character) ?? ["ok": true]
                respond(conn, status: 200, json: result)
            } catch {
                respond(conn, status: 500, json: ["ok": false, "error": error.localizedDescription])
            }
        }
    }

    private func respond(_ conn: NWConnection, status: Int, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}


struct BridgeView: View {
    @ObservedObject var model: TrialViewModel
    @State private var query = ""
    private var samples: [BundledSample] {
        let all = SampleLibrary.all()
        return query.isEmpty ? all : all.filter { ($0.title + $0.category).localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        List {
            Section("Muse連携") {
                Text(model.bridgeStatus)
                HStack {
                    Text("トークン").foregroundStyle(.secondary)
                    Text(model.bridgeToken).font(.footnote.monospaced()).textSelection(.enabled)
                }
                Text("POST http://<iPadのTailscale IP>:18090/speak").font(.footnote)
                Text("{\"lines\":[{\"speaker\":\"seri\",\"text\":\"お帰り\"},{\"speaker\":\"rinne\",\"text\":\"遅かったね\"}]}")
                    .font(.footnote.monospaced())
                Text("サンプル更新: POST /samples（dataBase64、同ID上書き）/ DELETE /samples/{id} / POST /samples/{id}/reference")
                    .font(.footnote)
            }
            Section("キャラ") {
                ForEach(bridgeCharacters) { character in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(character.name)
                            Text(character.id).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("参照に設定") { model.useCharacterReference(character) }
                    }
                }
            }
            Section("サンプル \(samples.count)本") {
                TextField("検索", text: $query)
                ForEach(samples) { sample in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(sample.title).lineLimit(1)
                            Text(sample.category).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("再生") { model.playBundled(sample) }
                        if sample.reference {
                            Button("参照") { model.importBundled(sample) }
                        }
                        if sample.isUploaded {
                            Button("削除", role: .destructive) { model.deleteUploadedSample(sample) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Muse連携")
    }
}
