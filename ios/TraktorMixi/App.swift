import AVFoundation
import AudioToolbox
import Combine
import MediaToolbox
import MediaPlayer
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

private enum RepeatMode: CaseIterable, Equatable {
    case off
    case all
    case one

    var title: String {
        switch self {
        case .off: return "Powtarzanie wyłączone"
        case .all: return "Powtarzaj kolejkę"
        case .one: return "Powtarzaj utwór"
        }
    }

    var symbol: String {
        self == .one ? "repeat.1" : "repeat"
    }
}

@MainActor
private final class NativeAudioPlayer: ObservableObject {
    private struct PreparedStream {
        let item: AVPlayerItem
        let tap: MTAudioProcessingTap?
    }

    @Published private(set) var isPlaying = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var isLoading = false
    @Published private(set) var bassBoostEnabled = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isShuffleEnabled = false
    @Published private(set) var repeatMode = RepeatMode.off

    private let bassSettings = BassSettings()
    private let crossfadeDuration: TimeInterval = 6
    var onCurrentTrackChanged: ((Track?) -> Void)?
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var audioTap: MTAudioProcessingTap?
    private var itemStatusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var activePlaybackRequest = UUID()
    private var progressObserver: Any?
    private weak var progressObserverPlayer: AVPlayer?
    private var catalogQueue: [Track] = []
    private var playbackQueue: [Track] = []
    private var nextPlayer: AVPlayer?
    private var nextPlayerItem: AVPlayerItem?
    private var nextAudioTap: MTAudioProcessingTap?
    private var nextStatusObservation: NSKeyValueObservation?
    private var nextTrack: Track?
    private var crossfadeStartedAt: Date?
    private var activeCrossfadeDuration: TimeInterval = 0
    private var waitingForNextTrack = false
    private var isPreparingNextTrack = false
    private var nextPreparationID = UUID()

    var bassReductionDB: Double {
        bassSettings.reductionDB
    }

    init() {
        configureAudioSession()
        configureLockScreenControls()
    }

    func setQueue(_ tracks: [Track]) {
        catalogQueue = tracks
        playbackQueue = tracks
        if isShuffleEnabled {
            shuffleQueue(keeping: currentTrack)
        }
        prepareNextTrackIfNeeded()
    }

    func toggleShuffle() {
        isShuffleEnabled.toggle()
        if isShuffleEnabled {
            shuffleQueue(keeping: currentTrack)
        } else {
            playbackQueue = catalogQueue
        }
        cancelPreparedTransition()
        prepareNextTrackIfNeeded()
    }

    func cycleRepeatMode() {
        guard let index = RepeatMode.allCases.firstIndex(of: repeatMode) else { return }
        repeatMode = RepeatMode.allCases[(index + 1) % RepeatMode.allCases.count]
        cancelPreparedTransition()
        prepareNextTrackIfNeeded()
    }

    func playNext() {
        guard let currentTrack,
              let next = trackFollowing(currentTrack, repeatCurrent: false) else { return }
        playFromQueue(next)
    }

    func playPrevious() {
        guard let currentTrack else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        guard let index = playbackQueue.firstIndex(where: { $0.id == currentTrack.id }),
              playbackQueue.indices.contains(index - 1) else {
            if repeatMode == .all, let last = playbackQueue.last, last.id != currentTrack.id {
                playFromQueue(last)
                return
            }
            seek(to: 0)
            return
        }
        playFromQueue(playbackQueue[index - 1])
    }

