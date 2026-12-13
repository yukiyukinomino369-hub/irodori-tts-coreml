import IrodoriTTSV5
import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct SynthesisHistory {
    struct Summary {
        let count: Int
        let belowTarget: Int
        let median: Double
        let p95: Double

        init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            count = sorted.count
            belowTarget = sorted.prefix { $0 < 0.05 }.count
            median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
            p95 = sorted[(95 * count - 1) / 100] // nearest rank
        }
    }

    private var recent: [(rtf: Double, total: Double)] = []
    var synthesis: Summary? { Summary(recent.map(\.rtf)) }
    var includingLoad: Summary? { Summary(recent.map(\.total)) }

    mutating func record(rtf: Double, total: Double) {
        guard rtf.isFinite, total.isFinite else { return }
        if recent.count == 50 { recent.removeFirst() }
        recent.append((rtf, total))
    }
}

@MainActor
final class TrialViewModel: ObservableObject {
    static weak var shared: TrialViewModel?
    struct Installation: Equatable {
        let url: URL
        let format: IrodoriV5ModelVariant
        let downloaded: Bool

        var label: String { format.label }

        static func manual(in directory: URL) -> [Installation] {
            IrodoriV5ModelVariant.allCases.compactMap { expected in
                let url = directory.appendingPathComponent(expected.localFolder, isDirectory: true)
                guard let format = try? IrodoriV5ModelBundle.variant(at: url),
                      expected == .fp16 || format == .int8 else { return nil }
                return Installation(url: url, format: format, downloaded: false)
            }
        }
    }

    struct Clip {
        let result: IrodoriV5Result
        let url: URL
        let style: String
    }

    struct Preview {
        let label: String
        let seed: UInt32
        let url: URL
    }

    struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    static let defaultText = "今日はいい天気なので、近くの公園まで散歩に行きましょう。"
    static let defaultReference = "窓を開けると、気持ちのいい風が吹いてきました。"
    @Published var text = TrialViewModel.defaultText
    @Published var style = ""
    @Published var seed = "11"
    @Published private(set) var references: [IrodoriV5Reference] = []
    @Published private(set) var selectedReference: IrodoriV5Reference?
    @Published private(set) var currentClip: Clip?
    @Published private(set) var previousClip: Preview?
    @Published private(set) var candidate: Clip?
    @Published private(set) var metrics: IrodoriV5Metrics?
    @Published private(set) var measuringPreload = false
    @Published private(set) var history = SynthesisHistory()
    @Published private(set) var ready = false
    @Published private(set) var installations = [Installation]()
    @Published private(set) var activeModel: Installation?
    @Published private(set) var warmed = false
    @Published private(set) var preloadStarted: Date?
    private var preloadTask: Task<Void, Never>?
    private var preloadID: UUID?
    private var stageStarted = ContinuousClock.now
    #if os(iOS)
    private var previousIdleSetting = false
    #endif
    @Published private(set) var activity: String?
    @Published private(set) var status: String?
    @Published private(set) var currentBytes = IrodoriV5Memory.current()
    @Published private(set) var modelBytes: UInt64?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var downloaded = [IrodoriV5ModelVariant: IrodoriV5InstalledModel]()
    @Published private(set) var partial = [IrodoriV5ModelVariant: UInt64]()
    @Published private(set) var manualFormats = Set<IrodoriV5ModelVariant>()
    @Published private(set) var downloading: IrodoriV5ModelVariant?
    @Published private(set) var downloadProgress: IrodoriV5DownloadProgress?
    @Published private(set) var storageMessage: String?
    @Published private(set) var playing: URL?
    @Published var alert: AlertMessage?
    @Published private(set) var bridgeToken = ""
    @Published private(set) var bridgeStatus = "未起動"
    @Published private(set) var sampleRevision = 0
    private var bridgeServer: MuseBridgeServer?
    private var keepalivePlayer: AVAudioPlayer?
    private var keepaliveObserversInstalled = false

    private let documents: URL
    private let store: IrodoriV5ModelStore
    private let modelSource: IrodoriV5ModelSource
    private var downloadTask: Task<Void, Never>?
    private var downloadID: UUID?
    var models: URL { activeModel?.url ?? documents.appendingPathComponent("Models") }
    private let library: IrodoriV5ReferenceLibrary
    private var engine: IrodoriV5Engine
    private let clipDirectory: URL
    private var player: AVAudioPlayer?

