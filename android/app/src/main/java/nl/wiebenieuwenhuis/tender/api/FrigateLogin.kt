package nl.wiebenieuwenhuis.tender.api

import android.webkit.CookieManager
import nl.wiebenieuwenhuis.tender.app.ServerConfig
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.util.concurrent.ConcurrentHashMap

/**
 * Frigate's own sign-in: a cookie in the web cookie store ([WebCookieJar]). In Frigate 0.18 and
 * older it holds the user and their role, and Frigate keeps renewing it with that same role. So a
 * session that still works says nothing about the username, password and role of now, and the app
 * logs in again: with a [NewLogin], which leaves the session in use alone until the login has worked.
 */
object FrigateLogin {
    const val COOKIE = "frigate_token"

    /** Forgets the sessions at the addresses of a removed or changed server, unless another server is at the same host (cookies do not tell ports apart). */
    fun forget(server: ServerConfig, others: List<ServerConfig>) {
        val kept = others.flatMap { ProxyLogin.urls(it) }.mapNotNull { it.toHttpUrlOrNull()?.host }.toSet()
        for (url in ProxyLogin.urls(server)) {
            if (url.toHttpUrlOrNull()?.host in kept) continue
            CookieManager.getInstance().setCookie(url, "$COOKIE=; Max-Age=0; path=/")
        }
        CookieManager.getInstance().flush()
    }
}

/** The app's cookies without its Frigate session; one that Frigate sets stays here until [adopt]. */
class NewLogin : CookieJar {
    private val sessions = ConcurrentHashMap<String, Cookie>()
    private fun key(url: HttpUrl) = "${url.host}:${url.port}"

    override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
        val (own, others) = cookies.partition { it.name == FrigateLogin.COOKIE }
        own.lastOrNull()?.let { sessions[key(url)] = it }
        if (others.isNotEmpty()) WebCookieJar.saveFromResponse(url, others)
    }

    override fun loadForRequest(url: HttpUrl): List<Cookie> =
        WebCookieJar.loadForRequest(url).filter { it.name != FrigateLogin.COOKIE } + listOfNotNull(sessions[key(url)])

    /** Takes the new session at [url] into the app's store, in place of the old one. */
    fun adopt(url: HttpUrl) {
        sessions[key(url)]?.let { WebCookieJar.saveFromResponse(url, listOf(it)) }
    }
}
