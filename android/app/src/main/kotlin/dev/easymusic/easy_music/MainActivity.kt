package dev.easymusic.easy_music

import android.Manifest
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

class UpdateFileProvider : FileProvider()

class MainActivity : AudioServiceActivity() {
    private var notificationPermissionResult: MethodChannel.Result? = null
    private var microphonePermissionResult: MethodChannel.Result? = null
    private var pendingUpdateInstall: Pair<File, MethodChannel.Result>? = null
    private var stemPlugin: StemPlugin? = null
    private var nfcPlugin: NfcPlugin? = null

    private fun resolveNfcPlugin(): NfcPlugin? =
        nfcPlugin ?: (flutterEngine?.plugins?.get(NfcPlugin::class.java) as? NfcPlugin)?.also {
            nfcPlugin = it
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        stemPlugin = (flutterEngine.plugins.get(StemPlugin::class.java) as? StemPlugin)
            ?: StemPlugin().also { flutterEngine.plugins.add(it) }
        nfcPlugin = (flutterEngine.plugins.get(NfcPlugin::class.java) as? NfcPlugin)
            ?: NfcPlugin().also { flutterEngine.plugins.add(it) }
        nfcPlugin?.attachActivity(this)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.easymusic.easy_music/external"
        ).setMethodCallHandler { call, result ->
            val value = call.arguments as? String
            try {
                when (call.method) {
                    "open" -> {
                        val uri = value?.let(Uri::parse)
                        if (uri == null || uri.scheme !in listOf("https", "http") || uri.host.isNullOrEmpty()) {
                            result.error("INVALID_URL", "Invalid web address", null)
                            return@setMethodCallHandler
                        }
                        startActivity(Intent(Intent.ACTION_VIEW, uri))
                    }
                    "share" -> {
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, value)
                        }
                        startActivity(Intent.createChooser(intent, null))
                    }
                    "playbackNotifications" -> {
                        AudioService.showPlaybackNotification()
                        managePlaybackNotifications(call.arguments == true, result)
                        return@setMethodCallHandler
                    }
                    "playbackNotificationNotice" -> {
                        if (value != null) Toast.makeText(applicationContext, value, Toast.LENGTH_SHORT).show()
                    }
                    "karaokeMicrophonePermission" -> {
                        when {
                            checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED ->
                                result.success(true)
                            microphonePermissionResult != null -> result.success(false)
                            else -> {
                                microphonePermissionResult = result
                                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), KARAOKE_MICROPHONE_REQUEST)
                            }
                        }
                        return@setMethodCallHandler
                    }
                    "installUpdate" -> {
                        installUpdate(call.argument("path"), call.argument("version"), result)
                        return@setMethodCallHandler
                    }
                    "setSensorAutoRotate" -> {
                        // 播放页开启忽略系统竖屏锁定的自动旋转时切到 SENSOR（含竖屏与左右横屏，不含倒置），关闭或离开时恢复 UNSPECIFIED。
                        requestedOrientation = if (call.arguments == true) {
                            ActivityInfo.SCREEN_ORIENTATION_SENSOR
                        } else {
                            ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                        }
                    }
                    "quit" -> finishAndRemoveTask()
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                result.success(null)
            } catch (error: ActivityNotFoundException) {
                result.error("NO_HANDLER", "No app can handle the request", null)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        preferHighRefreshRate()
        // 冷启动时提取 NFC / VIEW Intent 中的歌曲 URI 并暂存，供 Flutter 初始化完成后拉取；
        // savedInstanceState != null 表示系统重建页面，不再重放旧启动 Intent。
        resolveNfcPlugin()?.apply {
            attachActivity(this@MainActivity)
            if (savedInstanceState == null) {
                handleIncomingIntent(intent)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // 热启动收到新贴纸或深链时立刻分发给 Flutter。
        resolveNfcPlugin()?.handleIncomingIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        resolveNfcPlugin()?.onActivityResumed(this)
    }

    override fun onPause() {
        resolveNfcPlugin()?.onActivityPaused(this)
        super.onPause()
    }

    override fun onPostResume() {
        super.onPostResume()
        preferHighRefreshRate()
        AudioService.showPlaybackNotification()
    }

    /**
     * 在不改变屏幕分辨率且不跨刷新率模式组的前提下请求当前组的最高刷新率（如 120Hz），
     * 避免高刷设备被系统回落锁在 60Hz，同时防止在支持 120Hz/144Hz 分组切换的机型上
     * 跨组请求 144Hz 与系统当前 120Hz 模式组冲突。
     */
    private fun preferHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        runCatching {
            val activeDisplay = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay
            } ?: return
            val currentMode = activeDisplay.mode
            val sameResolutionModes = activeDisplay.supportedModes.filter {
                it.physicalWidth == currentMode.physicalWidth &&
                    it.physicalHeight == currentMode.physicalHeight
            }
            val candidateModes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // Android 12+ 通过 alternativeRefreshRates 识别与当前模式同组、可无缝切换的刷新率，
                // 避免在 allowGroupSwitching=false 时强行跨组投票（例如 120/60 组内请求 144/90 组）。
                val seamlessRates = buildList {
                    add(currentMode.refreshRate)
                    currentMode.alternativeRefreshRates.forEach { add(it) }
                }
                sameResolutionModes.filter { mode ->
                    seamlessRates.any { rate -> kotlin.math.abs(mode.refreshRate - rate) < 0.5f }
                }.ifEmpty { sameResolutionModes }
            } else {
                sameResolutionModes
            }
            val bestMode = candidateModes.maxByOrNull { it.refreshRate } ?: return
            val params = window.attributes
            if (params.preferredDisplayModeId != bestMode.modeId ||
                params.preferredRefreshRate != bestMode.refreshRate
            ) {
                params.preferredDisplayModeId = bestMode.modeId
                params.preferredRefreshRate = bestMode.refreshRate
                window.attributes = params
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun installUpdate(path: String?, version: String?, result: MethodChannel.Result) {
        if (pendingUpdateInstall != null) {
            result.error("UPDATE_PENDING", "An update is already pending", null)
            return
        }
        try {
            val file = path?.let { File(it).canonicalFile }
            if (version.isNullOrEmpty() || file == null || !file.isFile ||
                file.parentFile != File(cacheDir, "updates").canonicalFile
            ) {
                result.error("INVALID_APK", "Update APK is missing", null)
                return
            }
            val archived = packageManager.getPackageArchiveInfo(file.path, 0)
            // 只交给系统安装本应用的指定版本。Android 会校验签名并弹出安装确认。
            if (archived == null || archived.packageName != packageName || archived.versionName != version) {
                result.error("INVALID_APK", "APK does not match the Easy Music release", null)
                return
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                startActivityForResult(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.fromParts("package", packageName, null)),
                    UPDATE_INSTALL_PERMISSION_REQUEST
                )
                pendingUpdateInstall = file to result
                return
            }
            openUpdateInstaller(file, result)
        } catch (error: IOException) {
            result.error("INVALID_APK", error.message, null)
        } catch (error: ActivityNotFoundException) {
            result.error("NO_HANDLER", error.message, null)
        } catch (error: SecurityException) {
            result.error("INSTALL_FAILED", error.message, null)
        }
    }

    private fun openUpdateInstaller(file: File, result: MethodChannel.Result) {
        try {
            val uri = FileProvider.getUriForFile(this, "$packageName.updates", file)
            startActivity(Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            result.success(true)
        } catch (error: RuntimeException) {
            result.error("INSTALL_FAILED", error.message, null)
        }
    }

    @Deprecated("Used for the system's per-app install permission")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != UPDATE_INSTALL_PERMISSION_REQUEST) return
        val (file, result) = pendingUpdateInstall ?: return
        pendingUpdateInstall = null
        // 部分系统设置页不返回 RESULT_OK，回到应用后以实际授权状态为准。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && packageManager.canRequestPackageInstalls()) {
            openUpdateInstaller(file, result)
        } else {
            result.success(false)
        }
    }

    override fun onStart() {
        super.onStart()
        stemPlugin?.setForeground(true)
    }

    override fun onStop() {
        stemPlugin?.setForeground(false)
        super.onStop()
    }

    private fun managePlaybackNotifications(automatic: Boolean, result: MethodChannel.Result) {
        if (notificationPermissionResult != null) {
            result.success(false)
            return
        }
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !manager.areNotificationsEnabled() &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            val preferences = getPreferences(MODE_PRIVATE)
            val asked = preferences.getBoolean("playback_notification_permission_requested", false)
            val retry = !automatic && shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
            if (!asked || retry) {
                // 拒绝后不在每次启动播放时重复打扰，用户仍可从设置手动开启。
                preferences.edit().putBoolean("playback_notification_permission_requested", true).apply()
                notificationPermissionResult = result
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PLAYBACK_NOTIFICATION_REQUEST)
                return
            }
        }
        if (!automatic) {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
            }
            startActivity(intent)
        }
        result.success(false)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PLAYBACK_NOTIFICATION_REQUEST) {
            val result = notificationPermissionResult
            notificationPermissionResult = null
            AudioService.showPlaybackNotification()
            result?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        } else if (requestCode == KARAOKE_MICROPHONE_REQUEST) {
            val result = microphonePermissionResult
            microphonePermissionResult = null
            result?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        }
    }

    override fun onDestroy() {
        resolveNfcPlugin()?.detachActivity(this)
        notificationPermissionResult?.success(false)
        notificationPermissionResult = null
        microphonePermissionResult?.success(false)
        microphonePermissionResult = null
        pendingUpdateInstall?.second?.success(false)
        pendingUpdateInstall = null
        super.onDestroy()
    }

    private companion object {
        const val PLAYBACK_NOTIFICATION_REQUEST = 137
        const val KARAOKE_MICROPHONE_REQUEST = 138
        const val UPDATE_INSTALL_PERMISSION_REQUEST = 139
    }
}
