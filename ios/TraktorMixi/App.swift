import AVFoundation
import AudioToolbox
import Combine
import SwiftUI

private let releaseURL = URL(
    string: "https://api.github.com/repos/kiko12333333333/traktor-mix-library/releases/tags/v1"
)!

private struct ReleaseResponse: Decodable {
    let assets: [ReleaseAsset]
}

private struct ReleaseAsset: Decodable {
    let name: String
    let browserDownloadURL: URL
    let size: Int

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
    }
}

private struct Track: Identifiable, Hashable {
    let filename: String
    let title: String
    let url: URL
    let size: Int

    var id: String { filename }

    init(asset: ReleaseAsset) {
        filename = asset.name
        title = Self.readableTitle(asset.name)
        url = asset.browserDownloadURL
        size = asset.size
    }

    private static func readableTitle(_ filename: String) -> String {
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let readable = stem
            .replacingOccurrences(of: #"^\d+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_ "))
            .replacingOccurrences(of: ".-.", with: " - ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let parts = readable.components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count >= 3, parts[0].lowercased() == "mix", parts[1].lowercased() == "dj" {
            return parts.dropFirst(2).joined(separator: " - ")
        }
        return parts.count >= 2 ? parts.dropFirst().joined(separator: " - ") : readable
    }
}

@MainActor
private final class NativeAudioPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var isLoading = false
    @Published private(set) var bassBoostEnabled = false
    @Published private(set) var errorMessage: String?
    @Published var bassStrength = 1.0 {
        didSet { updateBassGraph() }
    }

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let dryMixer = AVAudioMixerNode()
    private let bassMixer = AVAudioMixerNode()
    private let subMixer = AVAudioMixerNode()
    private let sumMixer = AVAudioMixerNode()
    private let bassFilter = AVAudioUnitEQ(numberOfBands: 1)
    private let bassGain = AVAudioUnitEQ(numberOfBands: 0)
    private let subFilter = AVAudioUnitEQ(numberOfBands: 1)
    private let subGain = AVAudioUnitEQ(numberOfBands: 0)
    private let outputGain = AVAudioUnitEQ(numberOfBands: 0)
    private let limiter: AVAudioUnitEffect = {
        var description = AudioComponentDescription()
        description.componentType = kAudioUnitType_Effect
        description.componentSubType = kAudioUnitSubType_PeakLimiter
        description.componentManufacturer = kAudioUnitManufacturer_Apple
        return AVAudioUnitEffect(audioComponentDescription: description)
    }()
    private var audioFile: AVAudioFile?
    private var graphFormat: AVAudioFormat?
    private var currentTask: Task<Void, Error>?

    init() {
        configureAudioSession()
        buildAudioGraph()
    }

    func play(_ track: Track) async throws {
        currentTask?.cancel()
        currentTask = Task { @MainActor in
            isLoading = true
            defer { isLoading = false }
            do {
                let fileURL = try await cachedAudioURL(for: track)
                try Task.checkCancellation()
                try schedule(fileURL: fileURL, startingAt: 0)
                playerNode.play()
                isPlaying = true
                errorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                throw error
            }
        }
        try await currentTask?.value
    }

    func togglePlayback() {
        guard audioFile != nil else { return }
        if isPlaying {
            playerNode.pause()
            isPlaying = false
        } else {
            do {
                try startEngineIfNeeded()
                playerNode.play()
                isPlaying = true
                errorMessage = nil
            } catch {
                errorMessage = "Nie można uruchomić audio: \(error.localizedDescription)"
            }
        }
    }

    func setBassBoost(enabled: Bool) {
        bassBoostEnabled = enabled
        updateBassGraph()
    }

    func seek(to time: TimeInterval) {
        guard let audioFile else { return }
        let wasPlaying = isPlaying
        let safeTime = min(max(0, time), duration)
        do {
            try schedule(fileURL: audioFile.url, startingAt: safeTime)
            if wasPlaying {
                playerNode.play()
                isPlaying = true
            }
        } catch {
            isPlaying = false
        }
    }

