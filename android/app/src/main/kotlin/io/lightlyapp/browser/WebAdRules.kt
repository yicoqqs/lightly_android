package io.lightlyapp.browser

import android.content.res.AssetManager
import android.net.Uri
import java.util.Locale

internal fun adHost(uri: Uri?): String? = uri?.host?.lowercase(Locale.ROOT)?.trimEnd('.')

private fun String.withSubdomains(): Sequence<String> = generateSequence(this) {
    it.substringAfter('.', "").ifEmpty { null }
}

private val commonCountrySuffixes = setOf("com", "net", "org", "edu", "gov", "ac", "co")

private fun sameSite(one: String, other: String): Boolean {
    if (one == other) return true
    fun domain(host: String): String {
        val labels = host.split('.')
        if (labels.all { part -> part.all(Char::isDigit) }) return host
        val compound = labels.size >= 3 && labels.last().length == 2 &&
            labels[labels.lastIndex - 1] in commonCountrySuffixes
        return labels.takeLast(if (compound) 3 else 2).joinToString(".")
    }
    return domain(one) == domain(other)
}

/** Applies the supported subset of EasyList without promoting unknown options into blockers. */
internal class WebAdRules {
    private val blocked = HashMap<String, MutableList<NetworkRule>>()
    private val allowed = HashMap<String, MutableList<NetworkRule>>()
    private val genericBlocked = HashMap<String, MutableList<NetworkRule>>()
    private val genericAllowed = HashMap<String, MutableList<NetworkRule>>()
    private val genericTokenStarts = HashSet<Char>()
    private val exceptions = HashMap<String, MutableList<PageException>>()
    private val hidden = HashMap<String, MutableList<SelectorRule>>()
    private val shown = HashMap<String, MutableList<SelectorRule>>()

    private data class Domains(val include: List<String>, val exclude: List<String>) {
        fun matches(host: String): Boolean =
            exclude.none { host == it || host.endsWith(".$it") } &&
                (include.isEmpty() || include.any { host == it || host.endsWith(".$it") })
    }

    private data class NetworkRule(
        val literal: String?, val pattern: Regex?, val anchored: Boolean, val matchCase: Boolean,
        val page: Domains?, val thirdParty: Boolean?, val types: Set<String>, val excludedTypes: Set<String>,
    ) {
        val scoped: Boolean get() = page?.include?.isNotEmpty() == true

        fun matches(url: String, top: String, type: String?, isThirdParty: Boolean): Boolean =
            (thirdParty == null || thirdParty == isThirdParty) &&
                (page == null || page.matches(top)) &&
                (types.isEmpty() || type in types) &&
                (excludedTypes.isEmpty() || (type != null && type !in excludedTypes)) &&
                (literal == null || if (anchored) url.startsWith(literal, ignoreCase = !matchCase)
                    else url.contains(literal, ignoreCase = !matchCase)) &&
                (pattern == null || pattern.containsMatchIn(url))
    }

    internal enum class ExceptionKind { DOCUMENT, ELEMENTS, GENERIC_ELEMENTS, GENERIC_REQUESTS }
    private data class PageException(val rule: NetworkRule, val kinds: Set<ExceptionKind>)
    private data class SelectorRule(val selector: String, val except: List<String>)

    fun pageExceptions(uri: Uri): Set<ExceptionKind> {
        val host = adHost(uri) ?: return emptySet()
        val matches = host.withSubdomains().mapNotNull(exceptions::get)
        val path by lazy(LazyThreadSafetyMode.NONE) { requestPath(uri) }
        return matches.flatMap { group ->
            group.asSequence().filter { it.rule.matches(path, host, null, false) }.flatMap { it.kinds.asSequence() }
        }.toSet()
    }