    init(documents: URL, support: URL, cache: URL, modelSource: IrodoriV5ModelSource = .preview) {
        self.documents = documents
        self.modelSource = modelSource
        store = IrodoriV5ModelStore(directory: support.appendingPathComponent("IrodoriVoiceLab/Downloads"))
        clipDirectory = cache.appendingPathComponent("IrodoriVoiceLab")
        library = IrodoriV5ReferenceLibrary(root: support.appendingPathComponent("IrodoriVoiceLab/References"))
        engine = IrodoriV5Engine(modelDirectory: documents.appendingPathComponent("Models"), referenceLibrary: library)
        refreshModels()
        reloadReferences()
        let selected = UserDefaults.standard.string(forKey: "trialReferenceID")
        selectedReference = references.first { $0.id.uuidString == selected }
        startBridge()
    }

    var busy: Bool { activity != nil }

    func clearHistory() { history = SynthesisHistory() }

    private func resetEngine() {
        clearHistory()
        metrics = nil
        warmed = false
        // Release the previous session and its cached plans, keeping saved audio available.
        engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
    }

    func chooseModel(_ format: IrodoriV5ModelVariant) {
        guard !busy, installations.contains(where: { $0.format == format }) else { return }
        UserDefaults.standard.set(format.rawValue, forKey: "trialWeightFormat")
        refreshModels()
    }

    func refreshModels() {
        guard !busy else { return }
        let variants = IrodoriV5ModelVariant.allCases
        let managed = variants.compactMap { store.installed($0) }
        downloaded = Dictionary(uniqueKeysWithValues: managed.map { ($0.variant, $0) })
        partial = Dictionary(uniqueKeysWithValues: variants.map { ($0, store.partialBytes(for: $0)) })
        let manual = Installation.manual(in: documents)
        manualFormats = Set(manual.map(\.format))
        let choices = variants.compactMap { variant in
            if let copy = downloaded[variant] {
                return Installation(url: copy.directory, format: variant, downloaded: true)
            }
            return manual.first { $0.format == variant }
        }
        if choices != installations { installations = choices }
        let preferred = UserDefaults.standard.string(forKey: "trialWeightFormat")
        let next = choices.first { $0.format.rawValue == preferred } ?? choices.first { $0.format == .int8 } ?? choices.first
        if next != activeModel {
            stopPlayback()
            clearCandidate()
            if let clip = currentClip, let label = activeModel?.label {
                if let previousClip { try? FileManager.default.removeItem(at: previousClip.url) }
                // The previous take only needs its WAV for playback, not an
                // in-memory copy of its samples or the model that made it.
                previousClip = Preview(label: label, seed: clip.result.seed, url: clip.url)
            }
            currentClip = nil
            status = nil
            activeModel = next
            resetEngine()
            #if os(iOS)
            for choice in choices {
                var folder = choice.url
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
            }
            #endif
        }
        ready = next != nil
        modelBytes = ready ? IrodoriV5ModelBundle.installedBytes(at: models) : nil
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let available = (try? store.directory.resourceValues(forKeys: key).volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key).volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        refreshDisplay()
    }

