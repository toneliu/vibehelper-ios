package __VIBEHELPER_PACKAGE__

import android.annotation.SuppressLint
import android.app.Activity
import android.app.ActivityManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.net.http.SslCertificate
import android.net.http.SslError
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.PopupMenu
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import org.json.JSONObject
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * In-process registry linking MainActivity (Flutter UI) with independent OS
 * task-card MiniAppActivity windows.
 */
object MiniAppWindowRegistry {
    private val windows = ConcurrentHashMap<String, WeakReference<MiniAppActivity>>()
    private val metadata = ConcurrentHashMap<String, MutableMap<String, Any?>>()

    @Volatile
    var eventSink: ((String, Map<String, Any?>) -> Unit)? = null

    fun openOrFocus(context: Context, args: Map<String, Any?>): Boolean {
        val appId = (args["appId"] as? String)?.trim().orEmpty()
        val launchUrl = (args["launchUrl"] as? String)?.trim().orEmpty()
        if (appId.isEmpty() || launchUrl.isEmpty()) return false

        val meta = metadata.getOrPut(appId) { HashMap() }
        meta["appId"] = appId
        meta["title"] = (args["title"] as? String)?.trim().orEmpty().ifEmpty { appId }
        meta["subtitle"] = (args["subtitle"] as? String)?.trim().orEmpty()
        meta["kind"] = (args["kind"] as? String)?.trim().orEmpty().ifEmpty { "port" }
        meta["port"] = (args["port"] as? Number)?.toInt() ?: 0
        meta["launchUrl"] = launchUrl
        meta["hostHttpBase"] = (args["hostHttpBase"] as? String)?.trim().orEmpty()
        meta["hostToken"] = (args["hostToken"] as? String)?.trim().orEmpty()
        meta["tlsCertSha256"] = (args["tlsCertSha256"] as? String)?.trim().orEmpty()
        meta["bridgeEnabled"] = (args["bridgeEnabled"] as? Boolean) ?: false
        meta["tintColor"] = (args["tintColor"] as? String)?.trim().orEmpty().ifEmpty { "#4F7CFF" }
        meta["pinned"] = (args["pinned"] as? Boolean) ?: false
        meta["isDark"] = (args["isDark"] as? Boolean) ?: false

        val intent = Intent(context, MiniAppActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            data = Uri.parse("vibehelper://miniapp/${Uri.encode(appId)}")
            addFlags(Intent.FLAG_ACTIVITY_NEW_DOCUMENT)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra("appId", appId)
            putExtra("title", meta["title"] as String)
            putExtra("subtitle", meta["subtitle"] as String)
            putExtra("kind", meta["kind"] as String)
            putExtra("port", meta["port"] as Int)
            putExtra("launchUrl", launchUrl)
            putExtra("hostHttpBase", meta["hostHttpBase"] as String)
            putExtra("hostToken", meta["hostToken"] as String)
            putExtra("tlsCertSha256", meta["tlsCertSha256"] as String)
            putExtra("bridgeEnabled", meta["bridgeEnabled"] as Boolean)
            putExtra("tintColor", meta["tintColor"] as String)
            putExtra("pinned", meta["pinned"] as Boolean)
            putExtra("isDark", meta["isDark"] as Boolean)
            putExtra("forceReload", (args["forceReload"] as? Boolean) ?: false)
        }
        context.startActivity(intent)
        return true
    }

    fun focus(appId: String): Boolean {
        val act = windows[appId]?.get()
        if (act != null && !act.isFinishing && !act.isDestroyed) {
            val saved = metadata[appId]
            if (saved != null) {
                return openOrFocus(act.applicationContext, saved + mapOf("forceReload" to false))
            }
        }
        return false
    }

    fun close(appId: String): Boolean {
        val act = windows[appId]?.get()
        if (act != null && !act.isFinishing && !act.isDestroyed) {
            act.runOnUiThread { act.closeAndRemoveTask() }
            return true
        }
        windows.remove(appId)
        metadata.remove(appId)
        return false
    }

    fun reload(appId: String): Boolean {
        val act = windows[appId]?.get() ?: return false
        if (act.isFinishing || act.isDestroyed) return false
        act.runOnUiThread { act.triggerReload() }
        return true
    }

