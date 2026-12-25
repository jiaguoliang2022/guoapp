package com.guoapp

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.Context
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.util.Base64
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class UpdaterBridge(
    private val activity: MainActivity,
    messenger: io.flutter.plugin.common.BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "duanju/updater")

    companion object {
        // PackageInstaller 状态回调（InstallStatusReceiver 转发）：
        // pending=系统确认界面已拉起、success、failure+原因。
        // 316 前无此回调，startActivity 不抛错就假报「已打开」。
        @Volatile
        var installStatusHandler: ((String, String) -> Unit)? = null
    }

    init {
        installStatusHandler = { status, message ->
            activity.runOnUiThread {
                channel.invokeMethod(
                    "installStatus",
                    mapOf("status" to status, "message" to message),
                )
            }
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> install(call.argument<String>("path"), result)
                "restart" -> {
                    activity.restartFromUpdater()
                    result.success(true)
                }
                "storageInfo" -> {
                    // 316 空间预检：data 分区剩余/总量，Dart 下载前
                    // 判定够不够（包+会话副本+解压），不足不白下载。
                    try {
                        val stat = StatFs(Environment.getDataDirectory().path)
                        result.success(
                            mapOf(
                                "availableBytes" to stat.availableBytes,
                                "totalBytes" to stat.totalBytes,
                            ),
                        )
                    } catch (error: Exception) {
                        result.error("storage_failed", error.message ?: "读不到存储空间", null)
                    }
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
                "openArchiveDirectory" -> openArchiveDirectory(result)
                "listModuleArchives" -> listModuleArchives(result)
                "readModuleArchive" -> readModuleArchive(
                    call.argument<String>("location"),
                    result,
                )
                "deleteModuleArchive" -> deleteModuleArchive(
                    call.argument<String>("location"),
                    result,
                )
                "shareModuleArchives" -> shareModuleArchives(
                    call.argument<List<String>>("locations"),
                    result,
                )
                "shareText" -> shareText(
                    call.argument<String>("title"),
                    call.argument<String>("text"),
                    result,
                )
                "moduleArchiveAccess" -> result.success(moduleArchiveAccess())
                "openModuleArchiveAccess" -> openModuleArchiveAccess(result)
                "ensureCandyDirectories" -> ensureCandyDirectories(result)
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
            // 310 TV 安卓 9：厂商设置常没有「未知来源」 per-app
            // 页面，旧逻辑开设置失败被吞、仍报 permission，
            // 下载完无任何界面。设置真打开了才报 permission；
            // 打不开就直达安装器——安卓 9 安装器自己会拦下并
            // 给设置入口，比死路强。
            if (tryOpenPermission()) {
                result.success(mapOf("outcome" to "permission", "publicPath" to ""))
                return
            }
        }
        // 316：先把安装包副本落公共 Download/Candy/updates，
        // 拉不起时用户能在文件管理器里手动点装，路径明示在
        // 失败弹窗里，不再埋私有 cache 无路可走。落副本失败
        // 不挡安装主路。
        // 空间紧张时不落公共副本占地（316 主因就是 data 满）：
        // 剩余不足包大小 3 倍跳过副本，session 优先保安装。
        val available = try {
            StatFs(Environment.getDataDirectory().path).availableBytes
        } catch (_: Exception) {
            Long.MAX_VALUE
        }
        if (available < file.length() * 2) {
            result.error(
                "insufficient_storage",
                "存储空间不足：剩余 ${available / 1024 / 1024} MB，安装至少还需腾 ${(file.length() * 2 - available) / 1024 / 1024} MB。先清理下载文件/旧安装包/应用缓存再重试",
                "",
            )
            return
        }
        val publicPath = if (available >= file.length() * 3) {
            copyToPublicUpdates(file)
        } else {
            ""
        }
        // 316 主路：PackageInstaller session。系统自己出确认
        // 界面，不靠 FileProvider URI 授权穿 resolver——VIDAA
        // 等厂商安装器不在 310 写死授权名单、安卓 11+ 包可见
        // 性又查不到它时，旧 VIEW 路径读不到私有 cache 静默
        // 退出，还假报「已打开」。session 状态经广播回调，
        // Dart 侧 pending 才报已打开、failure 明示原因。
        try {
            startPackageInstallerSession(file)
            result.success(mapOf("outcome" to "session", "publicPath" to publicPath))
            return
        } catch (_: Exception) {
            // session 起不来落 VIEW 兜底。
        }
        try {
            val uri = FileProvider.getUriForFile(
                activity,
                "${activity.packageName}.updates",
                file,
            )
            launchInstaller(uri)
            result.success(mapOf("outcome" to "installer", "publicPath" to publicPath))
        } catch (error: Exception) {
            result.error(
                "install_failed",
                "无法打开系统安装器：${error.message ?: error.javaClass.simpleName}",
                publicPath,
            )
        }
    }

    /**
     * PackageInstaller session 安装：把 APK 流式写进 session
     * 后 commit，系统经 InstallStatusReceiver 回报状态；
     * STATUS_PENDING_USER_ACTION 时由 receiver 拉起系统
     * 确认界面。写包在后台线程做（70MB 级），不堵 UI；
     * commit 前任何异常抛给调用方走 VIEW 兜底，commit 后
     * 成败只认状态回调，不假报。
     */
    private fun startPackageInstallerSession(file: File) {
        val installer = activity.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(
            PackageInstaller.SessionParams.MODE_FULL_INSTALL,
        )
        params.setAppPackageName(activity.packageName)
        if (Build.VERSION.SDK_INT >= 31) {
            params.setRequireUserAction(
                PackageInstaller.SessionParams.USER_ACTION_REQUIRED,
            )
        }
        val sessionId = installer.createSession(params)
        val session = installer.openSession(sessionId)
        Thread {
            try {
                session.openWrite("candy-update", 0, file.length()).use { out ->
                    FileInputStream(file).use { input -> input.copyTo(out) }
                    session.fsync(out)
                }
                val intent = Intent(activity, InstallStatusReceiver::class.java)
                    .setAction(InstallStatusReceiver.ACTION)
                    .putExtra(InstallStatusReceiver.EXTRA_SESSION_ID, sessionId)
                val pending = PendingIntent.getBroadcast(
                    activity,
                    sessionId,
                    intent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
                )
                session.commit(pending.intentSender)
            } catch (error: Exception) {
                try {
                    session.abandon()
                } catch (_: Exception) {
                }
                installStatusHandler?.invoke(
                    "failure",
                    "安装会话失败：${error.message ?: error.javaClass.simpleName}",
                )
            } finally {
                try {
                    session.close()
                } catch (_: Exception) {
                }
            }
        }.start()
    }

    /**
     * 安装包副本落 Download/Candy/updates（手动安装兜底）。
     * 安卓 10+ 走 MediaStore（同 saveArchive 口径，同名先删
     * 本应用旧条目防改名堆积），低版本直写公共目录。
     * 返回展示路径，失败返回空串不挡主路。
     */
    private fun copyToPublicUpdates(file: File): String {
        val displayPath = "/storage/emulated/0/Download/Candy/updates/${file.name}"
        return try {
            if (Build.VERSION.SDK_INT >= 29) {
                val resolver = activity.contentResolver
                try {
                    resolver.query(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                        arrayOf(MediaStore.Downloads._ID),
                        "${MediaStore.Downloads.DISPLAY_NAME} = ? AND " +
                            "(${MediaStore.Downloads.RELATIVE_PATH} = ? OR " +
                            "${MediaStore.Downloads.RELATIVE_PATH} = ?)",
                        arrayOf(file.name, "Download/Candy/updates", "Download/Candy/updates/"),
                        null,
                    )?.use { cursor ->
                        while (cursor.moveToNext()) {
                            resolver.delete(
                                ContentUris.withAppendedId(
                                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                    cursor.getLong(0),
                                ),
                                null,
                                null,
                            )
                        }
                    }
                } catch (_: Exception) {
                }
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, file.name)
                    put(
                        MediaStore.Downloads.MIME_TYPE,
                        "application/vnd.android.package-archive",
                    )
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/Candy/updates")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: return ""
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(file).use { input -> input.copyTo(out) }
                } ?: return ""
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                displayPath
            } else {
                val directory = File(
                    Environment.getExternalStoragePublicDirectory(
                        Environment.DIRECTORY_DOWNLOADS,
                    ),
                    "Candy/updates",
                )
                if (!directory.exists() && !directory.mkdirs()) return ""
                val target = File(directory, file.name)
                file.copyTo(target, overwrite = true)
                target.absolutePath
            }
        } catch (_: Exception) {
            ""
        }
    }

    /**
     * 拉起系统安装器。310 TV 安卓 9 根因修复：
     * - 只靠 FLAG_GRANT_READ_URI_PERMISSION 时，授权给的是
     *   resolver/选择器，真正安装器（厂商文件管理器/应用
     *   商店也抢 apk 的盒子很常见）读不到私有 cache 里的
     *   content URI，静默退出、无安装界面。逐个给所有能
     *   处理 apk 的包 grantUriPermission，并带 ClipData，
     *   授权穿过 resolver 链。
     * - ACTION_VIEW 无处理者时退 ACTION_INSTALL_PACKAGE
     *   （安卓 9 正规入口，API 29 才弃用），再不行才报错
     *   明示，不假成功。
     */
    private fun launchInstaller(uri: Uri) {
        val mime = "application/vnd.android.package-archive"
        val view = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, mime)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        view.clipData = ClipData.newUri(activity.contentResolver, "candy-update", uri)
        grantInstallerAccess(uri, view)
        try {
            activity.startActivity(view)
            return
        } catch (_: Exception) {
            // 落到下面的旧入口兜底。
        }
        @Suppress("DEPRECATION")
        val legacy = Intent(Intent.ACTION_INSTALL_PACKAGE)
            .setDataAndType(uri, mime)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        legacy.clipData = ClipData.newUri(activity.contentResolver, "candy-update", uri)
        grantInstallerAccess(uri, legacy)
        activity.startActivity(legacy)
    }

    private fun grantInstallerAccess(uri: Uri, intent: Intent) {
        val packages = mutableSetOf(
            "com.android.packageinstaller",
            "com.google.android.packageinstaller",
        )
        try {
            @Suppress("DEPRECATION")
            val handlers = activity.packageManager.queryIntentActivities(
                intent,
                PackageManager.MATCH_ALL,
            )
            for (handler in handlers) {
                handler.activityInfo?.packageName?.let { packages.add(it) }
            }
        } catch (_: Exception) {
        }
        for (pkg in packages) {
            try {
                activity.grantUriPermission(
                    pkg,
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (_: Exception) {
            }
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
                // 重复导出同一模块要覆盖旧包：MediaStore 同名 insert 会自动
                // 改名成「xxx (1).zip」，热加载里就会多出一份旧包。
                // 先删掉本应用之前写在同一目录的同名条目。
                try {
                    resolver.query(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                        arrayOf(MediaStore.Downloads._ID),
                        "${MediaStore.Downloads.DISPLAY_NAME} = ? AND " +
                            "(${MediaStore.Downloads.RELATIVE_PATH} = ? OR " +
                            "${MediaStore.Downloads.RELATIVE_PATH} = ?)",
                        arrayOf(name, "Download/Candy/modules", "Download/Candy/modules/"),
                        null,
                    )?.use { cursor ->
                        while (cursor.moveToNext()) {
                            resolver.delete(
                                ContentUris.withAppendedId(
                                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                    cursor.getLong(0),
                                ),
                                null,
                                null,
                            )
                        }
                    }
                } catch (_: Exception) {
                }
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, name)
                    put(MediaStore.Downloads.MIME_TYPE, "application/zip")
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/Candy/modules")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: throw IllegalStateException("系统没有返回下载条目")
                try {
                    resolver.openOutputStream(uri)?.use { it.write(bytes) }
                        ?: throw IllegalStateException("无法写入下载目录")
                } catch (error: Exception) {
                    try {
                        resolver.delete(uri, null, null)
                    } catch (_: Exception) {
                    }
                    throw error
                }
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                // 同名文件若是别的应用放的删不掉，系统会改名落盘，
                // 返回实际文件名，界面显示的路径才和热加载扫到的对得上。
                var actualName = name
                try {
                    resolver.query(
                        uri,
                        arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                        null,
                        null,
                        null,
                    )?.use { cursor ->
                        if (cursor.moveToFirst()) {
                            cursor.getString(0)?.takeIf { it.isNotBlank() }?.let {
                                actualName = it
                            }
                        }
                    }
                } catch (_: Exception) {
                }
                result.success("/storage/emulated/0/Download/Candy/modules/$actualName")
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

    /**
     * 建 Download/Candy/{modules,py,js} 三文件夹。没给「全部文件
     * 访问」时直接 mkdir 公共目录会被系统拒，改走 MediaStore 在
     * 每个目录落一个占位文件把目录建出来（不需要全部文件权限），
     * 占位条目随即删掉，空目录留在文件系统里供用户放爬虫。
     */
    private fun ensureCandyDirectories(result: MethodChannel.Result) {
        val downloads = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS,
        )
        for (name in listOf("modules", "py", "js")) {
            val directory = File(downloads, "Candy/$name")
            if (directory.isDirectory) continue
            try {
                directory.mkdirs()
            } catch (_: Exception) {
            }
            if (directory.isDirectory || Build.VERSION.SDK_INT < 29) continue
            try {
                val resolver = activity.contentResolver
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, ".candy-keep")
                    put(MediaStore.Downloads.MIME_TYPE, "text/plain")
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/Candy/$name")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val uri = resolver.insert(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    values,
                )
                if (uri != null) {
                    try {
                        resolver.openOutputStream(uri)?.use { it.write(0) }
                    } catch (_: Exception) {
                    }
                    values.clear()
                    values.put(MediaStore.Downloads.IS_PENDING, 0)
                    try {
                        resolver.update(uri, values, null, null)
                    } catch (_: Exception) {
                    }
                    try {
                        resolver.delete(uri, null, null)
                    } catch (_: Exception) {
                    }
                }
            } catch (_: Exception) {
            }
        }
        result.success(true)
    }

    private fun openArchiveDirectory(result: MethodChannel.Result) {
        // 先直达 Download/Candy/modules，文件管理器不支持目录直达时
        // 退回系统「下载」列表，都不行就报错让上层复制路径。
        val directory = DocumentsContract.buildDocumentUri(
            "com.android.externalstorage.documents",
            "primary:Download/Candy/modules",
        )
        val intents = listOf(
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(directory, "vnd.android.document/directory")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        for (intent in intents) {
            try {
                activity.startActivity(intent)
                result.success(true)
                return
            } catch (_: Exception) {
            }
        }
        result.error("open_failed", "无法打开下载目录", null)
    }

    /**
     * 打开「安装未知应用」设置，返回是否真打开了。
     * 310 TV 安卓 9：厂商设置常不处理 per-app 未知来源
     * intent（ActivityNotFound），旧逻辑抛错被 Dart 未捕获
     * 吞掉、无任何界面。逐级退：per-app 页 → 未知来源
     * 列表 → 安全设置 → 系统设置总页；全打不开返回
     * false，调用方直达安装器或明示，不假装已开设置。
     */
    private fun tryOpenPermission(): Boolean {
        if (Build.VERSION.SDK_INT < 26) return true
        val intents = listOf(
            Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}"),
            ),
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES),
            Intent(Settings.ACTION_SECURITY_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        for (intent in intents) {
            try {
                activity.startActivity(
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                return true
            } catch (_: Exception) {
            }
        }
        return false
    }

    private fun openPermission(result: MethodChannel.Result?) {
        if (Build.VERSION.SDK_INT < 26) {
            result?.success("installer")
            return
        }
        if (tryOpenPermission()) {
            result?.success("permission")
        } else {
            result?.error(
                "permission_failed",
                "这台设备打不开「安装未知应用」设置页",
                null,
            )
        }
    }

    // Candy 根目录：热加载递归扫描整个 Candy 目录找 .zip
    // 模块包，老用户把包放根层/modules/py/js/任意子目录哪层
    // 都能找到；新下载/导出落盘仍统一进 Candy/modules
    //（saveArchive 的口径不变）。
    private fun candyDirectory(): File = File(
        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
        "Candy",
    )

    /**
     * path：可以直接按文件路径读写（低版本系统或已授予全部文件访问）；
     * media：只能通过 MediaStore 读到本应用写入的条目；
     * unsupported：系统不支持申请全部文件访问（Android 10）。
     */
    private fun moduleArchiveAccess(): String {
        if (Build.VERSION.SDK_INT < 29) return "path"
        if (Build.VERSION.SDK_INT >= 30 && Environment.isExternalStorageManager()) {
            return "path"
        }
        return if (Build.VERSION.SDK_INT >= 30) "media" else "unsupported"
    }

    private fun listModuleArchives(result: MethodChannel.Result) {
        try {
            val rows = mutableListOf<Map<String, Any>>()
            // 同一文件会被路径扫描和 MediaStore 各看到一次，按相对
            // Candy 根目录（Download/Candy）的路径去重，如
            // modules/包.zip、包.zip（根层）、py/包.zip；同名同
            // 大小但在不同层级是不同文件，不能误杀。大小写不
            // 敏感：MediaStore 相对路径与实际目录大小写可能不一致。
            // 只认 .zip 扩展名，无关文件不扫；是不是真模块包在
            // 安装/恢复时按包内容校验，py/js 里的模块包 zip 也算。
            val seen = mutableSetOf<String>()
            if (moduleArchiveAccess() == "path") {
                val root = candyDirectory()
                // 递归整个 Candy：老包放哪层都能找到。walkTopDown
                // 的 maxDepth 把 Candy 根算第 0 层，6 = 根下最多
                // 5 层子目录里的包（modules/a/b/c/d/包.zip），与
                // 桌面端扫描口径一致且不比旧 modules 口径浅；
                // 限深同时防符号链接环无限递归。隐藏目录不扫。
                val walk = root.walkTopDown().maxDepth(6)
                    .onEnter { dir -> dir == root || !dir.name.startsWith(".") }
                for (file in walk) {
                    if (rows.size >= 5000) break
                    if (!file.isFile || !(file.name.endsWith(".zip", true) || file.name.endsWith(".idjplugin", true))) continue
                    val relative = file.relativeTo(root).path
                        .replace(File.separatorChar, '/')
                    if (!seen.add(relative.lowercase())) continue
                    rows.add(
                        mapOf(
                            "name" to file.name,
                            "location" to file.absolutePath,
                            "relative" to relative,
                            "size" to file.length(),
                            "modified" to file.lastModified(),
                        ),
                    )
                }
            }
            if (Build.VERSION.SDK_INT >= 29) {
                val projection = arrayOf(
                    MediaStore.Downloads._ID,
                    MediaStore.Downloads.DISPLAY_NAME,
                    MediaStore.Downloads.SIZE,
                    MediaStore.Downloads.DATE_MODIFIED,
                    MediaStore.Downloads.RELATIVE_PATH,
                )
                // LIKE 对 ASCII 大小写不敏感，目录大小写不一致也
                // 能命中；Download/Candy/% 跨层级，整个 Candy
                // 树（根层/modules/py/js/任意子目录）一并列出。
                // 没给全部文件访问时只能看到本应用写入的条目，
                // 旧版写在 Candy 任意层级的包同样可读。
                activity.contentResolver.query(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    projection,
                    "(${MediaStore.Downloads.RELATIVE_PATH} LIKE ? OR " +
                        "${MediaStore.Downloads.RELATIVE_PATH} LIKE ? OR " +
                        "${MediaStore.Downloads.RELATIVE_PATH} LIKE ?)",
                    arrayOf(
                        "Download/Candy",
                        "Download/Candy/",
                        "Download/Candy/%",
                    ),
                    "${MediaStore.Downloads.DATE_MODIFIED} DESC",
                )?.use { cursor ->
                    while (cursor.moveToNext()) {
                        if (rows.size >= 5000) break
                        val name = cursor.getString(1) ?: continue
                        if (!(name.endsWith(".zip", true) || name.endsWith(".idjplugin", true))) continue
                        // 相对路径去掉 Download/Candy 前缀，与路径
                        // 扫描的相对口径对齐后去重。
                        val relativePath = (cursor.getString(4) ?: "")
                            .trim('/')
                        val prefix = "Download/Candy"
                        val sub = when {
                            relativePath.equals(prefix, true) -> ""
                            relativePath.startsWith("$prefix/", true) ->
                                relativePath.substring(prefix.length + 1)
                            else -> continue
                        }
                        // 与路径扫描同一口径：隐藏目录不列，
                        // 子目录最多 5 层（LIKE 的 % 本身不限深）。
                        val subParts =
                            if (sub.isEmpty()) emptyList() else sub.split('/')
                        if (subParts.size > 5 ||
                            subParts.any { it.startsWith(".") }
                        ) {
                            continue
                        }
                        val relative =
                            if (sub.isEmpty()) name else "$sub/$name"
                        if (!seen.add(relative.lowercase())) continue
                        val uri = ContentUris.withAppendedId(
                            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                            cursor.getLong(0),
                        )
                        rows.add(
                            mapOf(
                                "name" to name,
                                "location" to uri.toString(),
                                "relative" to relative,
                                "size" to cursor.getLong(2),
                                "modified" to cursor.getLong(3) * 1000L,
                            ),
                        )
                    }
                }
            }
            result.success(rows)
        } catch (error: Exception) {
            result.error("list_failed", error.message ?: "无法读取模块目录", null)
        }
    }

    private fun readModuleArchive(location: String?, result: MethodChannel.Result) {
        if (location.isNullOrBlank()) {
            result.error("missing_archive", "缺少模块包位置", null)
            return
        }
        try {
            val bytes = when {
                location.startsWith("content://") -> activity.contentResolver
                    .openInputStream(Uri.parse(location))
                    ?.use { it.readBytes() }

                else -> File(location).takeIf { it.isFile }?.readBytes()
            }
            if (bytes == null) {
                result.error("missing_archive", "模块包不存在或无法读取", null)
                return
            }
            result.success(Base64.encodeToString(bytes, Base64.DEFAULT))
        } catch (error: Exception) {
            result.error("read_failed", error.message ?: "无法读取模块包", null)
        }
    }

    private fun deleteModuleArchive(location: String?, result: MethodChannel.Result) {
        if (location.isNullOrBlank()) {
            result.error("missing_archive", "缺少模块包位置", null)
            return
        }
        try {
            val done = if (location.startsWith("content://")) {
                activity.contentResolver.delete(Uri.parse(location), null, null) > 0
            } else {
                File(location).let { it.isFile && it.delete() }
            }
            result.success(done)
        } catch (error: Exception) {
            result.error("delete_failed", error.message ?: "无法删除模块包", null)
        }
    }

    private fun shareModuleArchives(
        locations: List<String>?,
        result: MethodChannel.Result,
    ) {
        if (locations.isNullOrEmpty()) {
            result.error("missing_archive", "没有要分享的模块包", null)
            return
        }
        try {
            val uris = ArrayList<Uri>()
            for (location in locations) {
                val uri = if (location.startsWith("content://")) {
                    Uri.parse(location)
                } else {
                    val file = File(location)
                    if (!file.isFile) continue
                    FileProvider.getUriForFile(
                        activity,
                        "${activity.packageName}.updates",
                        file,
                    )
                }
                uris.add(uri)
            }
            if (uris.isEmpty()) {
                result.error("missing_archive", "模块包不存在或无法读取", null)
                return
            }
            val intent = if (uris.size == 1) {
                Intent(Intent.ACTION_SEND)
                    .setType("application/zip")
                    .putExtra(Intent.EXTRA_STREAM, uris[0])
            } else {
                Intent(Intent.ACTION_SEND_MULTIPLE)
                    .setType("application/zip")
                    .putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
            }
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            activity.startActivity(
                Intent.createChooser(intent, "分享模块包")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (error: Exception) {
            result.error("share_failed", error.message ?: "无法打开系统分享", null)
        }
    }

    // 系统分享纯文本（诊断报告已在 Dart 侧脱敏）：走 ACTION_SEND
    // 分享面板，用户自己选发给谁，应用不直接外发任何内容。
    private fun shareText(title: String?, text: String?, result: MethodChannel.Result) {
        if (text.isNullOrBlank()) {
            result.error("missing_text", "没有要分享的内容", null)
            return
        }
        try {
            val intent = Intent(Intent.ACTION_SEND)
                .setType("text/plain")
                .putExtra(Intent.EXTRA_SUBJECT, title ?: "分享")
                .putExtra(Intent.EXTRA_TEXT, text)
            activity.startActivity(
                Intent.createChooser(intent, title ?: "分享")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (error: Exception) {
            result.error("share_failed", error.message ?: "无法打开系统分享", null)
        }
    }

    private fun openModuleArchiveAccess(result: MethodChannel.Result?) {
        if (Build.VERSION.SDK_INT < 30) {
            result?.success("unsupported")
            return
        }
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:${activity.packageName}"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
            result?.success("settings")
        } catch (error: Exception) {
            result?.error("permission_failed", error.message ?: "无法打开文件访问设置", null)
        }
    }
}

/**
 * PackageInstaller session 状态接收（316）：pending 时拉起
 * 系统确认界面（EXTRA_INTENT），success/failure 转发 Dart
 * 明示。PendingIntent 由本应用创建，receiver 不导出。
 */
class InstallStatusReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION = "com.jiaguoliang.candy.INSTALL_STATUS"
        const val EXTRA_SESSION_ID = "session_id"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION) return
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -1)
        val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: ""
        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                if (confirm != null) {
                    try {
                        context.startActivity(
                            confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        UpdaterBridge.installStatusHandler?.invoke("pending", "")
                        return
                    } catch (error: Exception) {
                        UpdaterBridge.installStatusHandler?.invoke(
                            "failure",
                            "系统安装确认界面打不开：${error.message ?: error.javaClass.simpleName}",
                        )
                        return
                    }
                }
                UpdaterBridge.installStatusHandler?.invoke(
                    "failure",
                    "系统没有给出安装确认界面",
                )
            }
            PackageInstaller.STATUS_SUCCESS ->
                UpdaterBridge.installStatusHandler?.invoke("success", "")
            else -> UpdaterBridge.installStatusHandler?.invoke(
                "failure",
                message.ifBlank { "系统安装失败（状态 $status）" },
            )
        }
    }
}
