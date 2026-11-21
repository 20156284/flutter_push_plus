package com.will.flutter_push_plus

import android.app.Activity
import android.app.NotificationManager
import android.app.PictureInPictureParams
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Rational
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.TextView

/** 通话期间的系统级窗口能力：被叫忙线判断、全屏来电权限、悬浮窗、画中画。 */
internal class CallWindow(private val context: Context) {
  private val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
  private var bubble: TextView? = null
  private var params: WindowManager.LayoutParams? = null

  /** 本机正在打系统（蜂窝）电话；VoIP 通话是 MODE_IN_COMMUNICATION，不会误判。 */
  fun systemCallActive(): Boolean =
    (context.getSystemService(Context.AUDIO_SERVICE) as AudioManager).mode == AudioManager.MODE_IN_CALL

  /** Android 14 起全屏来电意图需用户在系统设置里放行。 */
  fun canUseFullScreenIntent(): Boolean =
    Build.VERSION.SDK_INT < 34 ||
      (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).canUseFullScreenIntent()

  fun openFullScreenIntentSettings() {
    if (Build.VERSION.SDK_INT >= 34) startSettings(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT)
  }

  fun canDrawOverlays(): Boolean = Settings.canDrawOverlays(context)

  fun openOverlaySettings() = startSettings(Settings.ACTION_MANAGE_OVERLAY_PERMISSION)

  private fun startSettings(action: String) {
    val intent = Intent(action, Uri.parse("package:${context.packageName}")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    runCatching { context.startActivity(intent) }.onFailure {
      context.startActivity(
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}"))
          .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
      )
    }
  }

  /** 悬浮计时气泡：可拖动，点一下把 App 拉回前台。没有悬浮窗权限或已在画中画时不显示。 */
  fun showOverlay(text: String, activity: Activity?) {
    if (!canDrawOverlays() || activity?.isInPictureInPictureMode == true) return
    bubble?.let { it.text = text; return }
    val density = context.resources.displayMetrics.density
    val view = TextView(context).apply {
      this.text = text
      setTextColor(Color.WHITE)
      textSize = 14f
      gravity = Gravity.CENTER
      val pad = (12 * density).toInt()
      setPadding(pad, pad / 2, pad, pad / 2)
      background = GradientDrawable().apply {
        setColor(0xFF07C160.toInt())
        cornerRadius = 20 * density
      }
    }
    val layout = WindowManager.LayoutParams(
      WindowManager.LayoutParams.WRAP_CONTENT,
      WindowManager.LayoutParams.WRAP_CONTENT,
      if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
      else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
      WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
      PixelFormat.TRANSLUCENT,
    ).apply {
      gravity = Gravity.TOP or Gravity.START
      x = context.resources.displayMetrics.widthPixels - (110 * density).toInt()
      y = (120 * density).toInt()
    }
    view.setOnTouchListener(DragTap(layout) { openApp() })
    windowManager.addView(view, layout)
    bubble = view
    params = layout
  }

  fun hideOverlay() {
    bubble?.let { runCatching { windowManager.removeView(it) } }
    bubble = null
    params = null
  }

  private fun openApp() {
    context.packageManager.getLaunchIntentForPackage(context.packageName)
      ?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
      ?.let(context::startActivity)
  }

  /** 视频通话期间允许退到桌面时自动进画中画（Android 12+）；返回当前系统是否支持自动进入。 */
  fun setPictureInPicture(activity: Activity?, enabled: Boolean, width: Int, height: Int): Boolean {
    if (Build.VERSION.SDK_INT < 31 || activity == null) return false
    activity.setPictureInPictureParams(
      PictureInPictureParams.Builder()
        .setAspectRatio(Rational(width, height))
        .setAutoEnterEnabled(enabled)
        .build(),
    )
    return true
  }

  private inner class DragTap(
    private val layout: WindowManager.LayoutParams,
    private val onTap: () -> Unit,
  ) : View.OnTouchListener {
    private var downX = 0f
    private var downY = 0f
    private var startX = 0
    private var startY = 0
    private var moved = false

    override fun onTouch(v: View, event: MotionEvent): Boolean {
      when (event.action) {
        MotionEvent.ACTION_DOWN -> {
          downX = event.rawX; downY = event.rawY
          startX = layout.x; startY = layout.y
          moved = false
        }
        MotionEvent.ACTION_MOVE -> {
          val dx = (event.rawX - downX).toInt()
          val dy = (event.rawY - downY).toInt()
          if (!moved && (kotlin.math.abs(dx) > 8 || kotlin.math.abs(dy) > 8)) moved = true
          if (moved) {
            layout.x = startX + dx
            layout.y = startY + dy
            windowManager.updateViewLayout(v, layout)
          }
        }
        MotionEvent.ACTION_UP -> if (!moved) onTap()
      }
      return true
    }
  }
}
