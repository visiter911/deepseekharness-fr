// SPDX-License-Identifier: Apache-2.0
// 纯 Kotlin 的 PEM 拼装与自检（1.9.39 HarmonyOS 4.2 CA 事故的回归）。
//
// 背景：MainActivity 把系统 CA 拼成 ca-bundle.pem 交给内核的 OpenSSL 3。早先用
// `Base64.NO_WRAP or NO_PADDING` 编码，NO_PADDING 省掉了末尾的 '='；125 本证书里
// 71 本长度不是 4 的倍数 -> 全部缺 '=' -> OpenSSL 3 拒绝整个 bundle -> TLS 全挂。
//
// 这里把「DER -> PEM」「bundle 结构自检」抽成不依赖 android.util.Base64 的纯函数，
// 好让 JVM 单测（android/app/src/test）直接验证，不用跑设备。
package com.deepseek.dsh_flutter

object PemBundle {
    private const val BEGIN = "-----BEGIN CERTIFICATE-----"
    private const val END = "-----END CERTIFICATE-----"
    private const val LINE = 64

    /** PEM 体行允许的字符：base64 字母表 + 最多 2 个 '='（padding 必须在）。 */
    private val BODY_RE = Regex("^[A-Za-z0-9+/]+={0,2}$")

    /**
     * DER 证书 -> PEM。
     *
     * @param base64NoWrap 已是**带 padding、无换行**的 base64（Android 侧对应
     *        `Base64.NO_WRAP`，绝不能带 NO_PADDING）。
     */
    fun pemOf(base64NoWrap: String): String {
        val body = base64NoWrap.chunked(LINE).joinToString("\n")
        return BEGIN + "\n" + body + "\n" + END + "\n"
    }

    /**
     * bundle 结构自检。
     *
     * 判定：每本证书 BEGIN/END 成对且不嵌套；体行非空、≤64 列、纯 base64、长度是 4
     * 的倍数（缺 padding 的典型症状）；至少一本证书。
     */
    fun isSane(pem: String): Boolean {
        if (pem.isBlank()) return false
        var inside = false
        var count = 0
        var bodyOk = true
        for (raw in pem.split('\n')) {
            val line = raw.trim()
            when {
                line == BEGIN -> {
                    if (inside) return false
                    inside = true
                }
                line == END -> {
                    if (!inside) return false
                    inside = false
                    count++
                }
                inside -> {
                    if (line.isEmpty()) continue
                    if (line.length > LINE) bodyOk = false
                    if (line.length % 4 != 0) bodyOk = false
                    if (!BODY_RE.matches(line)) bodyOk = false
                }
            }
        }
        return bodyOk && !inside && count > 0
    }
}
