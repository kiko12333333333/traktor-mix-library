package pl.traktormix.player

import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

data class Track(
    val filename: String,
    val title: String,
    val url: String,
    val size: Long,
) {
    fun toMediaItem(): MediaItem = MediaItem.Builder()
        .setMediaId(filename)
        .setUri(Uri.parse(url))
        .setMediaMetadata(
            MediaMetadata.Builder()
                .setTitle(title)
                .setArtist("Traktor Mixy")
                .setIsBrowsable(false)
                .setIsPlayable(true)
                .build(),
        )
        .build()
}

object TrackCatalog {
    private const val RELEASE_URL =
        "https://api.github.com/repos/kiko12333333333/traktor-mix-library/releases/tags/v1"

    fun load(): List<Track> {
        val connection = URL(RELEASE_URL).openConnection() as HttpURLConnection
        connection.connectTimeout = 12_000
        connection.readTimeout = 20_000
        connection.setRequestProperty("Accept", "application/vnd.github+json")
        connection.setRequestProperty("User-Agent", "TraktorMixAndroid")
        try {
            val status = connection.responseCode
            if (status !in 200..299) {
                throw IllegalStateException("GitHub zwrócił HTTP $status")
            }
            val release = JSONObject(connection.inputStream.bufferedReader().use { it.readText() })
            val assets = release.optJSONArray("assets")
                ?: throw IllegalStateException("GitHub nie zwrócił listy utworów")
            val tracks = buildList {
                for (index in 0 until assets.length()) {
                    val asset = assets.getJSONObject(index)
                    val name = asset.optString("name")
                    val url = asset.optString("browser_download_url")
                    val size = asset.optLong("size")
                    if (
                        name.endsWith(".mp3", ignoreCase = true) &&
                        url.startsWith("https://") &&
                        size > 0
                    ) {
                        add(Track(name, readableTitle(name), url, size))
                    }
                }
            }.sortedBy { it.filename }
            if (tracks.isEmpty()) {
                throw IllegalStateException("Nie znaleziono plików MP3 w wydaniu GitHub")
            }
            return tracks
        } finally {
            connection.disconnect()
        }
    }

    internal fun resumeIndex(tracks: List<Track>, filename: String?): Int {
        val savedIndex = tracks.indexOfFirst { it.filename == filename }
        return savedIndex.takeIf { it >= 0 } ?: 0
    }

    internal fun readableTitle(filename: String): String {
        val stem = filename.substringBeforeLast('.')
        val readable = stem
            .replace(Regex("^\\d+"), "")
            .trimStart('.', '-', '_', ' ')
            .replace(".-.", " - ")
            .replace('.', ' ')
            .replace('_', ' ')
            .split(Regex("\\s+"))
            .filter(String::isNotBlank)
            .joinToString(" ")
        val parts = readable.split(" - ").map(String::trim)
        val title = when {
            parts.size >= 3 &&
                parts[0].equals("Mix", ignoreCase = true) &&
                parts[1].equals("DJ", ignoreCase = true) -> parts.drop(2).joinToString(" - ")
            parts.size >= 2 -> parts.drop(1).joinToString(" - ")
            else -> readable
        }
        return title.ifBlank { "Nieznany utwór" }
    }
}
