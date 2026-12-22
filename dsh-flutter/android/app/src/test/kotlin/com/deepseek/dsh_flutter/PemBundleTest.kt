// SPDX-License-Identifier: Apache-2.0
// JVM 单测：PEM 拼装必须保留 '=' padding（HarmonyOS 4.2 上 OpenSSL 3 拒收 71/125 本
// 证书，就是因为 NO_PADDING 把末尾的 '=' 省掉了）。
package com.deepseek.dsh_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PemBundleTest {
    /** 32 字符 base64（4 的倍数、无需 padding）：拼出来的 PEM 必须合格。 */
    @Test
    fun pemKeepsLineWidthAndTrailer() {
        val b64 = "AQID".repeat(8)
        val pem = PemBundle.pemOf(b64)
        assertTrue(pem.startsWith("-----BEGIN CERTIFICATE-----\n"))
        assertTrue(pem.endsWith("-----END CERTIFICATE-----\n"))
        assertTrue(PemBundle.isSane(pem))
    }

    /** 关键回归：体行长度不是 4 的倍数（旧 NO_PADDING 的典型输出）必须判不合格。 */
    @Test
    fun missingPaddingIsRejected() {
        val bad = "-----BEGIN CERTIFICATE-----\n" +
            "AQIDBAUGBwgJ\n" +
            "AQIDBAUGBw\n" +
            "-----END CERTIFICATE-----\n"
        assertFalse(PemBundle.isSane(bad))
    }

    /** 空 bundle / 只有 BEGIN 没 END / 嵌套 BEGIN 都不合格。 */
    @Test
    fun structuralBreakagesAreRejected() {
        assertFalse(PemBundle.isSane(""))
        assertFalse(PemBundle.isSane("-----BEGIN CERTIFICATE-----\nAQIDBAUG\n"))
        assertFalse(
            PemBundle.isSane(
                "-----BEGIN CERTIFICATE-----\n" +
                    "-----BEGIN CERTIFICATE-----\nAQIDBAUG\n-----END CERTIFICATE-----\n",
            ),
        )
    }

    /** 多本证书拼在一起仍然合格（真实 bundle 就是多本）。 */
    @Test
    fun multiCertBundleIsSane() {
        val one = PemBundle.pemOf("AQID".repeat(8))
        assertTrue(PemBundle.isSane(one + one))
        // 统计 BEGIN 的次数（不依赖 split 的分段语义）。
        var count = 0
        var at = 0
        while (true) {
            val i = (one + one).indexOf("-----BEGIN CERTIFICATE-----", at)
            if (i < 0) break
            count++
            at = i + 1
        }
        assertEquals(2, count)
    }
}
