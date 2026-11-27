package io.lightlyapp.browser

import android.app.Activity
import android.os.Build
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import java.io.Closeable

internal class SearchKeyboardMotion(
    private val activity: Activity, messenger: BinaryMessenger,
) : EventChannel.StreamHandler, Closeable {
    private val channel = EventChannel(messenger, "lightly/search_keyboard_motion")
    private var observedView: View? = null

    init { channel.setStreamHandler(this) }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        if (Build.VERSION.SDK_INT < 30) {
            sink.endOfStream()
            return
        }
        val view = activity.findViewById<View>(android.R.id.content) ?: run {
            sink.endOfStream()
            return
        }
        observedView = view
        // Observe above FlutterView so its existing inset handling continues.
        view.setWindowInsetsAnimationCallback(ImeCallback(view, sink))
    }

    override fun onCancel(arguments: Any?) {
        if (Build.VERSION.SDK_INT >= 30) observedView?.setWindowInsetsAnimationCallback(null)
        observedView = null
    }

    override fun close() {
        onCancel(null)
        channel.setStreamHandler(null)
    }

    @RequiresApi(30)
    private class ImeCallback(
        private val view: View, private val sink: EventChannel.EventSink,
    ) : WindowInsetsAnimation.Callback(DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
        private val ime = WindowInsets.Type.ime()
        private var active: WindowInsetsAnimation? = null
        private var bottom = 0
        private var target = 0

        override fun onPrepare(animation: WindowInsetsAnimation) {
            if (animation.typeMask and ime == 0) return
            active = animation
            bottom = view.rootWindowInsets?.getInsets(ime)?.bottom ?: 0
        }

        override fun onStart(
            animation: WindowInsetsAnimation, bounds: WindowInsetsAnimation.Bounds,
        ): WindowInsetsAnimation.Bounds {
            if (animation === active) {
                val endInsets = view.rootWindowInsets
                val lower = bounds.lowerBound.bottom
                val upper = bounds.upperBound.bottom
                target = endInsets?.getInsets(ime)?.bottom ?: 0
                if (target == bottom) target = if (bottom <= lower) upper else lower
                publish(0f)
            }
            return bounds
        }

        override fun onProgress(
            insets: WindowInsets, runningAnimations: MutableList<WindowInsetsAnimation>,
        ): WindowInsets {
            val animation = active
            if (animation != null && runningAnimations.contains(animation)) {
                bottom = insets.getInsets(ime).bottom
                publish(animation.interpolatedFraction)
            }
            return insets
        }

        override fun onEnd(animation: WindowInsetsAnimation) {
            if (animation !== active) return
            active = null
            bottom = view.rootWindowInsets?.getInsets(ime)?.bottom ?: target
            target = bottom
            publish(1f)
        }

        private fun publish(progress: Float) = sink.success(mapOf(
            "bottom" to bottom, "target" to target, "progress" to progress.toDouble(),
        ))
    }
}
