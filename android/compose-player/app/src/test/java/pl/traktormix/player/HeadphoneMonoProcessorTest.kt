package pl.traktormix.player

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import org.junit.Assert.assertEquals
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class HeadphoneMonoProcessorTest {
    private fun stereoPcm16() =
        HeadphoneMonoProcessor().apply {
            configure(AudioProcessor.AudioFormat(48_000, 2, C.ENCODING_PCM_16BIT))
            flush()
        }

    @Test
    fun foldsToMonoWhenRouteCannotRenderStereo() {
        val processor = stereoPcm16()
        processor.updateForOutput(routeCanRenderStereo = false)

        val input = ByteBuffer.allocateDirect(8).order(ByteOrder.nativeOrder())
            .putShort(10_000)
            .putShort(0)
            .putShort(0)
            .putShort(10_000)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        assertEquals(10_000, output.short.toInt())
        assertEquals(10_000, output.short.toInt())
        assertEquals(10_000, output.short.toInt())
        assertEquals(10_000, output.short.toInt())
    }

    @Test
    fun passesStereoUntouchedWhenRouteRendersStereo() {
        val processor = stereoPcm16()
        processor.updateForOutput(routeCanRenderStereo = true)

        val input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
            .putShort(10_000)
            .putShort(-5_000)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        assertEquals(10_000, output.short.toInt())
        assertEquals(-5_000, output.short.toInt())
    }

    @Test
    fun passesStereoUntouchedBeforeAnyRouteProbe() {
        val processor = stereoPcm16()

        val input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
            .putShort(10_000)
            .putShort(-5_000)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        assertEquals(10_000, output.short.toInt())
        assertEquals(-5_000, output.short.toInt())
    }

    @Test
    fun switchesBackToStereoWhenRouteChanges() {
        val processor = stereoPcm16()
        processor.updateForOutput(routeCanRenderStereo = false)
        processor.updateForOutput(routeCanRenderStereo = true)

        val input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
            .putShort(-8_000)
            .putShort(2_000)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        assertEquals(-8_000, output.short.toInt())
        assertEquals(2_000, output.short.toInt())
    }

    @Test
    fun softKneeKeepsFullScaleSumInsideShortRange() {
        val processor = stereoPcm16()
        processor.updateForOutput(routeCanRenderStereo = false)

        val input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
            .putShort(Short.MAX_VALUE)
            .putShort(Short.MAX_VALUE)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        val left = output.short.toInt()
        val right = output.short.toInt()
        assertEquals(left, right)
        assertEquals(true, left in -32_768..32_767)
        assertEquals(true, left < Short.MAX_VALUE.toInt())
        assertEquals(true, left > 20_000)
    }

    @Test
    fun foldsFloatPcmChannels() {
        val processor = HeadphoneMonoProcessor()
        processor.configure(AudioProcessor.AudioFormat(48_000, 2, C.ENCODING_PCM_FLOAT))
        processor.flush()
        processor.updateForOutput(routeCanRenderStereo = false)

        val input = ByteBuffer.allocateDirect(16).order(ByteOrder.nativeOrder())
            .putFloat(0.4f)
            .putFloat(0.1f)
            .putFloat(-0.2f)
            .putFloat(0.2f)
            .apply { flip() }
        processor.queueInput(input)

        val output = processor.output.order(ByteOrder.nativeOrder())
        assertEquals(0.5f, output.float, 0.0001f)
        assertEquals(0.5f, output.float, 0.0001f)
        assertEquals(0f, output.float, 0.0001f)
        assertEquals(0f, output.float, 0.0001f)
    }

    @Test
    fun safelyReprocessesItsPreviousOutputBuffer() {
        val processor = stereoPcm16()
        processor.updateForOutput(routeCanRenderStereo = false)

        val input = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder())
            .putShort(8_000)
            .putShort(8_000)
            .apply { flip() }
        processor.queueInput(input)
        val firstOutput = processor.output

        processor.queueInput(firstOutput)
        val output = processor.output.order(ByteOrder.nativeOrder())
        val left = output.short.toInt()
        val right = output.short.toInt()
        assertEquals(left, right)
    }
}
