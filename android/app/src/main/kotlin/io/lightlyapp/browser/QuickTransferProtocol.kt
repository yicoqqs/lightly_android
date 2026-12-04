package io.lightlyapp.browser

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.math.BigInteger
import java.net.Inet6Address
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets.UTF_8
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.CertificateException
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager
import javax.security.auth.x500.X500Principal

internal object QuickTransferProtocol {
    const val port = 47654
    const val maxEntries = 5000
    const val maxDepth = 32
    const val chunkSize = 128 * 1024
    const val pairingAttempts = 5
    const val queued = 0
    const val ready = 1
    const val thumbnailRequest = 2
    const val selectionRequest = 3
    const val maxThumbnailBytes = 64 * 1024
    private const val version = "lightly-transfer-1"
    private const val maxManifest = 8 * 1024 * 1024
    private val idPattern = Regex("[a-f0-9]{32}")
    private val pinPattern = Regex("[a-f0-9]{64}")

    data class Offer(
        val id: String, val name: String, val host: InetAddress, val port: Int,
        val fingerprint: String, val requiresCode: Boolean = false, val supportsQueue: Boolean = false,
        val supportsThumbnails: Boolean = false,
        val deviceType: String? = null,
        val supportsSelection: Boolean = false,
    ) {
        fun announcement() = JSONObject()
            .put("protocol", version)
            .put("id", id)
            .put("name", name)
            .put("port", port)
            .put("fingerprint", fingerprint)
            .put("requiresCode", requiresCode)
            .put("queue", supportsQueue)
            .put("thumbnails", supportsThumbnails)
            .put("deviceType", deviceType)
            .put("selectFiles", supportsSelection)
    }

    data class Entry(val path: List<String>, val directory: Boolean, val size: Long?, val mime: String? = null)
    data class Identity(val context: SSLContext, val fingerprint: String)

    fun newId(): String = hex(ByteArray(16).also(SecureRandom()::nextBytes))

    fun isIpv6Address(address: InetAddress): Boolean {
        if (address !is Inet6Address) return false
        val first = address.address.first().toInt() and 255
        return first and 0xe0 == 0x20 || first and 0xfe == 0xfc
    }

    fun isPublicIpv6Address(address: Inet6Address): Boolean {
        val prefix = ByteBuffer.wrap(address.address).int
        // Match the desktop sender's filters for routable, non-special-use addresses.
        return prefix ushr 29 == 1 &&
            prefix ushr 9 != (0x20010000 ushr 9) && // 2001::/23, IETF protocol assignments.
            prefix != 0x20010db8 && prefix ushr 12 != 0x3fff0 && // Documentation.
            prefix ushr 16 != 0x2002 // 6to4.
    }

    fun offer(json: JSONObject, host: InetAddress): Offer? {
        if (json.optString("protocol") != version) return null
        val id = json.optString("id")
        val pin = json.optString("fingerprint")
        val port = json.optInt("port")
        val name = json.optString("name").trim().take(60)
        if (!idPattern.matches(id) || !pinPattern.matches(pin) || port !in 1..65535 || name.isEmpty()) return null
        val deviceType = json.optString("deviceType").takeIf { it == "desktop" || it == "mobile" }
        return Offer(id, name, host, port, pin, json.optBoolean("requiresCode"), json.optBoolean("queue"),
            json.optBoolean("thumbnails"), deviceType, json.optBoolean("selectFiles"))
    }

    fun pairingCode(value: String?): String? {
        val code = value?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (code.toByteArray(UTF_8).size > 128 || code.any { it.isISOControl() }) {
            throw IOException("invalid_pairing_code")
        }
        return code
    }

    fun manifest(entries: List<Entry>) = JSONArray().apply {
        for (entry in entries) put(JSONObject().put("path", JSONArray(entry.path))
            .put("directory", entry.directory).put("size", entry.size ?: JSONObject.NULL).put("mime", entry.mime))
    }

    fun parseManifest(items: JSONArray): List<Entry> {
        require(items.length() in 1..maxEntries)
        val paths = mutableMapOf<List<String>, Boolean>()
        return List(items.length()) { index ->
            val item = items.getJSONObject(index)
            val parts = item.getJSONArray("path")
            require(parts.length() in 1..maxDepth)
            val path = List(parts.length()) { checkName(parts.getString(it)) }
            val isDirectory = item.getBoolean("directory")
            val size = if (item.isNull("size")) null else item.getLong("size").also { require(it >= 0) }
            require(path.size == 1 || paths[path.dropLast(1)] == true)
            require(paths.put(path, isDirectory) == null)
            val mime = item.optString("mime").takeIf { !isDirectory && it.length in 1..127 }
            Entry(path, isDirectory, size, mime)
        }
    }

