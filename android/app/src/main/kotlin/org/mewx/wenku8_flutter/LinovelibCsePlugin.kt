package org.mewx.wenku8_flutter

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import org.json.JSONObject

internal object LinovelibCseUrls {
    const val CX = "649de34f5e63448cb"
    private val novelPattern = Regex("""^/novel/(\d+)(?:/|\.html|$)""")

    fun build(query: String, page: Int = 1): String {
        val trimmed = query.trim()
        if (trimmed.isEmpty()) {
            return "https://cse.google.com/cse?cx=$CX#gsc.tab=0"
        }
        val encoded = Uri.encode(trimmed)
        val hash = if (page > 1) {
            "gsc.tab=0&gsc.q=$encoded&gsc.page=$page"
        } else {
            "gsc.tab=0&gsc.q=$encoded"
        }
        return "https://cse.google.com/cse?cx=$CX&q=$encoded#$hash"
    }

    fun extractWebsiteBookId(rawUrl: String?): Int? {
        if (rawUrl.isNullOrBlank()) return null
        val uri = runCatching { Uri.parse(rawUrl) }.getOrNull() ?: return null
        return extractFromUri(uri, depth = 0)
    }

    private fun extractFromUri(uri: Uri, depth: Int): Int? {
        val host = uri.host?.lowercase() ?: ""
        if (host == "linovelib.com" || host.endsWith(".linovelib.com")) {
            val path = uri.path ?: ""
            val match = novelPattern.find(path) ?: return null
            val id = match.groupValues[1].toIntOrNull() ?: return null
            if (id in 1..0x0fffffff) return id
            return null
        }
        if (depth >= 2) return null
        for (param in listOf("q", "url", "uddg")) {
            val nested = uri.getQueryParameter(param) ?: continue
            val nestedUri = runCatching { Uri.parse(nested) }.getOrNull() ?: continue
            val id = extractFromUri(nestedUri, depth + 1)
            if (id != null) return id
        }
        return null
    }
}

