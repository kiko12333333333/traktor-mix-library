package pl.traktormix.player

import org.junit.Assert.assertEquals
import org.junit.Test

class TrackCatalogTest {
    @Test
    fun resumesFirstTrackWhenThereIsNoSavedTrack() {
        val tracks = listOf(
            Track("first.mp3", "First", "https://example.com/first.mp3", 1),
            Track("second.mp3", "Second", "https://example.com/second.mp3", 1),
        )

        assertEquals(0, TrackCatalog.resumeIndex(tracks, null))
        assertEquals(0, TrackCatalog.resumeIndex(tracks, "removed.mp3"))
        assertEquals(1, TrackCatalog.resumeIndex(tracks, "second.mp3"))
    }

    @Test
    fun cleansReleaseAssetTitles() {
        assertEquals(
            "THE BEST OF CYPIS POMPAVIXASKLADANKAMIX",
            TrackCatalog.readableTitle("001.-.Mix.-.DJ.-.THE.BEST.OF.CYPIS.POMPAVIXASKLADANKAMIX.mp3"),
        )
        assertEquals(
            "AWARIA NOSA ABBERALL REMIX",
            TrackCatalog.readableTitle("004.-.CYPIS.-.AWARIA.NOSA.ABBERALL.REMIX.mp3"),
        )
        assertEquals(
            "Nayebany cala noc prod DJ GranTi",
            TrackCatalog.readableTitle("027.-.Hokus.Pokus.-.Nayebany.cala.noc.prod.DJ.GranTi.mp3"),
        )
    }
}
