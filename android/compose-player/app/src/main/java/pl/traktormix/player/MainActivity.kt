package pl.traktormix.player

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.MusicNote
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material.icons.filled.SkipPrevious
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.media3.common.MediaItem
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.MoreExecutors
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.util.concurrent.ExecutionException

private val SpotifyGreen = Color(0xFF1ED760)
private val PageBlack = Color(0xFF090B09)
private val CardBlack = Color(0xFF171A17)
private val Muted = Color(0xFFA8ACA8)

class MainActivity : ComponentActivity() {
    private var controller by mutableStateOf<MediaController?>(null)
    private val notificationPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (
            Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
        val token = SessionToken(this, ComponentName(this, PlayerService::class.java))
        val future = MediaController.Builder(this, token).buildAsync()
        future.addListener(
            {
                try {
                    controller = future.get()
                } catch (_: ExecutionException) {
                    controller = null
                }
            },
            MoreExecutors.directExecutor(),
        )
        setContent {
            MaterialTheme(
                colorScheme = darkColorScheme(
                    primary = SpotifyGreen,
                    background = PageBlack,
                    surface = CardBlack,
                ),
            ) {
                TraktorPlayerScreen(
                    context = this,
                    controller = controller,
                )
            }
        }
    }

    override fun onDestroy() {
        controller?.release()
        super.onDestroy()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TraktorPlayerScreen(
    context: Context,
    controller: MediaController?,
) {
    var tracks by remember { mutableStateOf<List<Track>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var search by remember { mutableStateOf("") }
    var currentIndex by remember { mutableStateOf(-1) }
    var isPlaying by remember { mutableStateOf(false) }
    var durationMs by remember { mutableStateOf(0L) }
    var positionMs by remember { mutableStateOf(0L) }
    var shuffle by remember { mutableStateOf(false) }
    var bass by remember { mutableStateOf(false) }
    var autoNext by remember { mutableStateOf(true) }
    var autoBluetooth by remember { mutableStateOf(true) }
    var volume by remember { mutableFloatStateOf(0.8f) }
    var showQueue by remember { mutableStateOf(false) }
    var playbackError by remember { mutableStateOf<String?>(null) }
    var outputLabel by remember { mutableStateOf("Wyjście audio · Android") }
    var scrubbing by remember { mutableStateOf(false) }
    var scrubPosition by remember { mutableFloatStateOf(0f) }
    val prefs = remember(context) {
        context.getSharedPreferences(PlayerService.PREFERENCES, Context.MODE_PRIVATE)
    }
    val savedFilename = remember(prefs) { prefs.getString(PlayerService.KEY_TRACK, null) }
    val savedPosition = remember(prefs) { prefs.getLong(PlayerService.KEY_POSITION, 0) }

    DisposableEffect(context) {
        val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        fun updateOutput() {
            val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            val bluetoothConnected = outputs.any { device ->
                device.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                    device.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    device.type == AudioDeviceInfo.TYPE_BLE_HEADSET ||
                    device.type == AudioDeviceInfo.TYPE_BLE_SPEAKER
            }
            outputLabel = if (bluetoothConnected) {
                "Bluetooth · sterowanie systemu"
            } else {
                "Głośnik / słuchawki · Android"
            }
        }
        val callback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<AudioDeviceInfo>) = updateOutput()
            override fun onAudioDevicesRemoved(removedDevices: Array<AudioDeviceInfo>) = updateOutput()
        }
        updateOutput()
        audioManager.registerAudioDeviceCallback(callback, null)
        onDispose { audioManager.unregisterAudioDeviceCallback(callback) }
    }

    LaunchedEffect(Unit) {
        shuffle = prefs.getBoolean(PlayerService.KEY_SHUFFLE, false)
        bass = prefs.getBoolean(PlayerService.KEY_BASS, false)
        autoNext = prefs.getBoolean(PlayerService.KEY_AUTO_NEXT, true)
        autoBluetooth = prefs.getBoolean(PlayerService.KEY_AUTO_BLUETOOTH, true)
        volume = prefs.getFloat("volume", 0.8f)
        try {
            tracks = withContext(Dispatchers.IO) { TrackCatalog.load() }
        } catch (exception: Exception) {
            error = exception.message ?: "Nie udało się połączyć z GitHub"
        } finally {
            loading = false
        }
    }

    LaunchedEffect(controller, tracks) {
        val player = controller ?: return@LaunchedEffect
        bass = prefs.getBoolean(PlayerService.KEY_BASS, false)
        if (tracks.isEmpty() || player.mediaItemCount > 0) return@LaunchedEffect
        val savedIndex = tracks.indexOfFirst { it.filename == savedFilename }
        val startIndex = TrackCatalog.resumeIndex(tracks, savedFilename)
        val startPosition = savedPosition.takeIf { savedIndex >= 0 } ?: 0L
        player.setMediaItems(tracks.map(Track::toMediaItem), startIndex, startPosition)
        player.shuffleModeEnabled = shuffle
        player.volume = volume
        player.prepare()
        player.playWhenReady = false
    }

    DisposableEffect(controller) {
        val player = controller ?: return@DisposableEffect onDispose { }
        val listener = object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                currentIndex = tracks.indexOfFirst { it.filename == mediaItem?.mediaId }
            }

            override fun onIsPlayingChanged(playing: Boolean) {
                isPlaying = playing
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                durationMs = player.duration.takeIf { it > 0 } ?: 0
                if (playbackState == Player.STATE_READY) playbackError = null
            }

            override fun onPlayerError(error: androidx.media3.common.PlaybackException) {
                playbackError = error.message ?: "Błąd odtwarzania strumienia"
            }
        }
        player.addListener(listener)
        currentIndex = tracks.indexOfFirst { it.filename == player.currentMediaItem?.mediaId }
        isPlaying = player.isPlaying
        onDispose { player.removeListener(listener) }
    }

    LaunchedEffect(controller) {
        while (true) {
            controller?.let { player ->
                if (!scrubbing) positionMs = player.currentPosition.coerceAtLeast(0)
                durationMs = player.duration.takeIf { it > 0 } ?: 0
                isPlaying = player.isPlaying
                currentIndex = tracks.indexOfFirst { it.filename == player.currentMediaItem?.mediaId }
                shuffle = player.shuffleModeEnabled
            }
            delay(350)
        }
    }

    val currentTrack = tracks.getOrNull(currentIndex)
    val filteredTracks = remember(tracks, search) {
        tracks.filter { it.title.contains(search, ignoreCase = true) }
    }
    val queueTracks = remember(controller, tracks, currentIndex, shuffle) {
        val player = controller
        if (player == null || player.mediaItemCount == 0) {
            emptyList()
        } else {
            buildList {
                var index = player.currentMediaItemIndex
                repeat(player.mediaItemCount) {
                    if (index == C.INDEX_UNSET) return@buildList
                    val id = player.getMediaItemAt(index).mediaId
                    if (index != player.currentMediaItemIndex) {
                        tracks.firstOrNull { it.filename == id }?.let(::add)
                    }
                    index = player.currentTimeline.getNextWindowIndex(
                        index,
                        player.repeatMode,
                        player.shuffleModeEnabled,
                    )
                }
            }
        }
    }
    val visibleTracks = if (showQueue) queueTracks else filteredTracks

    Scaffold(
        containerColor = PageBlack,
        contentWindowInsets = WindowInsets.statusBars.union(WindowInsets.navigationBars),
        bottomBar = {
            PlayerControls(
                track = currentTrack,
                controller = controller,
                isPlaying = isPlaying,
                positionMs = if (scrubbing) scrubPosition.toLong() else positionMs,
                durationMs = durationMs,
                shuffle = shuffle,
                bass = bass,
                autoNext = autoNext,
                autoBluetooth = autoBluetooth,
                outputLabel = outputLabel,
                onShuffle = {
                    shuffle = !shuffle
                    controller?.shuffleModeEnabled = shuffle
                    prefs.edit().putBoolean(PlayerService.KEY_SHUFFLE, shuffle).apply()
                },
                onBass = {
                    val requested = !bass
                    val command = controller?.sendCustomCommand(
                        SessionCommand(PlayerService.ACTION_BASS, Bundle.EMPTY),
                        Bundle().apply { putBoolean(PlayerService.KEY_BASS, requested) },
                    )
                    if (command == null) {
                        playbackError = "Odtwarzacz nie jest gotowy"
                    } else {
                        command.addListener(
                            {
                                try {
                                    if (command.get().resultCode == androidx.media3.session.SessionResult.RESULT_SUCCESS) {
                                        bass = requested
                                        prefs.edit().putBoolean(PlayerService.KEY_BASS, bass).apply()
                                        playbackError = null
                                    } else {
                                        bass = false
                                        playbackError = "Bass Boost nie jest obsługiwany przez to urządzenie"
                                    }
                                } catch (_: Exception) {
                                    bass = false
                                    playbackError = "Nie udało się zmienić Bass Boost"
                                }
                            },
                            ContextCompat.getMainExecutor(context),
                        )
                    }
                },
                onAutoNext = {
                    autoNext = !autoNext
                    prefs.edit().putBoolean(PlayerService.KEY_AUTO_NEXT, autoNext).apply()
                    controller?.sendCustomCommand(
                        SessionCommand(
                            PlayerService.ACTION_AUTO_NEXT,
                            Bundle.EMPTY,
                        ),
                        Bundle().apply {
                            putBoolean(PlayerService.KEY_AUTO_NEXT, autoNext)
                        },
                    )
                },
                onAutoBluetooth = {
                    val enabled = !autoBluetooth
                    autoBluetooth = enabled
                    prefs.edit().putBoolean(PlayerService.KEY_AUTO_BLUETOOTH, enabled).apply()
                    controller?.sendCustomCommand(
                        SessionCommand(PlayerService.ACTION_AUTO_BLUETOOTH, Bundle.EMPTY),
                        Bundle().apply {
                            putBoolean(PlayerService.KEY_AUTO_BLUETOOTH, enabled)
                        },
                    )
                },
                onRandom = {
                    if (tracks.isNotEmpty()) {
                        val candidates = tracks.indices.filter { it != currentIndex }
                            .ifEmpty { tracks.indices.toList() }
                        controller?.seekToDefaultPosition(candidates.random())
                        controller?.play()
                    }
                },
                onScrubStart = {
                    scrubbing = true
                    scrubPosition = positionMs.toFloat()
                },
                onScrub = { scrubPosition = it },
                onScrubEnd = {
                    controller?.seekTo(scrubPosition.toLong())
                    positionMs = scrubPosition.toLong()
                    scrubbing = false
                },
            )
        },
    ) { padding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .imePadding(),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(
                start = 14.dp,
                end = 14.dp,
                top = 10.dp,
                bottom = 10.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            item {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column {
                        Text(
                            "TRAKTOR MIXY",
                            color = SpotifyGreen,
                            style = MaterialTheme.typography.labelMedium,
                            fontWeight = FontWeight.Bold,
                        )
                        Text("Muzyka", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                    }
                    Text(
                        when {
                            loading -> "Łączenie…"
                            error != null -> "Brak połączenia"
                            else -> "${tracks.size} utworów"
                        },
                        color = Muted,
                        style = MaterialTheme.typography.labelMedium,
                    )
                }
            }

            item {
                TextField(
                    value = search,
                    onValueChange = { search = it },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    leadingIcon = { Icon(Icons.Default.Search, contentDescription = "Szukaj", tint = Muted) },
                    placeholder = { Text("Szukaj utworu", color = Muted) },
                    shape = RoundedCornerShape(12.dp),
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = CardBlack,
                        unfocusedContainerColor = CardBlack,
                        focusedIndicatorColor = Color.Transparent,
                        unfocusedIndicatorColor = Color.Transparent,
                    ),
                )
            }

            item {
                VolumeControl(
                    volume = volume,
                    onVolume = {
                        volume = it
                        prefs.edit().putFloat("volume", volume).apply()
                        controller?.volume = volume
                    },
                )
            }

            if (playbackError != null) {
                item {
                    Text(
                        playbackError!!,
                        color = Color(0xFFFF7777),
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            }

            item {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Surface(
                        onClick = { showQueue = false },
                        shape = RoundedCornerShape(999.dp),
                        color = if (!showQueue) SpotifyGreen else CardBlack,
                    ) {
                        Text(
                            "Utwory",
                            color = if (!showQueue) Color.Black else Color.White,
                            modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp),
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                    Surface(
                        onClick = { showQueue = true },
                        shape = RoundedCornerShape(999.dp),
                        color = if (showQueue) SpotifyGreen else CardBlack,
                    ) {
                        Text(
                            "Kolejka",
                            color = if (showQueue) Color.Black else Color.White,
                            modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp),
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                }
            }

            item {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column {
                        Text(
                            if (showQueue) "Kolejka" else "Wszystkie utwory",
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.Bold,
                        )
                        Text(
                            "${visibleTracks.size} utworów",
                            color = Muted,
                            style = MaterialTheme.typography.bodySmall,
                        )
                    }
                    Text(
                        outputLabel,
                        color = Muted,
                        style = MaterialTheme.typography.labelSmall,
                        maxLines = 1,
                    )
                }
            }

            if (visibleTracks.isEmpty() && !loading) {
                item {
                    Text(
                        playbackError ?: error ?: if (showQueue) "Kolejka jest pusta" else "Brak wyników wyszukiwania",
                        color = if (playbackError == null && error == null) Muted else Color(0xFFFF7777),
                        modifier = Modifier.padding(vertical = 18.dp),
                    )
                }
            }

            itemsIndexed(visibleTracks, key = { _, track -> track.filename }) { _, track ->
                val isCurrent = currentTrack?.filename == track.filename
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(if (isCurrent) Color(0xFF1A261C) else Color.Transparent)
                        .clickable {
                            val index = tracks.indexOf(track)
                            if (index >= 0) {
                                controller?.seekToDefaultPosition(index)
                                controller?.play()
                            }
                        }
                        .padding(horizontal = 8.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .background(if (isCurrent) Color(0xFF29442D) else CardBlack),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            if (isCurrent && isPlaying) Icons.Default.GraphicEq else Icons.Default.MusicNote,
                            contentDescription = null,
                            tint = if (isCurrent) SpotifyGreen else Muted,
                            modifier = Modifier.size(17.dp),
                        )
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            track.title,
                            color = if (isCurrent) SpotifyGreen else Color.White,
                            style = MaterialTheme.typography.bodyLarge,
                            fontWeight = if (isCurrent) FontWeight.SemiBold else FontWeight.Normal,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text("Traktor Mixy", color = Muted, style = MaterialTheme.typography.bodySmall)
                    }
                    if (isCurrent && isPlaying) {
                        Box(
                            Modifier.size(8.dp).clip(CircleShape).background(SpotifyGreen),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun PlayerControls(
    track: Track?,
    controller: MediaController?,
    isPlaying: Boolean,
    positionMs: Long,
    durationMs: Long,
    shuffle: Boolean,
    bass: Boolean,
    autoNext: Boolean,
    autoBluetooth: Boolean,
    outputLabel: String,
    onShuffle: () -> Unit,
    onBass: () -> Unit,
    onAutoNext: () -> Unit,
    onAutoBluetooth: () -> Unit,
    onRandom: () -> Unit,
    onScrubStart: () -> Unit,
    onScrub: (Float) -> Unit,
    onScrubEnd: () -> Unit,
) {
    Surface(color = Color(0xFF101310), shadowElevation = 12.dp) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 12.dp, vertical = 6.dp)
                .imePadding(),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        track?.title ?: "Wybierz utwór",
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        fontWeight = FontWeight.SemiBold,
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    Text(
                        if (track == null) "Gotowy" else "Streaming · $outputLabel",
                        color = Muted,
                        style = MaterialTheme.typography.labelSmall,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ControlChip("Tasuj", shuffle, onShuffle)
                ControlChip(if (bass) "Bass: ON" else "Bass: OFF", bass, onBass)
                ControlChip(if (autoNext) "Auto: ON" else "Auto: OFF", autoNext, onAutoNext)
                ControlChip(
                    if (autoBluetooth) "Auto BT: ON" else "Auto BT: OFF",
                    autoBluetooth,
                    onAutoBluetooth,
                )
                ControlChip("Losuj", false, onRandom, enabled = track != null)
            }
            Slider(
                value = if (durationMs > 0) positionMs.coerceIn(0, durationMs).toFloat() else 0f,
                onValueChange = {
                    if (durationMs > 0) {
                        if (it != positionMs.toFloat()) onScrubStart()
                        onScrub(it)
                    }
                },
                onValueChangeFinished = onScrubEnd,
                valueRange = 0f..durationMs.coerceAtLeast(1).toFloat(),
                enabled = track != null && durationMs > 0,
                modifier = Modifier.fillMaxWidth().height(40.dp),
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.Center,
            ) {
                Text(formatTime(positionMs), color = Muted, style = MaterialTheme.typography.labelSmall)
                Spacer(Modifier.weight(1f))
                IconButton(
                    onClick = { controller?.seekToPreviousMediaItem() },
                    enabled = track != null,
                ) {
                    Icon(Icons.Default.SkipPrevious, contentDescription = "Poprzedni utwór", tint = Color.White)
                }
                Surface(
                    onClick = {
                        controller?.let { if (it.isPlaying) it.pause() else it.play() }
                    },
                    enabled = controller != null,
                    shape = CircleShape,
                    color = SpotifyGreen,
                    modifier = Modifier.size(52.dp),
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            if (isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow,
                            contentDescription = if (isPlaying) "Pauza" else "Odtwórz",
                            tint = Color.Black,
                            modifier = Modifier.size(25.dp),
                        )
                    }
                }
                IconButton(
                    onClick = { controller?.seekToNextMediaItem() },
                    enabled = track != null,
                ) {
                    Icon(Icons.Default.SkipNext, contentDescription = "Następny utwór", tint = Color.White)
                }
                Spacer(Modifier.weight(1f))
                Text(formatTime(durationMs), color = Muted, style = MaterialTheme.typography.labelSmall)
            }
        }
    }
}

@Composable
private fun VolumeControl(
    volume: Float,
    onVolume: (Float) -> Unit,
) {
    Surface(
        color = CardBlack,
        shape = RoundedCornerShape(12.dp),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                Icons.AutoMirrored.Filled.VolumeUp,
                contentDescription = "Głośność aplikacji",
                tint = Muted,
                modifier = Modifier.size(18.dp),
            )
            Text(
                "Głośność",
                color = Muted,
                style = MaterialTheme.typography.labelMedium,
            )
            Slider(
                value = volume,
                onValueChange = onVolume,
                valueRange = 0f..1f,
                modifier = Modifier
                    .weight(1f)
                    .height(42.dp),
            )
            Text(
                "${(volume * 100).toInt()}%",
                color = Muted,
                style = MaterialTheme.typography.labelSmall,
            )
        }
    }
}

@Composable
private fun ControlChip(
    label: String,
    active: Boolean,
    onClick: () -> Unit,
    enabled: Boolean = true,
) {
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(999.dp),
        color = if (active) Color(0xFF1A3A22) else CardBlack,
    ) {
        Text(
            label,
            color = if (active) SpotifyGreen else Muted,
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 6.dp),
            maxLines = 1,
        )
    }
}

private fun formatTime(milliseconds: Long): String {
    val seconds = milliseconds.coerceAtLeast(0) / 1000
    return "%d:%02d".format(seconds / 60, seconds % 60)
}