    fun listRunning(): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        for ((id, ref) in windows.entries) {
            val act = ref.get()
            if (act == null || act.isFinishing || act.isDestroyed) {
                windows.remove(id)
                continue
            }
            val meta = metadata[id]
            out.add(
                mapOf(
                    "appId" to id,
                    "title" to (act.currentDisplayTitle()),
                    "currentUrl" to act.currentPageUrl,
                    "kind" to ((meta?.get("kind") as? String) ?: "port"),
                    "port" to ((meta?.get("port") as? Int) ?: 0),
                )
            )
        }
        return out
    }

    fun resolveBridge(appId: String, reqId: String, ok: Boolean, dataJson: String?, error: String?) {
        val act = windows[appId]?.get() ?: return
        if (act.isFinishing || act.isDestroyed) return
        val jsCall =
            "window.__vhBridgeResolve&&window.__vhBridgeResolve(${JSONObject.quote(reqId)},$ok,${dataJson ?: "null"},${if (error != null) JSONObject.quote(error) else "null"});"
        act.runOnUiThread {
            act.evaluateJs(jsCall)
        }
    }

    internal fun register(appId: String, act: MiniAppActivity) {
        windows[appId] = WeakReference(act)
    }

    internal fun unregister(appId: String, act: MiniAppActivity) {
        val existing = windows[appId]?.get()
        if (existing == null || existing === act) {
            windows.remove(appId)
            metadata.remove(appId)
        }
        emit("onWindowClosed", mapOf("appId" to appId))
    }

    internal fun emit(event: String, payload: Map<String, Any?>) {
        eventSink?.invoke(event, payload)
    }
}

/**
 * Pure-SDK FrameLayout implementing touch-based Pull-to-Refresh for Android WebView
 * without extra Gradle/AndroidX dependencies.
 */
class MiniAppPullRefreshLayout(
    context: Context,
    private val webView: WebView,
    private val accentColor: Int,
    private val isDark: Boolean,
    private val onRefresh: () -> Unit,
) : FrameLayout(context) {

    @Volatile
    var innerScrollAtTop: Boolean = true

    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val triggerDistPx = dp(72).toFloat()
    private val maxPullPx = dp(112).toFloat()

    private val pillContainer: LinearLayout
    private val spinner: ProgressBar
    private val labelView: TextView

    private var tracking = false
    private var dragging = false
    private var refreshing = false
    private var downX = 0f
    private var downY = 0f
    private var currentPull = 0f

    init {
        addView(
            webView,
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT)
        )

        pillContainer = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(6), dp(14), dp(6))
            background = GradientDrawable().apply {
                cornerRadius = dp(999).toFloat()
                setColor(if (isDark) Color.parseColor("#1E293B") else Color.WHITE)
                setStroke(dp(1), if (isDark) Color.parseColor("#334155") else Color.parseColor("#E2E8F0"))
            }
            elevation = dp(4).toFloat()
            visibility = View.GONE
        }

        spinner = ProgressBar(context).apply {
            isIndeterminate = true
            layoutParams = LinearLayout.LayoutParams(dp(16), dp(16)).apply {
                marginEnd = dp(8)
            }
        }
        labelView = TextView(context).apply {
            text = "下拉刷新"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setTextColor(if (isDark) Color.parseColor("#E2E8F0") else Color.parseColor("#334155"))
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        pillContainer.addView(spinner)
        pillContainer.addView(labelView)

        val pillLp = LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            topMargin = dp(10)
        }
        addView(pillContainer, pillLp)
    }

    fun setRefreshing(active: Boolean) {
        refreshing = active
        if (!active) {
            dragging = false
            currentPull = 0f
            webView.animate().translationY(0f).setDuration(180).start()
            pillContainer.visibility = View.GONE
        } else {
            pillContainer.visibility = View.VISIBLE
            spinner.visibility = View.VISIBLE
            labelView.text = "刷新中..."
            pillContainer.translationY = 0f
        }
    }

    private fun canStartPull(): Boolean {
        return !refreshing && innerScrollAtTop && webView.scrollY <= 0 && !webView.canScrollVertically(-1)
    }

    override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = ev.x
                downY = ev.y
                tracking = canStartPull()
                dragging = false
            }
            MotionEvent.ACTION_MOVE -> {
                if (!tracking || refreshing) return false
                val dy = ev.y - downY
                val dx = ev.x - downX
                if (dy > touchSlop && dy > abs(dx) * 1.4f && canStartPull()) {
                    dragging = true
                    return true
                }
                if (abs(dx) > touchSlop && abs(dx) > abs(dy)) {
                    tracking = false
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                tracking = false
                dragging = false
            }
        }
        return dragging
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!dragging) return super.onTouchEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE -> {
                val rawDy = (event.y - downY).coerceAtLeast(0f)
                currentPull = min(maxPullPx, rawDy * 0.52f)
                webView.translationY = currentPull
                pillContainer.visibility = View.VISIBLE
                spinner.visibility = if (currentPull >= triggerDistPx) View.VISIBLE else View.GONE
                labelView.text = if (currentPull >= triggerDistPx) "松开刷新" else "下拉刷新"
                pillContainer.translationY = (currentPull - dp(38)).coerceAtLeast(0f) * 0.3f
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val shouldTrigger = event.actionMasked == MotionEvent.ACTION_UP && currentPull >= triggerDistPx
                dragging = false
                tracking = false
                if (shouldTrigger) {
                    refreshing = true
                    webView.animate().translationY(dp(44).toFloat()).setDuration(140).start()
                    spinner.visibility = View.VISIBLE
                    labelView.text = "刷新中..."
                    labelView.setTextColor(accentColor)
                    onRefresh()
                } else {
                    currentPull = 0f
                    webView.animate().translationY(0f).setDuration(180).start()
                    pillContainer.visibility = View.GONE
                }
                return true
            }
        }
        return super.onTouchEvent(event)
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).roundToInt()
}

