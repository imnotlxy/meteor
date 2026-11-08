package cc.lxy.meteor

import android.net.http.X509TrustManagerExtensions
import java.security.KeyStore
import java.security.cert.CertPathValidatorException
import java.security.cert.CertificateException
import java.security.cert.CertificateExpiredException
import java.security.cert.CertificateFactory
import java.security.cert.CertificateNotYetValidException
import java.security.cert.X509Certificate
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager

/**
 * Decides for the Rust TLS stack whether a server's chain is trusted, the way
 * Android's own TLS does for any app: the platform's default trust manager,
 * which follows the network security config (`res/xml`) per host, and checks
 * no revocation online. The host name itself is checked on the Rust side.
 *
 * The answers are kept in step with `trust_answer` in
 * `native/meteor-net/src/platform_tls.rs`.
 */
object PlatformTrust {
    private const val TRUSTED = 0
    private const val UNTRUSTED = 1
    private const val EXPIRED = 2
    private const val NOT_YET_VALID = 3
    private const val UNREADABLE = 4

    // Conscrypt only requires an auth type to be named; "GENERIC" is what it
    // passes itself for TLS 1.3, where the key exchange says nothing about it.
    private const val AUTH_TYPE = "GENERIC"

    private val trustManager: X509TrustManagerExtensions by lazy {
        val factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        factory.init(null as KeyStore?)
        X509TrustManagerExtensions(
            factory.trustManagers.filterIsInstance<X509TrustManager>().first(),
        )
    }

    /** [chain] is the server's certificates, leaf first, DER back to back. */
    @JvmStatic
    fun check(host: String, chain: ByteArray): Int {
        val certificates = try {
            CertificateFactory.getInstance("X.509")
                .generateCertificates(chain.inputStream())
                .map { it as X509Certificate }
                .toTypedArray()
        } catch (_: CertificateException) {
            return UNREADABLE
        }
        if (certificates.isEmpty()) {
            return UNREADABLE
        }
        return try {
            trustManager.checkServerTrusted(certificates, AUTH_TYPE, host)
            TRUSTED
        } catch (refusal: CertificateException) {
            refusalOf(refusal)
        }
    }

    private fun refusalOf(refusal: CertificateException): Int {
        for (cause in generateSequence<Throwable>(refusal) { it.cause }) {
            when {
                cause is CertificateExpiredException -> return EXPIRED
                cause is CertificateNotYetValidException -> return NOT_YET_VALID
                cause is CertPathValidatorException &&
                    cause.reason == CertPathValidatorException.BasicReason.EXPIRED -> return EXPIRED
                cause is CertPathValidatorException &&
                    cause.reason == CertPathValidatorException.BasicReason.NOT_YET_VALID ->
                    return NOT_YET_VALID
            }
        }
        return UNTRUSTED
    }
}
