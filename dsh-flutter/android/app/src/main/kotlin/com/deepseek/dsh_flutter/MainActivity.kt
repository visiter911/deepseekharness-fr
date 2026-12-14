package com.deepseek.dsh_flutter

import android.os.Environment
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 给 Dart 侧提供真实可写路径。
 *
 * 为什么必须走原生：Dart 的 `Directory.systemTemp` 在 Android 上映射到
 * `code_cache`（会被系统清空），而真正适合放用户数据的位置是
 * `getExternalFilesDir()`（/sdcard/Android/data/<pkg>/files，免权限、
 * 文件管理器可见、卸载才删）。这个路径只有 Android API 能拿到，
 * 不引 path_provider 插件的话就必须自己开一个 channel。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "dsh/paths"

    /**
     * 把系统 libssl / libcrypto 与 CA bundle 准备到 `filesDir/dsh/ssl`。
     *
     * 为什么必须复制：Android 7+ 的 linker namespace 只允许 app 访问
     * permitted_paths（/data/data/<pkg> 等），/system/lib64 被拒，dlopen 报
     * "is not accessible for the namespace"。复制到私有目录后绝对路径可 dlopen。
     *
     * 为什么放在 `filesDir/dsh/ssl`：内核拿到的 homeDir 是
     * `filesDir/dsh`（见 DshPaths.appSupportDir），于是它能用
     * `<homeDir>/ssl/libssl.so` 自洽定位，不需要环境变量或额外通道。
     */
    private fun prepareSslAssets() {
        // 注意：内核的 homeDir 是 `appSupportDir()`，它返回
        // `filesDir.parentFile/dsh` = /data/data/<pkg>/dsh（不是 filesDir/dsh）。
        // ssl 目录必须跟着它走，否则内核找不到 <homeDir>/ssl。
        val dir = File(File(filesDir.parentFile, "dsh"), "ssl")
        if (!dir.exists()) dir.mkdirs()
        val libDirs = listOf(
            "/apex/com.android.conscrypt/lib64",
            "/system/lib64",
            "/system/lib",
        )
        for (name in listOf("libcrypto.so", "libssl.so")) {
            val target = File(dir, name)
            val source = libDirs.map { File(it, name) }.firstOrNull { it.exists() } ?: continue
            if (target.exists() && target.length() == source.length()) continue
            try {
                source.inputStream().use { input ->
                    target.outputStream().use { output -> input.copyTo(output) }
                }
                target.setReadable(true, false)
            } catch (_: Throwable) {
                // 复制失败不影响其它功能；内核会报 TLS 不可用。
            }
        }
        prepareCaBundle(dir)
    }

    /**
     * 把「系统 + 用户安装」的全部根证书导出成单个 PEM。
     *
     * 为什么不用直接读 /system/etc/security/cacerts：
     *   1) 那是 BoringSSL 的哈希命名布局，OpenSSL 目录加载依赖 hash 匹配，
     *      两者算法不同，会「加载成功但一个证书都没进信任库」；
     *   2) **用户安装的 CA（settings → 安全 → 加密与凭据 → 安装证书）
     *      在 /data/misc/keychain/cacerts-added，app 无权读**，但它正是
     *      VPN / 企业代理 / 抓包工具的根证书所在位置。
     *
     * 正确做法：走 Java 的 AndroidCAStore —— 它把系统 CA 与用户 CA 合成
     * 一个 KeyStore，app 通过标准 API 即可枚举。这里把每个证书编码成 PEM
     * 拼进一个文件，C++ 侧按文件加载，绕开 hash 与权限两个问题。
     */
    private fun prepareCaBundle(dir: File) {
        val out = StringBuilder()
        // 1) 首选 AndroidCAStore（系统 + 用户）。
        try {
            val ks = java.security.KeyStore.getInstance("AndroidCAStore")
            ks.load(null, null)
            val aliases = ks.aliases()
            while (aliases.hasMoreElements()) {
                val alias = aliases.nextElement()
                val cert = ks.getCertificate(alias) ?: continue
                try {
                    val pem = "-----BEGIN CERTIFICATE-----\n" +
                        android.util.Base64.encodeToString(
                            cert.encoded,
                            android.util.Base64.NO_WRAP or android.util.Base64.NO_PADDING,
                        ).chunked(64).joinToString("\n") +
                        "\n-----END CERTIFICATE-----\n"
                    out.append(pem)
                } catch (_: Throwable) {
                    // 单个证书编码失败就跳过。
                }
            }
        } catch (_: Throwable) {
            // AndroidCAStore 不可用时退回文件目录（见下）。
        }
        // 2) 兜底：直接读系统目录（只有系统 CA，至少能连公网）。
        if (out.isEmpty()) {
            for (caDir in listOf(
                "/apex/com.android.conscrypt/cacerts",
                "/system/etc/security/cacerts",
            )) {
                val files = File(caDir).listFiles() ?: continue
                for (f in files) {
                    if (!f.isFile) continue
                    try {
                        out.append(f.readText()).append('\n')
                    } catch (_: Throwable) {
                    }
                }
                if (out.isNotEmpty()) break
            }
        }
        if (out.isEmpty()) return
        // 每次启动都重写：用户可能在系统设置里装了新根证书，
        // 用大小判断会一直用旧的（代价只是几十 KB 写盘）。
        val bundle = File(dir, "ca-bundle.pem")
        try {
            bundle.writeText(out.toString())
        } catch (_: Throwable) {
            // 写不了就退回系统默认路径。
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 权限相关的第二个 channel：UI 点「全访问」时直接跳系统设置页。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/permissions")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openAllFilesAccessSettings" -> {
                        openAllFilesAccessSettings()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        // 系统 OpenSSL 的拷贝：Android 7+ 的 linker namespace 禁止 app
        // dlopen /system/lib64/libssl.so，但 permitted_paths 包含
        // /data/data/<pkg>。所以启动时把 libssl/libcrypto 复制到私有目录，
        // 内核再从那里 dlopen。这是让 HTTPS 可用的关键一步。
        prepareSslAssets()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "appSupportDir" -> {
                        // 内部私有目录：随 App 卸载删除，不受「清理缓存」影响。
                        val dir = File(filesDir.parentFile, "dsh")
                        result.success(ensureDir(dir))
                    }
                    "externalFilesDir" -> {
                        // 外部私有目录：文件管理器可见，用户可往里放文件。
                        val base = getExternalFilesDir(null)
                        if (base == null) {
                            result.error("no_external", "external files dir unavailable", null)
                        } else {
                            result.success(ensureDir(File(base, "dsh")))
                        }
                    }
                    "sharedStorageRoot" -> {
                        // 共享存储根。API 30+ 需要 MANAGE_EXTERNAL_STORAGE 才能真正读写。
                        result.success(Environment.getExternalStorageDirectory().absolutePath)
                    }
                    "sslDebug" -> {
                        // 诊断：报告 ssl 目录里有啥、多大。用来确认复制是否成功。
                        val dir = File(File(filesDir.parentFile, "dsh"), "ssl")
                        val items = (dir.listFiles() ?: emptyArray()).map {
                            it.name + ":" + it.length()
                        }
                        result.success(items.joinToString(",") + " | dir=" + dir.absolutePath)
                    }
                    "hasAllFilesAccess" -> {
                        val granted = if (android.os.Build.VERSION.SDK_INT >= 30) {
                            Environment.isExternalStorageManager()
                        } else {
                            true
                        }
                        result.success(granted)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun openAllFilesAccessSettings() {
        if (android.os.Build.VERSION.SDK_INT < 30) return
        val intent = android.content.Intent(
            android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
            android.net.Uri.parse("package:$packageName"),
        )
        intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            startActivity(intent)
        } catch (e: Exception) {
            // 个别 ROM 没有这个页面，退到总列表。
            startActivity(
                android.content.Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                    .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        }
    }

    private fun ensureDir(dir: File): String {
        if (!dir.exists()) dir.mkdirs()
        return dir.absolutePath
    }
}