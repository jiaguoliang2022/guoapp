package com.guoapp

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** 覆盖安装完成后尝试把新版本重新拉到前台；系统若拦截后台启动则至少让用户看到桌面图标已更新。 */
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
    }
}
