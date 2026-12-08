package com.guoapp

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File

class UpdaterBridge(
    private val activity: MainActivity,
    messenger: io.flutter.plugin.common.BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "duanju/updater")

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> install(call.argument<String>("path"), result)
                "restart" -> {
                    activity.restartFromUpdater()
                    result.success(true)
                }
                "canInstall" -> {
                    val allowed = Build.VERSION.SDK_INT < 26 ||
                        activity.packageManager.canRequestPackageInstalls()
                    result.success(allowed)
                }
                "openInstallPermission" -> {
                    openPermission(result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun install(path: String?, result: MethodChannel.Result) {
        if (path.isNullOrBlank()) {
            result.error("missing_path", "缺少安装包路径", null)
            return
        }
        val file = File(path)
        if (!file.exists() || file.length() == 0L) {
            result.error("missing_package", "安装包不存在或为空", null)
            return
        }
        if (Build.VERSION.SDK_INT >= 26 &&
            !activity.packageManager.canRequestPackageInstalls()
        ) {
            openPermission(null)
            result.success("permission")
            return
        }
        try {
            val uri = FileProvider.getUriForFile(
                activity,
                "${activity.packageName}.updates",
                file,
            )
            val intent = Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
            result.success("installer")
        } catch (error: Exception) {
            result.error("install_failed", error.message ?: "无法打开系统安装器", null)
        }
    }

    private fun openPermission(result: MethodChannel.Result?) {
        if (Build.VERSION.SDK_INT < 26) {
            result?.success("installer")
            return
        }
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
            result?.success("permission")
        } catch (error: Exception) {
            result?.error("permission_failed", error.message ?: "无法打开安装权限设置", null)
        }
    }
}