    func play(_ track: Track, startingAt time: TimeInterval = 0, shouldResume: Bool = true) async throws {
        let requestID = UUID()
        activePlaybackRequest = requestID
        isLoading = true
        defer {
            if activePlaybackRequest == requestID {
                isLoading = false
            }
        }
        stopCurrentItem()

        do {
            let prepared = try await makePlayer(for: track, applyBassBoost: bassBoostEnabled)
            guard activePlaybackRequest == requestID else { throw CancellationError() }
            playerItem = prepared.item
            audioTap = prepared.tap
            setCurrentTrack(track)
            let streamingPlayer = AVPlayer(playerItem: prepared.item)
            streamingPlayer.volume = 1
            player = streamingPlayer
            observeProgress(of: streamingPlayer)
            observeCurrentItem(prepared.item)
            if time > 0 {
                await streamingPlayer.seek(
                    to: CMTime(seconds: time, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
            }
            guard activePlaybackRequest == requestID else { throw CancellationError() }
            currentTime = max(0, time)
            try AVAudioSession.sharedInstance().setActive(true)
            if shouldResume {
                streamingPlayer.play()
                isPlaying = true
            }
            updateNowPlayingInfo()
            errorMessage = nil
            prepareNextTrackIfNeeded()
        } catch {
            if activePlaybackRequest == requestID {
                stopCurrentItem()
                isPlaying = false
            }
            throw error
        }
    }

    func togglePlayback() {
        if isPlaying {
            pausePlayback()
        } else {
            resumePlayback()
        }
    }

    private func resumePlayback() {
        guard let player, !isPlaying else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            player.play()
            if crossfadeStartedAt != nil {
                nextPlayer?.play()
            }
            isPlaying = true
            updateNowPlayingInfo()
            errorMessage = nil
        } catch {
            errorMessage = "Nie można uruchomić audio: \(error.localizedDescription)"
        }
    }

    private func pausePlayback() {
        guard let player, isPlaying else { return }
        player.pause()
        nextPlayer?.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func setBassBoost(enabled: Bool) {
        guard bassBoostEnabled != enabled else { return }
        bassBoostEnabled = enabled
        bassSettings.set(enabled: enabled)
        guard let currentTrack else { return }
        let resume = isPlaying
        let position = currentTime
        Task {
            do {
                try await play(currentTrack, startingAt: position, shouldResume: resume)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = "Nie można zmienić Bass Boost: \(error.localizedDescription)"
            }
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        if crossfadeStartedAt != nil {
            cancelPreparedTransition()
            prepareNextTrackIfNeeded()
        }
        let safeTime = duration > 0 ? min(max(0, time), duration) : max(0, time)
        player.seek(
            to: CMTime(seconds: safeTime, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        currentTime = safeTime
    }

    func refreshTime() {
        guard let player else { return }
        let seconds = CMTimeGetSeconds(player.currentTime())
        if seconds.isFinite {
            currentTime = max(0, seconds)
        }
        if let item = player.currentItem {
            let itemSeconds = CMTimeGetSeconds(item.duration)
            if itemSeconds.isFinite, itemSeconds > 0 {
                duration = itemSeconds
            }
        }
        isPlaying = player.timeControlStatus == .playing
        isLoading = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        updateCrossfade()
        updateNowPlayingInfo()

        guard duration > 0, let currentTrack else { return }
        let remaining = duration - currentTime
        if waitingForNextTrack, nextPlayer != nil {
            startCrossfade(duration: 1.5)
        } else if remaining <= crossfadeDuration, remaining > 0, nextPlayer != nil, crossfadeStartedAt == nil {
            startCrossfade(duration: min(crossfadeDuration, remaining))
        }
        if remaining <= 10, remaining > 0, nextPlayer == nil {
            prepareNextTrackIfNeeded(after: currentTrack)
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
        } catch {
            errorMessage = "Nie można ustawić kategorii audio: \(error.localizedDescription)"
        }
    }

    private func configureLockScreenControls() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = true
        commands.pauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.isEnabled = true
        commands.nextTrackCommand.isEnabled = true
        commands.previousTrackCommand.isEnabled = true
        commands.changePlaybackPositionCommand.isEnabled = true

        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.resumePlayback()
            }
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                self.togglePlayback()
            }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.togglePlayback()
            }
            return .success
        }
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.playNext()
            }
            return .success
        }
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.playPrevious()
            }
            return .success
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                self?.seek(to: event.positionTime)
            }
            return .success
        }
    }

    private func observeProgress(of player: AVPlayer) {
        if let progressObserver, let progressObserverPlayer {
            progressObserverPlayer.removeTimeObserver(progressObserver)
        }
        progressObserverPlayer = player
        progressObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshTime()
            }
        }
    }

    private func updateNowPlayingInfo() {
        guard let currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var information = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        information[MPMediaItemPropertyTitle] = currentTrack.title
        information[MPMediaItemPropertyAlbumTitle] = "Traktor Mixy"
        information[MPMediaItemPropertyPlaybackDuration] = duration
        information[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        information[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = information
    }

    private func makePlayer(for track: Track, applyBassBoost: Bool) async throws -> PreparedStream {
        let asset = AVURLAsset(
            url: track.url,
            options: ["AVURLAssetOutOfBandMIMETypeKey": "audio/mpeg"]
        )
        let item = AVPlayerItem(asset: asset)
        var tap: MTAudioProcessingTap?
        if applyBassBoost {
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard let audioTrack = audioTracks.first else {
                throw NSError(
                    domain: "TraktorMixi",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Plik nie zawiera ścieżki audio."]
                )
            }
            let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
            let processorTap = try makeStreamingBassTap(for: StreamBassProcessor(settings: bassSettings))
            parameters.audioTapProcessor = processorTap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            item.audioMix = mix
            tap = processorTap
        }

        return PreparedStream(item: item, tap: tap)
    }

    private func observeCurrentItem(_ item: AVPlayerItem) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error as NSError?
            let description = error?.localizedDescription ?? "Nieznany błąd strumienia audio."
            let httpStatus = item.errorLog()?.events.last?.errorStatusCode ?? 0
            let statusDescription = httpStatus > 0 ? ", HTTP \(httpStatus)" : ""
            let message = error.map {
                "Nie można otworzyć utworu (\($0.domain) \($0.code)\(statusDescription)): \(description)"
            } ?? "Nie można otworzyć utworu\(statusDescription): \(description)"
            Task { @MainActor in
                self?.isPlaying = false
                self?.isLoading = false
                self?.errorMessage = message
            }
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playerItem === item else { return }
                if self.nextPlayer != nil {
                    self.startCrossfade(duration: 1.5)
                } else {
                    self.waitingForNextTrack = true
                    self.isPlaying = false
                    self.prepareNextTrackIfNeeded()
                    if self.nextPlayer == nil, !self.isPreparingNextTrack {
                        self.waitingForNextTrack = false
                    }
                }
            }
        }
    }

    private func prepareNextTrackIfNeeded(after track: Track? = nil) {
        guard !isPreparingNextTrack, nextPlayer == nil else { return }
        guard let current = track ?? currentTrack,
              let candidate = trackFollowing(current, repeatCurrent: true) else { return }
        let preparationID = UUID()
        nextPreparationID = preparationID
        isPreparingNextTrack = true

        Task { @MainActor in
            defer {
                if self.nextPreparationID == preparationID {
                    self.isPreparingNextTrack = false
                }
            }
            do {
                let prepared = try await self.makePlayer(
                    for: candidate,
                    applyBassBoost: self.bassBoostEnabled
                )
                guard self.nextPreparationID == preparationID,
                      self.currentTrack?.id == current.id else { return }
                let next = AVPlayer(playerItem: prepared.item)
                next.volume = 0
                self.nextPlayerItem = prepared.item
                self.nextAudioTap = prepared.tap
                self.nextPlayer = next
                self.nextTrack = candidate
                self.nextStatusObservation = prepared.item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        if item.status == .failed {
                            let error = item.error as NSError?
                            let httpStatus = item.errorLog()?.events.last?.errorStatusCode ?? 0
                            let statusDescription = httpStatus > 0 ? ", HTTP \(httpStatus)" : ""
                            self.errorMessage = error.map {
                                "Nie można przygotować następnego utworu (\($0.domain) \($0.code)\(statusDescription)): \($0.localizedDescription)"
                            } ?? "Nie można przygotować następnego utworu\(statusDescription)."
                        } else if item.status == .readyToPlay, self.waitingForNextTrack {
                            self.startCrossfade(duration: 1.5)
                        }
                    }
                }
                if self.waitingForNextTrack {
                    self.startCrossfade(duration: 1.5)
                }
            } catch {
                guard self.nextPreparationID == preparationID else { return }
                self.errorMessage = "Nie można przygotować następnego utworu: \(error.localizedDescription)"
            }
        }
    }

    private func startCrossfade(duration: TimeInterval) {
        guard let nextPlayer, nextPlayerItem?.status == .readyToPlay else {
            waitingForNextTrack = true
            return
        }
        guard crossfadeStartedAt == nil else { return }
        waitingForNextTrack = false
        activeCrossfadeDuration = max(0.1, duration)
        crossfadeStartedAt = Date()
        nextPlayer.volume = 0
        nextPlayer.play()
    }

    private func updateCrossfade() {
        guard crossfadeStartedAt != nil,
              let currentPlayer = player,
              let incomingPlayer = nextPlayer,
              let incomingItem = nextPlayerItem,
              let incomingTrack = nextTrack else { return }
        let incomingTime = CMTimeGetSeconds(incomingPlayer.currentTime())
        guard incomingTime.isFinite else { return }
        let progress = min(1, max(0, incomingTime / activeCrossfadeDuration))
        currentPlayer.volume = Float(cos(progress * .pi / 2))
        incomingPlayer.volume = Float(sin(progress * .pi / 2))
        guard progress >= 1 else { return }

        currentPlayer.pause()
        itemStatusObservation?.invalidate()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player = incomingPlayer
        playerItem = incomingItem
        audioTap = nextAudioTap
        setCurrentTrack(incomingTrack)
        let incomingDuration = CMTimeGetSeconds(incomingItem.duration)
        duration = incomingDuration.isFinite && incomingDuration > 0 ? incomingDuration : 0
        currentTime = max(0, CMTimeGetSeconds(incomingPlayer.currentTime()))
        observeProgress(of: incomingPlayer)
        observeCurrentItem(incomingItem)
        clearPreparedNextTrack()
        isPlaying = true
        updateNowPlayingInfo()
        prepareNextTrackIfNeeded()
    }

    private func playFromQueue(_ track: Track) {
        errorMessage = nil
        Task {
            do {
                try await play(track)
            } catch {
                errorMessage = "Nie można otworzyć utworu: \(error.localizedDescription)"
            }
        }
    }

    private func cancelPreparedTransition() {
        if crossfadeStartedAt != nil {
            player?.volume = 1
        }
        clearPreparedNextTrack()
    }

    private func trackFollowing(_ track: Track, repeatCurrent: Bool) -> Track? {
        if repeatCurrent, repeatMode == .one {
            return track
        }
        guard let index = playbackQueue.firstIndex(where: { $0.id == track.id }) else {
            return nil
        }
        let nextIndex = index + 1
        if playbackQueue.indices.contains(nextIndex) {
            return playbackQueue[nextIndex]
        }
        if repeatMode == .all {
            return playbackQueue.first
        }
        return nil
    }

    private func shuffleQueue(keeping current: Track?) {
        guard !catalogQueue.isEmpty else {
            playbackQueue = []
            return
        }
        let remaining = catalogQueue.filter { $0.id != current?.id }.shuffled()
        if let current {
            playbackQueue = [current] + remaining
        } else {
            playbackQueue = remaining
        }
    }

    private func clearPreparedNextTrack() {
        nextPreparationID = UUID()
        isPreparingNextTrack = false
        nextStatusObservation?.invalidate()
        nextStatusObservation = nil
        nextPlayer?.pause()
        nextPlayer = nil
        nextPlayerItem?.cancelPendingSeeks()
        nextPlayerItem = nil
        nextAudioTap = nil
        nextTrack = nil
        crossfadeStartedAt = nil
        waitingForNextTrack = false
    }

    private func setCurrentTrack(_ track: Track?) {
        currentTrack = track
        onCurrentTrackChanged?(track)
    }

    private func stopCurrentItem() {
        nextPreparationID = UUID()
        isPreparingNextTrack = false
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        if let progressObserver, let progressObserverPlayer {
            progressObserverPlayer.removeTimeObserver(progressObserver)
        }
        progressObserver = nil
        progressObserverPlayer = nil
        playerItem?.cancelPendingSeeks()
        player = nil
        playerItem = nil
        audioTap = nil
        setCurrentTrack(nil)
        clearPreparedNextTrack()
        isPlaying = false
        currentTime = 0
        duration = 0
        updateNowPlayingInfo()
    }
}