    func downloadModel(_ variant: IrodoriV5ModelVariant) {
        guard !busy, downloaded[variant] == nil else { return }
        downloading = variant
        downloadProgress = nil
        storageMessage = nil
        let operation = UUID()
        downloadID = operation
        downloadTask = run("\(variant.label) をダウンロード中…") { [self] in
            defer {
                self.downloading = nil
                self.downloadID = nil
                self.downloadProgress = nil
                self.downloadTask = nil
            }
            do {
                let target = try await self.store.install(variant, from: self.modelSource) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.downloadID == operation,
                              progress.receivedBytes >= (self.downloadProgress?.receivedBytes ?? 0) else { return }
                        self.downloadProgress = progress
                    }
                }
                UserDefaults.standard.set(target.variant.rawValue, forKey: "trialWeightFormat")
                self.storageMessage = "\(variant.label) を取得しました。合成に使えます。"
            } catch is CancellationError {
                self.storageMessage = "ダウンロードを中止しました。完了済みのファイルは再開時に再利用できます。"
            } catch let error as URLError where error.code == .cancelled {
                self.storageMessage = "ダウンロードを中止しました。"
            } catch {
                self.storageMessage = error.localizedDescription
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func removeDownloaded(_ variant: IrodoriV5ModelVariant) {
        guard let copy = downloaded[variant] else { return }
        _ = run("\(variant.label) を削除中…") {
            if self.activeModel?.url == copy.directory { await self.engine.unload() }
            try await self.store.remove(variant)
            self.storageMessage = "\(variant.label) のダウンロード版を削除しました。"
        }
    }

    func discardPartial(_ variant: IrodoriV5ModelVariant) {
        _ = run("一時ファイルを削除中…") {
            try await self.store.discardPartial(variant)
            self.storageMessage = "\(variant.label) の一時ファイルを削除しました。"
        }
    }

    func refreshDisplay() {
        if preloadID != nil, stageStarted.duration(to: .now) >= .seconds(60) {
            stopPreload(timedOut: true)
        }
        currentBytes = IrodoriV5Memory.current()
        if player?.isPlaying == false { playing = nil }
    }

    func preload() {
        guard ready, !busy else { return }
        let request: IrodoriV5Request
        do {
            request = try makeRequest(text: text.isEmpty ? Self.defaultText : text, style: style,
                                      seed: seed, reference: selectedReference)
        } catch {
            alert = AlertMessage(text: error.localizedDescription)
            return
        }
        stopPlayback()
        status = nil
        warmed = false
        let id = UUID()
        preloadID = id
        preloadStarted = Date()
        #if os(iOS)
        previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        showPreloadStage(.preparing, id: id)
        let update: @Sendable (IrodoriV5PreloadStage) -> Void = { [weak self] stage in
            Task { @MainActor in self?.showPreloadStage(stage, id: id) }
        }
        preloadTask = Task(priority: .userInitiated) { [weak self, engine] in
            let result: Result<IrodoriV5Metrics, Error>
            do { result = .success(try await engine.preloadFirstSegment(request, progress: update)) }
            catch { result = .failure(error) }
            guard let self, self.preloadID == id else { return }
            self.finishPreload()
            switch result {
            case .success(let value):
                self.metrics = value
                self.measuringPreload = true
                self.warmed = true
                self.status = String(format: "事前ロード完了（%.1f秒）。別の文章もそのまま合成できます。", value.elapsedMS / 1000)
            case .failure(let error):
                self.alert = AlertMessage(text: error.localizedDescription)
            }
            self.refreshModels()
        }
    }

    private func showPreloadStage(_ stage: IrodoriV5PreloadStage, id: UUID) {
        guard id == preloadID else { return }
        stageStarted = .now
        switch stage {
        case .preparing: activity = "モデルを確認中"
        case .reference: activity = "参照音声を解析中"
        case .style: activity = "話し方を解析中"
        case .text: activity = "本文を解析中"
        case .generation: activity = "音声生成モデルを準備中"
        case .decoder(let index): activity = "波形復元を準備中（\(index + 1)/4）"
        }
    }

    private func finishPreload() {
        preloadID = nil
        preloadTask = nil
        preloadStarted = nil
        activity = nil
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
        #endif
    }

    func stopPreload(timedOut: Bool = false) {
        guard preloadID != nil else { return }
        let stage = activity ?? "事前ロード"
        preloadTask?.cancel()
        finishPreload()
        // Keep the session on normal cancellation so an in-flight Core ML load
        // can be reused. Only abandon the actor when a stage stops responding.
        if timedOut {
            engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
        }
        status = timedOut
            ? "「\(stage)」で60秒間進まなかったため事前ロードを中止しました。空き容量を確認して再試行してください。"
            : "事前ロードを中止しました。"
    }

    func synthesize() {
        run("音声を合成中…") {
            let request = try self.makeRequest(text: self.text, style: self.style, seed: self.seed, reference: self.selectedReference)
            let result = try await self.engine.synthesize(request)
            let clip = try await self.saveClip(result, style: request.style, previous: self.currentClip?.url)
            self.currentClip = clip
            self.measuringPreload = false
            self.metrics = result.metrics
            self.play(clip.url)
            self.history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
        }
    }

    func importReference(_ url: URL) {
        run("参照音声を登録中…") {
            let (item, clipped) = try await self.engine.importReference(from: url)
            self.reloadReferences()
            self.select(item)
            self.status = clipped ? "先頭30秒を参照音声として登録しました。" : "参照音声を登録しました。"
        }
    }

    func createCandidate(text: String, style: String, seed: String) {
        run("参照音声の候補を生成中…") {
            let request = try self.makeRequest(text: text, style: style, seed: seed, reference: nil)
            let result = try await self.engine.synthesize(request)
            self.candidate = try await self.saveClip(result, style: request.style, previous: self.candidate?.url)
        }
    }

    func saveAsReference(_ clip: Clip, title: String, onSaved: @escaping @MainActor () -> Void = {}) {
        run("参照音声を登録中…") {
            let limit = IrodoriV5Audio.referenceLimitSeconds * IrodoriV5Audio.sampleRate
            let samples = Array(clip.result.samples.prefix(limit))
            let item = try await self.engine.saveReference(samples: samples, title: title, origin: .generated,
                                                           seed: clip.result.seed, style: clip.style)
            self.reloadReferences()
            self.select(item)
            self.status = samples.count < clip.result.samples.count
                ? "生成した音声の先頭30秒を参照に設定しました。"
                : "生成した音声を参照に設定しました。"
            onSaved()
        }
    }

    func select(_ item: IrodoriV5Reference?) {
        selectedReference = item
        UserDefaults.standard.set(item?.id.uuidString, forKey: "trialReferenceID")
    }

    func delete(_ item: IrodoriV5Reference) {
        run("参照音声を削除中…") {
            try await self.engine.removeReference(item)
            if self.selectedReference?.id == item.id { self.select(nil) }
            self.reloadReferences()
        }
    }

    func previewReference(_ item: IrodoriV5Reference) { play(library.url(for: item)) }

    func play(_ url: URL) {
        if playing == url {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
            try session.setActive(true)
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
            player = audio
            playing = url
        } catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
    }

    func clearCandidate() {
        guard let candidate else { return }
        if playing == candidate.url { stopPlayback() }
        try? FileManager.default.removeItem(at: candidate.url)
        self.candidate = nil
    }

    private func reloadReferences() {
        do { references = try library.list() }
        catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    private func makeRequest(text: String, style: String, seed: String, reference: IrodoriV5Reference?) throws -> IrodoriV5Request {
        guard let value = UInt32(seed.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw IrodoriV5Error.input("seed は0〜4294967295の整数で指定してください。")
        }
        return IrodoriV5Request(text: text, style: style, seed: value, referenceURL: reference.map { library.url(for: $0) })
    }

    private func saveClip(_ result: IrodoriV5Result, style: String, previous: URL?) async throws -> Clip {
        let folder = clipDirectory
        let url = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let new = folder.appendingPathComponent("Irodori-\(result.seed)-\(UUID().uuidString.prefix(6)).wav")
            try result.writeWAV(to: new)
            return new
        }.value
        if let previous {
            if playing == previous { stopPlayback() }
            try? FileManager.default.removeItem(at: previous)
        }
        return Clip(result: result, url: url, style: style)
    }

    @discardableResult
    private func run(_ activity: String, _ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !busy else { return nil }
        self.activity = activity
        status = nil
        stopPlayback()
        return Task {
            defer {
                self.activity = nil
                self.refreshModels()
            }
            do { try await action() }
            catch { self.alert = AlertMessage(text: error.localizedDescription) }
        }
    }
}

// MARK: - Muse連携
extension TrialViewModel {

