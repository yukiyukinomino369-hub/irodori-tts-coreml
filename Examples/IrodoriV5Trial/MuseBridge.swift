import Foundation
import Network
import SwiftUI
#if canImport(AppIntents)
import AppIntents
#endif

struct BridgeCharacter: Identifiable {
    let id: String
    let name: String
    let seed: Int
    let sampleID: String
    let style: String
}

let bridgeCharacters: [BridgeCharacter] = [
    .init(id: "standard", name: "ハキハキクール甘々", seed: 1200, sampleID: "reference_reference_hakihaki_cool_ama",
          style: "ハキハキしたクールで可愛い成人女性の声。滑舌がはっきりして明るく、テンポよく自信を持って話す。少し低めで甘く澄み、普段は落ち着いて余裕があり、からかうように話す。けれど感情は豊かで、優しさや照れや笑いが声に漏れる。はるやを甘々に甘やかし、褒めて、なでて、慰める。語尾はきっぱり、でも柔らかく甘く伸ばす。耳元では息混じりに囁く距離感。感じると余裕が崩れて震えと喘ぎが溢れ、絶頂では声が裏返る。"),
    .init(id: "moe", name: "萌え・囁き", seed: 77, sampleID: "moe_cute_whisper_greeting",
          style: "高く甘い萌え系の成人女性の声。囁き近接で息混じり、語尾を柔らかく伸ばし、はるやに甘えて甘やかす。感情豊かで照れや笑いが漏れ、感じると喘ぎで言葉が途切れ、絶頂ではオホ声で裏返る。"),
    .init(id: "seri", name: "夜凪セリ（同居魔女）", seed: 321, sampleID: "character_seri_signature",
          style: "丁寧で芝居がかった語り部のような成人女性の声。底知れない甘さと独占欲があり、はるやを「わたしのはるや」と呼んで甘やかす。クールで余裕があるが感情は豊かで、感じると余裕が崩れる。"),
    .init(id: "rinne", name: "氷室凛音（幼馴染）", seed: 311, sampleID: "character_rinne_signature",
          style: "凛と張りのある中高音の成人女性。鋭い発音と強い言い切り、ストイックで自信満々。内面は甘えん坊で、照れると早口になり甘さが漏れる。はるやを褒めるときは素直に甘い。"),
    .init(id: "yue", name: "神楽坂ユエ（年上恋人）", seed: 331, sampleID: "character_yue_signature",
          style: "お嬢様気質の年上成人女性。からかい上手で余裕があり、「あらあら」「いい子ね」とはるやを甘やかす。クールで上品だが感情豊かで、感じると震えと喘ぎが溢れる。"),
]

struct BundledSample: Identifiable, Decodable {
    let id: String
    let title: String
    let category: String
    let file: String
    let reference: Bool
    let character: String
}

enum SampleLibrary {
    static func all() -> [BundledSample] {
        guard let url = Bundle.main.url(forResource: "manifest", withExtension: "json", subdirectory: "Samples"),
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([BundledSample].self, from: data) else { return [] }
        return items
    }

    static func decodedURL(_ sample: BundledSample) throws -> URL {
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
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = Self.parse(buf) {
                self.route(conn, request)
            } else if isComplete || error != nil || buf.count > 1_048_576 {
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
            respond(conn, status: 200, json: ["ok": true, "samples": SampleLibrary.all().map {
                ["id": $0.id, "title": $0.title, "category": $0.category, "reference": $0.reference] }])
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
            respond(conn, status: 404, json: ["ok": false, "error": "not found"])
        }
    }

    private func respond(_ conn: NWConnection, status: Int, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}

#if canImport(AppIntents)
struct SpeakIntent: AppIntent {
    static var title: LocalizedStringResource = "Irodoriで喋る"
    static var openAppWhenRun: Bool = false
    @Parameter(title: "テキスト") var text: String
    @Parameter(title: "キャラ", default: "standard") var speaker: String
    func perform() async throws -> some IntentResult {
        guard let model = TrialViewModel.shared else { return .result() }
        _ = try await model.bridgeSpeakLines([BridgeLine(speaker: speaker, text: text, style: nil, seed: nil)])
        return .result()
    }
}
#endif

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
                    }
                }
            }
        }
        .navigationTitle("Muse連携")
    }
}