private final class BassSettings {
    private let lock = NSLock()
    private var enabled = false
    private var currentReductionDB = 0.0

    func set(enabled: Bool) {
        lock.lock()
        self.enabled = enabled
        if !enabled {
            currentReductionDB = 0
        }
        lock.unlock()
    }

    func isEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func setReductionDB(_ value: Double) {
        lock.lock()
        currentReductionDB = value
        lock.unlock()
    }

    var reductionDB: Double {
        lock.lock()
        defer { lock.unlock() }
        return currentReductionDB
    }
}

private final class StreamBassProcessor {
    private let settings: BassSettings
    private let dsp = BassDSP()
    private var channelCount = 0
    private var supportsFloat32 = false

    init(settings: BassSettings) {
        self.settings = settings
    }

    func prepare(format: AudioStreamBasicDescription) {
        channelCount = Int(format.mChannelsPerFrame)
        supportsFloat32 = format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
            && (1...2).contains(channelCount)
        guard supportsFloat32 else { return }
        dsp.prepare(sampleRate: format.mSampleRate, channelCount: channelCount)
    }

    func process(_ audioBuffers: UnsafeMutableAudioBufferListPointer) {
        guard supportsFloat32, settings.isEnabled() else {
            settings.setReductionDB(0)
            return
        }

        var maximumGainReduction: Float = 1
        if audioBuffers.count == 1, let data = audioBuffers[0].mData {
            let sampleCount = Int(audioBuffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let samples = data.assumingMemoryBound(to: Float.self)
            if channelCount == 2, audioBuffers[0].mNumberChannels > 1 {
                let frameCount = sampleCount / 2
                for frame in 0..<frameCount {
                    let index = frame * 2
                    let left = samples[index].isFinite ? samples[index] : 0
                    let right = samples[index + 1].isFinite ? samples[index + 1] : 0
                    let output = dsp.process(left: left, right: right)
                    samples[index] = output.left
                    samples[index + 1] = output.right
                    maximumGainReduction = min(maximumGainReduction, dsp.gainReduction)
                }
            } else if channelCount == 1 {
                for index in 0..<sampleCount {
                    let input = samples[index].isFinite ? samples[index] : 0
                    let output = dsp.process(left: input, right: input)
                    samples[index] = output.left
                    maximumGainReduction = min(maximumGainReduction, dsp.gainReduction)
                }
            }
        } else if channelCount == 2, audioBuffers.count >= 2,
                  let leftData = audioBuffers[0].mData,
                  let rightData = audioBuffers[1].mData {
            let leftSamples = leftData.assumingMemoryBound(to: Float.self)
            let rightSamples = rightData.assumingMemoryBound(to: Float.self)
            let frameCount = min(
                Int(audioBuffers[0].mDataByteSize),
                Int(audioBuffers[1].mDataByteSize)
            ) / MemoryLayout<Float>.size
            for frame in 0..<frameCount {
                let left = leftSamples[frame].isFinite ? leftSamples[frame] : 0
                let right = rightSamples[frame].isFinite ? rightSamples[frame] : 0
                let output = dsp.process(left: left, right: right)
                leftSamples[frame] = output.left
                rightSamples[frame] = output.right
                maximumGainReduction = min(maximumGainReduction, dsp.gainReduction)
            }
        }
        let reductionDB = maximumGainReduction > 0 && maximumGainReduction < 1
            ? -20 * Foundation.log10(Double(maximumGainReduction))
            : 0
        settings.setReductionDB(reductionDB)
    }
}

private func makeStreamingBassTap(for processor: StreamBassProcessor) throws -> MTAudioProcessingTap {
    let retainedProcessor = Unmanaged.passRetained(processor).toOpaque()
    var callbacks = MTAudioProcessingTapCallbacks(
        version: kMTAudioProcessingTapCallbacksVersion_0,
        clientInfo: retainedProcessor,
        init: { _, clientInfo, storageOut in
            storageOut.pointee = clientInfo
        },
        finalize: { tap in
            Unmanaged<StreamBassProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
        },
        prepare: { tap, _, format in
            let processor = Unmanaged<StreamBassProcessor>
                .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                .takeUnretainedValue()
            processor.prepare(format: format.pointee)
        },
        unprepare: nil,
        process: { tap, numberFrames, _, bufferList, framesOut, flagsOut in
            let status = MTAudioProcessingTapGetSourceAudio(
                tap,
                numberFrames,
                bufferList,
                flagsOut,
                nil,
                framesOut
            )
            guard status == noErr else {
                framesOut.pointee = 0
                return
            }
            let processor = Unmanaged<StreamBassProcessor>
                .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                .takeUnretainedValue()
            processor.process(UnsafeMutableAudioBufferListPointer(bufferList))
        }
    )
    var unmanagedTap: Unmanaged<MTAudioProcessingTap>?
    let status = MTAudioProcessingTapCreate(
        kCFAllocatorDefault,
        &callbacks,
        kMTAudioProcessingTapCreationFlag_PreEffects,
        &unmanagedTap
    )
    guard status == noErr, let unmanagedTap else {
        Unmanaged<StreamBassProcessor>.fromOpaque(retainedProcessor).release()
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return unmanagedTap.takeRetainedValue()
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

    let audioPlayer = NativeAudioPlayer()

    init() {
        audioPlayer.onCurrentTrackChanged = { [weak self] track in
            self?.currentTrack = track
        }
    }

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
            audioPlayer.setQueue(tracks)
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
        VStack(alignment: .leading, spacing: 10) {
            Button {
                model.isBassBoostEnabled.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                    Text(model.isBassBoostEnabled ? "Bass Boost MAX — WŁĄCZONY" : "Włącz Bass Boost MAX")
                        .font(.headline)
                    Spacer()
                    Image(systemName: model.isBassBoostEnabled ? "checkmark.circle.fill" : "bolt.fill")
                }
                .foregroundStyle(model.isBassBoostEnabled ? .black : green)
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(
                    model.isBassBoostEnabled ? green : green.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 12)
                )
            }
            .buttonStyle(.plain)

            if model.isBassBoostEnabled {
                Text("Redukcja w bloku audio: \(String(format: "%.1f", model.audioPlayer.bassReductionDB)) dB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text("Głośność reguluj przyciskami iPhone’a • crossfade DJ 6 s")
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
                    Text(model.audioPlayer.isLoading ? "Łączenie ze strumieniem…" : playbackStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if model.currentTrack != nil {
                    Image(systemName: "waveform")
                        .foregroundStyle(green)
                        .accessibilityLabel("Odtwarzany utwór")
                }
            }
            HStack(spacing: 0) {
                Button {
                    model.audioPlayer.toggleShuffle()
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(model.audioPlayer.isShuffleEnabled ? green : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityLabel(model.audioPlayer.isShuffleEnabled ? "Wyłącz losowe odtwarzanie" : "Włącz losowe odtwarzanie")

                Button {
                    model.audioPlayer.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .disabled(model.currentTrack == nil)
                .accessibilityLabel("Poprzedni utwór")

                Button {
                    model.audioPlayer.togglePlayback()
                } label: {
                    Image(systemName: model.audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 54, height: 54)
                        .background(green, in: Circle())
                }
                .disabled(model.currentTrack == nil || model.audioPlayer.isLoading)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(model.audioPlayer.isPlaying ? "Wstrzymaj" : "Odtwórz")

                Button {
                    model.audioPlayer.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .disabled(model.currentTrack == nil)
                .accessibilityLabel("Następny utwór")

                Button {
                    model.audioPlayer.cycleRepeatMode()
                } label: {
                    Image(systemName: model.audioPlayer.repeatMode.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(model.audioPlayer.repeatMode == .off ? .secondary : green)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityLabel(model.audioPlayer.repeatMode.title)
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

    private var playbackStatus: String {
        let transition = "Przejście DJ • 6 s"
        switch model.audioPlayer.repeatMode {
        case .off:
            return transition
        case .all:
            return "Powtarzanie kolejki • \(transition)"
        case .one:
            return "Powtarzanie utworu • \(transition)"
        }
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds)
        return "\(whole / 60):\(String(format: "%02d", whole % 60))"
    }
}