    fun blocks(uri: Uri, top: Uri, headers: Map<String, String>?): Boolean {
        val host = adHost(uri) ?: return false
        val page = adHost(top) ?: return false
        val pageExceptions = pageExceptions(top)
        if (ExceptionKind.DOCUMENT in pageExceptions) return false
        val genericEnabled = ExceptionKind.GENERIC_REQUESTS !in pageExceptions
        val isThirdParty by lazy(LazyThreadSafetyMode.NONE) { !sameSite(host, page) }
        val path = requestPath(uri)
        val address by lazy(LazyThreadSafetyMode.NONE) { uri.toString().substringBefore('#') }
        val foldedAddress by lazy(LazyThreadSafetyMode.NONE) { address.lowercase(Locale.ROOT) }
        val type = requestType(uri, headers)
        fun matches(rule: NetworkRule, subject: String): Boolean =
            rule.matches(subject, page, type, rule.thirdParty != null && isThirdParty)
        fun domainsMatch(index: Map<String, List<NetworkRule>>, respectOptOut: Boolean) =
            host.withSubdomains().any { name -> index[name]?.any { rule ->
                (!respectOptOut || genericEnabled || rule.scoped) && matches(rule, path)
            } == true }
        fun genericMatches(index: Map<String, List<NetworkRule>>, respectOptOut: Boolean): Boolean {
            if (index.isEmpty() || address.length > 8192) return false
            for (start in 0..foldedAddress.length - tokenLength) {
                if (foldedAddress[start] !in genericTokenStarts) continue
                val token = foldedAddress.substring(start, start + tokenLength)
                if (index[token]?.any { rule ->
                        (!respectOptOut || genericEnabled || rule.scoped) && matches(rule, address)
                    } == true) return true
            }
            return false
        }
        val matched = domainsMatch(blocked, true) || genericMatches(genericBlocked, true)
        return matched && !domainsMatch(allowed, false) && !genericMatches(genericAllowed, false)
    }

    fun selectorsFor(host: String, includeGeneric: Boolean): Set<String> {
        fun collect(index: Map<String, List<SelectorRule>>, includeGlobal: Boolean) =
            (if (includeGlobal) sequenceOf("").plus(host.withSubdomains()) else host.withSubdomains())
                .flatMap { index[it].orEmpty().asSequence() }
                .filter { rule -> rule.except.none { host == it || host.endsWith(".$it") } }
                .map { it.selector }.toSet()
        return collect(hidden, includeGeneric) - collect(shown, true)
    }

    private fun readRule(line: String) {
        if (line.isEmpty() || line.startsWith('!') || line.startsWith('[')) return
        val exception = line.indexOf("#@#")
        val cosmetic = if (exception >= 0) exception else line.indexOf("##")
        if (cosmetic >= 0) {
            val scope = parseDomains(line.substring(0, cosmetic), ',') ?: return
            val selector = line.substring(cosmetic + if (exception >= 0) 3 else 2).trim()
            if (selector.length !in 1..800 || selector.any { it == '{' || it == '}' }) return
            val rule = SelectorRule(selector, scope.exclude)
            val index = if (exception >= 0) shown else hidden
            for (domain in scope.include.ifEmpty { listOf("") }) {
                index.getOrPut(domain) { mutableListOf() }.add(rule)
            }
            return
        }

        val allow = line.startsWith("@@")
        val rule = line.removePrefix("@@")
        val isDomainRule = rule.startsWith("||")
        val pattern = rule.removePrefix("||").substringBefore('$')
        if (pattern.isEmpty() || pattern.length > 512 || pattern.count { it == '*' } > 5 ||
            (!isDomainRule && pattern.startsWith('/') && pattern.endsWith('/'))) return
        val domain = if (isDomainRule) pattern.takeWhile { it.isLetterOrDigit() || it == '-' || it == '.' }
            .lowercase(Locale.ROOT) else ""
        if (isDomainRule && !isDomain(domain)) return
        val path = pattern.substring(domain.length)
        if (isDomainRule && (path.isEmpty() || path.first() !in "/^:")) return
        var page: Domains? = null
        var thirdParty: Boolean? = null
        var matchCase = false
        val types = mutableSetOf<String>()
        val excludedTypes = mutableSetOf<String>()
        val kinds = mutableSetOf<ExceptionKind>()
        for (option in rule.substringAfter('$', "").split(',').filter(String::isNotEmpty)) {
            when {
                option == "third-party" -> thirdParty = true
                option == "~third-party" -> thirdParty = false
                option == "match-case" -> matchCase = true
                option.startsWith("domain=") -> page = parseDomains(option.substringAfter('='), '|') ?: return
                option in resourceTypes -> types.add(option)
                option.startsWith('~') && option.substring(1) in resourceTypes -> excludedTypes.add(option.substring(1))
                allow && option in pageOptions -> kinds.add(pageOptions.getValue(option))
                else -> return
            }
        }
        if (kinds.isNotEmpty() && (!isDomainRule || types.isNotEmpty() || excludedTypes.isNotEmpty())) return
        val anchored = isDomainRule || path.startsWith('|')
        val normalized = if (isDomainRule) path else path.removePrefix("|")
        val literal = normalized.takeIf { text -> text.none { it in "*^|" } }
        val matcher = if (literal != null) null else Regex(
            buildString {
                if (anchored) append('^')
                for ((index, character) in normalized.withIndex()) {
                    append(when (character) {
                        '*' -> ".*"
                        '^' -> "(?:[^a-zA-Z0-9_.%\\-]|$)"
                        '|' -> if (index == normalized.lastIndex) "$" else "\\|"
                        else -> Regex.escape(character.toString())
                    })
                }
            },
            if (matchCase) emptySet() else setOf(RegexOption.IGNORE_CASE),
        )
        val parsed = NetworkRule(literal, matcher, anchored, matchCase, page, thirdParty, types, excludedTypes)
        when {
            kinds.isNotEmpty() -> exceptions.getOrPut(domain) { mutableListOf() }.add(PageException(parsed, kinds))
            isDomainRule -> (if (allow) allowed else blocked).getOrPut(domain) { mutableListOf() }.add(parsed)
            else -> {
                val token = literalChunks.findAll(normalized).maxByOrNull { it.value.length }
                    ?.value?.lowercase(Locale.ROOT)?.take(tokenLength) ?: return
                genericTokenStarts.add(token.first())
                (if (allow) genericAllowed else genericBlocked).getOrPut(token) { mutableListOf() }.add(parsed)
            }
        }
    }

