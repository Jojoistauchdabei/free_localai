package com.orailnoor.privatelm

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.TextUtils
import android.util.Base64
import android.view.Display
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.io.ByteArrayOutputStream
import kotlin.math.abs

/**
 * Reads the screen and carries out single steps for the phone agent.
 *
 * It does nothing on its own: events are ignored and nothing is stored. Every
 * call comes from [PhoneAgentChannel] while a task runs.
 */
class PhoneAgentService : AccessibilityService() {
    companion object {
        var instance: PhoneAgentService? = null
            private set
        /** Receives stop, pause, resume, allow and deny from the floating control. */
        var onCommand: ((String) -> Unit)? = null
    }

    private var panel: Panel? = null

    override fun onServiceConnected() {
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}

    override fun onDestroy() {
        show(null)
        if (instance === this) instance = null
        super.onDestroy()
    }

    // The floating control is an accessibility overlay and never focused, so
    // it is neither the active window nor an application window.
    private fun root(): AccessibilityNodeInfo? = rootInActiveWindow
        ?: windows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }?.root

    fun showsOwnApp(): Boolean = root()?.packageName == packageName

    /** Also true while the user has the password shown: isPassword is false then. */
    private fun isSecret(node: AccessibilityNodeInfo): Boolean {
        if (node.isPassword) return true
        val variation = node.inputType and InputType.TYPE_MASK_VARIATION
        return when (node.inputType and InputType.TYPE_MASK_CLASS) {
            InputType.TYPE_CLASS_TEXT -> variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
            InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
            else -> false
        }
    }

    fun screen(): List<Map<String, Any>> {
        val nodes = mutableListOf<Map<String, Any>>()
        val screen = Rect(0, 0, 0, 0).also { root()?.getBoundsInScreen(it) }
        fun walk(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 60 || nodes.size >= 600) return
            val text = node.text?.toString().orEmpty()
            val description = (node.contentDescription ?: node.hintText)?.toString().orEmpty()
            val interactive = node.isClickable || node.isLongClickable || node.isEditable ||
                node.isScrollable || node.isCheckable
            val area = Rect().also(node::getBoundsInScreen)
            if (node.isVisibleToUser && area.width() > 0 && area.height() > 0 &&
                Rect.intersects(area, screen) &&
                (interactive || text.isNotBlank() || description.isNotBlank())
            ) {
                // Taps go to the middle of what can be seen.
                area.intersect(screen)
                val secret = isSecret(node)
                nodes += mapOf(
                    "index" to nodes.size,
                    "text" to if (secret) "" else text,
                    "description" to description,
                    "className" to node.className?.toString().orEmpty(),
                    "packageName" to node.packageName?.toString().orEmpty(),
                    "clickable" to node.isClickable,
                    "editable" to node.isEditable,
                    "scrollable" to node.isScrollable,
                    "checkable" to node.isCheckable,
                    "checked" to node.isChecked,
                    "password" to secret,
                    "focused" to node.isFocused,
                    "enabled" to node.isEnabled,
                    "left" to area.left,
                    "top" to area.top,
                    "right" to area.right,
                    "bottom" to area.bottom,
                )
            }
            for (i in 0 until node.childCount) walk(node.getChild(i), depth + 1)
        }
        walk(root(), 0)
        return nodes
    }

    fun tap(x: Float, y: Float, done: (Boolean) -> Unit) =
        gesture(Path().apply { moveTo(x, y) }, 80, done)

    /** [direction] is where the hidden content is: "down" moves the finger up. */
    fun swipe(direction: String, done: (Boolean) -> Unit) {
        val width = resources.displayMetrics.widthPixels.toFloat()
        val height = resources.displayMetrics.heightPixels.toFloat()
        // Away from the edges, where system gestures start.
        val (from, to) = when (direction) {
            "up" -> (width / 2 to height * 0.30f) to (width / 2 to height * 0.72f)
            "left" -> (width * 0.2f to height / 2) to (width * 0.8f to height / 2)
            "right" -> (width * 0.8f to height / 2) to (width * 0.2f to height / 2)
            else -> (width / 2 to height * 0.72f) to (width / 2 to height * 0.30f)
        }
        gesture(Path().apply {
            moveTo(from.first, from.second)
            lineTo(to.first, to.second)
        }, 450, done)
    }

    private fun gesture(path: Path, millis: Long, done: (Boolean) -> Unit) {
        val start = RectF().also { path.computeBounds(it, true) }
        val covered = panel?.covers(start) == true
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, millis)).build()
        // The floating control must not catch a tap meant for the app below.
        if (covered) panel?.setTouchable(false)
        var finished = false
        fun finish(ok: Boolean) {
            if (finished) return
            finished = true
            if (covered) panel?.setTouchable(true)
            done(ok)
        }
        val handler = Handler(Looper.getMainLooper())
        // Android never calls back when screen control is turned off meanwhile.
        handler.postDelayed({ finish(false) }, millis + 3000)
        // The window manager needs a moment to let touches through.
        handler.postDelayed({
            val accepted = dispatchGesture(gesture, object : GestureResultCallback() {
                override fun onCompleted(description: GestureDescription?) = finish(true)
                override fun onCancelled(description: GestureDescription?) = finish(false)
            }, null)
            if (!accepted) finish(false)
        }, if (covered) 200 else 0)
    }

    fun scroll(direction: String): Boolean {
        val vertical = direction == "up" || direction == "down"
        val found = mutableListOf<AccessibilityNodeInfo>()
        fun walk(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 60) return
            if (node.isScrollable && node.isVisibleToUser) found += node
            for (i in 0 until node.childCount) walk(node.getChild(i), depth + 1)
        }
        walk(root(), 0)
        fun bounds(node: AccessibilityNodeInfo) = Rect().also(node::getBoundsInScreen)
        val action = when (direction) {
            "up" -> AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_UP
            "left" -> AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_LEFT
            "right" -> AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_RIGHT
            else -> AccessibilityNodeInfo.AccessibilityAction.ACTION_SCROLL_DOWN
        }
        // The biggest list that runs the right way, not a row of chips.
        val list = found.filter { node ->
            node.actionList.contains(action) ||
                bounds(node).let { if (vertical) it.height() >= it.width() / 3 else it.width() >= it.height() }
        }.maxByOrNull { bounds(it).let { area -> area.width().toLong() * area.height() } } ?: return false
        if (list.actionList.contains(action)) return list.performAction(action.id)
        return list.performAction(
            if (direction == "down" || direction == "right") AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
            else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
        )
    }

    fun type(text: String): Boolean {
        val root = root() ?: return false
        val field = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.takeIf { it.isEditable }
            ?: firstField(root) ?: return false
        if (isSecret(field)) return false
        field.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        return field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        })
    }

    private fun firstField(node: AccessibilityNodeInfo?, depth: Int = 0): AccessibilityNodeInfo? {
        if (node == null || depth > 60) return null
        if (node.isEditable && node.isVisibleToUser && node.isEnabled) return node
        for (i in 0 until node.childCount) {
            firstField(node.getChild(i), depth + 1)?.let { return it }
        }
        return null
    }

    fun key(name: String): Boolean = when (name) {
        "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
        "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
        "enter" -> Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            root()?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.performAction(
                AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id
            ) == true
        else -> false
    }

    /** A Base64 PNG, or null below Android 11 and on protected screens. */
    fun screenshot(done: (String?) -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return done(null)
        takeScreenshot(Display.DEFAULT_DISPLAY, mainExecutor, object : TakeScreenshotCallback {
            override fun onSuccess(result: ScreenshotResult) {
                val image = result.hardwareBuffer.use { buffer ->
                    Bitmap.wrapHardwareBuffer(buffer, result.colorSpace)
                        ?.copy(Bitmap.Config.ARGB_8888, false)
                } ?: return done(null)
                val bytes = ByteArrayOutputStream()
                image.compress(Bitmap.CompressFormat.PNG, 100, bytes)
                image.recycle()
                done(Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP))
            }

            override fun onFailure(errorCode: Int) = done(null)
        })
    }

    /** Updates the floating control; null removes it. */
    fun show(status: Map<*, *>?) {
        if (status == null) {
            panel?.remove()
            panel = null
        } else {
            (panel ?: Panel().also { panel = it }).update(status)
        }
    }

    /** Shows the running task over other apps, with Pause, Stop and questions. */
    private inner class Panel {
        private val density = resources.displayMetrics.density
        private fun dp(value: Int) = (value * density).toInt()
        private val manager = getSystemService(WINDOW_SERVICE) as WindowManager
        private val goal = text(13f, Color.WHITE, 1)
        private val status = text(12f, 0xFFB8B8BE.toInt(), 2)
        private val first = button()
        private val second = button()
        private val stop = button()
        private val layout = WindowManager.LayoutParams(
            minOf(dp(320), resources.displayMetrics.widthPixels - dp(24)),
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            y = dp(40)
        }
        private val view = LinearLayout(this@PhoneAgentService).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(10), dp(8), dp(4))
            background = GradientDrawable().apply {
                setColor(0xF01C1C1F.toInt())
                cornerRadius = dp(18).toFloat()
            }
            addView(goal)
            addView(status)
            addView(LinearLayout(context).apply {
                gravity = Gravity.END
                addView(first)
                addView(second)
                addView(stop)
            })
        }

        init {
            stop.text = getString(R.string.phone_agent_stop)
            stop.setTextColor(0xFFFF6961.toInt())
            stop.setOnClickListener { onCommand?.invoke("stop") }
            drag()
            manager.addView(view, layout)
        }

        private fun text(size: Float, color: Int, lines: Int) =
            TextView(this@PhoneAgentService).apply {
                textSize = size
                setTextColor(color)
                maxLines = lines
                ellipsize = TextUtils.TruncateAt.END
            }

        private fun button() = Button(
            this@PhoneAgentService, null, android.R.attr.borderlessButtonStyle
        ).apply {
            isAllCaps = false
            textSize = 14f
            minWidth = dp(64)
            minimumWidth = dp(64)
            minHeight = dp(48)
            setTextColor(ColorStateList.valueOf(0xFF6CB2FF.toInt()))
        }

        fun update(values: Map<*, *>) {
            val question = values["question"] as String?
            goal.text = if (question == null) values["goal"] as String
                else getString(R.string.phone_agent_question)
            status.text = question ?: values["status"] as String
            status.maxLines = if (question == null) 2 else 5
            fun set(button: Button, label: Int, command: String) {
                button.text = getString(label)
                button.setOnClickListener { onCommand?.invoke(command) }
            }
            if (question != null) {
                second.visibility = View.VISIBLE
                set(first, R.string.phone_agent_deny, "deny")
                set(second, R.string.phone_agent_allow, "allow")
            } else {
                second.visibility = View.GONE
                if (values["paused"] == true) set(first, R.string.phone_agent_resume, "resume")
                else set(first, R.string.phone_agent_pause, "pause")
            }
        }

        fun covers(area: RectF): Boolean {
            val corner = IntArray(2).also(view::getLocationOnScreen)
            val x = corner[0].toFloat()
            val y = corner[1].toFloat()
            return area.left <= x + view.width && area.right >= x &&
                area.top <= y + view.height && area.bottom >= y
        }

        fun setTouchable(touchable: Boolean) {
            val flag = WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            layout.flags = if (touchable) layout.flags and flag.inv() else layout.flags or flag
            if (view.isAttachedToWindow) manager.updateViewLayout(view, layout)
        }

        /** The control can be moved off whatever it covers. */
        private fun drag() {
            var startX = 0f
            var startY = 0f
            var originX = 0
            var originY = 0
            val slop = ViewConfiguration.get(this@PhoneAgentService).scaledTouchSlop
            view.setOnTouchListener { _, event ->
                when (event.action) {
                    MotionEvent.ACTION_DOWN -> {
                        startX = event.rawX
                        startY = event.rawY
                        originX = layout.x
                        originY = layout.y
                    }
                    MotionEvent.ACTION_MOVE -> {
                        val dx = (event.rawX - startX).toInt()
                        val dy = (event.rawY - startY).toInt()
                        if (abs(dx) > slop || abs(dy) > slop) {
                            layout.x = originX + dx
                            layout.y = (originY + dy).coerceAtLeast(0)
                            manager.updateViewLayout(view, layout)
                        }
                    }
                }
                true
            }
        }

        fun remove() {
            if (view.isAttachedToWindow) manager.removeView(view)
        }
    }
}