    func refreshTime() {
        guard isPlaying,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else { return }
        currentTime = min(
            duration,
            max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        )
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.allowBluetoothA2DP, .allowAirPlay])
            try session.setActive(true)
        } catch {
            errorMessage = "Nie można skonfigurować wyjścia audio: \(error.localizedDescription)"
        }
    }

    private func buildAudioGraph() {
        engine.attach(playerNode)
        engine.attach(dryMixer)
        engine.attach(bassFilter)
        engine.attach(bassGain)
        engine.attach(bassMixer)
        engine.attach(subFilter)
        engine.attach(subGain)
        engine.attach(subMixer)
        engine.attach(sumMixer)
        engine.attach(outputGain)
        engine.attach(limiter)

        bassFilter.bands[0].filterType = .lowPass
        bassFilter.bands[0].frequency = 320
        bassFilter.bands[0].bandwidth = 1
        subFilter.bands[0].filterType = .lowPass
        subFilter.bands[0].frequency = 120
        subFilter.bands[0].bandwidth = 1

        limiter.auAudioUnit.parameterTree?
            .parameter(withAddress: AUParameterAddress(kLimiterParam_AttackTime))?.value = 0.001
        limiter.auAudioUnit.parameterTree?
            .parameter(withAddress: AUParameterAddress(kLimiterParam_DecayTime))?.value = 0.05

        updateBassGraph()
    }

    private func updateBassGraph() {
        guard bassFilter.bands.count == 1, subFilter.bands.count == 1 else { return }
        guard bassBoostEnabled else {
            bassFilter.bypass = true
            subFilter.bypass = true
            bassGain.bypass = true
            subGain.bypass = true
            outputGain.bypass = true
            limiter.bypass = true
            bassMixer.outputVolume = 0
            subMixer.outputVolume = 0
            sumMixer.outputVolume = 1
            return
        }
        bassFilter.bypass = false
        subFilter.bypass = false
        bassGain.bypass = false
        subGain.bypass = false
        let amount = Float(min(max(bassStrength, 0), 1.5))
        guard amount > 0 else {
            bassFilter.bypass = true
            subFilter.bypass = true
            bassGain.bypass = true
            subGain.bypass = true
            outputGain.bypass = true
            limiter.bypass = true
            bassMixer.outputVolume = 0
            subMixer.outputVolume = 0
            return
        }
        outputGain.bypass = false
        limiter.bypass = false
        bassGain.globalGain = 20 * log10(4.5 * amount)
        subGain.globalGain = 20 * log10(1.6 * amount)
        outputGain.globalGain = 20 * log10(1.6)
        bassMixer.outputVolume = 1
        subMixer.outputVolume = 1
        sumMixer.outputVolume = 1
    }

    private func startEngineIfNeeded() throws {
        if !engine.isRunning {
            try engine.start()
        }
    }

    private func connectAudioGraph(format: AVAudioFormat) {
        if let graphFormat,
           graphFormat.sampleRate == format.sampleRate,
           graphFormat.channelCount == format.channelCount,
           graphFormat.commonFormat == format.commonFormat,
           graphFormat.isInterleaved == format.isInterleaved {
            return
        }

        engine.stop()
        [
            playerNode,
            dryMixer,
            bassFilter,
            bassGain,
            bassMixer,
            subFilter,
            subGain,
            subMixer,
            sumMixer,
            outputGain,
            limiter,
        ].forEach { engine.disconnectNodeOutput($0) }

        engine.connect(playerNode, to: dryMixer, format: format)
        engine.connect(playerNode, to: bassFilter, format: format)
        engine.connect(playerNode, to: subFilter, format: format)
        engine.connect(bassFilter, to: bassGain, format: format)
        engine.connect(bassGain, to: bassMixer, format: format)
        engine.connect(subFilter, to: subGain, format: format)
        engine.connect(subGain, to: subMixer, format: format)
        engine.connect(dryMixer, to: sumMixer, format: format)
        engine.connect(bassMixer, to: sumMixer, format: format)
        engine.connect(subMixer, to: sumMixer, format: format)
        engine.connect(sumMixer, to: outputGain, format: format)
        engine.connect(outputGain, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        graphFormat = format
    }

    private func schedule(fileURL: URL, startingAt time: TimeInterval) throws {
        playerNode.stop()
        let file = try AVAudioFile(forReading: fileURL)
        audioFile = file
        duration = Double(file.length) / file.processingFormat.sampleRate
        currentTime = min(max(0, time), duration)
        connectAudioGraph(format: file.processingFormat)
        try startEngineIfNeeded()

        let startFrame = AVAudioFramePosition(currentTime * file.processingFormat.sampleRate)
        let frameCount = AVAudioFrameCount(max(0, file.length - startFrame))
        guard frameCount > 0 else {
            currentTime = 0
            return
        }
        playerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil
        ) { [weak self] in
            Task { @MainActor in
                self?.isPlaying = false
                self?.currentTime = self?.duration ?? 0
            }
        }
    }

    private func cachedAudioURL(for track: Track) async throws -> URL {
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tracks", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let destination = cacheDirectory.appendingPathComponent(track.filename)
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        let (temporaryURL, response) = try await URLSession.shared.download(from: track.url)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return destination
    }
}

