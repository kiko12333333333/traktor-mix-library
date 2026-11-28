package pl.traktormix.player

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Copies the stereo mix into both channels when the active output route can only
 * render one of them. There is no user switch: [PlayerService] probes the route from
 * AudioManager and calls [updateForOutput] whenever the set of output devices changes.
 *
 * The fold is a sum, not an average. Averaging costs 6 dB on a mono route, so a fully
 * panned track would be 6 dB quieter than the same track in stereo; the sum keeps the
 * level, and a soft knee holds the peak at full scale instead of clipping.
 */
class HeadphoneMonoProcessor : BaseAudioProcessor() {
    @Volatile
    private var foldToMono = false

    private var lastOutputBuffer: ByteBuffer? = null

    fun updateForOutput(routeCanRenderStereo: Boolean) {
        foldToMono = !routeCanRenderStereo
    }

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        return if (
            inputAudioFormat.channelCount == 2 &&
            (inputAudioFormat.encoding == C.ENCODING_PCM_16BIT ||
                inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT)
        ) {
            inputAudioFormat
        } else {
            AudioProcessor.AudioFormat.NOT_SET
        }
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val inputLimit = inputBuffer.limit()
        val aliasesPreviousOutput = inputBuffer === lastOutputBuffer
        val source = if (aliasesPreviousOutput) {
            ByteBuffer.allocateDirect(inputBuffer.remaining())
                .order(ByteOrder.nativeOrder())
                .put(inputBuffer.duplicate())
                .apply { flip() }
        } else {
            inputBuffer
        }
        val outputBuffer = replaceOutputBuffer(source.remaining()).order(ByteOrder.nativeOrder())
        if (!foldToMono) {
            outputBuffer.put(source)
        } else if (inputAudioFormat.encoding == C.ENCODING_PCM_16BIT) {
            val input = source.order(ByteOrder.nativeOrder()).asShortBuffer()
            val output = outputBuffer.asShortBuffer()
            while (input.remaining() >= 2) {
                val folded = foldShort(input.get().toInt(), input.get().toInt()).toShort()
                output.put(folded)
                output.put(folded)
            }
            source.position(source.limit())
            outputBuffer.position(output.position() * Short.SIZE_BYTES)
        } else {
            val input = source.order(ByteOrder.nativeOrder()).asFloatBuffer()
            val output = outputBuffer.asFloatBuffer()
            while (input.remaining() >= 2) {
                val folded = foldFloat(input.get(), input.get())
                output.put(folded)
                output.put(folded)
            }
            source.position(source.limit())
            outputBuffer.position(output.position() * Float.SIZE_BYTES)
        }
        if (!aliasesPreviousOutput) inputBuffer.position(inputLimit)
        outputBuffer.flip()
        lastOutputBuffer = outputBuffer
    }

    override fun onFlush() {
        lastOutputBuffer = null
    }

    private fun foldShort(left: Int, right: Int): Int {
        val sum = left + right
        val magnitude = if (sum < 0) -sum else sum
        val knee = (SOFT_KNEE * Short.MAX_VALUE).toInt()
        if (magnitude <= knee) return sum
        val headroom = (Short.MAX_VALUE - knee).toDouble()
        val limited = knee + headroom * kotlin.math.tanh((magnitude - knee) / headroom)
        return if (sum < 0) -limited.toInt() else limited.toInt()
    }

    private fun foldFloat(left: Float, right: Float): Float {
        val sum = left + right
        val magnitude = if (sum < 0f) -sum else sum
        if (magnitude <= SOFT_KNEE) return sum
        val headroom = 1f - SOFT_KNEE
        val limited = SOFT_KNEE + headroom * kotlin.math.tanh((magnitude - SOFT_KNEE) / headroom)
        return if (sum < 0f) -limited else limited
    }

    private companion object {
        /** Above this fraction of full scale the fold bends instead of clipping. */
        const val SOFT_KNEE = 0.82f
    }
}
