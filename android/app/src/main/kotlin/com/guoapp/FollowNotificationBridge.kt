package com.guoapp

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 追剧更新本地通知：独立渠道「追剧更新」，点击带剧 id 回到 MainActivity，
 * Dart 侧通过 takePendingFollow 取走并打开详情。
 */
class FollowNotificationBridge(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "duanju/notifications")

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "showFollowUpdate" -> result.success(
                    show(
                        call.argument<Int>("id") ?: 0,
                        call.argument<String>("title").orEmpty(),
                        call.argument<String>("body").orEmpty(),
                        call.argument<String>("dramaId").orEmpty(),
                    ),
                )
                "takePendingFollow" -> {
                    val pending = pendingDramaId
                    pendingDramaId = null
                    result.success(pending)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun show(id: Int, title: String, body: String, dramaId: String): Boolean {
        if (title.isBlank()) return false
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissionOnce()
            return false
        }
        return try {
            val manager = activity.getSystemService(Context.NOTIFICATION_SERVICE)
                as? NotificationManager ?: return false
            if (Build.VERSION.SDK_INT >= 26) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID,
                        "追剧更新",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply { description = "追的剧更新新集或上线新季时提醒" },
                )
            }
            val intent = Intent(activity, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP,
            )
            if (dramaId.isNotEmpty()) intent.putExtra(EXTRA_DRAMA_ID, dramaId)
            val content = PendingIntent.getActivity(
                activity,
                id,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val icon = activity.applicationInfo.icon
                .takeIf { it != 0 } ?: android.R.drawable.stat_notify_more
            val notification = NotificationCompat.Builder(activity, CHANNEL_ID)
                .setSmallIcon(icon)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(body))
                .setContentIntent(content)
                .setAutoCancel(true)
                .build()
            manager.notify(id, notification)
            true
        } catch (_: Exception) {
            false
        }
    }

    /** 通知权限只主动申请一次，被拒后不再反复弹框，提醒改为下次检查静默重试。 */
    private fun requestPermissionOnce() {
        val prefs = activity.getSharedPreferences("follow_notifications", Context.MODE_PRIVATE)
        if (prefs.getBoolean("permission_requested", false)) return
        prefs.edit().putBoolean("permission_requested", true).apply()
        if (Build.VERSION.SDK_INT >= 33) {
            activity.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                PERMISSION_REQUEST,
            )
        }
    }

    companion object {
        private const val CHANNEL_ID = "candy-follow-updates"
        private const val PERMISSION_REQUEST = 7303
        const val EXTRA_DRAMA_ID = "followDramaId"

        @Volatile
        var pendingDramaId: String? = null

        fun captureIntent(intent: Intent?) {
            val id = intent?.getStringExtra(EXTRA_DRAMA_ID)
            if (!id.isNullOrEmpty()) pendingDramaId = id
        }
    }
}
