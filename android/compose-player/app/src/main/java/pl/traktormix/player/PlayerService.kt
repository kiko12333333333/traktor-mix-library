package pl.traktormix.player

import android.media.audiofx.BassBoost
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.session.LibraryResult
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaLibraryService
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionCommands
import androidx.media3.session.SessionResult
import com.google.common.collect.ImmutableList
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.MoreExecutors
import com.google.common.util.concurrent.SettableFuture
import java.util.concurrent.Executors

class PlayerService : MediaLibraryService() {
    private lateinit var player: ExoPlayer
    private lateinit var mediaSession: MediaLibrarySession
    private var bassBoost: BassBoost? = null
    private val headphoneMonoProcessor = HeadphoneMonoProcessor()
    private lateinit var audioManager: AudioManager
    private var bluetoothOutputConnected = false
    private val catalogExecutor = Executors.newSingleThreadExecutor()
    @Volatile
    private var cachedTracks: List<Track>? = null
    private val handler = Handler(Looper.getMainLooper())
    private val saveProgress = object : Runnable {
        override fun run() {
            saveState()
            handler.postDelayed(this, 1_000)
        }
    }

    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<AudioDeviceInfo>) {
            updateBluetoothOutputState()
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<AudioDeviceInfo>) {
            updateBluetoothOutputState()
        }
    }

    @OptIn(UnstableApi::class)
    override fun onCreate() {
        super.onCreate()
        audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        headphoneMonoProcessor.updateForOutput(hasStereoOutput())
        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                15_000,
                60_000,
                2_500,
                5_000,
            )
            .build()
        val renderersFactory = object : DefaultRenderersFactory(this) {
            override fun buildAudioSink(
                context: android.content.Context,
                enableFloatOutput: Boolean,
                enableAudioTrackPlaybackParams: Boolean,
            ): AudioSink = DefaultAudioSink.Builder(context)
                .setAudioProcessorChain(
                    DefaultAudioSink.DefaultAudioProcessorChain(headphoneMonoProcessor),
                )
                .setEnableFloatOutput(enableFloatOutput)
                .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                .build()
        }
        player = ExoPlayer.Builder(this, renderersFactory)
            .setLoadControl(loadControl)
            .build()
            .apply {
            setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                    .build(),
                true,
            )
            addListener(object : Player.Listener {
                override fun onAudioSessionIdChanged(audioSessionId: Int) {
                    configureBassBoost(audioSessionId)
                }

                override fun onMediaItemTransition(mediaItem: androidx.media3.common.MediaItem?, reason: Int) {
                    saveState()
                    if (
                        reason == Player.MEDIA_ITEM_TRANSITION_REASON_AUTO &&
                        !getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                            .getBoolean(KEY_AUTO_NEXT, true)
                    ) {
                        player.pause()
                    }
                }

                override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                    if (reason == Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST) {
                        getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                            .edit()
                            .putBoolean(KEY_AUTO_RESUME_ARMED, playWhenReady)
                            .apply()
                    }
                }
            })
        }
        mediaSession = MediaLibrarySession.Builder(
            this,
            player,
            object : MediaLibrarySession.Callback {
                @OptIn(UnstableApi::class)
                override fun onConnect(
                    session: MediaSession,
                    controller: MediaSession.ControllerInfo,
                ): MediaSession.ConnectionResult {
                    val commands = SessionCommands.Builder()
                        .addSessionCommands(MediaSession.ConnectionResult.DEFAULT_SESSION_COMMANDS.commands)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_GET_LIBRARY_ROOT)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_GET_CHILDREN)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_GET_ITEM)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_SUBSCRIBE)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_UNSUBSCRIBE)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_SEARCH)
                        .add(SessionCommand.COMMAND_CODE_LIBRARY_GET_SEARCH_RESULT)
                        .add(SessionCommand(ACTION_BASS, android.os.Bundle.EMPTY))
                        .add(SessionCommand(ACTION_AUTO_NEXT, android.os.Bundle.EMPTY))
                        .add(SessionCommand(ACTION_AUTO_BLUETOOTH, android.os.Bundle.EMPTY))
                        .build()
                    return MediaSession.ConnectionResult.AcceptedResultBuilder(session)
                        .setAvailableSessionCommands(commands)
                        .build()
                }

                override fun onCustomCommand(
                    session: MediaSession,
                    controller: MediaSession.ControllerInfo,
                    customCommand: SessionCommand,
                    args: android.os.Bundle,
                ): ListenableFuture<SessionResult> {
                    val result = when (customCommand.customAction) {
                        ACTION_BASS -> {
                            if (setBassBoostEnabled(args.getBoolean(KEY_BASS))) {
                                SessionResult.RESULT_SUCCESS
                            } else {
                                SessionResult.RESULT_ERROR_NOT_SUPPORTED
                            }
                        }
                        ACTION_AUTO_NEXT -> {
                            getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                                .edit()
                                .putBoolean(KEY_AUTO_NEXT, args.getBoolean(KEY_AUTO_NEXT))
                                .apply()
                            SessionResult.RESULT_SUCCESS
                        }
                        ACTION_AUTO_BLUETOOTH -> {
                            getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                                .edit()
                                .putBoolean(KEY_AUTO_BLUETOOTH, args.getBoolean(KEY_AUTO_BLUETOOTH))
                                .apply()
                            SessionResult.RESULT_SUCCESS
                        }
                        else -> SessionResult.RESULT_ERROR_NOT_SUPPORTED
                    }
                    return Futures.immediateFuture(SessionResult(result))
                }

                override fun onAddMediaItems(
                    mediaSession: MediaSession,
                    controller: MediaSession.ControllerInfo,
                    mediaItems: List<MediaItem>,
                ): ListenableFuture<List<MediaItem>> =
                    loadCatalogValue { tracks ->
                        mediaItems.map { requested ->
                            tracks.firstOrNull { it.filename == requested.mediaId }
                                ?.let(::libraryTrack)
                                ?: requested.takeIf { it.localConfiguration != null }
                                ?: throw IllegalArgumentException(
                                    "Nie znaleziono utworu ${requested.mediaId} w bibliotece",
                                )
                        }
                    }

                override fun onSetMediaItems(
                    mediaSession: MediaSession,
                    controller: MediaSession.ControllerInfo,
                    mediaItems: List<MediaItem>,
                    startIndex: Int,
                    startPositionMs: Long,
                ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> {
                    if (mediaItems.size != 1) {
                        val safeIndex = startIndex.takeIf { it in mediaItems.indices } ?: 0
                        return Futures.immediateFuture(
                            MediaSession.MediaItemsWithStartPosition(
                                mediaItems,
                                safeIndex,
                                startPositionMs,
                            ),
                        )
                    }
                    return loadCatalogValue { tracks ->
                        val selectedIndex = tracks.indexOfFirst {
                            it.filename == mediaItems.single().mediaId
                        }
                        if (selectedIndex < 0) {
                            throw IllegalArgumentException(
                                "Nie znaleziono utworu ${mediaItems.single().mediaId} w bibliotece",
                            )
                        }
                        MediaSession.MediaItemsWithStartPosition(
                            tracks.map(::libraryTrack),
                            selectedIndex,
                            startPositionMs,
                        )
                    }
                }

                override fun onPlaybackResumption(
                    mediaSession: MediaSession,
                    controller: MediaSession.ControllerInfo,
                ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> =
                    loadCatalogValue { tracks ->
                        val preferences = getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                        val savedTrack = preferences.getString(KEY_TRACK, null)
                        val selectedIndex = tracks.indexOfFirst { it.filename == savedTrack }
                        if (selectedIndex < 0) {
                            throw IllegalStateException("Brak zapisanego utworu do wznowienia")
                        }
                        MediaSession.MediaItemsWithStartPosition(
                            tracks.map(::libraryTrack),
                            selectedIndex,
                            preferences.getLong(KEY_POSITION, 0).coerceAtLeast(0),
                        )
                    }

                override fun onGetLibraryRoot(
                    session: MediaLibrarySession,
                    browser: MediaSession.ControllerInfo,
                    params: LibraryParams?,
                ): ListenableFuture<LibraryResult<MediaItem>> =
                    Futures.immediateFuture(LibraryResult.ofItem(libraryRoot(), params))

                override fun onGetChildren(
                    session: MediaLibrarySession,
                    browser: MediaSession.ControllerInfo,
                    parentId: String,
                    page: Int,
                    pageSize: Int,
                    params: LibraryParams?,
                ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> {
                    if (parentId != ROOT_ID) {
                        return Futures.immediateFuture(
                            LibraryResult.ofItemList(emptyList(), params),
                        )
                    }
                    if (page < 0 || pageSize <= 0) {
                        return Futures.immediateFuture(
                            LibraryResult.ofError(LibraryResult.RESULT_ERROR_BAD_VALUE),
                        )
                    }
                    return loadCatalogResult { tracks ->
                        LibraryResult.ofItemList(
                            tracks.page(page, pageSize).map(::libraryTrack),
                            params,
                        )
                    }
                }

                override fun onGetItem(
                    session: MediaLibrarySession,
                    browser: MediaSession.ControllerInfo,
                    mediaId: String,
                ): ListenableFuture<LibraryResult<MediaItem>> =
                    loadCatalogResult { tracks ->
                        val track = tracks.firstOrNull { it.filename == mediaId }
                        if (track == null) {
                            LibraryResult.ofError(LibraryResult.RESULT_ERROR_BAD_VALUE)
                        } else {
                            LibraryResult.ofItem(libraryTrack(track), null)
                        }
                    }

                override fun onSearch(
                    session: MediaLibrarySession,
                    browser: MediaSession.ControllerInfo,
                    query: String,
                    params: LibraryParams?,
                ): ListenableFuture<LibraryResult<Void>> =
                    loadCatalogResult { tracks ->
                        val resultCount = tracks.count { it.title.contains(query, ignoreCase = true) }
                        session.notifySearchResultChanged(browser, query, resultCount, params)
                        LibraryResult.ofVoid(params)
                    }

                override fun onGetSearchResult(
                    session: MediaLibrarySession,
                    browser: MediaSession.ControllerInfo,
                    query: String,
                    page: Int,
                    pageSize: Int,
                    params: LibraryParams?,
                ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> {
                    if (page < 0 || pageSize <= 0) {
                        return Futures.immediateFuture(
                            LibraryResult.ofError(LibraryResult.RESULT_ERROR_BAD_VALUE),
                        )
                    }
                    return loadCatalogResult { tracks ->
                        LibraryResult.ofItemList(
                            tracks.filter { it.title.contains(query, ignoreCase = true) }
                                .page(page, pageSize)
                                .map(::libraryTrack),
                            params,
                        )
                    }
                }
            },
        )
            .build()
        configureBassBoost(player.audioSessionId)
        bluetoothOutputConnected = hasBluetoothOutput()
        audioManager.registerAudioDeviceCallback(audioDeviceCallback, handler)
        if (bluetoothOutputConnected) {
            resumeForBluetoothIfEnabled()
        }
        handler.post(saveProgress)
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaLibrarySession = mediaSession

    private fun libraryRoot(): MediaItem = MediaItem.Builder()
        .setMediaId(ROOT_ID)
        .setMediaMetadata(
            MediaMetadata.Builder()
                .setTitle("Traktor Mixy")
                .setIsBrowsable(true)
                .setIsPlayable(false)
                .build(),
        )
        .build()

    private fun getCatalogTracks(): List<Track> {
        cachedTracks?.let { return it }
        return TrackCatalog.load().also { cachedTracks = it }
    }

    private fun <T : Any> loadCatalogResult(
        createResult: (List<Track>) -> LibraryResult<T>,
    ): ListenableFuture<LibraryResult<T>> {
        val result = SettableFuture.create<LibraryResult<T>>()
        try {
            catalogExecutor.execute {
                try {
                    result.set(createResult(getCatalogTracks()))
                } catch (exception: Exception) {
                    Log.e(TAG, "Nie udało się obsłużyć żądania biblioteki Android Auto", exception)
                    result.set(LibraryResult.ofError<T>(LibraryResult.RESULT_ERROR_IO))
                }
            }
        } catch (exception: java.util.concurrent.RejectedExecutionException) {
            Log.e(TAG, "Nie można uruchomić żądania biblioteki Android Auto", exception)
            result.set(LibraryResult.ofError<T>(LibraryResult.RESULT_ERROR_UNKNOWN))
        }
        return result
    }

    private fun <T : Any> loadCatalogValue(
        createValue: (List<Track>) -> T,
    ): ListenableFuture<T> {
        val result = SettableFuture.create<T>()
        try {
            catalogExecutor.execute {
                try {
                    result.set(createValue(getCatalogTracks()))
                } catch (exception: Exception) {
                    Log.e(TAG, "Nie udało się przygotować odtwarzania z biblioteki", exception)
                    result.setException(exception)
                }
            }
        } catch (exception: java.util.concurrent.RejectedExecutionException) {
            Log.e(TAG, "Usługa nie może obsłużyć żądania odtwarzania", exception)
            result.setException(exception)
        }
        return result
    }

    private fun hasBluetoothOutput(): Boolean =
        audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any(::isBluetoothOutput)

    private fun isBluetoothOutput(device: AudioDeviceInfo): Boolean =
        device.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
            device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            device.type == AudioDeviceInfo.TYPE_BLE_HEADSET ||
            device.type == AudioDeviceInfo.TYPE_BLE_SPEAKER

    /**
     * True when the device audio is most likely leaving through can carry two channels.
     *
     * GET_DEVICES_OUTPUTS lists every route, not the active one, so a plain "any" test
     * answers yes on a phone that is currently on a mono headset — the built-in speaker
     * is still in the list. Rank the routes by how much a platform prefers them and only
     * trust the winner: headset profiles beat speaker, USB beats analog, and the wired/BT
     * rank order is the one MediaRouter uses. A one-channel count mask on the winning route
     * means the right channel (bass, drums) never reaches a speaker, so fold it in.
     *
     * Known miss: a Bluetooth A2DP sink that negotiates a mono codec still advertises a
     * stereo count here. The fold is skipped tail-end worst case — quiet, never dead.
     */
    private fun hasStereoOutput(): Boolean {
        val outputs = audioManager
            .getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .filter { it.type != AudioDeviceInfo.TYPE_TELEPHONY }
        val routed = outputs.maxByOrNull(::outputRouteRank) ?: return true
        return routed.channelCounts.any { count -> count >= 2 }
    }

    private fun outputRouteRank(device: AudioDeviceInfo): Int = when (device.type) {
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_USB_DEVICE,
        AudioDeviceInfo.TYPE_USB_ACCESSORY,
        -> 60
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLE_SPEAKER,
        -> 50
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        -> 45
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        -> 40
        AudioDeviceInfo.TYPE_HEARING_AID,
        -> 35
        AudioDeviceInfo.TYPE_LINE_ANALOG,
        AudioDeviceInfo.TYPE_LINE_DIGITAL,
        -> 30
        AudioDeviceInfo.TYPE_HDMI,
        AudioDeviceInfo.TYPE_HDMI_ARC,
        AudioDeviceInfo.TYPE_HDMI_EARC,
        -> 25
        AudioDeviceInfo.TYPE_DOCK,
        -> 20
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
        -> 10
        else -> 0
    }

    private fun updateBluetoothOutputState() {
        val connected = hasBluetoothOutput()
        val justConnected = connected && !bluetoothOutputConnected
        bluetoothOutputConnected = connected
        headphoneMonoProcessor.updateForOutput(hasStereoOutput())
        if (justConnected) {
            resumeForBluetoothIfEnabled()
        }
    }

    private fun resumeForBluetoothIfEnabled() {
        if (
            !getSharedPreferences(PREFERENCES, MODE_PRIVATE).getBoolean(KEY_AUTO_BLUETOOTH, true) ||
            !getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                .getBoolean(KEY_AUTO_RESUME_ARMED, false)
        ) {
            return
        }
        if (player.mediaItemCount > 0 && player.currentMediaItem != null) {
            if (!player.playWhenReady) player.play()
            return
        }
        val resumeFuture = loadCatalogValue { tracks ->
            val preferences = getSharedPreferences(PREFERENCES, MODE_PRIVATE)
            val savedTrack = preferences.getString(KEY_TRACK, null)
            val selectedIndex = tracks.indexOfFirst { it.filename == savedTrack }
            if (selectedIndex < 0) {
                throw IllegalStateException("Brak zapisanego utworu do automatycznego wznowienia")
            }
            MediaSession.MediaItemsWithStartPosition(
                tracks.map(::libraryTrack),
                selectedIndex,
                preferences.getLong(KEY_POSITION, 0).coerceAtLeast(0),
            )
        }
        resumeFuture.addListener(
            Runnable {
                try {
                    val restored = resumeFuture.get()
                    handler.post {
                        if (player.mediaItemCount == 0 && restored.mediaItems.isNotEmpty()) {
                            player.setMediaItems(
                                restored.mediaItems,
                                restored.startIndex,
                                restored.startPositionMs,
                            )
                            player.prepare()
                            player.play()
                        } else if (player.currentMediaItem != null && !player.playWhenReady) {
                            player.play()
                        }
                    }
                } catch (exception: Exception) {
                    Log.e(TAG, "Nie udało się wznowić odtwarzania po połączeniu Bluetooth", exception)
                }
            },
            MoreExecutors.directExecutor(),
        )
    }

    private fun libraryTrack(track: Track): MediaItem = MediaItem.Builder()
        .setMediaId(track.filename)
        .setUri(track.url)
        .setMediaMetadata(
            MediaMetadata.Builder()
                .setTitle(track.title)
                .setArtist("Traktor Mixy")
                .setIsBrowsable(false)
                .setIsPlayable(true)
                .build(),
        )
        .build()

    private fun <T> List<T>.page(page: Int, pageSize: Int): List<T> {
        val start = (page.toLong() * pageSize).coerceAtMost(size.toLong()).toInt()
        val end = (start.toLong() + pageSize).coerceAtMost(size.toLong()).toInt()
        return subList(start, end)
    }

    fun setBassBoostEnabled(enabled: Boolean): Boolean {
        if (enabled && bassBoost == null) {
            return false
        }
        val effect = bassBoost ?: return false
        try {
            if (enabled) {
                if (!effect.strengthSupported) return false
                effect.setStrength(BASS_STRENGTH)
                effect.enabled = true
            } else {
                effect.enabled = false
            }
        } catch (_: RuntimeException) {
            return false
        }
        getSharedPreferences(PREFERENCES, MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_BASS, enabled)
            .apply()
        return true
    }

    private fun configureBassBoost(audioSessionId: Int) {
        bassBoost?.release()
        bassBoost = null
        if (audioSessionId == C.AUDIO_SESSION_ID_UNSET) return
        try {
            bassBoost = BassBoost(0, audioSessionId).apply {
                if (!strengthSupported) {
                    getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                        .edit()
                        .putBoolean(KEY_BASS, false)
                        .apply()
                } else {
                    setStrength(BASS_STRENGTH)
                    enabled = getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                        .getBoolean(KEY_BASS, false)
                }
            }
        } catch (_: RuntimeException) {
            getSharedPreferences(PREFERENCES, MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_BASS, false)
                .apply()
        }
    }

    private fun saveState() {
        if (!::player.isInitialized) return
        val currentItem = player.currentMediaItem ?: return
        getSharedPreferences(PREFERENCES, MODE_PRIVATE)
            .edit()
            .putString(KEY_TRACK, currentItem.mediaId)
            .putLong(KEY_POSITION, player.currentPosition.coerceAtLeast(0))
            .putBoolean(KEY_SHUFFLE, player.shuffleModeEnabled)
            .apply()
    }

    override fun onTaskRemoved(rootIntent: android.content.Intent?) {
        saveState()
        if (
            (!player.playWhenReady || player.mediaItemCount == 0) &&
            !getSharedPreferences(PREFERENCES, MODE_PRIVATE).getBoolean(KEY_AUTO_RESUME_ARMED, false)
        ) {
            stopSelf()
        }
    }

    override fun onDestroy() {
        handler.removeCallbacks(saveProgress)
        if (::audioManager.isInitialized) {
            audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
        }
        saveState()
        bassBoost?.release()
        catalogExecutor.shutdownNow()
        mediaSession.release()
        player.release()
        super.onDestroy()
    }

    companion object {
        const val ACTION_BASS = "pl.traktormix.player.SET_BASS"
        const val ACTION_AUTO_NEXT = "pl.traktormix.player.SET_AUTO_NEXT"
        const val ACTION_AUTO_BLUETOOTH = "pl.traktormix.player.SET_AUTO_BLUETOOTH"
        const val PREFERENCES = "traktor_mix_player"
        const val KEY_TRACK = "track"
        const val KEY_POSITION = "position"
        const val KEY_SHUFFLE = "shuffle"
        const val KEY_BASS = "bass"
        const val KEY_AUTO_NEXT = "auto_next"
        const val KEY_AUTO_BLUETOOTH = "auto_bluetooth"
        const val KEY_AUTO_RESUME_ARMED = "auto_resume_armed"
        const val BASS_STRENGTH: Short = 850
        const val ROOT_ID = "traktor_mix_root"
        private const val TAG = "TraktorMixPlayer"
    }
}