    func startBridge() {
        Self.shared = self
        let defaults = UserDefaults.standard
        if bridgeToken.isEmpty {
            bridgeToken = defaults.string(forKey: "museBridgeToken") ?? UUID().uuidString
            defaults.set(bridgeToken, forKey: "museBridgeToken")
        }
        let server = MuseBridgeServer()
        server.token = bridgeToken
        server.onHealth = { [weak self] in
            await MainActor.run {
                ["ok": true, "modelReady": self?.ready ?? false, "warmed": self?.warmed ?? false,
                 "busy": self?.busy ?? false, "samples": SampleLibrary.all().count,
                 "uploadedSamples": SampleLibrary.uploaded().count,
                 "characters": bridgeCharacters.map(\.id)]
            }
        }
        server.onStop = { [weak self] in await MainActor.run { self?.stopPlayback() } }
        server.onSamplesChanged = { [weak self] id in
            await MainActor.run {
                // キャラ参照サンプルが差し替わったら登録済み参照を無効化して次回取り直す
                for character in bridgeCharacters where character.sampleID == id {
                    UserDefaults.standard.removeObject(forKey: "museCharacterRef-\(character.id)")
                }
                self?.sampleRevision += 1
                self?.status = "サンプルを更新しました: \(id)"
            }
        }
        server.onSetReference = { [weak self] sampleID, characterID in
            guard let self else { throw IrodoriV5Error.input("アプリが起動していません") }
            return try await self.bridgeSetReference(sampleID: sampleID, characterID: characterID)
        }
        server.onPlaySample = { [weak self] sampleID in
            guard let self else { throw IrodoriV5Error.input("アプリが起動していません") }
            try await MainActor.run {
                guard let sample = SampleLibrary.all().first(where: { $0.id == sampleID }) else {
                    throw IrodoriV5Error.input("サンプルがありません: \(sampleID)")
                }
                self.playBundled(sample)
            }
        }
        server.onSpeakLines = { [weak self] lines in
            guard let self else { throw IrodoriV5Error.input("アプリが起動していません") }
            return try await self.bridgeSpeakLines(lines)
        }
        do {
            try server.start()
            bridgeServer = server
            bridgeStatus = "待受中 :18090（Tailscale経由可）"
        } catch {
            bridgeStatus = "起動失敗: \(error.localizedDescription)"
        }
        startKeepalive()
        // 速度: モデルがあれば起動直後に事前ロード
        if ready {
            Task { try? await Task.sleep(nanoseconds: 500_000_000); self.preload() }
        }
    }

