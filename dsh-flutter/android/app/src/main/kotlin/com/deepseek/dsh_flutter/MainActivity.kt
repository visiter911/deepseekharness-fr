package com.deepseek.dsh_flutter

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.OpenableColumns
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 原生半边：路径 / 权限 / 系统文件选择器。
 *
 * 三个 MethodChannel：
 *   * dsh/paths       —— 目录与 SSL 资产（既有，本轮不动）；
 *   * dsh/permissions —— 运行时权限（既有 openAllFilesAccessSettings + 本轮新增
 *                        getPermissionStatus / requestPermissions）；
 *   * dsh/files       —— 系统文件 / 图片选择（本轮新增）。
 *
 * 权限策略（用户 2026-12-16：「应多尽多地申请权限，由用户评判」）：
 *   启动后（首帧之后，不阻塞界面）把**功能相关的危险权限**一次性交给系统弹窗；
 *   用户拒绝不崩、不重弹；被系统标为「不再询问」的，交给用户在系统设置里改。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "dsh/paths"

    /** 权限通道（既有方法 + 本轮新增方法）。 */
    private lateinit var permissionsChannel: MethodChannel

    /** 文件选择通道。 */
    private lateinit var filesChannel: MethodChannel

    /** 等待权限结果的 Dart 回调；自动申请时为空。 */
    private var permissionResult: MethodChannel.Result? = null

    /** 等待文件选择结果的 Dart 回调。 */
    private var pickResult: MethodChannel.Result? = null

    /** 选择模式的 MIME 过滤（null = 任意文件）。 */
    private var pickMimeTypes: Array<String>? = null

    companion object {
        private const val PERMISSION_REQUEST_CODE = 4701
        private const val PICK_REQUEST_CODE = 4702
        private const val PREFS_NAME = "dsh_permissions"
        private const val PICKED_DIR = "picked"

        /** 单次选择的总字节上限：防止把缓存写爆。 */
        private const val MAX_PICK_TOTAL_BYTES = 512L * 1024 * 1024
    }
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


    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 权限只在**首次启动**问一次，且放到首帧之后：不阻塞启动、不挡界面。
        window.decorView.post { requestUnaskedPermissions(null) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        permissionsChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/permissions")
        permissionsChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "openAllFilesAccessSettings" -> {
                    openAllFilesAccessSettings()
                    result.success(true)
                }
                // ---- 本轮新增（Dart 侧可随时调用）----
                "getPermissionStatus" -> result.success(permissionStatus())
                "requestPermissions" -> {
                    // 可选参数 {"permissions": ["camera", "photos", ...]}；
                    // 缺省 = 全部功能相关的危险权限。短名映射见 matchRequest。
                    val names: List<String> =
                        call.argument<List<String>>("permissions") ?: emptyList()
                    requestUnaskedPermissions(if (names.isEmpty()) null else names, result)
                }
                else -> result.notImplemented()
            }
        }

        filesChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/files")
        filesChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                // 两者都允许多选；pickImages 只给图片 / 视频的 MIME 过滤。
                "pickImages" -> launchPicker(arrayOf("image/*", "video/*"), result)
                "pickFiles" -> launchPicker(null, result)
                else -> result.notImplemented()
            }
        }

        // 系统 OpenSSL 的拷贝（让 HTTPS 可用）。既有逻辑，原样保留。
        prepareSslAssets()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "appSupportDir" -> {
                        val dir = File(filesDir.parentFile, "dsh")
                        result.success(ensureDir(dir))
                    }
                    "externalFilesDir" -> {
                        val base = getExternalFilesDir(null)
                        if (base == null) {
                            result.error("no_external", "external files dir unavailable", null)
                        } else {
                            result.success(ensureDir(File(base, "dsh")))
                        }
                    }
                    "sharedStorageRoot" -> {
                        result.success(Environment.getExternalStorageDirectory().absolutePath)
                    }
                    "sslDebug" -> {
                        val dir = File(File(filesDir.parentFile, "dsh"), "ssl")
                        val items = (dir.listFiles() ?: emptyArray()).map {
                            it.name + ":" + it.length()
                        }
                        result.success(items.joinToString(",") + " | dir=" + dir.absolutePath)
                    }
                    "hasAllFilesAccess" -> {
                        val granted = if (Build.VERSION.SDK_INT >= 30) {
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

    // ============================ 需求 1：运行时权限 ============================

    /**
     * 功能相关的危险权限，按当前 SDK 级别过滤。
     *
     * 不申请通讯录 / 短信 / 电话 / 位置 / 日历 / 身体传感器（与功能无关）。
     * READ_EXTERNAL_STORAGE 在 33+ 无效（系统按媒体类型分流），28 及以下才要
     * WRITE_EXTERNAL_STORAGE —— 与 Manifest 的 maxSdkVersion 双重把关，
     * 请求「不适用」的权限只会拿到永久拒绝，属于无意义打扰。
     */
    private fun wantedPermissions(): List<String> {
        val list = mutableListOf<String>()
        list.add(Manifest.permission.CAMERA)
        list.add(Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33) {
            list.add(Manifest.permission.READ_MEDIA_IMAGES)
            list.add(Manifest.permission.READ_MEDIA_VIDEO)
            list.add(Manifest.permission.READ_MEDIA_AUDIO)
            if (Build.VERSION.SDK_INT >= 34) {
                list.add("android.permission.READ_MEDIA_VISUAL_USER_SELECTED")
            }
            list.add(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            list.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            if (Build.VERSION.SDK_INT <= 28) {
                list.add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
        }
        return list
    }

    private fun isGranted(permission: String): Boolean =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    /** 是否已经问过一次（避免对「永久拒绝」的权限每次启动都弹）。 */
    private fun alreadyAsked(permission: String): Boolean =
        getSharedPreferences(PREFS_NAME, MODE_PRIVATE).getBoolean(permission, false)

    private fun markAsked(permissions: Collection<String>) {
        val editor = getSharedPreferences(PREFS_NAME, MODE_PRIVATE).edit()
        for (p in permissions) editor.putBoolean(p, true)
        editor.apply()
    }

    /**
     * 请求权限。
     *
     * [requested] 为 null = 启动时的自动申请（只问「从未问过且未授予」的）；
     * 非 null = 手动申请（短名或全名，已授予的直接跳过）。
     * [result] 为空表示结果没人等（自动申请）。
     */
    private fun requestUnaskedPermissions(
        requested: List<String>?,
        result: MethodChannel.Result? = null,
    ) {
        val wanted: List<String> = if (requested == null) {
            wantedPermissions()
        } else {
            wantedPermissions().filter { perm -> requested.any { r -> matchRequest(r, perm) } }
        }
        // 已授予的不问；自动申请时，问过的也不再问。
        val askable = wanted.filter {
            !isGranted(it) && (requested != null || !alreadyAsked(it))
        }
        if (askable.isEmpty() || permissionResult != null) {
            result?.success(false)
            return
        }
        permissionResult = result
        markAsked(askable)
        try {
            requestPermissions(askable.toTypedArray(), PERMISSION_REQUEST_CODE)
        } catch (_: Throwable) {
            // 极端 ROM 拒绝：不崩，直接按「没授予」回复。
            permissionResult = null
            result?.success(false)
        }
    }

    /** Dart 侧短名 -> Manifest 权限名。 */
    private fun matchRequest(request: String, permission: String): Boolean {
        val short = permission.substringAfterLast('.').lowercase()
        return when (request.trim().lowercase()) {
            "camera" -> permission == Manifest.permission.CAMERA
            "microphone", "record_audio", "audio" ->
                permission == Manifest.permission.RECORD_AUDIO
            "photos", "images" ->
                short == "read_media_images" ||
                    short == "read_external_storage" ||
                    short == "read_media_visual_user_selected"
            "videos", "video" ->
                short == "read_media_video" || short == "read_external_storage"
            "music", "audio_files" ->
                short == "read_media_audio" || short == "read_external_storage"
            "notifications" -> permission == Manifest.permission.POST_NOTIFICATIONS
            "storage" ->
                short == "read_external_storage" || short == "write_external_storage"
            else -> permission == request
        }
    }

    /** {权限短名: 是否已授予}；MANAGE_EXTERNAL_STORAGE 也报（特殊权限）。 */
    private fun permissionStatus(): Map<String, Boolean> {
        val out = LinkedHashMap<String, Boolean>()
        for (perm in wantedPermissions()) out[perm.substringAfterLast('.')] = isGranted(perm)
        out["MANAGE_EXTERNAL_STORAGE"] =
            if (Build.VERSION.SDK_INT >= 30) Environment.isExternalStorageManager() else true
        return out
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != PERMISSION_REQUEST_CODE) return
        // 只在 Dart 侧回「这一次是否全拿到」+ 明细；不重弹、不引导。
        val allGranted = grantResults.isNotEmpty() &&
            grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        val perPermission = LinkedHashMap<String, Boolean>()
        permissions.forEachIndexed { i, name ->
            perPermission[name.substringAfterLast('.')] =
                grantResults.getOrNull(i) == PackageManager.PERMISSION_GRANTED
        }
        val pending = permissionResult
        permissionResult = null
        pending?.success(mapOf("granted" to allGranted, "results" to perPermission))
    }

    // ========================= 需求 2：系统文件选择器 ==========================

    /**
     * 打开系统选择器（允许多选）。
     *
     * 用 ACTION_OPEN_DOCUMENT：返回持久可读的 document URI，且支持
     * EXTRA_ALLOW_MULTIPLE；ACTION_GET_CONTENT 在部分 ROM 上只回一条、授权也只到
     * 本次会话。minSdk 24 起都可用，这里不按 API 分流，选最稳的一种。
     */
    private fun launchPicker(mimeTypes: Array<String>?, result: MethodChannel.Result) {
        if (pickResult != null) {
            result.success(emptyList<Map<String, Any>>())
            return
        }
        pickMimeTypes = mimeTypes
        pickResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = if (mimeTypes != null && mimeTypes.size == 1) mimeTypes[0] else "*/*"
                if (mimeTypes != null && mimeTypes.size > 1) {
                    putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
                }
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            }
            startActivityForResult(intent, PICK_REQUEST_CODE)
        } catch (_: Throwable) {
            pickResult = null
            result.error("picker_unavailable", "no system file picker available", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != PICK_REQUEST_CODE) return
        val pending = pickResult ?: return
        pickResult = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            pending.success(emptyList<Map<String, Any>>())  // 取消 = 空列表
            return
        }
        val uris = mutableListOf<Uri>()
        val clip = data.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i).uri?.let { uris.add(it) }
            }
        } else {
            data.data?.let { uris.add(it) }
        }
        if (uris.isEmpty()) {
            pending.success(emptyList<Map<String, Any>>())
            return
        }
        // 复制到私有缓存：URI 授权会过期，复制后的绝对路径才是内核能读的。
        val dir = File(cacheDir, PICKED_DIR)
        try {
            dir.mkdirs()
        } catch (_: Throwable) {
        }
        val out = mutableListOf<Map<String, Any>>()
        var total = 0L
        for (uri in uris) {
            try {
                val name = displayName(uri)
                val declaredSize = sizeOf(uri)
                if (declaredSize > 0 && total + declaredSize > MAX_PICK_TOTAL_BYTES) {
                    pending.error(
                        "too_large",
                        "selected files exceed " + MAX_PICK_TOTAL_BYTES + " bytes",
                        null,
                    )
                    return
                }
                // 同名冲突加序号：同一张图选两次也不会互相覆盖。
                val target = File(dir, uniqueName(dir, name))
                val input = contentResolver.openInputStream(uri)
                if (input == null) continue
                input.use { src ->
                    target.outputStream().use { dst -> src.copyTo(dst, 64 * 1024) }
                }
                total += target.length()
                out.add(
                    linkedMapOf(
                        "uri" to uri.toString(),
                        "name" to name,
                        "size" to target.length(),
                        "mimeType" to (contentResolver.getType(uri) ?: "application/octet-stream"),
                        "path" to target.absolutePath,
                    ),
                )
            } catch (_: Throwable) {
                // 单个失败不影响其余：跳过即可。
            }
        }
        pending.success(out)
    }

    /** 显示名：先查 OpenableColumns，查不到退回 URI 末段。 */
    private fun displayName(uri: Uri): String {
        try {
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) {
                    val v = c.getString(idx)
                    if (!v.isNullOrBlank()) return sanitize(v)
                }
            }
        } catch (_: Throwable) {
        }
        return sanitize(uri.lastPathSegment ?: "file")
    }

    private fun sizeOf(uri: Uri): Long {
        try {
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(OpenableColumns.SIZE)
                if (idx >= 0 && c.moveToFirst() && !c.isNull(idx)) return c.getLong(idx)
            }
        } catch (_: Throwable) {
        }
        return -1L
    }

    /** 只留安全字符：路径穿越与分隔符一律去掉。 */
    private fun sanitize(name: String): String {
        val base = name.substringAfterLast('/').substringAfterLast('\\')
        val cleaned = base.map { ch ->
            if (ch.isLetterOrDigit() || ch == '.' || ch == '-' || ch == '_') ch else '_'
        }.joinToString("")
        return cleaned.ifEmpty { "file" }
    }

    private fun uniqueName(dir: File, name: String): String {
        if (!File(dir, name).exists()) return name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        for (i in 1..999) {
            val candidate = stem + "_" + i + ext
            if (!File(dir, candidate).exists()) return candidate
        }
        return System.currentTimeMillis().toString() + "_" + name
    }

    // ============================ 既有方法（原样保留） ============================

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