    private fun parseDomains(value: String, separator: Char): Domains? {
        if (value.isEmpty()) return Domains(emptyList(), emptyList())
        val include = mutableListOf<String>()
        val exclude = mutableListOf<String>()
        for (entry in value.split(separator)) {
            val host = entry.removePrefix("~").lowercase(Locale.ROOT)
            if (!isDomain(host)) return null
            if (entry.startsWith('~')) exclude.add(host) else include.add(host)
        }
        return Domains(include, exclude)
    }

    private fun requestPath(uri: Uri): String =
        (if (uri.port >= 0) ":${uri.port}" else "") + uri.encodedPath.orEmpty() +
            (uri.encodedQuery?.let { "?$it" } ?: "")

    private fun requestType(uri: Uri, headers: Map<String, String>?): String? {
        when (headers?.entries?.firstOrNull { it.key.equals("Sec-Fetch-Dest", ignoreCase = true) }?.value) {
            "image" -> return "image"
            "script" -> return "script"
            "style" -> return "stylesheet"
            "font" -> return "font"
            "frame", "iframe" -> return "subdocument"
            "audio", "video" -> return "media"
            "empty" -> return "xmlhttprequest"
        }
        val extension = uri.lastPathSegment?.substringAfterLast('.', "")?.lowercase(Locale.ROOT)
        return when (extension) {
            "png", "jpg", "jpeg", "gif", "svg", "webp", "avif", "ico" -> "image"
            "js", "mjs" -> "script"
            "css" -> "stylesheet"
            "woff", "woff2", "ttf" -> "font"
            "mp4", "webm", "m3u8", "ts", "m4s", "mp3", "m4a", "aac" -> "media"
            else -> null
        }
    }

    companion object {
        private const val tokenLength = 5
        private val literalChunks = Regex("[^*^|]{$tokenLength,}")
        private val pageOptions = mapOf(
            "document" to ExceptionKind.DOCUMENT,
            "elemhide" to ExceptionKind.ELEMENTS,
            "generichide" to ExceptionKind.GENERIC_ELEMENTS,
            "genericblock" to ExceptionKind.GENERIC_REQUESTS,
        )
        private val resourceTypes = setOf("image", "script", "stylesheet", "font", "subdocument", "media", "xmlhttprequest")
        private val domainPattern = Regex("[a-z0-9-]+(?:\\.[a-z0-9-]+)+")
        private fun isDomain(value: String) = value.length <= 253 && domainPattern.matches(value)

        fun load(assets: AssetManager): WebAdRules = WebAdRules().apply {
            for (file in listOf("easylist.txt", "easylistchina.txt")) {
                assets.open("ad_filter/$file").bufferedReader().useLines {
                    it.forEach { line -> readRule(line.trim()) }
                }
            }
        }
    }
}
