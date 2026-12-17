package dev.easymusic.easy_music

import android.content.Intent
import android.net.Uri
import android.nfc.NdefMessage
import android.nfc.NdefRecord
import org.json.JSONObject
import java.nio.ByteBuffer

/** 通道内使用紧凑标识。贴纸上只保存音频编号和酷狗官方通用链接。 */
internal data class KugouSticker(val audioId: Long, val hash: String) {
    val channelUri get() = "easymusic://kugou/$audioId/$hash"

    fun message(): NdefMessage {
        // AAR 只保证启动应用，不能把歌曲作为 VIEW 参数传进去。
        // Android 按首条外部类型交给 Easy Music，iOS 查找首条 URI。
        val id = ByteBuffer.allocate(Long.SIZE_BYTES).putLong(audioId).array()
        val marker = NdefRecord.createExternal("dev.easymusic", "kg", id)
        val link = NdefRecord.createUri(LINK_PREFIX + hash + LINK_SUFFIX)
        return NdefMessage(arrayOf(marker, link))
    }

    fun playIntent(filename: String, lite: Boolean): Intent {
        // 两版单曲分享页使用不同命令。概念版缺少 filename 时只启动、不切歌。
        val song = JSONObject()
            .put("hash", hash)
            .put("album_audio_id", audioId.toString())
            .put("filename", filename)
        val command = JSONObject().put("jsonStr", song)
        if (lite) {
            command.put("cmd", 103301)
            song.put("isplay", 1).put("action", 2)
        } else {
            command.put("cmd", 212).put("type", 1).put("action", 1)
        }
        val scheme = if (lite) "kugouyouth" else "kugou"
        val uri = Uri.parse("$scheme://start.weixin?" + Uri.encode(command.toString()))
        return Intent(Intent.ACTION_VIEW, uri)
            .setPackage(if (lite) "com.kugou.android.lite" else "com.kugou.android")
    }

    companion object {
        private const val LINK_PREFIX = "https://mo.kugou.com/universal/?Type=1&Action=1&Json=%7B%22hash%22%3A%22"
        private const val LINK_SUFFIX = "%22%7D"
        private val channelPattern = Regex("easymusic://kugou/([1-9][0-9]*)/([A-F0-9]{32})")
        private val linkPattern = Regex(Regex.escape(LINK_PREFIX) + "([A-F0-9]{32})" + LINK_SUFFIX)

        fun parse(uri: String): KugouSticker? {
            val match = channelPattern.matchEntire(uri) ?: return null
            val id = match.groupValues[1].toLongOrNull() ?: return null
            return KugouSticker(id, match.groupValues[2])
        }

        fun read(message: NdefMessage): KugouSticker? {
            val records = message.records
            if (records.size != 2) return null
            val marker = records[0]
            if (marker.tnf != NdefRecord.TNF_EXTERNAL_TYPE ||
                !marker.type.contentEquals("dev.easymusic:kg".toByteArray()) ||
                marker.payload.size != Long.SIZE_BYTES
            ) return null
            val id = ByteBuffer.wrap(marker.payload).long
            if (id <= 0) return null
            val link = records[1]
            if (link.tnf != NdefRecord.TNF_WELL_KNOWN || !link.type.contentEquals(NdefRecord.RTD_URI)) return null
            val match = linkPattern.matchEntire(link.toUri()?.toString() ?: return null) ?: return null
            return KugouSticker(id, match.groupValues[1])
        }
    }
}
