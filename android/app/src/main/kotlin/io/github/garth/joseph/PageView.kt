package io.github.garth.joseph

import android.annotation.SuppressLint
import android.content.Context
import android.view.MotionEvent
import android.webkit.WebView

/**
 * The WebView the pages are shown in. It holds back a loss of window focus
 * while a finger is down, so that a touch is not cancelled under the
 * user's finger, and tells [released] when a touch the page watched ends
 * (see [TouchFocus]).
 */
@SuppressLint("ViewConstructor")
class PageView(context: Context, private val released: () -> Unit) : WebView(context) {
    private val touch = TouchFocus()

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) touch.down()
        val handled = super.dispatchTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
            val end = touch.up()
            if (end.loseFocus) super.onWindowFocusChanged(hasWindowFocus())
            if (end.released) released()
        }
        return handled
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        if (touch.focusChanged(hasWindowFocus)) super.onWindowFocusChanged(hasWindowFocus)
    }

    /** The page asks to hear when the touch in progress ends: at once if none is. */
    fun watchRelease() {
        if (touch.watch()) released()
    }
}
