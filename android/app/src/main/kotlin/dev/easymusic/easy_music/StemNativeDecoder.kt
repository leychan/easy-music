package dev.easymusic.easy_music

import android.util.Log
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

internal data class NativeDecodeResult(
    val frames: Int,
    val format: String,
    val sampleRate: Int,
    val channels: Int,
)

/** 进程内原生音频解码器（Vorbis / FLAC / WAV / MP3），避免 MediaCodec 跨进程逐包 IPC。 */
internal object StemNativeDecoder {
    private const val RESULT_UNSUPPORTED = -1L
    private const val RESULT_ERROR = -2L
    private const val RESULT_TOO_LONG = -3L
    private const val RESULT_CANCELLED = -4L

    private val loaded: Boolean = runCatching {
        System.loadLibrary("stem_decoder")
        true
    }.onFailure {
        Log.w("EasyMusicStems", "Native stem decoder unavailable: " + it.javaClass.simpleName)
    }.getOrDefault(false)

    @JvmStatic
    private external fun nativeDecodeToPcm(
        inputPath: String,
        outputPath: String,
        targetSampleRate: Int,
        maxFrames: Long,
        cancelledFlag: AtomicBoolean,
        metaOut: IntArray,
    ): Long

    /**
     * 尝试用原生解码器直接解码为 44.1 kHz 16-bit 立体声 PCM。
     * 返回 null 表示当前格式或设备不支持，应回退到 MediaCodec。
     */
    fun decode(source: File, output: File, maxFrames: Long, job: StemJob): NativeDecodeResult? {
        if (!loaded) return null
        val meta = IntArray(3)
        val result = nativeDecodeToPcm(
            source.path,
            output.path,
            STEM_SAMPLE_RATE,
            maxFrames,
            job.cancelledFlag,
            meta,
        )
        return when {
            result > 0L -> NativeDecodeResult(
                frames = result.toInt(),
                format = formatName(meta[0]),
                sampleRate = meta[1],
                channels = meta[2],
            )
            result == RESULT_TOO_LONG -> throw StemFailure("length", "这首歌过长，超出了分轨缓存上限。")
            result == RESULT_CANCELLED -> {
                job.check()
                null
            }
            result == RESULT_UNSUPPORTED || result == RESULT_ERROR -> {
                // 回退前清空可能残留的不完整输出文件。
                runCatching { output.delete() }
                null
            }
            else -> {
                runCatching { output.delete() }
                null
            }
        }
    }

    private fun formatName(code: Int): String = when (code) {
        1 -> "vorbis"
        2 -> "flac"
        3 -> "wav"
        4 -> "mp3"
        else -> "unknown"
    }
}
