package com.guoapp

import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import android.util.Base64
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
                "saveArchive" -> saveArchive(
                    call.argument<String>("name"),
                    call.argument<String>("data"),
                    result,
                )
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

    private fun saveArchive(name: String?, data: String?, result: MethodChannel.Result) {
        if (name.isNullOrBlank() || data.isNullOrBlank()) {
            result.error("invalid_archive", "缺少文件名或内容", null)
            return
        }
        val bytes = try {
            Base64.decode(data, Base64.DEFAULT)
        } catch (error: Exception) {
            result.error("invalid_archive", "模块内容不是有效的 Base64", null)
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                val resolver = activity.contentResolver
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, name)
                    put(MediaStore.Downloads.MIME_TYPE, "application/zip")
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/Candy/modules")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: throw IllegalStateException("系统没有返回下载条目")
                resolver.openOutputStream(uri)?.use { it.write(bytes) }
                    ?: throw IllegalStateException("无法写入下载目录")
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                result.success("/storage/emulated/0/Download/Candy/modules/$name")
            } else {
                val directory = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                    "Candy/modules",
                )
                if (!directory.exists() && !directory.mkdirs()) {
                    throw IllegalStateException("无法创建下载目录")
                }
                val file = File(directory, name)
                file.writeBytes(bytes)
                result.success(file.absolutePath)
            }
        } catch (error: Exception) {
            result.error("save_failed", error.message ?: "无法保存到公共下载目录", null)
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
