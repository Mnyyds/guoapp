package com.guoapp

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.net.Proxy
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.graphics.Color
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.lang.reflect.InvocationHandler
import java.lang.reflect.Method
import java.util.concurrent.Executor

/**
 * 与 WebView 内部 ProxyControllerBoundaryInterface 同签名，
 * 只用来拿 Method 对象喂给 boundary InvocationHandler，
 * 不依赖 androidx.webkit（构建环境拉不到该依赖）。
 */
private interface ProxyControllerBoundary {
    fun setProxyOverride(
        proxyConfig: InvocationHandler,
        executor: Executor,
        listener: Runnable,
    )

    fun clearProxyOverride(executor: Executor, listener: Runnable)
}

/**
 * 手动过 Cloudflare 验证的 WebView（ASMR 分区与全 App 模块共用）：
 * 403 时打开
 * 网站让用户点验证框。UA 与 App 请求一致（cf_clearance 与
 * UA+IP 绑定），开 JS/DOM 存储/Cookie（含第三方，挑战脚本
 * 在 challenges.cloudflare.com 上）。页面加载完把标题与
 * Cookie 回传 Dart：拿到 cf_clearance 后合并进直连请求
 * 并自动回来重试翻页。
 */
class JaVerifyWebViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val params = args as? Map<*, *>
        val url = params?.get("url") as? String ?: "https://japaneseasmr.com/"
        val userAgent = params?.get("userAgent") as? String ?: ""
        val proxy = params?.get("proxy") as? String ?: ""
        return JaVerifyPlatformView(context, url, userAgent, proxy, messenger)
    }

    companion object {
        const val VIEW_TYPE = "duanju/ja_verify_webview"
    }
}