    func character(_ id: String) -> BridgeCharacter {
        bridgeCharacters.first { $0.id == id } ?? bridgeCharacters[0]
    }

    // バックグラウンド常駐: 無音ループ再生でaudio background modeを維持し、
    // ブリッジ受信→合成→再生を画面OFFでも続けやすくする（iOSの裁量で止まる場合あり）
    func startKeepalive() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
        try? session.setActive(true)
        if keepalivePlayer == nil {
            let dir = clipDirectory.appendingPathComponent("bridge-cache", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("keepalive-silence.wav")
            if !FileManager.default.fileExists(atPath: url.path) {
                // 1秒・8kHz・mono・16bit無音WAV
                var wav = Data()
                let sampleRate: UInt32 = 8000
                let dataSize: UInt32 = sampleRate * 2
                func append32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }
                func append16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
                wav.append(Data("RIFF".utf8)); append32(36 + dataSize); wav.append(Data("WAVEfmt ".utf8))
                append32(16); append16(1); append16(1); append32(sampleRate); append32(sampleRate * 2)
                append16(2); append16(16); wav.append(Data("data".utf8)); append32(dataSize)
                wav.append(Data(count: Int(dataSize)))
                try? wav.write(to: url)
            }
            keepalivePlayer = try? AVAudioPlayer(contentsOf: url)
            keepalivePlayer?.numberOfLoops = -1
            keepalivePlayer?.volume = 0.01
        }
        if keepalivePlayer?.isPlaying == false { keepalivePlayer?.play() }
        guard !keepaliveObserversInstalled else { return }
        keepaliveObserversInstalled = true
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startKeepalive() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.ended.rawValue {
                Task { @MainActor in self?.startKeepalive() }
            }
        }
        #endif
    }

    func deleteUploadedSample(_ sample: BundledSample) {
        do {
            if try SampleLibrary.deleteUploaded(id: sample.id) {
                for character in bridgeCharacters where character.sampleID == sample.id {
                    UserDefaults.standard.removeObject(forKey: "museCharacterRef-\(character.id)")
                }
                sampleRevision += 1
                status = "サンプルを削除しました: \(sample.id)"
            }
        } catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    func bridgeSetReference(sampleID: String, characterID: String?) async throws -> [String: Any] {
        guard let sample = SampleLibrary.all().first(where: { $0.id == sampleID }) else {
            throw IrodoriV5Error.input("サンプルがありません: \(sampleID)")
        }
        let url = try SampleLibrary.decodedURL(sample)
        let (item, clipped) = try await engine.importReference(from: url)
        reloadReferences()
        select(item)
        var result: [String: Any] = ["ok": true, "sample": sampleID, "referenceID": item.id.uuidString,
                                     "clipped": clipped]
        if let characterID, bridgeCharacters.contains(where: { $0.id == characterID }) {
            UserDefaults.standard.set(item.id.uuidString, forKey: "museCharacterRef-\(characterID)")
            result["character"] = characterID
        }
        status = "参照音声を設定しました: \(sample.title)"
        return result
    }

    func useCharacterReference(_ character: BridgeCharacter) {
        Task {
            do {
                let ref = try await ensureCharacterReference(character)
                select(ref)
                status = "\(character.name) の参照音声を設定しました"
            } catch { alert = AlertMessage(text: error.localizedDescription) }
        }
    }

    func playBundled(_ sample: BundledSample) {
        do { play(try SampleLibrary.decodedURL(sample)) }
        catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    func importBundled(_ sample: BundledSample) {
        do { importReference(try SampleLibrary.decodedURL(sample)) }
        catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    private func ensureCharacterReference(_ character: BridgeCharacter) async throws -> IrodoriV5Reference {
        let key = "museCharacterRef-\(character.id)"
        if let saved = UserDefaults.standard.string(forKey: key),
           let found = references.first(where: { $0.id.uuidString == saved }) { return found }
        guard let sample = SampleLibrary.all().first(where: { $0.id == character.sampleID }) else {
            throw IrodoriV5Error.input("キャラ参照サンプルがありません: \(character.id)")
        }
        let url = try SampleLibrary.decodedURL(sample)
        let (item, _) = try await engine.importReference(from: url)
        reloadReferences()
        UserDefaults.standard.set(item.id.uuidString, forKey: key)
        return item
    }

    private func cacheURL(_ line: BridgeLine, _ character: BridgeCharacter, _ refID: String) -> URL {
        let raw = "\(character.id)|\(refID)|\(line.seed ?? character.seed)|\(line.style ?? character.style)|\(line.text)"
        var hash: UInt64 = 1469598103934665603
        for byte in raw.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let dir = clipDirectory.appendingPathComponent("bridge-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(String(hash, radix: 16) + ".wav")
    }

    private func synthesizeLine(_ line: BridgeLine) async throws -> (url: URL, seconds: Double, rtf: Double, cached: Bool) {
        let character = character(line.speaker)
        let reference = try await ensureCharacterReference(character)
        let cached = cacheURL(line, character, reference.id.uuidString)
        if FileManager.default.fileExists(atPath: cached.path) {
            let player = try AVAudioPlayer(contentsOf: cached)
            return (cached, player.duration, 0, true)
        }
        let request = try makeRequest(text: line.text, style: line.style ?? character.style,
                                      seed: String(line.seed ?? character.seed), reference: reference)
        let result = try await engine.synthesize(request)
        try result.writeWAV(to: cached)
        metrics = result.metrics
        history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
        return (cached, result.metrics.audioSeconds, result.metrics.rtf, false)
    }

    func bridgeSpeakLines(_ lines: [BridgeLine]) async throws -> [[String: Any]] {
        guard ready else { throw IrodoriV5Error.input("モデル未配置です") }
        activity = "Muse連携で合成中…"
        defer { activity = nil; refreshModels() }
        var results: [[String: Any]] = []
        // 先読み: 現在行の再生中に次行を合成する
        var pending: Task<(url: URL, seconds: Double, rtf: Double, cached: Bool), Error>?
        if let first = lines.first { pending = Task { try await self.synthesizeLine(first) } }
        for (index, line) in lines.enumerated() {
            guard let current = pending else { break }
            let clip = try await current.value
            if index + 1 < lines.count {
                let next = lines[index + 1]
                pending = Task { try await self.synthesizeLine(next) }
            } else { pending = nil }
            play(clip.url)
            let wait = UInt64(max(clip.seconds, 0.1) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: wait)
            results.append(["speaker": line.speaker, "seconds": clip.seconds,
                            "rtf": clip.rtf, "cached": clip.cached])
        }
        return results
    }
}
