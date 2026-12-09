package com.guoapp

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat

/**
 * 覆盖安装完成后的两件事：
 * 1. 直接把新版本拉到前台（部分系统允许）；
 * 2. 无论拉没拉起来，都发一条「已更新，点此打开」的通知。
 * 安卓 10 起广播接收器基本被禁止启动 Activity，通知是最稳的兜底。
 */
class UpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val launch = Intent(context, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP,
        )
        try {
            context.startActivity(launch)
        } catch (_: Exception) {
        }
        notifyReady(context)
    }

    private fun notifyReady(context: Context) {
        try {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE)
                as? NotificationManager ?: return
            val channel = "candy-updates"
            if (Build.VERSION.SDK_INT >= 26) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        channel,
                        "版本更新",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ),
                )
            }
            val content = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java).addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP,
                ),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val icon = context.applicationInfo.icon
                .takeIf { it != 0 } ?: android.R.drawable.stat_sys_download_done
            val notification = NotificationCompat.Builder(context, channel)
                .setSmallIcon(icon)
                .setContentTitle("糖果已更新")
                .setContentText("新版本已安装完成，点这里打开")
                .setContentIntent(content)
                .setAutoCancel(true)
                .build()
            manager.notify(1001, notification)
        } catch (_: Exception) {
        }
    }
}
