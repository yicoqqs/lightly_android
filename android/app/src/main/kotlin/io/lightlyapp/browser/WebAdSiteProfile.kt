package io.lightlyapp.browser

import android.net.Uri

/** Site-specific additions to the bundled filter lists. */
internal object WebAdSiteProfile {
    val videoSites = setOf("w8u2i.top", "q5f9b.top")
    const val seniuHost = "9.seniu6347.cc"
    const val seniuOrigin = "https://$seniuHost:8888"
    private const val verifiedDataHost = "q5f9b.top"
    private val promotionLists = listOf(
        "shouyeHF", "neiyeHF", "zuoyouPF", "neiyeDB", "xiaoshuoWZ", "dianyingFK",
        "dainyingWZ", "neirongDT", "neirongHF", "dibuHF", "dibuPF", "JCNR",
        "SYUp", "SYDown", "XQUp", "XQDown", "shouyeTC", "hengfuWZ",
    )
    private val emptyPromotionLists = promotionLists.joinToString("\n") { "var $it = 'W10=';" }

    fun includes(host: String) = host == seniuHost || videoSites.any { host == it || host.endsWith(".$it") }

    fun replacement(page: Uri, request: Uri): String? {
        val host = adHost(page)
        if (host != verifiedDataHost && host != "www.$verifiedDataHost") return null
        if (page.path !in setOf("", "/", "/index/home.html") ||
            page.scheme != request.scheme || host != adHost(request) ||
            page.port != request.port || request.userInfo != null) return null
        return when (request.encodedPath) {
            "/banner_list.js" -> "var pc_banner = [], wap_banner = [];"
            "/bodylist.js" -> emptyPromotionLists
            else -> null
        }
    }
}
