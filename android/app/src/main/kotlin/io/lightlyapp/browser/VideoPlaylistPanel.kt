package io.lightlyapp.browser

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.BaseAdapter
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.TextView
import kotlin.math.roundToInt

internal class VideoPlaylistPanel(
    private val activity: Activity,
    private val accent: Int,
    private val live: Boolean = false,
    select: (Int) -> Unit,
    changeMode: (Int) -> Unit,
    close: () -> Unit,
) : FrameLayout(activity) {
    private var names = emptyList<String>()
    private var current = -1
    private val modeNames = if (live) emptyList() else
        listOf(activity.getString(R.string.play_in_order), activity.getString(R.string.repeat), activity.getString(R.string.shuffle))
    private val modeControls = modeNames.mapIndexed { index, name ->
        label(name, 13f).apply {
            gravity = Gravity.CENTER
            isFocusable = true
            setOnClickListener { changeMode(index) }
        }
    }
    private val status = label(activity.getString(R.string.reading_the_video_folder), 14f).apply { gravity = Gravity.CENTER }
    private val list = ListView(activity).apply {
        divider = null
        setPadding(0, dp(4), 0, dp(8))
        clipToPadding = false
        setOnItemClickListener { _, _, position, _ -> select(position) }
        adapter = object : BaseAdapter() {
            override fun getCount(): Int = names.size
            override fun getItem(position: Int): String = names[position]
            override fun getItemId(position: Int): Long = position.toLong()
            override fun getView(position: Int, recycled: View?, parent: ViewGroup): View {
                val row = recycled as? TextView ?: label("", 15f).apply {
                    gravity = Gravity.CENTER_VERTICAL
                    minHeight = dp(52)
                    setPadding(dp(16), dp(8), dp(16), dp(8))
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                }
                val selected = position == current
                row.text = names[position]
                    row.contentDescription = if (selected) activity.getString(
                        if (live) R.string.current_tv_channel else R.string.current_playlist_video, names[position],
                    ) else null
                row.isSelected = selected
                row.setTextColor(if (selected) accent else Color.WHITE)
                row.setBackgroundColor(if (selected) Color.argb(38, 105, 224, 199) else Color.TRANSPARENT)
                return row
            }
        }
    }
    private val body = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        isClickable = true
        setBackgroundColor(Color.rgb(24, 26, 28))
        addView(LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), 0, dp(4), 0)
            addView(label(activity.getString(if (live) R.string.tv_channels else R.string.playlist), 18f).apply {
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            }, LinearLayout.LayoutParams(0, -2, 1f))
            addView(label(activity.getString(R.string.close), 14f).apply {
                gravity = Gravity.CENTER
                contentDescription = activity.getString(R.string.close_playlist)
                isFocusable = true
                setOnClickListener { close() }
            }, LinearLayout.LayoutParams(dp(56), dp(48)))
        }, LinearLayout.LayoutParams(-1, dp(52)))
        if (!live) {
            addView(LinearLayout(activity).apply {
                setPadding(dp(8), 0, dp(8), dp(4))
                modeControls.forEach { addView(it, LinearLayout.LayoutParams(0, dp(44), 1f)) }
            }, LinearLayout.LayoutParams(-1, -2))
        }
        addView(FrameLayout(activity).apply {
            addView(list, FrameLayout.LayoutParams(-1, -1))
            addView(status, FrameLayout.LayoutParams(-1, -1))
        }, LinearLayout.LayoutParams(-1, 0, 1f))
    }

    init {
        visibility = GONE
        setBackgroundColor(Color.argb(92, 0, 0, 0))
        setOnClickListener { close() }
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        addView(body, LayoutParams(-1, -1))
        modeControls.forEach { it.isEnabled = false }
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val height = MeasureSpec.getSize(heightMeasureSpec)
        val landscape = width > height
        val parameters = body.layoutParams as LayoutParams
        parameters.width = if (landscape) minOf(width, dp(320)) else -1
        parameters.height = if (landscape) -1 else (height * .56f).roundToInt()
        parameters.gravity = if (landscape) Gravity.END else Gravity.BOTTOM
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
    }

    fun update(items: List<String>?, selected: Int, mode: Int) {
        if (items != null) names = items
        val selectionChanged = current != selected || items != null
        current = selected
        modeControls.forEachIndexed { index, control ->
            control.isEnabled = names.isNotEmpty()
            control.isSelected = index == mode
            control.setTextColor(if (index == mode) accent else Color.LTGRAY)
        }
        status.text = activity.getString(R.string.no_playable_videos_in_this_folder)
        status.visibility = if (names.isEmpty()) VISIBLE else GONE
        (list.adapter as BaseAdapter).notifyDataSetChanged()
        if (selectionChanged && current in names.indices) list.setSelection(current)
    }

    private fun label(value: String, size: Float) = TextView(activity).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
}