/**
 * Independent OS window Activity hosting one Mini-App instance with WeChat-style
 * capsule bar, Recents task card label, split-screen/freeform support, and pull-to-refresh.
 */
class MiniAppActivity : Activity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var webView: WebView
    private lateinit var refreshLayout: MiniAppPullRefreshLayout
    private lateinit var progressBar: ProgressBar
    private lateinit var titleView: TextView
    private lateinit var subtitleView: TextView
    private lateinit var backBtn: TextView
    private lateinit var errorBanner: LinearLayout
    private lateinit var errorText: TextView

    private var appId: String = ""
    private var appTitle: String = "小程序"
    private var appSubtitle: String = ""
    private var appKind: String = "port"
    private var appPort: Int = 0
    private var launchUrl: String = ""
    private var hostHttpBase: String = ""
    private var hostToken: String = ""
    private var tlsCertSha256: String = ""
    private var bridgeEnabled: Boolean = false
    private var tintColorInt: Int = Color.parseColor("#4F7CFF")
    private var pinned: Boolean = false
    private var isDark: Boolean = false

    @Volatile
    var currentPageUrl: String = ""
    private var pageTitle: String = ""
    private var refreshTimeoutRunnable: Runnable? = null
    private var backCallback: Any? = null

    fun currentDisplayTitle(): String = pageTitle.ifBlank { appTitle }

    fun evaluateJs(script: String) {
        if (::webView.isInitialized) {
            webView.evaluateJavascript(script, null)
        }
    }

    fun triggerReload() {
        if (!::webView.isInitialized) return
        hideErrorBanner()
        refreshLayout.setRefreshing(true)
        scheduleRefreshSafetyTimeout()
        val reauth = buildReauthReloadUrl()
        if (reauth != null) {
            currentPageUrl = reauth
            webView.loadUrl(reauth)
        } else {
            webView.reload()
        }
    }

    fun closeAndRemoveTask() {
        MiniAppWindowRegistry.unregister(appId, this)
        finishAndRemoveTask()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        readIntentExtras(intent)
        MiniAppWindowRegistry.register(appId, this)

        buildUi()
        applyTaskDescription(appTitle)
        registerBackNavigation()

        if (launchUrl.isNotEmpty()) {
            currentPageUrl = launchUrl
            webView.loadUrl(launchUrl)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val prevLaunch = launchUrl
        readIntentExtras(intent)
        MiniAppWindowRegistry.register(appId, this)
        updateHeaderLabels()
        applyTaskDescription(currentDisplayTitle())
        val force = intent.getBooleanExtra("forceReload", false)
        if (force || (launchUrl.isNotEmpty() && launchUrl != prevLaunch)) {
            currentPageUrl = launchUrl
            webView.loadUrl(launchUrl)
        }
    }

    override fun onDestroy() {
        refreshTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val cb = backCallback as? OnBackInvokedCallback
            if (cb != null) {
                try {
                    onBackInvokedDispatcher.unregisterOnBackInvokedCallback(cb)
                } catch (_: Throwable) {}
            }
        }
        if (isFinishing) {
            MiniAppWindowRegistry.unregister(appId, this)
        }
        if (::webView.isInitialized) {
            webView.stopLoading()
            webView.destroy()
        }
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (!handleBackNavigation()) {
            @Suppress("DEPRECATION")
            super.onBackPressed()
        }
    }

    private fun handleBackNavigation(): Boolean {
        if (::webView.isInitialized && webView.canGoBack()) {
            webView.goBack()
            return true
        }
        moveTaskToBack(true)
        return true
    }

    private fun registerBackNavigation() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val cb = OnBackInvokedCallback { handleBackNavigation() }
            backCallback = cb
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                cb
            )
        }
    }

    private fun readIntentExtras(src: Intent?) {
        if (src == null) return
        appId = src.getStringExtra("appId")?.trim().orEmpty().ifEmpty { appId.ifEmpty { "miniapp" } }
        appTitle = src.getStringExtra("title")?.trim().orEmpty().ifEmpty { "小程序" }
        appSubtitle = src.getStringExtra("subtitle")?.trim().orEmpty()
        appKind = src.getStringExtra("kind")?.trim().orEmpty().ifEmpty { "port" }
        appPort = src.getIntExtra("port", 0)
        launchUrl = src.getStringExtra("launchUrl")?.trim().orEmpty()
        hostHttpBase = src.getStringExtra("hostHttpBase")?.trim().orEmpty()
        hostToken = src.getStringExtra("hostToken")?.trim().orEmpty()
        tlsCertSha256 = src.getStringExtra("tlsCertSha256")?.trim().orEmpty()
        bridgeEnabled = src.getBooleanExtra("bridgeEnabled", false)
        pinned = src.getBooleanExtra("pinned", false)
        isDark = src.getBooleanExtra("isDark", false)
        val rawColor = src.getStringExtra("tintColor")?.trim().orEmpty()
        tintColorInt = try {
            if (rawColor.isNotEmpty()) Color.parseColor(rawColor) else Color.parseColor("#4F7CFF")
        } catch (_: Throwable) {
            Color.parseColor("#4F7CFF")
        }
    }

    private fun applyTaskDescription(label: String) {
        val primaryBg = if (isDark) Color.parseColor("#0F172A") else Color.WHITE
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                setTaskDescription(
                    ActivityManager.TaskDescription.Builder()
                        .setLabel(label)
                        .setPrimaryColor(primaryBg)
                        .build()
                )
            } else {
                @Suppress("DEPRECATION")
                setTaskDescription(ActivityManager.TaskDescription(label, null, primaryBg))
            }
        } catch (_: Throwable) {}
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildUi() {
        val bgColor = if (isDark) Color.parseColor("#0B0F19") else Color.parseColor("#F5F6FA")
        val panelColor = if (isDark) Color.parseColor("#131A2A") else Color.WHITE
        val borderColor = if (isDark) Color.parseColor("#243049") else Color.parseColor("#E5E7EB")
        val textColor = if (isDark) Color.parseColor("#F8FAFC") else Color.parseColor("#18181B")
        val mutedColor = if (isDark) Color.parseColor("#94A3B8") else Color.parseColor("#71717A")

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(bgColor)
        }
        root.setOnApplyWindowInsetsListener { v, insets ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val sys = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                v.setPadding(sys.left, sys.top, sys.right, sys.bottom)
            } else {
                @Suppress("DEPRECATION")
                v.setPadding(
                    insets.systemWindowInsetLeft,
                    insets.systemWindowInsetTop,
                    insets.systemWindowInsetRight,
                    insets.systemWindowInsetBottom
                )
            }
            insets
        }

        // Top WeChat-style Chrome Bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(panelColor)
            setPadding(dp(8), dp(4), dp(10), dp(4))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(48)
            )
        }

        backBtn = TextView(this).apply {
            text = "‹"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
            setTextColor(textColor)
            setPadding(dp(8), 0, dp(8), dp(2))
            visibility = View.GONE
            setOnClickListener {
                if (::webView.isInitialized && webView.canGoBack()) {
                    webView.goBack()
                }
            }
        }
        topBar.addView(backBtn)

        val homeBtn = TextView(this).apply {
            text = "⌄"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setTextColor(mutedColor)
            setPadding(dp(8), 0, dp(10), dp(2))
            contentDescription = "切回 VibeHelper"
            setOnClickListener { returnToMainApp() }
        }
        topBar.addView(homeBtn)

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                0,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                1f
            ).apply {
                marginEnd = dp(8)
            }
        }
        titleView = TextView(this).apply {
            text = appTitle
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            setTextColor(textColor)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        subtitleView = TextView(this).apply {
            text = appSubtitle.ifEmpty { if (appKind == "port") "端口 :$appPort" else "" }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setTextColor(mutedColor)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        titleCol.addView(titleView)
        titleCol.addView(subtitleView)
        topBar.addView(titleCol)

        // WeChat Capsule: [ ··· | ○ ]
        val capsule = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(30)
            )
            background = GradientDrawable().apply {
                cornerRadius = dp(15).toFloat()
                setColor(if (isDark) Color.parseColor("#1E293B") else Color.parseColor("#F0F2F7"))
                setStroke(dp(1), borderColor)
            }
        }
        val menuBtn = TextView(this).apply {
            text = "•••"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            setTextColor(textColor)
            setPadding(dp(12), dp(4), dp(10), dp(4))
            setOnClickListener { showCapsuleMenu(this) }
        }
        val divider = View(this).apply {
            setBackgroundColor(borderColor)
            layoutParams = LinearLayout.LayoutParams(dp(1), dp(15))
        }
        val closeBtn = TextView(this).apply {
            text = "◎"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(textColor)
            setPadding(dp(10), dp(4), dp(12), dp(4))
            setOnClickListener { closeAndRemoveTask() }
        }
        capsule.addView(menuBtn)
        capsule.addView(divider)
        capsule.addView(closeBtn)
        topBar.addView(capsule)
        root.addView(topBar)

        root.addView(View(this).apply {
            setBackgroundColor(borderColor)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(1)
            )
        })

        progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            progress = 0
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(2)
            )
        }
        root.addView(progressBar)

        errorBanner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#22DC2626"))
            setPadding(dp(12), dp(7), dp(12), dp(7))
            visibility = View.GONE
        }
        errorText = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setTextColor(Color.parseColor("#DC2626"))
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                0,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                1f
            )
        }
        val retryBtn = TextView(this).apply {
            text = "重试"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            setTextColor(tintColorInt)
            setPadding(dp(10), dp(4), dp(4), dp(4))
            setOnClickListener { triggerReload() }
        }
        errorBanner.addView(errorText)
        errorBanner.addView(retryBtn)
        root.addView(errorBanner)

        webView = WebView(this).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.databaseEnabled = true
            settings.mediaPlaybackRequiresUserGesture = false
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            settings.allowFileAccess = false
            settings.useWideViewPort = true
            settings.loadWithOverviewMode = true
            settings.setSupportZoom(true)
            settings.builtInZoomControls = true
            settings.displayZoomControls = false
            CookieManager.getInstance().setAcceptCookie(true)
            CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)
        }

        refreshLayout = MiniAppPullRefreshLayout(
            context = this,
            webView = webView,
            accentColor = tintColorInt,
            isDark = isDark,
            onRefresh = { triggerReload() },
        ).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f
            )
        }
        root.addView(refreshLayout)

        webView.addJavascriptInterface(NativePullBridge(refreshLayout), "VibePullChannel")
        webView.addJavascriptInterface(NativeVibeBridge(), "VibeBridgeChannel")

        webView.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView?, newProgress: Int) {
                if (newProgress in 1..99) {
                    progressBar.visibility = View.VISIBLE
                    progressBar.progress = newProgress
                } else {
                    progressBar.visibility = View.GONE
                }
            }

            override fun onReceivedTitle(view: WebView?, title: String?) {
                val cleaned = title?.trim().orEmpty()
                if (cleaned.isNotEmpty() && cleaned != pageTitle) {
                    pageTitle = cleaned
                    titleView.text = cleaned
                    applyTaskDescription(cleaned)
                    MiniAppWindowRegistry.emit(
                        "onWindowTitleChanged",
                        mapOf("appId" to appId, "title" to cleaned)
                    )
                }
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val rawUrl = request?.url?.toString() ?: return false
                val rewritten = rewriteLoopbackUrl(rawUrl)
                if (rewritten != null) {
                    currentPageUrl = rewritten
                    view?.loadUrl(rewritten)
                    return true
                }
                return false
            }

            override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
                if (!url.isNullOrEmpty()) currentPageUrl = url
                hideErrorBanner()
                updateNavButtons()
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                if (!url.isNullOrEmpty()) currentPageUrl = url
                finishRefreshingUi()
                updateNavButtons()
                injectNestedScrollTracker()
                if (isTrustedBridgeUrl(currentPageUrl)) {
                    injectVibeBridgeClient()
                }
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?
            ) {
                if (request?.isForMainFrame == true) {
                    finishRefreshingUi()
                    val msg = error?.description?.toString()?.takeIf { it.isNotEmpty() } ?: "页面加载失败"
                    showErrorBanner(msg)
                }
            }

            @SuppressLint("WebViewClientOnReceivedSslError")
            override fun onReceivedSslError(view: WebView?, handler: SslErrorHandler?, error: SslError?) {
                if (handler == null) return
                if (isSslAllowedForHost(error)) {
                    handler.proceed()
                } else {
                    handler.cancel()
                    finishRefreshingUi()
                    showErrorBanner("HTTPS 证书校验未通过，已阻止不安全连接")
                }
            }
        }

        setContentView(root)
    }

    private fun updateHeaderLabels() {
        titleView.text = currentDisplayTitle()
        subtitleView.text = appSubtitle.ifEmpty { if (appKind == "port") "端口 :$appPort" else "" }
    }

    private fun updateNavButtons() {
        backBtn.visibility = if (::webView.isInitialized && webView.canGoBack()) View.VISIBLE else View.GONE
    }

    private fun showErrorBanner(msg: String) {
        errorText.text = msg
        errorBanner.visibility = View.VISIBLE
    }

    private fun hideErrorBanner() {
        errorBanner.visibility = View.GONE
    }

    private fun scheduleRefreshSafetyTimeout() {
        refreshTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        val r = Runnable { finishRefreshingUi() }
        refreshTimeoutRunnable = r
        mainHandler.postDelayed(r, 6500L)
    }

    private fun finishRefreshingUi() {
        refreshTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        refreshTimeoutRunnable = null
        if (::refreshLayout.isInitialized) {
            refreshLayout.setRefreshing(false)
        }
    }

    private fun returnToMainApp() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
    }

    private fun showCapsuleMenu(anchor: View) {
        val menu = PopupMenu(this, anchor)
        menu.menu.add(0, 1, 0, "刷新页面")
        menu.menu.add(0, 2, 1, "切回 VibeHelper（保留多任务窗口）")
        if (!pinned) {
            menu.menu.add(0, 3, 2, "固定到小程序")
        }
        menu.menu.add(0, 4, 3, "复制链接")
        menu.menu.add(0, 5, 4, "系统浏览器打开")
        if (appKind == "port" && appPort > 0) {
            menu.menu.add(0, 6, 5, "发送 :$appPort 报错给 AI")
        }
        menu.menu.add(0, 7, 6, "关闭小程序窗口")

        menu.setOnMenuItemClickListener { item ->
            when (item.itemId) {
                1 -> triggerReload()
                2 -> returnToMainApp()
                3 -> {
                    pinned = true
                    MiniAppWindowRegistry.emit(
                        "onWindowAction",
                        mapOf(
                            "appId" to appId,
                            "action" to "pin",
                            "title" to currentDisplayTitle(),
                            "kind" to appKind,
                            "port" to appPort,
                            "url" to currentPageUrl.ifEmpty { launchUrl },
                        )
                    )
                    Toast.makeText(this, "已请求固定到小程序桌面", Toast.LENGTH_SHORT).show()
                }
                4 -> {
                    val target = currentPageUrl.ifEmpty { launchUrl }
                    val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("url", target))
                    Toast.makeText(this, "已复制链接", Toast.LENGTH_SHORT).show()
                }
                5 -> {
                    val target = currentPageUrl.ifEmpty { launchUrl }
                    if (target.isNotEmpty()) {
                        try {
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(target)))
                        } catch (_: Throwable) {}
                    }
                }
                6 -> {
                    MiniAppWindowRegistry.emit(
                        "onWindowAction",
                        mapOf("appId" to appId, "action" to "sendErrorsToAi", "port" to appPort)
                    )
                    Toast.makeText(this, "已发送 :$appPort 报错给 AI", Toast.LENGTH_SHORT).show()
                }
                7 -> closeAndRemoveTask()
            }
            true
        }
        menu.show()
    }

    private fun rewriteLoopbackUrl(rawUrl: String): String? {
        val uri = try { Uri.parse(rawUrl) } catch (_: Throwable) { return null }
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme != "http" && scheme != "https") return null
        val host = uri.host?.lowercase() ?: return null
        if (host !in setOf("127.0.0.1", "localhost", "0.0.0.0", "::1", "[::1]")) return null
        if (hostHttpBase.isEmpty()) return null
        val base = try { Uri.parse(hostHttpBase) } catch (_: Throwable) { return null }
        val targetPort = if (uri.port > 0) uri.port else if (scheme == "https") 443 else 80
        val basePort = if (base.port > 0) base.port else if (base.scheme == "https") 443 else 80
        if (base.host?.lowercase() == host && basePort == targetPort) return null

        val subPath = (uri.encodedPath ?: "/").let { if (it.startsWith("/")) it else "/$it" }
        val basePath = (base.encodedPath ?: "").trimEnd('/')
        val fullPath = "$basePath/api/dev-proxy/$targetPort$subPath"
        val b = base.buildUpon().encodedPath(fullPath)
        val rawQ = uri.encodedQuery
        val qp = StringBuilder()
        if (!rawQ.isNullOrEmpty()) qp.append(rawQ)
        if (hostToken.isNotEmpty() && (rawQ == null || !rawQ.contains("vh_token="))) {
            if (qp.isNotEmpty()) qp.append("&")
            qp.append("vh_token=").append(Uri.encode(hostToken))
        }
        b.encodedQuery(if (qp.isNotEmpty()) qp.toString() else null)
        return b.build().toString()
    }

    private fun buildReauthReloadUrl(): String? {
        if (appKind == "url" || hostHttpBase.isEmpty() || hostToken.isEmpty()) return null
        val target = currentPageUrl.ifEmpty { launchUrl }
        if (target.isEmpty()) return null
        val cur = try { Uri.parse(target) } catch (_: Throwable) { return null }
        val base = try { Uri.parse(hostHttpBase) } catch (_: Throwable) { return null }
        if (cur.scheme?.lowercase() != base.scheme?.lowercase()) return null
        if (cur.host?.lowercase() != base.host?.lowercase()) return null
        val curPort = if (cur.port > 0) cur.port else if (cur.scheme == "https") 443 else 80
        val basePort = if (base.port > 0) base.port else if (base.scheme == "https") 443 else 80
        if (curPort != basePort) return null
        val basePath = (base.encodedPath ?: "").trimEnd('/')
        val p = cur.path ?: ""
        if (!p.startsWith("$basePath/api/dev-proxy/") && !p.startsWith("$basePath/api/miniapps/static/")) {
            return null
        }
        if (!cur.getQueryParameter("vh_token").isNullOrEmpty()) return null
        return cur.buildUpon().appendQueryParameter("vh_token", hostToken).build().toString()
    }

    private fun isTrustedBridgeUrl(rawUrl: String): Boolean {
        if (!bridgeEnabled || appKind == "url" || hostHttpBase.isEmpty() || rawUrl.isEmpty()) return false
        val cur = try { Uri.parse(rawUrl) } catch (_: Throwable) { return false }
        val base = try { Uri.parse(hostHttpBase) } catch (_: Throwable) { return false }
        if (cur.scheme?.lowercase() != base.scheme?.lowercase()) return false
        if (cur.host?.lowercase() != base.host?.lowercase()) return false
        val curPort = if (cur.port > 0) cur.port else if (cur.scheme == "https") 443 else 80
        val basePort = if (base.port > 0) base.port else if (base.scheme == "https") 443 else 80
        if (curPort != basePort) return false
        val basePath = (base.encodedPath ?: "").trimEnd('/')
        val p = cur.path ?: ""
        return p.startsWith("$basePath/api/dev-proxy/") || p.startsWith("$basePath/api/miniapps/static/")
    }

    private fun isSslAllowedForHost(error: SslError?): Boolean {
        if (appKind == "url" || hostHttpBase.isEmpty() || error == null) return false
        val failingUrl = error.url ?: currentPageUrl
        val cur = try { Uri.parse(failingUrl) } catch (_: Throwable) { return false }
        val base = try { Uri.parse(hostHttpBase) } catch (_: Throwable) { return false }
        val curPort = if (cur.port > 0) cur.port else if (cur.scheme == "https") 443 else 80
        val basePort = if (base.port > 0) base.port else if (base.scheme == "https") 443 else 80
        if (cur.host?.lowercase() != base.host?.lowercase() || curPort != basePort) return false

        val normPinned = tlsCertSha256.replace(Regex("[^0-9a-fA-F]"), "").lowercase()
        if (normPinned.length == 64) {
            val encoded = extractCertDer(error.certificate) ?: return false
            val digest = MessageDigest.getInstance("SHA-256").digest(encoded)
            val hex = digest.joinToString("") { "%02x".format(it) }
            return hex == normPinned
        }
        return true
    }

    private fun extractCertDer(cert: SslCertificate?): ByteArray? {
        if (cert == null) return null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            return cert.x509Certificate?.encoded
        }
        val state = SslCertificate.saveState(cert) ?: return null
        return state.getByteArray("x509-certificate")
    }

    private fun injectNestedScrollTracker() {
        val js = """
(() => {
  if (window.__vhNativeScrollTracker) return;
  window.__vhNativeScrollTracker = true;
  document.addEventListener('touchstart', (e) => {
    try {
      let el = e.target;
      let atTop = (window.scrollY || document.documentElement.scrollTop || 0) <= 1;
      while (el && el !== document && el !== document.documentElement) {
        if (el.nodeType === 1 && el.scrollTop > 1 && el.scrollHeight > el.clientHeight + 2) {
          atTop = false;
          break;
        }
        el = el.parentNode;
      }
      if (window.VibePullChannel && typeof window.VibePullChannel.setAtTop === 'function') {
        window.VibePullChannel.setAtTop(atTop);
      }
    } catch (_) {}
  }, { capture: true, passive: true });
})();
""".trimIndent()
        webView.evaluateJavascript(js, null)
    }

    private fun injectVibeBridgeClient() {
        val infoJson = JSONObject(
            mapOf(
                "id" to appId,
                "name" to appTitle,
                "kind" to appKind,
                "port" to appPort,
                "bridgeVersion" to "1.0",
                "nativeWindow" to true,
            )
        ).toString()
        val js = """
(() => {
  if (window.VibeBridge && window.VibeBridge.__installed) return;
  const pending = new Map();
  let seq = 0;
  window.__vhBridgeResolve = (id, ok, data, error) => {
    const entry = pending.get(String(id));
    if (!entry) return;
    pending.delete(String(id));
    if (ok) entry.resolve(data);
    else entry.reject(new Error(error || 'VibeBridge error'));
  };
  function call(method, params) {
    return new Promise((resolve, reject) => {
      if (!window.VibeBridgeChannel || typeof window.VibeBridgeChannel.postMessage !== 'function') {
        reject(new Error('VibeBridgeChannel unavailable'));
        return;
      }
      const id = 'vhb_' + (++seq) + '_' + Date.now();
      pending.set(id, { resolve, reject });
      window.VibeBridgeChannel.postMessage(JSON.stringify({ id, method, params: params || {} }));
    });
  }
  window.VibeBridge = {
    __installed: true,
    info: $infoJson,
    call,
    getInfo: () => call('getInfo'),
    toast: (message, isError) => call('toast', { message: String(message || ''), isError: !!isError }),
    copyText: (text) => call('copyText', { text: String(text || '') }),
    minimize: () => call('minimize'),
    close: () => call('close'),
    readFile: (path) => call('readFile', { path: String(path || '') }),
    listDir: (path) => call('listDir', { path: String(path || '') }),
    writeFile: (path, text) => call('writeFile', { path: String(path || ''), text: String(text || '') }),
    sendToAi: (text, autoEnter) => call('sendToAi', { text: String(text || ''), autoEnter: !!autoEnter }),
    getProxyErrors: (port) => call('getProxyErrors', port != null ? { port } : {})
  };
})();
""".trimIndent()
        webView.evaluateJavascript(js, null)
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).roundToInt()

    private class NativePullBridge(private val layout: MiniAppPullRefreshLayout) {
        @JavascriptInterface
        fun setAtTop(atTop: Boolean) {
            layout.innerScrollAtTop = atTop
        }
    }

    private inner class NativeVibeBridge {
        @JavascriptInterface
        fun postMessage(rawJson: String?) {
            val raw = rawJson ?: return
            mainHandler.post {
                if (!isTrustedBridgeUrl(currentPageUrl)) {
                    try {
                        val obj = JSONObject(raw)
                        val reqId = obj.optString("id", "")
                        if (reqId.isNotEmpty()) {
                            MiniAppWindowRegistry.resolveBridge(appId, reqId, false, null, "Untrusted origin for VibeBridge")
                        }
                    } catch (_: Throwable) {}
                    return@post
                }
                try {
                    val obj = JSONObject(raw)
                    val reqId = obj.optString("id", "")
                    val method = obj.optString("method", "")
                    if (method == "minimize") {
                        returnToMainApp()
                        if (reqId.isNotEmpty()) {
                            MiniAppWindowRegistry.resolveBridge(appId, reqId, true, "{\"minimized\":true}", null)
                        }
                        return@post
                    }
                    if (method == "close") {
                        closeAndRemoveTask()
                        return@post
                    }
                } catch (_: Throwable) {}
                MiniAppWindowRegistry.emit(
                    "onBridgeRequest",
                    mapOf("appId" to appId, "currentUrl" to currentPageUrl, "rawJson" to raw)
                )
            }
        }
    }
}