    fun selectionWithParents(entries: List<Entry>, selected: Collection<Int>): Set<Int> {
        if (selected.isEmpty() || selected.size > entries.size || selected.any { it !in entries.indices }) {
            throw IOException("invalid_receive_selection")
        }
        val indices = entries.withIndex().associate { (index, entry) -> entry.path to index }
        return buildSet {
            for (index in selected) {
                val path = entries[index].path
                add(index)
                for (depth in 1 until path.size) add(indices.getValue(path.take(depth)))
            }
        }
    }

    fun selectionAfterSkipping(entries: List<Entry>, selected: Set<Int>, skippedPaths: Set<List<String>>): Set<Int> {
        if (skippedPaths.isEmpty()) return selected
        val selectedParents = selected.mapTo(hashSetOf()) { entries[it].path.dropLast(1) }
        val keptParents = hashSetOf<List<String>>()
        return buildSet {
            for (index in entries.indices.reversed()) {
                if (index !in selected) continue
                val entry = entries[index]
                val path = entry.path
                if (path.indices.any { path.subList(0, it + 1) in skippedPaths }) continue
                if (entry.directory && path in selectedParents && path !in keptParents) continue
                add(index)
                keptParents.add(path.dropLast(1))
            }
        }
    }

    fun checkName(name: String): String {
        require(name.length in 1..255 && name.isNotBlank() && name != "." && name != "..")
        require(name.none { it == '/' || it == '\\' || it.code < 32 || it.code == 127 })
        return name
    }

    fun writeMessage(output: DataOutputStream, message: String) {
        val bytes = message.toByteArray(UTF_8)
        require(bytes.size in 1..maxManifest)
        output.writeInt(bytes.size)
        output.write(bytes)
        output.flush()
    }

    fun readMessage(input: DataInputStream, maxBytes: Int = maxManifest): String {
        val length = input.readInt()
        if (length !in 1..maxBytes) throw IOException("Invalid transfer message size")
        return String(ByteArray(length).also(input::readFully), UTF_8)
    }

    fun serverIdentity(): Identity {
        val pair = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        val name = X500Principal("CN=Lightly File Transfer").encoded
        val algorithm = byteArrayOf(0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86.toByte(), 0x48,
            0xce.toByte(), 0x3d, 0x04, 0x03, 0x02)
        val serial = BigInteger(120, SecureRandom()).add(BigInteger.ONE).toByteArray()
        val validity = der(0x30, der(0x18, "20200101000000Z".toByteArray(UTF_8)) +
            der(0x18, "20600101000000Z".toByteArray(UTF_8)))
        val tbs = der(0x30, der(0x02, serial) + algorithm + name + validity + name + pair.public.encoded)
        val signed = Signature.getInstance("SHA256withECDSA").run {
            initSign(pair.private)
            update(tbs)
            sign()
        }
        val bytes = der(0x30, tbs + algorithm + der(0x03, byteArrayOf(0) + signed))
        val cert = CertificateFactory.getInstance("X.509")
            .generateCertificate(ByteArrayInputStream(bytes)) as X509Certificate
        val password = CharArray(0)
        val keys = KeyStore.getInstance("PKCS12").apply {
            load(null, null)
            setKeyEntry("lightly", pair.private, password, arrayOf(cert))
        }
        val manager = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply {
            init(keys, password)
        }
        val context = SSLContext.getInstance("TLS").apply { init(manager.keyManagers, null, null) }
        return Identity(context, fingerprint(cert))
    }

    fun receiverContext(expectedPin: String): SSLContext = SSLContext.getInstance("TLS").apply {
        init(null, arrayOf(object : X509TrustManager {
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                throw CertificateException("No client certificates")
            }
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                if (chain.size != 1 || !MessageDigest.isEqual(
                        fingerprint(chain.single()).toByteArray(UTF_8), expectedPin.toByteArray(UTF_8),
                    )) throw CertificateException("Transfer certificate does not match")
            }
        }), null)
    }

    private fun fingerprint(certificate: X509Certificate) =
        hex(MessageDigest.getInstance("SHA-256").digest(certificate.encoded))

    private fun hex(bytes: ByteArray): String = bytes.joinToString("") {
        (it.toInt() and 255).toString(16).padStart(2, '0')
    }

    // The ephemeral TLS certificate only needs standard X.509 fields.
    private fun der(tag: Int, bytes: ByteArray): ByteArray {
        val length = bytes.size
        val prefix = when {
            length < 128 -> byteArrayOf(length.toByte())
            length < 256 -> byteArrayOf(0x81.toByte(), length.toByte())
            else -> byteArrayOf(0x82.toByte(), (length shr 8).toByte(), length.toByte())
        }
        return byteArrayOf(tag.toByte()) + prefix + bytes
    }
}