/** Runs Linovelib's official Google CSE page in an Android WebView and closes it once parsed. */
class LinovelibCsePlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val main = Handler(Looper.getMainLooper())
    private var activeFetch: FetchSession? = null
    private var pendingInteractive: MethodChannel.Result? = null

    private companion object {
        const val CHANNEL = "org.mewx.wenku8/linovelib_cse"
        const val REQUEST_INTERACTIVE = 8031
        const val FETCH_TIMEOUT_MS = 8500L
        const val POLL_INTERVAL_MS = 160L
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        detachActivity()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() = detachActivity()

    private fun detachActivity() {
        cancelActiveFetch(reason = "detached")
        pendingInteractive?.success(null)
        pendingInteractive = null
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error("NO_ACTIVITY", "Cse search requires an active Android activity", null)
            return
        }
        when (call.method) {
            "fetch" -> {
                val query = (call.argument<String>("query") ?: "").trim()
                val page = (call.argument<Int>("page") ?: 1).coerceAtLeast(1)
                if (query.isEmpty()) {
                    result.success(mapOf("status" to "ok", "items" to emptyList<Any>(), "hasMore" to false, "totalPages" to 0))
                    return
                }
                startFetch(activity, query, page, result)
            }
            "openInteractive" -> {
                if (pendingInteractive != null) {
                    result.error("busy", "官网搜索页面已打开", null)
                    return
                }
                val query = (call.argument<String>("query") ?: "").trim()
                pendingInteractive = result
                try {
                    val intent = Intent(activity, LinovelibCseActivity::class.java)
                        .putExtra(LinovelibCseActivity.EXTRA_QUERY, query)
                    @Suppress("DEPRECATION")
                    activity.startActivityForResult(intent, REQUEST_INTERACTIVE)
                } catch (_: Exception) {
                    pendingInteractive = null
                    result.error("open_failed", "无法打开官网搜索", null)
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_INTERACTIVE) return false
        val callback = pendingInteractive ?: return true
        pendingInteractive = null
        val bookId = if (resultCode == Activity.RESULT_OK) {
            data?.getIntExtra(LinovelibCseActivity.EXTRA_BOOK_ID, 0)?.takeIf { it > 0 }
        } else {
            null
        }
        callback.success(bookId)
        return true
    }

    private fun cancelActiveFetch(reason: String) {
        activeFetch?.finishCancelled(reason)
        activeFetch = null
    }

    private fun startFetch(
        activity: Activity,
        query: String,
        page: Int,
        result: MethodChannel.Result,
    ) {
        cancelActiveFetch(reason = "superseded")
        val root = activity.window?.decorView as? ViewGroup
        if (root == null) {
            result.error("no_window", "Window decor view unavailable", null)
            return
        }
        val session = FetchSession(activity, root, query, page, main) { finished, payload ->
            if (activeFetch === finished) activeFetch = null
            result.success(payload)
        }
        activeFetch = session
        session.start()
    }

    private inner class FetchSession(
        private val activity: Activity,
        private val root: ViewGroup,
        private val query: String,
        private val requestedPage: Int,
        private val main: Handler,
        private val onComplete: (FetchSession, Map<String, Any?>) -> Unit,
    ) {
        private var webView: WebView? = null
        private var done = false
        private val startMs = System.currentTimeMillis()
        private var pollingStarted = false

        private val timeoutTask = Runnable {
            complete(mapOf("status" to "timeout", "items" to emptyList<Any>(), "hasMore" to false, "totalPages" to 0))
        }

        private val pollTask = object : Runnable {
            override fun run() {
                if (done) return
                val view = webView ?: return
                val elapsed = System.currentTimeMillis() - startMs
                view.evaluateJavascript(extractScript(requestedPage, elapsed)) { raw ->
                    if (done) return@evaluateJavascript
                    val parsed = decodeJsResult(raw)
                    if (parsed == null) {
                        main.postDelayed(this, POLL_INTERVAL_MS)
                        return@evaluateJavascript
                    }
                    when (parsed.optString("status")) {
                        "ok" -> complete(jsonToPayload(parsed))
                        "challenge" -> complete(
                            mapOf(
                                "status" to "challenge",
                                "url" to parsed.optString("url"),
                                "items" to emptyList<Any>(),
                                "hasMore" to false,
                                "totalPages" to 0,
                            )
                        )
                        else -> main.postDelayed(this, POLL_INTERVAL_MS)
                    }
                }
            }
        }

        @SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
        fun start() {
            try {
                val view = WebView(activity).apply {
                    visibility = View.INVISIBLE
                    alpha = 0f
                    isFocusable = false
                    isFocusableInTouchMode = false
                    setOnTouchListener { _, _ -> true }
                    val density = activity.resources.displayMetrics.density
                    layoutParams = ViewGroup.LayoutParams(
                        (360 * density).toInt().coerceAtLeast(360),
                        (640 * density).toInt().coerceAtLeast(640),
                    )
                    settings.apply {
                        javaScriptEnabled = true
                        domStorageEnabled = true
                        loadsImagesAutomatically = false
                        blockNetworkImage = true
                        cacheMode = WebSettings.LOAD_DEFAULT
                    }
                    CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)
                    webViewClient = object : WebViewClient() {
                        override fun shouldOverrideUrlLoading(
                            view: WebView?,
                            request: WebResourceRequest?,
                        ): Boolean {
                            val url = request?.url?.toString() ?: return false
                            val host = request.url?.host?.lowercase() ?: ""
                            if (host == "cse.google.com" || host == "www.google.com" || host == "google.com") {
                                return false
                            }
                            if (LinovelibCseUrls.extractWebsiteBookId(url) != null) return true
                            return false
                        }

                        override fun onPageFinished(view: WebView?, url: String?) {
                            if (!done && !pollingStarted) {
                                pollingStarted = true
                                main.postDelayed(pollTask, 120L)
                            }
                        }
                    }
                }
                webView = view
                root.addView(view)
                main.postDelayed(timeoutTask, FETCH_TIMEOUT_MS)
                view.loadUrl(LinovelibCseUrls.build(query, requestedPage))
            } catch (_: Exception) {
                complete(mapOf("status" to "error", "items" to emptyList<Any>(), "hasMore" to false, "totalPages" to 0))
            }
        }

        fun finishCancelled(reason: String) {
            complete(mapOf("status" to reason, "items" to emptyList<Any>(), "hasMore" to false, "totalPages" to 0))
        }

        private fun complete(payload: Map<String, Any?>) {
            if (done) return
            done = true
            main.removeCallbacks(timeoutTask)
            main.removeCallbacks(pollTask)
            val view = webView
            webView = null
            if (view != null) {
                runCatching {
                    view.stopLoading()
                    (view.parent as? ViewGroup)?.removeView(view)
                    view.removeAllViews()
                    view.destroy()
                }
            }
            onComplete(this, payload)
        }
    }

    private fun decodeJsResult(raw: String?): JSONObject? {
        if (raw.isNullOrBlank() || raw == "null") return null
        return runCatching {
            val unquoted = if (raw.startsWith("\"")) {
                JSONObject("{\"v\":$raw}").getString("v")
            } else {
                raw
            }
            JSONObject(unquoted)
        }.getOrNull()
    }

    private fun jsonToPayload(obj: JSONObject): Map<String, Any?> {
        val rawItems = obj.optJSONArray("items")
        val items = ArrayList<Map<String, String>>(rawItems?.length() ?: 0)
        if (rawItems != null) {
            for (i in 0 until rawItems.length()) {
                val entry = rawItems.optJSONObject(i) ?: continue
                items.add(
                    mapOf(
                        "url" to entry.optString("url"),
                        "title" to entry.optString("title"),
                        "snippet" to entry.optString("snippet"),
                    )
                )
            }
        }
        return mapOf(
            "status" to "ok",
            "items" to items,
            "currentPage" to obj.optInt("currentPage", 1),
            "totalPages" to obj.optInt("totalPages", if (items.isEmpty()) 0 else 1),
            "hasMore" to obj.optBoolean("hasMore", false),
        )
    }

    private fun extractScript(requestedPage: Int, elapsedMs: Long): String = """
        (function() {
          try {
            var href = location.href || '';
            if (href.indexOf('/sorry/') >= 0 ||
                document.querySelector('#recaptcha, .g-recaptcha, iframe[src*="recaptcha"], form[action*="sorry"]')) {
              return JSON.stringify({status: 'challenge', url: href});
            }
            var bodyText = document.body ? (document.body.innerText || '') : '';
            if (/unusual traffic|系統偵測到您的電腦網路|detected unusual traffic/i.test(bodyText)) {
              return JSON.stringify({status: 'challenge', url: href});
            }
            var box = document.querySelector('.gsc-resultsbox-visible');
            if (!box) {
              var emptyOut = document.querySelector('.gs-no-results-result');
              if (emptyOut) return JSON.stringify({status: 'ok', items: [], currentPage: 1, totalPages: 0, hasMore: false});
              return JSON.stringify({status: 'pending'});
            }
            var noRes = box.querySelector('.gs-no-results-result');
            if (noRes && !box.querySelector('.gsc-webResult.gsc-result a.gs-title')) {
              return JSON.stringify({status: 'ok', items: [], currentPage: $requestedPage, totalPages: 0, hasMore: false});
            }
            var pages = document.querySelectorAll('.gsc-cursor-page');
            var maxPage = 1;
            var currentPage = 1;
            for (var j = 0; j < pages.length; j++) {
              var p = parseInt((pages[j].innerText || '').trim(), 10);
              if (!isNaN(p) && p > maxPage) maxPage = p;
              if (pages[j].classList.contains('gsc-cursor-current-page') && !isNaN(p)) currentPage = p;
            }
            if ($requestedPage > 1 && pages.length > 0 && currentPage !== $requestedPage && $elapsedMs < 2400) {
              return JSON.stringify({status: 'pending'});
            }
            var nodes = box.querySelectorAll('.gsc-results .gsc-webResult.gsc-result');
            if (!nodes || nodes.length === 0) return JSON.stringify({status: 'pending'});
            var items = [];
            var seen = {};
            for (var i = 0; i < nodes.length; i++) {
              var node = nodes[i];
              if (node.closest('.gsc-adBlock')) continue;
              var link = node.querySelector('a.gs-title');
              if (!link) continue;
              var rawHref = link.getAttribute('data-ctorig') || link.getAttribute('href') || '';
              if (!rawHref || seen[rawHref]) continue;
              seen[rawHref] = true;
              var title = (link.innerText || link.textContent || '').trim();
              var snippetEl = node.querySelector('.gs-snippet');
              var snippet = snippetEl ? (snippetEl.innerText || snippetEl.textContent || '').trim() : '';
              items.push({url: rawHref, title: title, snippet: snippet});
            }
            if (items.length === 0) return JSON.stringify({status: 'pending'});
            return JSON.stringify({
              status: 'ok',
              items: items,
              currentPage: currentPage,
              totalPages: maxPage,
              hasMore: currentPage < maxPage
            });
          } catch (e) {
            return JSON.stringify({status: 'pending'});
          }
        })();
    """.trimIndent()
}
