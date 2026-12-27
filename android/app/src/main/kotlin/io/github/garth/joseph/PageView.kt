package io.github.garth.joseph

import android.annotation.SuppressLint
import android.content.Context
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.accessibility.AccessibilityNodeProvider
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.webkit.WebView

/**
 * The WebView the pages are shown in. It holds back a loss of window focus
 * while a finger is down, so that a touch is not cancelled under the
 * user's finger, and tells [released] when a touch the page watched ends
 * (see [TouchFocus]).
 *
 * While it is [covered] nothing reaches the page or reads it: no touch,
 * pointer or key, no keyboard's text, and no screen reader. The page goes
 * on running.
 */
@SuppressLint("ViewConstructor")
class PageView(context: Context, private val released: () -> Unit) : WebView(context) {
    private val touch = TouchFocus()

    /** Whether the page lies under the cover over the lock screen. */
    var covered = false
        set(value) {
            if (field == value) return
            field = value
            // Losing the focus also takes the text box from the on-screen keyboard.
            isFocusable = !value
            isFocusableInTouchMode = !value
            importantForAccessibility =
                if (value) IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS else IMPORTANT_FOR_ACCESSIBILITY_AUTO
        }

    // A service that asks for the views not important to it would still be
    // given the page's own tree.
    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider? =
        if (covered) null else super.getAccessibilityNodeProvider()

    override fun dispatchKeyEvent(event: KeyEvent): Boolean = !covered && super.dispatchKeyEvent(event)

    override fun dispatchKeyShortcutEvent(event: KeyEvent): Boolean = !covered && super.dispatchKeyShortcutEvent(event)

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean =
        !covered && super.dispatchGenericMotionEvent(event)

    override fun dispatchTrackballEvent(event: MotionEvent): Boolean = !covered && super.dispatchTrackballEvent(event)

    override fun onCreateInputConnection(attributes: EditorInfo): InputConnection? =
        if (covered) null else super.onCreateInputConnection(attributes)

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (covered && event.actionMasked == MotionEvent.ACTION_DOWN) return false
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

    /**
     * Has the page shown for a moment while the app is out of sight, so that
     * Chromium does not freeze it yet ([PageAwake]). Nothing is drawn: the
     * window itself stays hidden.
     */
    fun stir() {
        super.onWindowVisibilityChanged(VISIBLE)
        // What the window is by then: the user may have come back.
        postDelayed({ super.onWindowVisibilityChanged(windowVisibility) }, STIR_MS)
    }

    /** The page asks to hear when the touch in progress ends: at once if none is. */
    fun watchRelease() {
        if (touch.watch()) released()
    }

    private companion object {
        const val STIR_MS = 100L
    }
}
