package dev.easymusic.easy_music

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.nfc.FormatException
import android.nfc.NdefMessage
import android.nfc.NdefRecord
import android.nfc.NfcAdapter
import android.nfc.NfcManager
import android.nfc.Tag
import android.nfc.TagLostException
import android.nfc.tech.Ndef
import android.nfc.tech.NdefFormatable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Android 原生 NFC 贴纸读写与 Intent 监听插件。
 *
 * 设计约束：
 * - 开关关闭时不主动调用任何 NfcAdapter 硬件 API；
 * - 通过默认禁用的 `<activity-alias>` 门控贴纸拉起行为；
 * - 写卡期间使用 `enableReaderMode` 独占前台标签发现，避免贴近旧贴纸误触发播放。
 */
internal class NfcPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private val main = Handler(Looper.getMainLooper())
    private val writingTag = AtomicBoolean(false)

    private var attached = false
    private var activity: Activity? = null
    private var sink: EventChannel.EventSink? = null
    private var pendingInitialUri: String? = null
    private var pendingWriteMessage: NdefMessage? = null
    private var readerModeActive = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        attached = true
        methods = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        events = EventChannel(binding.binaryMessenger, EVENT_CHANNEL).also {
            it.setStreamHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        attached = false
        stopWriteSessionInternal()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
        activity = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun attachActivity(target: Activity) {
        activity = target
    }

    fun detachActivity(target: Activity) {
        if (activity === target) {
            disableReaderModeOn(target)
            activity = null
        }
    }

    fun onActivityPaused(target: Activity) {
        if (activity === target) {
            // 退后台时立即释放读卡模式，避免占用系统 NFC 调度。
            disableReaderModeOn(target)
        }
    }

    fun onActivityResumed(target: Activity) {
        activity = target
        val message = pendingWriteMessage ?: return
        if (readerModeActive) return
        // 写卡弹窗仍打开时回到前台，重新检查系统 NFC 状态并恢复读卡模式。
        val adapter = getNfcAdapter()
        when {
            adapter == null -> {
                pendingWriteMessage = null
                emitWriteError("NFC_UNSUPPORTED", "当前设备不支持 NFC 功能。")
            }
            !hasNfcPermission() -> {
                pendingWriteMessage = null
                emitWriteError("PERMISSION_DENIED", "缺少 NFC 权限，无法写入贴纸。")
            }
            !adapter.isEnabled -> {
                pendingWriteMessage = null
                emitWriteError("NFC_DISABLED", "系统 NFC 已关闭，请先开启系统 NFC。")
            }
            else -> enableReaderModeOn(target, adapter, message)
        }
    }

    /** 提取冷启动或热启动携带的 `easymusic://play?...` URI，并做一次性消费防重入。 */
    fun handleIncomingIntent(intent: Intent?) {
        val uri = extractEasyMusicUri(intent) ?: return
        // 标记 Intent 已消费，避免屏幕旋转或 Activity 重建时重复触发播放。
        intent?.putExtra(EXTRA_NFC_URI_CONSUMED, true)
        val currentSink = sink
        if (currentSink != null && attached) {
            main.post {
                if (attached) {
                    sink?.success(mapOf("type" to "uri", "uri" to uri))
                }
            }
        } else {
            pendingInitialUri = uri
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> {
                val adapter = getNfcAdapter()
                result.success(
                    mapOf(
                        "supported" to (adapter != null),
                        "permissionGranted" to hasNfcPermission(),
                        "systemEnabled" to (adapter?.isEnabled == true),
                        "aliasEnabled" to isAliasEnabled(),
                    )
                )
            }
            "setEnabled" -> {
                val enabled = call.arguments == true
                try {
                    if (!enabled) {
                        stopWriteSessionInternal()
                    }
                    setAliasEnabled(enabled)
                    result.success(true)
                } catch (error: RuntimeException) {
                    result.error("ALIAS_UPDATE_FAILED", error.message, null)
                }
            }
            "openNfcSettings" -> {
                result.success(openNfcSettings())
            }
            "consumeInitialUri" -> {
                val uri = pendingInitialUri
                pendingInitialUri = null
                result.success(uri)
            }
            "playKugou" -> {
                val song = KugouSticker.parse(call.argument<String>("uri")!!)
                val current = activity
                if (song == null || current == null || !isAliasEnabled() || pendingWriteMessage != null) {
                    result.success(false)
                    return
                }
                val filename = call.argument<String>("filename")!!
                // 优先标准版，仅安装概念版时改用其专用协议。
                for (lite in listOf(false, true)) {
                    try {
                        current.startActivity(song.playIntent(filename, lite))
                        result.success(true)
                        return
                    } catch (_: ActivityNotFoundException) {
                        continue
                    }
                }
                result.success(false)
            }
            "startWriteSession" -> {
                val uri = call.argument<String>("uri")
                startWriteSession(uri, result)
            }
            "stopWriteSession" -> {
                stopWriteSessionInternal()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun startWriteSession(rawUri: String?, result: MethodChannel.Result) {
        val parsed = rawUri?.let(Uri::parse)
        if (rawUri.isNullOrEmpty() ||
            (KugouSticker.parse(rawUri) == null && (parsed?.scheme != SCHEME || parsed.host != HOST))
        ) {
            result.error("INVALID_URI", "无效的 NFC 歌曲协议地址。", null)
            return
        }
        val currentActivity = activity
        if (currentActivity == null || currentActivity.isFinishing || currentActivity.isDestroyed) {
            result.error("NO_ACTIVITY", "当前页面不可用，请重试。", null)
            return
        }
        val adapter = getNfcAdapter()
        if (adapter == null) {
            result.error("NFC_UNSUPPORTED", "当前设备不支持 NFC 功能。", null)
            return
        }
        if (!hasNfcPermission()) {
            result.error("PERMISSION_DENIED", "缺少 NFC 权限，请在系统设置中检查应用权限。", null)
            return
        }
        if (!adapter.isEnabled) {
            result.error("NFC_DISABLED", "系统 NFC 未开启，请先前往系统设置开启 NFC。", null)
            return
        }

        val message = try {
            buildNdefMessage(rawUri)
        } catch (error: RuntimeException) {
            result.error("INVALID_URI", "无法构建 NFC 数据记录：${error.message}", null)
            return
        }

        pendingWriteMessage = message
        val enabled = enableReaderModeOn(currentActivity, adapter, message)
        if (!enabled) {
            pendingWriteMessage = null
            result.error("WRITE_SESSION_FAILED", "无法启动 NFC 写卡模式，请重试。", null)
            return
        }
        result.success(mapOf("byteSize" to message.toByteArray().size))
    }

    private fun buildNdefMessage(rawUri: String): NdefMessage {
        KugouSticker.parse(rawUri)?.let { return it.message() }
        val uriRecord = NdefRecord.createUri(rawUri)
        val aar = NdefRecord.createApplicationRecord(context.packageName)
        return NdefMessage(arrayOf(uriRecord, aar))
    }

    private fun enableReaderModeOn(
        target: Activity,
        adapter: NfcAdapter,
        message: NdefMessage,
    ): Boolean = try {
        val flags = NfcAdapter.FLAG_READER_NFC_A or
            NfcAdapter.FLAG_READER_NFC_B or
            NfcAdapter.FLAG_READER_NFC_F or
            NfcAdapter.FLAG_READER_NFC_V
        adapter.enableReaderMode(target, { tag -> handleTagDiscovered(tag, message) }, flags, null)
        readerModeActive = true
        true
    } catch (_: RuntimeException) {
        readerModeActive = false
        false
    }

    private fun disableReaderModeOn(target: Activity) {
        if (!readerModeActive) return
        readerModeActive = false
        // 仅在确实启用过 readerMode 时才访问 NfcAdapter 释放。
        runCatching {
            getNfcAdapter()?.disableReaderMode(target)
        }
    }

    private fun stopWriteSessionInternal() {
        pendingWriteMessage = null
        activity?.let(::disableReaderModeOn)
    }

    private fun handleTagDiscovered(tag: Tag, expectedMessage: NdefMessage) {
        if (!writingTag.compareAndSet(false, true)) return
        try {
            val activeMessage = pendingWriteMessage ?: return
            if (activeMessage !== expectedMessage) return
            val payloadBytes = activeMessage.toByteArray()

            val ndef = Ndef.get(tag)
            if (ndef != null) {
                writeFormattedTag(ndef, activeMessage, payloadBytes)
                return
            }

            val formatable = NdefFormatable.get(tag)
            if (formatable != null) {
                writeBlankTag(tag, formatable, activeMessage, payloadBytes)
                return
            }

            emitWriteError(
                "UNSUPPORTED_TAG",
                "这张 NFC 贴纸不支持 NDEF 格式，请更换 NTAG213/215/216 等标准贴纸。",
            )
        } finally {
            writingTag.set(false)
        }
    }

    private fun writeFormattedTag(ndef: Ndef, message: NdefMessage, payloadBytes: ByteArray) {
        try {
            ndef.connect()
            if (!ndef.isWritable) {
                emitWriteError("READ_ONLY", "这张 NFC 贴纸已锁定为只读，无法写入。")
                return
            }
            val maxSize = ndef.maxSize
            if (maxSize > 0 && payloadBytes.size > maxSize) {
                emitWriteError(
                    code = "INSUFFICIENT_CAPACITY",
                    message = "贴纸容量不足：需要 ${payloadBytes.size} 字节，当前贴纸仅支持 $maxSize 字节。",
                    requiredBytes = payloadBytes.size,
                    maxBytes = maxSize,
                )
                return
            }
            ndef.writeNdefMessage(message)

            // 写后立即回读校验，确认贴纸内容完整无损。
            val verified = runCatching { ndef.ndefMessage }.getOrNull()
            if (verified == null || !verified.toByteArray().contentEquals(payloadBytes)) {
                emitWriteError("VERIFY_FAILED", "写入校验未通过，请保持贴紧贴纸重试。")
                return
            }

            emitWriteSuccess(payloadBytes.size, maxSize)
        } catch (_: TagLostException) {
            emitWriteError("IO_ERROR", "贴纸移开过快导致写入中断，请保持手机背面贴紧贴纸重试。")
        } catch (_: IOException) {
            emitWriteError("IO_ERROR", "贴纸连接中断，请保持手机背面贴紧贴纸重试。")
        } catch (_: FormatException) {
            emitWriteError("FORMAT_ERROR", "贴纸数据格式异常或容量不足，请更换贴纸重试。")
        } catch (_: SecurityException) {
            emitWriteError("PERMISSION_DENIED", "缺少 NFC 权限，无法写入贴纸。")
        } catch (_: RuntimeException) {
            emitWriteError("WRITE_FAILED", "写入 NFC 贴纸失败，请重试。")
        } finally {
            runCatching { ndef.close() }
        }
    }

    private fun writeBlankTag(
        tag: Tag,
        formatable: NdefFormatable,
        message: NdefMessage,
        payloadBytes: ByteArray,
    ) {
        try {
            formatable.connect()
            formatable.format(message)
        } catch (_: TagLostException) {
            emitWriteError("IO_ERROR", "贴纸移开过快导致格式化中断，请保持手机背面贴紧贴纸重试。")
            return
        } catch (_: IOException) {
            emitWriteError("IO_ERROR", "贴纸连接中断，请保持手机背面贴紧贴纸重试。")
            return
        } catch (_: FormatException) {
            emitWriteError(
                code = "FORMAT_ERROR",
                message = "空白贴纸格式化失败，可能是贴纸容量不足（需要 ${payloadBytes.size} 字节）或贴纸损坏。",
                requiredBytes = payloadBytes.size,
            )
            return
        } catch (_: SecurityException) {
            emitWriteError("PERMISSION_DENIED", "缺少 NFC 权限，无法写入贴纸。")
            return
        } catch (_: RuntimeException) {
            emitWriteError("WRITE_FAILED", "空白贴纸写入失败，请重试。")
            return
        } finally {
            runCatching { formatable.close() }
        }

        // 部分芯片在 format 完成后可直接通过 Ndef 回读校验，若可连接则核对字节一致。
        var verifiedMaxSize: Int? = null
        val ndefAfterFormat = Ndef.get(tag)
        if (ndefAfterFormat != null) {
            try {
                ndefAfterFormat.connect()
                verifiedMaxSize = ndefAfterFormat.maxSize.takeIf { it > 0 }
                val readBack = ndefAfterFormat.ndefMessage
                if (readBack != null && !readBack.toByteArray().contentEquals(payloadBytes)) {
                    emitWriteError("VERIFY_FAILED", "空白贴纸写入校验未通过，请重新贴近贴纸重试。")
                    return
                }
            } catch (_: Exception) {
                // 某些空白芯片格式化后需要重新感应才能读取 Ndef，此处不误判为失败。
            } finally {
                runCatching { ndefAfterFormat.close() }
            }
        }

        emitWriteSuccess(payloadBytes.size, verifiedMaxSize)
    }

    private fun emitWriteSuccess(byteSize: Int, maxBytes: Int?) {
        main.post {
            stopWriteSessionInternal()
            if (!attached) return@post
            sink?.success(
                mapOf(
                    "type" to "writeResult",
                    "status" to "success",
                    "byteSize" to byteSize,
                    "maxBytes" to maxBytes,
                )
            )
        }
    }

    private fun emitWriteError(
        code: String,
        message: String,
        requiredBytes: Int? = null,
        maxBytes: Int? = null,
    ) {
        main.post {
            if (!attached) return@post
            sink?.success(
                mapOf(
                    "type" to "writeResult",
                    "status" to "error",
                    "code" to code,
                    "message" to message,
                    "requiredBytes" to requiredBytes,
                    "maxBytes" to maxBytes,
                )
            )
        }
    }

    private fun openNfcSettings(): Boolean {
        val currentActivity = activity
        val flags = if (currentActivity == null) Intent.FLAG_ACTIVITY_NEW_TASK else 0
        val targets = listOf(Settings.ACTION_NFC_SETTINGS, Settings.ACTION_WIRELESS_SETTINGS)
        for (action in targets) {
            try {
                val intent = Intent(action).addFlags(flags)
                if (currentActivity != null) {
                    currentActivity.startActivity(intent)
                } else {
                    context.startActivity(intent)
                }
                return true
            } catch (_: ActivityNotFoundException) {
                continue
            }
        }
        return false
    }

    private fun getNfcAdapter(): NfcAdapter? {
        val manager = context.getSystemService(NfcManager::class.java)
        return manager?.defaultAdapter ?: NfcAdapter.getDefaultAdapter(context)
    }

    private fun hasNfcPermission(): Boolean =
        context.checkSelfPermission(Manifest.permission.NFC) == PackageManager.PERMISSION_GRANTED

    private fun aliasComponent(): ComponentName =
        ComponentName(context.packageName, "${context.packageName}.$ALIAS_CLASS_NAME")

    private fun isAliasEnabled(): Boolean =
        context.packageManager.getComponentEnabledSetting(aliasComponent()) ==
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED

    private fun setAliasEnabled(enabled: Boolean) {
        val targetState = if (enabled) {
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED
        } else {
            PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        }
        context.packageManager.setComponentEnabledSetting(
            aliasComponent(),
            targetState,
            PackageManager.DONT_KILL_APP,
        )
    }

    private fun extractEasyMusicUri(intent: Intent?): String? {
        if (intent == null) return null
        if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return null
        if (intent.getBooleanExtra(EXTRA_NFC_URI_CONSUMED, false)) return null
        val action = intent.action
        if (action != NfcAdapter.ACTION_NDEF_DISCOVERED && action != Intent.ACTION_VIEW) {
            return null
        }

        val fromNdef = if (action == NfcAdapter.ACTION_NDEF_DISCOVERED) {
            extractUriFromNdefIntent(intent)
        } else {
            null
        }
        if (fromNdef != null) return fromNdef
        val candidate = intent.dataString ?: return null
        val parsed = runCatching { Uri.parse(candidate) }.getOrNull() ?: return null
        if (parsed.scheme != SCHEME || parsed.host != HOST) return null
        return candidate
    }

    private fun extractUriFromNdefIntent(intent: Intent): String? {
        val messages = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayExtra(NfcAdapter.EXTRA_NDEF_MESSAGES, NdefMessage::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayExtra(NfcAdapter.EXTRA_NDEF_MESSAGES)
                ?.filterIsInstance<NdefMessage>()
                ?.toTypedArray()
        } ?: return null

        for (message in messages) {
            KugouSticker.read(message)?.let { return it.channelUri }
            for (record in message.records) {
                val uri = runCatching { record.toUri() }.getOrNull() ?: continue
                if (uri.scheme == SCHEME && uri.host == HOST) {
                    return uri.toString()
                }
            }
        }
        return null
    }

    private companion object {
        const val METHOD_CHANNEL = "dev.easymusic.easy_music/nfc"
        const val EVENT_CHANNEL = "dev.easymusic.easy_music/nfc_events"
        const val ALIAS_CLASS_NAME = "NfcPlayAlias"
        const val SCHEME = "easymusic"
        const val HOST = "play"
        const val EXTRA_NFC_URI_CONSUMED = "dev.easymusic.easy_music.NFC_URI_CONSUMED"
    }
}