@SuppressLint("SetJavaScriptEnabled")
private class JaVerifyPlatformView(
    context: Context,
    url: String,
    userAgent: String,
    proxy: String,
    messenger: BinaryMessenger,
) : PlatformView {

    private val channel = MethodChannel(messenger, "duanju/ja_verify")

    // 初始网址主域名（最后两段）：www/apex 互跳都放行。
    private val siteDomain: String = run {
        val host = android.net.Uri.parse(url).host ?: ""
        host.split(".").takeLast(2).joinToString(".")
    }
    private var disposed = false

    // 主框架只放行本站（初始网址主域名）与 Cloudflare 全部相关
    // 域名：挑战框 challenges.cloudflare.com、统计脚本
    // static.cloudflareinsights.com（后缀不是 cloudflare.com，
    // 旧白名单会误拦）、cloudflare.net。按点边界匹配，
    // 不放行 evilcloudflare.com 这类仿冒后缀。
    private fun isAllowedHost(host: String): Boolean {
        if (siteDomain.isNotEmpty() &&
            (host == siteDomain || host.endsWith(".$siteDomain"))
        ) {
            return true
        }
        return host == "cloudflare.com" || host.endsWith(".cloudflare.com") ||
            host == "cloudflareinsights.com" ||
            host.endsWith(".cloudflareinsights.com") ||
            host == "cloudflare.net" || host.endsWith(".cloudflare.net")
    }

    private val webView = WebView(context).apply {
        layoutParams = ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        )
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.databaseEnabled = true
        settings.loadsImagesAutomatically = true
        settings.useWideViewPort = true
        settings.loadWithOverviewMode = true
        settings.javaScriptCanOpenWindowsAutomatically = true
        // 挑战脚本可能 window.open 开窗：支持多窗口，
        // 弹窗地址在下面 onCreateWindow 里转回本 WebView 打开，
        // 不支持时 window.open 返回空、验证框起不来。
        settings.setSupportMultipleWindows(true)
        setBackgroundColor(Color.WHITE)
        settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
        if (userAgent.isNotEmpty()) settings.userAgentString = userAgent
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)
        webChromeClient = object : WebChromeClient() {
            override fun onCreateWindow(
                view: WebView?,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: Message?,
            ): Boolean {
                val mainView = view ?: return false
                val transport =
                    resultMsg?.obj as? WebView.WebViewTransport ?: return false
                val popup = WebView(mainView.context)
                popup.settings.javaScriptEnabled = true
                if (userAgent.isNotEmpty()) {
                    popup.settings.userAgentString = userAgent
                }
                popup.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        popupView: WebView,
                        request: WebResourceRequest,
                    ): Boolean {
                        // 弹窗只转回本页打开本站/Cloudflare 地址，
                        // 其余外链丢弃，不跳走验证页。
                        val host = request.url.host?.lowercase()
                        if (host != null && isAllowedHost(host)) {
                            mainView.loadUrl(request.url.toString())
                        }
                        return true
                    }
                }
                transport.webView = popup
                resultMsg.sendToTarget()
                return true
            }
        }
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView,
                request: WebResourceRequest,
            ): Boolean {
                val uri = request.url
                // 挑战框先建 about:blank/blob: iframe 再填内容，
                // 这些 scheme 没有 host，不能按外链拦掉，
                // 拦了就报「网络配置已阻止 challenges.cloudflare.com」。
                when (uri.scheme?.lowercase()) {
                    "about", "blob", "data", "javascript" -> return false
                }
                // 子框架（iframe）一律放行：Cloudflare 验证框就跑在
                // challenges.cloudflare.com 的 iframe 里，白名单只管
                // 主框架跳转，防止点外链跳走。
                if (!request.isForMainFrame) return false
                val host = uri.host?.lowercase() ?: return true
                return !isAllowedHost(host)
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                if (disposed || !request.isForMainFrame) return
                channel.invokeMethod(
                    "onError",
                    "${error.errorCode} ${error.description}",
                )
            }

            override fun onReceivedHttpError(
                view: WebView,
                request: WebResourceRequest,
                errorResponse: WebResourceResponse,
            ) {
                // 403 挑战页本身就是要点的验证页，不报错误。
                if (disposed || !request.isForMainFrame) return
                if (errorResponse.statusCode == 403) return
                channel.invokeMethod(
                    "onError",
                    "HTTP ${errorResponse.statusCode}",
                )
            }

            override fun onPageFinished(view: WebView, finishedUrl: String?) {
                if (disposed) return
                CookieManager.getInstance().flush()
                val cookies = CookieManager.getInstance()
                    .getCookie(finishedUrl ?: url) ?: ""
                channel.invokeMethod(
                    "onPageFinished",
                    mapOf(
                        "url" to (finishedUrl ?: ""),
                        "title" to (view.title ?: ""),
                        "cookies" to cookies,
                    ),
                )
            }
        }
    }

    private val appContext: Context = context.applicationContext

    // 是否已设置进程级 WebView 代理覆盖（dispose 时清除，
    // 不影响 App 内其它 WebView/后续直连验证）。
    private var proxyOverrideSet = false

    // 反射 boundary 不可用时是否走了系统属性兜底（dispose 时清）。
    private var systemPropertyProxySet = false
    private var loadStarted = false

    init {
        loadWithProxy(url, proxy)
    }

    private fun loadOnce(url: String) {
        if (disposed || loadStarted) return
        loadStarted = true
        webView.loadUrl(url)
    }

    /**
     * 验证页与内容请求同一出口：Dart 按模块勾选算好代理
     * （App 内本地代理优先、其次手机系统代理）传进来。
     * 此前 WebView 不接 App 内代理，只开 App 内代理时主站
     * 挑战页能开、challenges.cloudflare.com 直连到不了，
     * Cloudflare 报「浏览器扩展或网络配置不兼容」没验证框。
     * 代理覆盖是异步生效，必须等回调再 loadUrl，
     * 先加载会抢跑直连、验证脚本照样到不了；
     * 回调 3 秒不来也先加载，不能一直白屏等。
     */
    private fun loadWithProxy(url: String, proxy: String) {
        val rule = proxy.trim()
            .removePrefix("http://").removePrefix("https://")
            .trimEnd('/')
        if (rule.isEmpty()) {
            // 直连/系统 TUN：清掉可能残留的旧覆盖再加载。
            clearProxyOverride { loadOnce(url) }
            Handler(Looper.getMainLooper()).postDelayed({ loadOnce(url) }, 3000)
            return
        }
        proxyOverrideSet = true
        val applied = setProxyOverrideReflective(rule) { loadOnce(url) }
        if (applied) {
            Handler(Looper.getMainLooper()).postDelayed({ loadOnce(url) }, 3000)
            return
        }
        // boundary 反射不可用（老 WebView/非 Chromium 内核）：
        // 退到系统属性 + 通知 ProxyChangeListener 重读的老办法。
        if (applySystemPropertyProxy(rule)) {
            systemPropertyProxySet = true
        } else {
            channel.invokeMethod(
                "onError",
                "当前 WebView 不支持代理，验证可能打不开，请开手机代理后重试",
            )
        }
        loadOnce(url)
    }

    /**
     * 不引 androidx.webkit（构建环境拉不到依赖），反射调
     * WebView 内部 boundary 接口，等价于官方
     * ProxyController.setProxyOverride：
     * WebViewFactory.getProvider() 拿到 provider，
     * getProxyController() 返回 boundary InvocationHandler，
     * 按方法名把 ProxyConfig 的 handler 传进去，
     * WebView 侧再回调 getProxyRules/getBypassRules/
     * isReverseBypassEnabled 取规则（每条 [schemeFilter, proxyUrl]，
     * "*"=全部 scheme，"direct://"=直连兜底，与官方
     * ProxyConfig.Builder.addProxyRule+addDirect 一致）。
     */
    private fun setProxyOverrideReflective(
        rule: String,
        onApplied: () -> Unit,
    ): Boolean {
        return try {
            val handler = proxyControllerHandler() ?: return false
            val method: Method = ProxyControllerBoundary::class.java.getMethod(
                "setProxyOverride",
                InvocationHandler::class.java,
                Executor::class.java,
                Runnable::class.java,
            )
            val configHandler = InvocationHandler { _, configMethod, _ ->
                when (configMethod.name) {
                    "getProxyRules" -> arrayOf(
                        arrayOf("*", rule),
                        arrayOf("*", "direct://"),
                    )
                    "getBypassRules" -> emptyArray<String>()
                    "isReverseBypassEnabled" -> false
                    "toString" -> "JaVerifyProxyConfig($rule)"
                    "hashCode" -> rule.hashCode()
                    "equals" -> false
                    else -> null
                }
            }
            handler.invoke(
                null,
                method,
                arrayOf<Any>(
                    configHandler,
                    mainExecutor(),
                    Runnable { onApplied() },
                ),
            )
            true
        } catch (e: Throwable) {
            false
        }
    }

    private fun proxyControllerHandler(): InvocationHandler? {
        val factoryClass = Class.forName("android.webkit.WebViewFactory")
        val getProvider = factoryClass.getDeclaredMethod("getProvider")
        getProvider.isAccessible = true
        val provider = getProvider.invoke(null) ?: return null
        val getProxyController =
            provider.javaClass.getMethod("getProxyController")
        getProxyController.isAccessible = true
        return getProxyController.invoke(provider) as? InvocationHandler
    }

    private fun mainExecutor(): Executor =
        Executor { runnable ->
            Handler(Looper.getMainLooper()).post(runnable)
        }

    private fun clearProxyOverride(done: () -> Unit) {
        if (systemPropertyProxySet) {
            systemPropertyProxySet = false
            applySystemPropertyProxy(null)
        }
        val cleared = try {
            val handler = proxyControllerHandler()
            if (handler == null) {
                false
            } else {
                val method: Method =
                    ProxyControllerBoundary::class.java.getMethod(
                        "clearProxyOverride",
                        Executor::class.java,
                        Runnable::class.java,
                    )
                handler.invoke(
                    null,
                    method,
                    arrayOf<Any>(mainExecutor(), Runnable { done() }),
                )
                true
            }
        } catch (e: Throwable) {
            false
        }
        if (!cleared) done()
    }

    /**
     * 兜底：写 http/https 代理系统属性，再反射找到 WebView
     * 注册的 ProxyChangeListener 接收器，通知它重读属性
     * （Chromium 保留了这条反射路径）。rule 为 null 表示清除。
     * 返回是否真的通知到了接收器。
     */
    private fun applySystemPropertyProxy(rule: String?): Boolean {
        val hostPort = rule?.substringBefore('/')?.trim().orEmpty()
        val host = hostPort.substringBeforeLast(':', "")
        val port = hostPort.substringAfterLast(':', "")
        for (scheme in listOf("http", "https")) {
            if (host.isEmpty() || port.isEmpty()) {
                System.clearProperty("$scheme.proxyHost")
                System.clearProperty("$scheme.proxyPort")
            } else {
                System.setProperty("$scheme.proxyHost", host)
                System.setProperty("$scheme.proxyPort", port)
            }
        }
        return try {
            var cls: Class<*>? = appContext.javaClass
            var loadedApk: Any? = null
            while (cls != null && loadedApk == null) {
                try {
                    val field = cls.getDeclaredField("mLoadedApk")
                    field.isAccessible = true
                    loadedApk = field.get(appContext)
                } catch (e: NoSuchFieldException) {
                    cls = cls.superclass
                }
            }
            if (loadedApk == null) return false
            val receiversField =
                loadedApk.javaClass.getDeclaredField("mReceivers")
            receiversField.isAccessible = true
            val receivers = receiversField.get(loadedApk) as? Map<*, *>
                ?: return false
            var notified = false
            for (receiverMap in receivers.values) {
                val map = receiverMap as? Map<*, *> ?: continue
                for (receiver in map.keys) {
                    if (receiver == null) continue
                    if (!receiver.javaClass.name.contains("ProxyChangeListener")) {
                        continue
                    }
                    val onReceive = receiver.javaClass.getDeclaredMethod(
                        "onReceive",
                        Context::class.java,
                        Intent::class.java,
                    )
                    onReceive.isAccessible = true
                    onReceive.invoke(
                        receiver,
                        appContext,
                        Intent(Proxy.PROXY_CHANGE_ACTION),
                    )
                    notified = true
                }
            }
            notified
        } catch (e: Throwable) {
            false
        }
    }

    override fun getView(): View = webView

    override fun dispose() {
        if (disposed) return
        disposed = true
        if (proxyOverrideSet) {
            proxyOverrideSet = false
            clearProxyOverride {}
        }
        webView.stopLoading()
        webView.webViewClient = WebViewClient()
        webView.destroy()
    }
}
