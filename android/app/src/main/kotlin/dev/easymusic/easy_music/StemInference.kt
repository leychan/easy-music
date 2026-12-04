package dev.easymusic.easy_music

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtProvider
import ai.onnxruntime.OrtSession
import android.os.Process
import android.os.SystemClock
import android.util.Log
import java.io.BufferedOutputStream
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.CancellationException
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

private const val FFT_SIZE = 4096
private const val HOP = 1024
private const val BINS = 1024
private const val SIBILANCE_START = 7000 * FFT_SIZE / STEM_SAMPLE_RATE
private const val EXTENDED_BINS = 16000 * FFT_SIZE / STEM_SAMPLE_RATE + 1
private const val WINDOWS = 512
private const val CONTEXT = 16
private const val CHUNK_FRAMES = (WINDOWS - CONTEXT * 2) * HOP
private const val CHUNK_PADDING = CONTEXT * HOP + FFT_SIZE / 2
private const val CROSSFADE = 8 * HOP
private const val SPECTRUM_FRAMES = (WINDOWS - 1) * HOP + FFT_SIZE
private const val SPECTRUM_SIZE = 2 * WINDOWS * BINS
private const val PHASE_SIZE = 2 * WINDOWS * EXTENDED_BINS
private const val INV_32768 = 1f / 32768f
internal const val STEM_HEADROOM = 0.5f

private data class StemChunkSpan(
    val cursor: Int,
    val count: Int,
    val written: Int,
    val firstChunk: Boolean,
)

private enum class StemProvider(val tag: String) {
    WEBGPU("webgpu"),
    XNNPACK("xnnpack"),
    CPU("cpu"),
}

private class StemSessionPair(
    val vocals: OrtSession,
    val accompaniment: OrtSession,
    val provider: StemProvider,
) : AutoCloseable {
    override fun close() {
        runCatching { accompaniment.close() }
        runCatching { vocals.close() }
    }
}

private class WebGpuChunkZeroFailure(cause: Throwable) : Exception(cause)