@MainActor
private final class PlayerModel: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published var search = ""
    @Published private(set) var currentTrack: Track?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoadingCatalog = true
    @Published var isBassBoostEnabled = false {
        didSet { audioPlayer.setBassBoost(enabled: isBassBoostEnabled) }
    }
    @Published var bassStrength = 1.0 {
        didSet { audioPlayer.bassStrength = bassStrength }
    }

    let audioPlayer = NativeAudioPlayer()

    var filteredTracks: [Track] {
        guard !search.isEmpty else { return tracks }
        return tracks.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }

    func loadCatalog() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        do {
            var request = URLRequest(url: releaseURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("TraktorMixi-iOS", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let release = try JSONDecoder().decode(ReleaseResponse.self, from: data)
            tracks = release.assets
                .filter { $0.name.lowercased().hasSuffix(".mp3") && $0.size > 0 }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map(Track.init(asset:))
            if tracks.isEmpty {
                throw NSError(
                    domain: "TraktorMixi",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Nie znaleziono plików MP3 w wydaniu GitHub."]
                )
            }
            errorMessage = nil
        } catch {
            errorMessage = "Nie udało się pobrać biblioteki: \(error.localizedDescription)"
        }
    }

    func play(_ track: Track) {
        currentTrack = track
        errorMessage = nil
        Task {
            do {
                try await audioPlayer.play(track)
            } catch {
                errorMessage = "Nie udało się odtworzyć \(track.title): \(error.localizedDescription)"
            }
        }
    }
}

@main
struct TraktorMixiApp: App {
    var body: some Scene {
        WindowGroup {
            PlayerView()
                .preferredColorScheme(.dark)
        }
    }
}

private struct PlayerView: View {
    @StateObject private var model = PlayerModel()
    @State private var seekValue = 0.0
    @State private var isSeeking = false
    private let green = Color(red: 0.12, green: 0.84, blue: 0.36)

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            bassPanel
            if let error = model.errorMessage ?? model.audioPlayer.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
            trackList
            playbackPanel
        }
        .background(Color(red: 0.035, green: 0.045, blue: 0.04))
        .task { await model.loadCatalog() }
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
            model.audioPlayer.refreshTime()
            if !isSeeking {
                seekValue = model.audioPlayer.currentTime
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("TRAKTOR MIXY")
                    .font(.caption.weight(.bold))
                    .tracking(1.5)
                    .foregroundStyle(green)
                Text("Dźwięk")
                    .font(.largeTitle.bold())
            }
            Spacer()
            Text(model.isLoadingCatalog ? "Ładowanie…" : "\(model.tracks.count) utworów")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Szukaj utworu", text: $model.search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private var bassPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $model.isBassBoostEnabled) {
                Label("Bass Boost", systemImage: "waveform")
                    .font(.headline)
            }
            .tint(green)

            HStack {
                Text("Siła efektu")
                Spacer()
                Text("\(Int(model.bassStrength * 100))% punktu odniesienia Windows")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Slider(value: $model.bassStrength, in: 0...1.5, step: 0.01)
                .tint(green)
                .disabled(!model.isBassBoostEnabled)

            Text("Natywny AVAudioEngine • filtry i limiter są wyłączone razem z efektem")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private var trackList: some View {
        Group {
            if model.isLoadingCatalog && model.tracks.isEmpty {
                ProgressView("Pobieranie biblioteki…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.filteredTracks) { track in
                    Button {
                        model.play(track)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: model.currentTrack == track && model.audioPlayer.isPlaying
                                  ? "waveform"
                                  : "music.note")
                                .foregroundStyle(green)
                                .frame(width: 38, height: 38)
                                .background(green.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                                Text("MP3 • \(ByteCountFormatter.string(fromByteCount: Int64(track.size), countStyle: .file))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if model.currentTrack == track && model.audioPlayer.isLoading {
                                ProgressView()
                            }
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(.white.opacity(0.08))
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private var playbackPanel: some View {
        VStack(spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.currentTrack?.title ?? "Wybierz utwór")
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    Text(model.audioPlayer.isLoading ? "Pobieranie MP3…" : "Oryginalny plik MP3")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.audioPlayer.togglePlayback()
                } label: {
                    Image(systemName: model.audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .foregroundStyle(.black)
                        .frame(width: 52, height: 52)
                        .background(green, in: Circle())
                }
                .disabled(model.currentTrack == nil || model.audioPlayer.isLoading)
            }
            Slider(
                value: $seekValue,
                in: 0...max(model.audioPlayer.duration, 1),
                onEditingChanged: { editing in
                    isSeeking = editing
                    if !editing {
                        model.audioPlayer.seek(to: seekValue)
                    }
                }
            )
            .tint(green)
            HStack {
                Text(timeString(model.audioPlayer.currentTime))
                Spacer()
                Text(timeString(model.audioPlayer.duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(Color.black.opacity(0.86))
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds)
        return "\(whole / 60):\(String(format: "%02d", whole % 60))"
    }
}