internal fun writeStems(
    vocalsModel: File,
    accompanimentModel: File,
    inputFile: File,
    frames: IntRange,
    output: File,
    job: StemJob,
    lowMemory: Boolean = false,
    progress: (String, Double?) -> Unit,
) {
    val frameCount = frames.last - frames.first + 1
    val cores = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)
    val threads = minOf(cores, (cores / 2).coerceIn(2, 4)).coerceAtLeast(1)
    val useArena = !lowMemory
    val usePipeline = !lowMemory && cores >= 3
    progress("separating", 0.0)
    val environment = OrtEnvironment.getEnvironment()
    val candidates = preferredProviders(lowMemory)
    var index = 0
    while (index < candidates.size) {
        val provider = candidates[index]
        val startMs = SystemClock.elapsedRealtime()
        val sessions = try {
            createSessionPair(environment, vocalsModel, accompanimentModel, threads, useArena, provider, job)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (index == candidates.lastIndex) throw error
            Log.w("EasyMusicStems", "Provider ${provider.tag} init failed, fallback: " + error.javaClass.simpleName)
            index++
            continue
        }
        val sessionMs = SystemClock.elapsedRealtime() - startMs
        val inferStartMs = SystemClock.elapsedRealtime()
        try {
            val spans = buildChunkSpans(frameCount)
            val inputBuffer = nativeFloats(SPECTRUM_SIZE)
            val voiceBuffer = nativeFloats(SPECTRUM_SIZE)
            val musicBuffer = nativeFloats(SPECTRUM_SIZE)
            val shape = longArrayOf(2, 1, WINDOWS.toLong(), BINS.toLong())
            var firstChunkMs = 0L
            sessions.use { pair ->
                OnnxTensor.createTensor(environment, inputBuffer, shape).use { input ->
                    OnnxTensor.createTensor(environment, voiceBuffer, shape).use { voice ->
                        OnnxTensor.createTensor(environment, musicBuffer, shape).use { music ->
                            val inputs = mapOf(pair.vocals.inputNames.single() to input)
                            val voiceOutputs = mapOf(pair.vocals.outputNames.single() to voice)
                            val musicOutputs = mapOf(pair.accompaniment.outputNames.single() to music)
                            val tail = Array(2) { FloatArray(CROSSFADE) }
                            RandomAccessFile(inputFile, "r").use { pcm ->
                                StemWaveWriter(output, frameCount).use { wave ->
                                    firstChunkMs = if (usePipeline && spans.size > 1) {
                                        runPipelined(
                                            pair, inputs, voiceOutputs, musicOutputs,
                                            inputBuffer, voiceBuffer, musicBuffer,
                                            pcm, frames, spans, tail, wave, job,
                                            canFallbackFirstChunk = provider == StemProvider.WEBGPU && index < candidates.lastIndex,
                                            progress = progress,
                                        )
                                    } else {
                                        runSequential(
                                            pair, inputs, voiceOutputs, musicOutputs,
                                            inputBuffer, voiceBuffer, musicBuffer,
                                            pcm, frames, spans, tail, wave, job,
                                            canFallbackFirstChunk = provider == StemProvider.WEBGPU && index < candidates.lastIndex,
                                            progress = progress,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
            val inferMs = SystemClock.elapsedRealtime() - inferStartMs
            Log.i(
                "EasyMusicStems",
                "writeStems ep=${provider.tag} threads=$threads arena=$useArena " +
                    "pipeline=${usePipeline && spans.size > 1} chunks=${spans.size} " +
                    "session=${sessionMs}ms firstChunk=${firstChunkMs}ms infer=${inferMs}ms",
            )
            return
        } catch (fallback: WebGpuChunkZeroFailure) {
            Log.w(
                "EasyMusicStems",
                "WebGPU first chunk failed, fallback to CPU/XNNPACK: " + (fallback.cause?.javaClass?.simpleName ?: "unknown"),
            )
            progress("separating", 0.0)
            index++
        }
    }
}

private fun preferredProviders(lowMemory: Boolean): List<StemProvider> {
    val available = runCatching { OrtEnvironment.getAvailableProviders() }.getOrDefault(emptySet())
    val list = ArrayList<StemProvider>(3)
    if (!lowMemory && available.contains(OrtProvider.WEBGPU)) {
        list.add(StemProvider.WEBGPU)
    }
    if (available.contains(OrtProvider.XNNPACK)) {
        list.add(StemProvider.XNNPACK)
    }
    list.add(StemProvider.CPU)
    return list
}

private fun buildChunkSpans(frameCount: Int): List<StemChunkSpan> {
    val spans = ArrayList<StemChunkSpan>((frameCount / (CHUNK_FRAMES - CROSSFADE)) + 2)
    var cursor = 0
    while (cursor < frameCount) {
        val count = minOf(CHUNK_FRAMES, frameCount - cursor)
        val last = cursor + count == frameCount
        val written = if (last) count else count - CROSSFADE
        spans.add(StemChunkSpan(cursor, count, written, cursor == 0))
        cursor += written
    }
    return spans
}

private fun runModelPair(
    sessions: StemSessionPair,
    inputs: Map<String, OnnxTensor>,
    voiceOutputs: Map<String, OnnxTensor>,
    musicOutputs: Map<String, OnnxTensor>,
    job: StemJob,
    wrapWebGpuFailure: Boolean,
) {
    try {
        job.run(sessions.vocals, inputs, voiceOutputs)
        job.run(sessions.accompaniment, inputs, musicOutputs)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        if (wrapWebGpuFailure) throw WebGpuChunkZeroFailure(error)
        throw error
    }
}

private fun runSequential(
    sessions: StemSessionPair,
    inputs: Map<String, OnnxTensor>,
    voiceOutputs: Map<String, OnnxTensor>,
    musicOutputs: Map<String, OnnxTensor>,
    inputBuffer: FloatBuffer,
    voiceBuffer: FloatBuffer,
    musicBuffer: FloatBuffer,
    pcm: RandomAccessFile,
    frames: IntRange,
    spans: List<StemChunkSpan>,
    tail: Array<FloatArray>,
    wave: StemWaveWriter,
    job: StemJob,
    canFallbackFirstChunk: Boolean,
    progress: (String, Double?) -> Unit,
): Long {
    val frameCount = frames.last - frames.first + 1
    val slot = StemSlot()
    var processed = 0
    var firstChunkMs = 0L
    for ((index, span) in spans.withIndex()) {
        job.check()
        slot.read(pcm, frames, span.cursor)
        slot.analyze(job)
        copyToDirect(slot.magnitudes, inputBuffer)
        val chunkStart = if (index == 0) SystemClock.elapsedRealtime() else 0L
        runModelPair(sessions, inputs, voiceOutputs, musicOutputs, job, index == 0 && canFallbackFirstChunk)
        if (index == 0) firstChunkMs = SystemClock.elapsedRealtime() - chunkStart
        copyFromDirect(voiceBuffer, slot.vocals)
        copyFromDirect(musicBuffer, slot.accompaniment)
        slot.synthesize(span, tail, wave, job)
        processed += span.written
        progress("separating", processed.toDouble() / frameCount)
    }
    return firstChunkMs
}

/**
 * 双槽流水线：推理当前分段时，后台单线程同时完成上一段的逆变换写盘和下一段的读盘与 FFT，
 * 两个槽位严格交替读写，不共享可变缓冲。
 */
private fun runPipelined(
    sessions: StemSessionPair,
    inputs: Map<String, OnnxTensor>,
    voiceOutputs: Map<String, OnnxTensor>,
    musicOutputs: Map<String, OnnxTensor>,
    inputBuffer: FloatBuffer,
    voiceBuffer: FloatBuffer,
    musicBuffer: FloatBuffer,
    pcm: RandomAccessFile,
    frames: IntRange,
    spans: List<StemChunkSpan>,
    tail: Array<FloatArray>,
    wave: StemWaveWriter,
    job: StemJob,
    canFallbackFirstChunk: Boolean,
    progress: (String, Double?) -> Unit,
): Long {
    val frameCount = frames.last - frames.first + 1
    val slots = arrayOf(StemSlot(), StemSlot())
    val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_LESS_FAVORABLE)
            runnable.run()
        }, "EasyMusicStemPipe").apply { isDaemon = true }
    }
    var pendingTask: Future<*>? = null
    var firstChunkMs = 0L
    try {
        job.check()
        slots[0].read(pcm, frames, spans[0].cursor)
        slots[0].analyze(job)
        var processed = 0
        for (index in spans.indices) {
            job.check()
            awaitPipelineTask(pendingTask)
            pendingTask = null
            val currentSlot = slots[index and 1]
            copyToDirect(currentSlot.magnitudes, inputBuffer)

            val prevIndex = index - 1
            val nextIndex = index + 1
            if (prevIndex >= 0 || nextIndex < spans.size) {
                val otherSlot = slots[(index + 1) and 1]
                pendingTask = executor.submit {
                    if (prevIndex >= 0) {
                        otherSlot.synthesize(spans[prevIndex], tail, wave, job)
                    }
                    if (nextIndex < spans.size) {
                        otherSlot.read(pcm, frames, spans[nextIndex].cursor)
                        otherSlot.analyze(job)
                    }
                }
            }

            val chunkStart = if (index == 0) SystemClock.elapsedRealtime() else 0L
            runModelPair(sessions, inputs, voiceOutputs, musicOutputs, job, index == 0 && canFallbackFirstChunk)
            if (index == 0) firstChunkMs = SystemClock.elapsedRealtime() - chunkStart
            copyFromDirect(voiceBuffer, currentSlot.vocals)
            copyFromDirect(musicBuffer, currentSlot.accompaniment)

            processed += spans[index].written
            progress("separating", minOf(0.99, processed.toDouble() / frameCount))
        }
        awaitPipelineTask(pendingTask)
        pendingTask = null
        val lastIndex = spans.lastIndex
        slots[lastIndex and 1].synthesize(spans[lastIndex], tail, wave, job)
        progress("separating", 1.0)
        return firstChunkMs
    } finally {
        pendingTask?.cancel(true)
        executor.shutdownNow()
        runCatching { executor.awaitTermination(5, TimeUnit.SECONDS) }
    }
}

private fun awaitPipelineTask(task: Future<*>?) {
    if (task == null) return
    try {
        task.get()
    } catch (error: ExecutionException) {
        throw error.cause ?: error
    } catch (_: InterruptedException) {
        Thread.currentThread().interrupt()
        throw CancellationException()
    }
}

private fun createSessionPair(
    environment: OrtEnvironment,
    vocalsModel: File,
    accompanimentModel: File,
    threads: Int,
    useArena: Boolean,
    provider: StemProvider,
    job: StemJob,
): StemSessionPair {
    job.check()
    buildSessionOptions(threads, useArena, provider).use { options ->
        val vocals = environment.createSession(vocalsModel.path, options)
        try {
            job.check()
            val accompaniment = environment.createSession(accompanimentModel.path, options)
            return StemSessionPair(vocals, accompaniment, provider)
        } catch (error: Throwable) {
            runCatching { vocals.close() }
            throw error
        }
    }
}

private fun buildSessionOptions(
    threads: Int,
    useArena: Boolean,
    provider: StemProvider,
): OrtSession.SessionOptions = OrtSession.SessionOptions().apply {
    setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
    setIntraOpNumThreads(threads)
    setMemoryPatternOptimization(true)
    setCPUArenaAllocator(useArena)
    when (provider) {
        StemProvider.WEBGPU -> {
            // 推理主要在 Vulkan GPU 上执行，关闭 CPU 线程池自旋，避免回退算子空耗 CPU。
            addConfigEntry("session.intra_op.allow_spinning", "0")
            // ORT 1.24.3 在最后一个 WebGPU 会话关闭时会先销毁缓冲管理器再释放残留张量导致空指针，
            // 保留底层设备可避免关闭崩溃，并让后续分轨复用已初始化的 Vulkan 设备。
            addConfigEntry("ep.webgpuexecutionprovider.preserveDevice", "1")
            addWebGPU(emptyMap())
        }
        StemProvider.XNNPACK -> {
            // XNNPACK 自带线程池，按 ORT 建议关闭 CPU 线程池自旋，避免两个线程池互相抢核。
            addConfigEntry("session.intra_op.allow_spinning", "0")
            addXnnpack(mapOf("intra_op_num_threads" to threads.toString()))
        }
        StemProvider.CPU -> {
            // 纯 CPU 模式允许层间自旋提速，推理结束后立刻停转避免空闲耗电。
            addConfigEntry("session.intra_op.allow_spinning", "1")
            addConfigEntry("session.force_spinning_stop", "1")
        }
    }
}

private fun nativeFloats(size: Int): FloatBuffer =
    ByteBuffer.allocateDirect(size * Float.SIZE_BYTES).order(ByteOrder.nativeOrder()).asFloatBuffer()

private fun copyToDirect(source: FloatArray, target: FloatBuffer) {
    target.clear()
    target.put(source)
    target.rewind()
}

private fun copyFromDirect(source: FloatBuffer, target: FloatArray) {
    source.clear()
    source.get(target)
    source.rewind()
}

private class StemSlot {
    val magnitudes = FloatArray(SPECTRUM_SIZE)
    val vocals = FloatArray(SPECTRUM_SIZE)
    val accompaniment = FloatArray(SPECTRUM_SIZE)
    private val phaseReal = FloatArray(PHASE_SIZE)
    private val phaseImaginary = FloatArray(PHASE_SIZE)
    private val real = FloatArray(FFT_SIZE)
    private val imaginary = FloatArray(FFT_SIZE)
    private val fft = StemFft()
    private val window = FloatArray(FFT_SIZE) { (0.5 - 0.5 * cos(it * 2 * PI / FFT_SIZE)).toFloat() }
    private val pcm = ByteArray(SPECTRUM_FRAMES * 4)
    private val leftPcm = FloatArray(SPECTRUM_FRAMES)
    private val rightPcm = FloatArray(SPECTRUM_FRAMES)
    private val masks = FloatArray(BINS)
    private val separated = Array(2) { FloatArray(SPECTRUM_FRAMES) }

    fun read(input: RandomAccessFile, frames: IntRange, cursor: Int) {
        val start = cursor - CHUNK_PADDING
        val actualStart = maxOf(0, start)
        val actualEnd = minOf(frames.last - frames.first + 1, start + SPECTRUM_FRAMES)
        val firstFrame = actualStart - start
        val readFrames = actualEnd - actualStart
        val firstByte = firstFrame * 4
        val bytes = readFrames * 4
        input.seek((frames.first + actualStart.toLong()) * 4)
        input.readFully(pcm, firstByte, bytes)

        leftPcm.fill(0f, 0, firstFrame)
        rightPcm.fill(0f, 0, firstFrame)
        var byteOffset = firstByte
        val endFrame = firstFrame + readFrames
        for (i in firstFrame until endFrame) {
            val left = (pcm[byteOffset].toInt() and 0xFF) or (pcm[byteOffset + 1].toInt() shl 8)
            val right = (pcm[byteOffset + 2].toInt() and 0xFF) or (pcm[byteOffset + 3].toInt() shl 8)
            leftPcm[i] = left * INV_32768
            rightPcm[i] = right * INV_32768
            byteOffset += 4
        }
        leftPcm.fill(0f, endFrame, SPECTRUM_FRAMES)
        rightPcm.fill(0f, endFrame, SPECTRUM_FRAMES)
    }

    fun analyze(job: StemJob) {
        for (frame in 0 until WINDOWS) {
            if ((frame and 31) == 0) job.check()
            val start = frame * HOP
            for (i in 0 until FFT_SIZE) {
                // 两个实数声道共用一次复数 FFT，实部存左声道，虚部存右声道。
                val w = window[i]
                real[i] = leftPcm[start + i] * w
                imaginary[i] = rightPcm[start + i] * w
            }
            fft.transform(real, imaginary, inverse = false)
            val leftPhase = frame * EXTENDED_BINS
            val rightPhase = (WINDOWS + frame) * EXTENDED_BINS
            val leftMag = frame * BINS
            val rightMag = (WINDOWS + frame) * BINS
            for (bin in 0 until EXTENDED_BINS) {
                // 利用实数频谱的共轭对称，从正负频点拆开两个声道。
                val mirror = if (bin == 0) 0 else FFT_SIZE - bin
                val leftReal = (real[bin] + real[mirror]) * 0.5f
                val leftImaginary = (imaginary[bin] - imaginary[mirror]) * 0.5f
                val rightReal = (imaginary[bin] + imaginary[mirror]) * 0.5f
                val rightImaginary = (real[mirror] - real[bin]) * 0.5f
                phaseReal[leftPhase + bin] = leftReal
                phaseImaginary[leftPhase + bin] = leftImaginary
                phaseReal[rightPhase + bin] = rightReal
                phaseImaginary[rightPhase + bin] = rightImaginary
                if (bin < BINS) {
                    magnitudes[leftMag + bin] = sqrt(leftReal * leftReal + leftImaginary * leftImaginary)
                    magnitudes[rightMag + bin] = sqrt(rightReal * rightReal + rightImaginary * rightImaginary)
                }
            }
        }
    }

    fun synthesize(span: StemChunkSpan, tail: Array<FloatArray>, wave: StemWaveWriter, job: StemJob) {
        val count = span.count
        val written = span.written
        val firstChunk = span.firstChunk
        val coreEnd = CHUNK_PADDING + count
        separated[0].fill(0f, CHUNK_PADDING, coreEnd)
        separated[1].fill(0f, CHUNK_PADDING, coreEnd)
        val sibilance = FloatArray(2)
        for (frame in 0 until WINDOWS) {
            if ((frame and 31) == 0) job.check()
            val start = frame * HOP
            if (start + FFT_SIZE <= CHUNK_PADDING) continue
            if (start >= coreEnd) break
            real.fill(0f)
            imaginary.fill(0f)
            for (channel in 0..1) {
                val position = channel * WINDOWS + frame
                val offset = position * BINS
                val phaseOffset = position * EXTENDED_BINS
                var mixPower = 0f
                var vocalPower = 0f
                // 单次遍历同时计算人声掩码和高频齿音能量，避免高频段重复算掩码。
                for (bin in 0 until BINS) {
                    val idx = offset + bin
                    val vocal = vocals[idx]
                    val music = accompaniment[idx]
                    val power = vocal * vocal
                    val mask = power / (power + music * music + 1e-10f)
                    masks[bin] = mask
                    if (bin >= SIBILANCE_START) {
                        val magnitude = magnitudes[idx]
                        val energy = magnitude * magnitude
                        mixPower += energy
                        vocalPower += energy * mask
                    }
                }
                val confidence = ((vocalPower / (mixPower + 1e-6f) - 0.62f) / 0.28f).coerceIn(0f, 1f)
                val prior = sibilance[channel]
                val smoothed = prior + (confidence - prior) * if (confidence > prior) 0.8f else 0.55f
                sibilance[channel] = smoothed
                for (bin in 0 until EXTENDED_BINS) {
                    val baseMask = if (bin < BINS) masks[bin] else 0f
                    val ratio = stemSibilanceMask(baseMask, bin, smoothed)
                    val r = phaseReal[phaseOffset + bin] * ratio
                    val i = phaseImaginary[phaseOffset + bin] * ratio
                    if (channel == 0) {
                        real[bin] = r
                        imaginary[bin] = i
                        if (bin > 0) {
                            val mirror = FFT_SIZE - bin
                            real[mirror] = r
                            imaginary[mirror] = -i
                        }
                    } else {
                        // 左声道谱 + i × 右声道谱，逆变换后实部和虚部各还原一路。
                        real[bin] -= i
                        imaginary[bin] += r
                        if (bin > 0) {
                            val mirror = FFT_SIZE - bin
                            real[mirror] += i
                            imaginary[mirror] += r
                        }
                    }
                }
            }
            fft.transform(real, imaginary, inverse = true)
            val first = maxOf(CHUNK_PADDING - start, 0)
            val last = minOf(FFT_SIZE, coreEnd - start)
            val outLeft = separated[0]
            val outRight = separated[1]
            for (i in first until last) {
                val w = window[i]
                outLeft[start + i] += real[i] * w
                outRight[start + i] += imaginary[i] * w
            }
        }
        // 只保留带有完整上下文的中段。周期 Hann 窗和 75% 重叠的平方窗恒定为 1.5。
        val invWindowSum = 1f / 1.5f
        val outLeft = separated[0]
        val outRight = separated[1]
        val tailLeft = tail[0]
        val tailRight = tail[1]
        for (frame in 0 until written) {
            val i = CHUNK_PADDING + frame
            var left = outLeft[i] * invWindowSum
            var right = outRight[i] * invWindowSum
            if (!firstChunk && frame < CROSSFADE) {
                // 相邻推理窗口的估计略有变化，交叉淡化避免分段边界出现爆音。
                val gain = frame.toFloat() / (CROSSFADE - 1)
                left = tailLeft[frame] * (1f - gain) + left * gain
                right = tailRight[frame] * (1f - gain) + right * gain
            }
            // 从原声里扣除人声，包括识别出的高频齿音，剩下的作为伴奏。
            wave.write(left, right, leftPcm[i] - left, rightPcm[i] - right)
        }
        for (frame in written until count) {
            val tailIndex = frame - written
            val i = CHUNK_PADDING + frame
            tailLeft[tailIndex] = outLeft[i] * invWindowSum
            tailRight[tailIndex] = outRight[i] * invWindowSum
        }
    }
}

/** 用模型高频端的人声把握补偿齿音；频带越高越收敛，保留不确定的镲片声。 */
internal fun stemSibilanceMask(base: Float, bin: Int, confidence: Float): Float {
    if (confidence <= 0f || bin < SIBILANCE_START) return base
    if (bin < BINS) {
        val blend = (bin - SIBILANCE_START).toFloat() / (BINS - SIBILANCE_START)
        return base + (1f - base) * base * blend * confidence * 0.3f
    }
    val taper = (EXTENDED_BINS - 1 - bin).toFloat() / (EXTENDED_BINS - BINS)
    return 0.7f * confidence * taper.coerceIn(0f, 1f)
}

/** 固定窗口的原地 FFT，重用位倒序和系数表，避免每帧分配内存。 */
private class StemFft {
    private val reversed = IntArray(FFT_SIZE) { Integer.reverse(it) ushr 20 }
    private val cosines = FloatArray(FFT_SIZE / 2) { cos(it * 2 * PI / FFT_SIZE).toFloat() }
    private val sines = FloatArray(FFT_SIZE / 2) { sin(it * 2 * PI / FFT_SIZE).toFloat() }
    private val negSines = FloatArray(FFT_SIZE / 2) { -sines[it] }

    fun transform(real: FloatArray, imaginary: FloatArray, inverse: Boolean) {
        val rev = reversed
        for (i in 0 until FFT_SIZE) {
            val j = rev[i]
            if (j <= i) continue
            val r = real[i]
            val im = imaginary[i]
            real[i] = real[j]
            imaginary[i] = imaginary[j]
            real[j] = r
            imaginary[j] = im
        }
        // 第 1 级（size = 2）：旋转因子恒为 1，只需加减。
        var start = 0
        while (start < FFT_SIZE) {
            val second = start + 1
            val r = real[second]
            val im = imaginary[second]
            real[second] = real[start] - r
            imaginary[second] = imaginary[start] - im
            real[start] += r
            imaginary[start] += im
            start += 2
        }
        // 第 2 级（size = 4）：旋转因子只有 1 和 ±i，免去三角查表与乘法。
        start = 0
        if (inverse) {
            while (start < FFT_SIZE) {
                val r0 = real[start + 2]
                val i0 = imaginary[start + 2]
                real[start + 2] = real[start] - r0
                imaginary[start + 2] = imaginary[start] - i0
                real[start] += r0
                imaginary[start] += i0

                val r1 = -imaginary[start + 3]
                val i1 = real[start + 3]
                real[start + 3] = real[start + 1] - r1
                imaginary[start + 3] = imaginary[start + 1] - i1
                real[start + 1] += r1
                imaginary[start + 1] += i1
                start += 4
            }
        } else {
            while (start < FFT_SIZE) {
                val r0 = real[start + 2]
                val i0 = imaginary[start + 2]
                real[start + 2] = real[start] - r0
                imaginary[start + 2] = imaginary[start] - i0
                real[start] += r0
                imaginary[start] += i0

                val r1 = imaginary[start + 3]
                val i1 = -real[start + 3]
                real[start + 3] = real[start + 1] - r1
                imaginary[start + 3] = imaginary[start + 1] - i1
                real[start + 1] += r1
                imaginary[start + 1] += i1
                start += 4
            }
        }
        val cosTable = cosines
        val sinTable = if (inverse) sines else negSines
        var size = 8
        while (size <= FFT_SIZE) {
            val half = size ushr 1
            val stride = FFT_SIZE / size
            start = 0
            while (start < FFT_SIZE) {
                var index = 0
                for (i in 0 until half) {
                    val cos = cosTable[index]
                    val sin = sinTable[index]
                    index += stride
                    val first = start + i
                    val second = first + half
                    val sr = real[second]
                    val si = imaginary[second]
                    val r = sr * cos - si * sin
                    val im = sr * sin + si * cos
                    real[second] = real[first] - r
                    imaginary[second] = imaginary[first] - im
                    real[first] += r
                    imaginary[first] += im
                }
                start += size
            }
            size = size shl 1
        }
        if (inverse) {
            val scale = 1f / FFT_SIZE
            for (i in 0 until FFT_SIZE) {
                real[i] *= scale
                imaginary[i] *= scale
            }
        }
    }
}

private class StemWaveWriter(file: File, frames: Int) : AutoCloseable {
    private val stream = BufferedOutputStream(file.outputStream(), 64 * 1024)
    private val output = ByteBuffer.allocate(64 * 1024).order(ByteOrder.LITTLE_ENDIAN)

    init {
        // 「人声 L/R、伴奏 L/R」共享 WAV 时间轴，Media3 输出前再合成两声道。
        val size = frames * 8
        output.put("RIFF".toByteArray()).putInt(size + 36).put("WAVEfmt ".toByteArray())
        output.putInt(16).putShort(1).putShort(4).putInt(STEM_SAMPLE_RATE).putInt(STEM_SAMPLE_RATE * 8)
        output.putShort(8).putShort(16).put("data".toByteArray()).putInt(size)
        flush()
    }

    fun write(voiceLeft: Float, voiceRight: Float, musicLeft: Float, musicRight: Float) {
        output.putShort(pcm16(voiceLeft * STEM_HEADROOM))
        output.putShort(pcm16(voiceRight * STEM_HEADROOM))
        output.putShort(pcm16(musicLeft * STEM_HEADROOM))
        output.putShort(pcm16(musicRight * STEM_HEADROOM))
        if (!output.hasRemaining()) flush()
    }

    private fun flush() {
        stream.write(output.array(), 0, output.position())
        output.clear()
    }

    override fun close() {
        stream.use { flush() }
    }
}
