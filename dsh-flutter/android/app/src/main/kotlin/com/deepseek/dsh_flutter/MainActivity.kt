package com.deepseek.dsh_flutter

import android.Manifest
import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.media.ExifInterface
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.MediaStore
import java.io.IOException
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.OpenableColumns
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.zip.ZipInputStream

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

    /** 本次选择是否要压缩图片（pickImages=true，pickFiles=false）。 */
    private var pickCompressImages: Boolean = false

    /** 本次选择是否是「授权文件给 Agent」：真时走 SAF 持久授权 + 复制到目标目录。 */
    private var pickGrantRoot: String? = null


    companion object {
        /** 日志 tag（SSL/CA 相关，release 里也只打 info/warn）。 */
        private const val TAG = "DshSsl"
        private const val PERMISSION_REQUEST_CODE = 4701
        private const val PICK_REQUEST_CODE = 4702
        private const val PREFS_NAME = "dsh_permissions"
        private const val PICKED_DIR = "picked"

        /** 授权副本的目录名（workspace 下可见；agent 的 read/glob/grep 用相对路径访问）。 */
        private const val GRANT_DIR_NAME = "_grants"

        /** 单次选择的总字节上限：防止把缓存写爆。 */
        private const val MAX_PICK_TOTAL_BYTES = 512L * 1024 * 1024

        // ---- 图片入库前的规范化（1.9.24 真机 CONTEXT_WINDOW_EXCEEDED）----
        //
        // 现场：一张 2.9 MB 的原图原样 base64 进请求 ≈ 3.9M 字符，网关按约 1 字符
        // 1 token 计 → 4.2M tokens，超过 1M 上下文窗口，整轮 400。
        // 做法与系统相册缩略图同口径：限定最长边 + JPEG 有损压缩；
        // 内核侧还有一道总预算兜底（llm_headers::kLlmImageBudgetBytes），两边都守。
        /** 图片最长边上限（像素）。1568 是主流多模态蒸馏的常用上限。 */
        private const val IMAGE_MAX_EDGE_PX = 1568

        /** JPEG 起始质量。 */
        private const val IMAGE_JPEG_QUALITY_START = 80

        /** 压缩后目标体积：超过就继续降质量 / 缩边。 */
        private const val IMAGE_TARGET_BYTES = 300L * 1024

        /** 质量下降的下限；到下限仍超目标就缩边重试。 */
        private const val IMAGE_JPEG_QUALITY_FLOOR = 45

        /** 缩边的步长（百分比）。 */
        private const val IMAGE_SHRINK_STEP_PCT = 80

        /** 最多缩边几轮（每轮乘 0.8）。 */
        private const val IMAGE_SHRINK_ROUNDS = 4

    }
    private fun prepareSslAssets() {
        // 注意：内核的 homeDir 是 appSupportDir()，它返回 filesDir.parentFile/dsh
        // （/data/data/<pkg>/dsh）。ssl 目录必须跟着它走，否则内核找不到 <homeDir>/ssl。
        val dir = File(File(filesDir.parentFile, "dsh"), "ssl")
        if (!dir.exists()) dir.mkdirs()
        prepareSslLibsFromAssets(dir)
        prepareCaBundle(dir)
    }

    /**
     * 从 APK 自带的 pwsh 包里取 OpenSSL 3 的 libssl / libcrypto。
     *
     * 为什么不再用系统的：HarmonyOS 4.2 的 system/lib64/libssl.so 是 2018 年的
     * BoringSSL（缺 SSL_set1_host，内核一加载就 TLS 不可用），且没有
     * apex/com.android.conscrypt。pwsh 包里本来就是 OpenSSL 3。
     *
     * 四个 entry 都要拷：ELF 头的 SONAME/DT_NEEDED 用 .so.3 版本名
     * （libssl.so -> SONAME libssl.so.3, NEEDED libcrypto.so.3），只放普通名时
     * 动态链接器找不到 libcrypto.so.3，libssl 一加载就失败。.so 与 .so.3 在 zip
     * 里同字节（CRC 相同），多占 6 MB 私有盘、不增加 APK 体积。
     *
     * 资产路径必须是 flutter_assets 下（AssetManager 相对 assets/，不带前缀）。
     * 幂等（长度相同就跳过）、临时文件 + renameTo 原子替换、失败回退系统库。
     */
    private fun prepareSslLibsFromAssets(sslDir: File) {
        val abi = selectedPwshAbi() ?: run {
            android.util.Log.w(TAG, "ssl: unsupported ABI ${Build.SUPPORTED_ABIS.joinToString()}")
            return
        }
        val zipName = "pwsh-bionic-$abi.zip"
        val assetPath = "flutter_assets/assets/pwsh/$zipName"
        var opened = false
        try {
            assets.open(assetPath).use { raw ->
                opened = true
                android.util.Log.i(TAG, "ssl: opened asset $assetPath")
                ZipInputStream(raw).use { zip ->
                    val base = "pwsh-bionic-$abi/"
                    val names = listOf("libssl.so", "libcrypto.so", "libssl.so.3", "libcrypto.so.3")
                    val wanted = names.map { base + it }.toSet()
                    val done = mutableSetOf<String>()
                    while (done.size < wanted.size) {
                        val entry = zip.nextEntry ?: break
                        val entryName = entry.name ?: continue
                        if (entryName !in wanted) continue
                        done.add(entryName)
                        val target = File(sslDir, entryName.substringAfterLast('/'))
                        if (target.exists() && target.length() == entry.size) {
                            android.util.Log.i(TAG, "ssl: keep $entryName ($entry.size bytes)")
                            continue
                        }
                        val tmp = File(sslDir, target.name + ".tmp")
                        try {
                            tmp.outputStream().use { out -> zip.copyTo(out) }
                            if (!tmp.renameTo(target)) tmp.delete()
                            target.setReadable(true, false)
                            android.util.Log.i(TAG, "ssl: extracted $entryName -> $target.absolutePath ($target.length bytes)")
                        } catch (e: Throwable) {
                            tmp.delete()
                            android.util.Log.w(TAG, "ssl: extract $entryName failed", e)
                        }
                    }
                    if (!done.containsAll(wanted)) {
                        android.util.Log.w(TAG, "ssl: missing ${wanted - done} in $assetPath")
                    }
                }
            }
        } catch (e: Throwable) {
            if (!opened) {
                val listed = runCatching { assets.list("flutter_assets/assets/pwsh/")?.joinToString() }.getOrNull()
                android.util.Log.w(TAG, "ssl: open $assetPath failed (listed = $listed), fallback to system", e)
            }
        }
        val libDirs = listOf(
            "/apex/com.android.conscrypt/lib64",
            "/vendor/lib64",
            "/system/lib64",
            "/system/lib",
        )
        for (name in listOf("libcrypto.so", "libssl.so")) {
            val target = File(sslDir, name)
            if (target.exists() && target.length() > 0) continue
            val source = libDirs.map { File(it, name) }.firstOrNull { it.exists() } ?: continue
            try {
                val tmp = File(sslDir, name + ".tmp")
                source.inputStream().use { input ->
                    tmp.outputStream().use { output -> input.copyTo(output) }
                }
                if (!tmp.renameTo(target)) tmp.delete()
                target.setReadable(true, false)
                android.util.Log.w(TAG, "ssl: $name from system $source (not OpenSSL3)")
            } catch (_: Throwable) {
            }
        }
    }

    /** 按设备 ABI 选 pwsh 包后缀（与 lib/dsh/pwsh_install.dart 同一套口径）。 */
    private fun selectedPwshAbi(): String? {
        for (abi in Build.SUPPORTED_ABIS) {
            when (abi) {
                "arm64-v8a" -> return "arm64"
                "x86_64" -> return "x64"
                else -> Unit
            }
        }
        return null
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
                    // 1.9.39 修复：Base64 只能用 NO_WRAP（NO_PADDING 会省掉 '='，OpenSSL 3 拒收）。
                    out.append(
                        PemBundle.pemOf(
                            android.util.Base64.encodeToString(cert.encoded, android.util.Base64.NO_WRAP),
                        ),
                    )
                } catch (_: Throwable) {
                    // 单个证书编码失败就跳过。
                }
            }
        } catch (_: Throwable) {
            // AndroidCAStore 不可用时退回文件目录（见下）。
        }
        // 2) 兜底：把**所有**能读到的 CA 目录都并进来（HarmonyOS 没有 apex/conscrypt，
        //    但 system/etc/security/cacerts 与 system/security/cacerts 至少有一个在；
        //    老实现「第一个非空就停」，会漏掉另一处的系统根）。
        for (caDir in listOf(
            "/apex/com.android.conscrypt/cacerts",
            "/system/etc/security/cacerts",
            "/system/security/cacerts",
            "/data/misc/keychain/cacerts-added",
        )) {
            val files = File(caDir).listFiles() ?: continue
            for (f in files) {
                if (!f.isFile) continue
                try {
                    out.append(f.readText().trimEnd()).append('\n')
                } catch (_: Throwable) {
                }
            }
        }
        if (out.isEmpty()) {
            android.util.Log.w(TAG, "ca: no CA found (AndroidCAStore and all cacerts dirs empty)")
            return
        }
        val pemText = out.toString()
        if (!PemBundle.isSane(pemText)) {
            android.util.Log.w(TAG, "ca: bundle sanity check failed; skip writing")
            return
        }
        // 每次启动都重写：用户可能在系统设置里装了新根证书，
        // 用大小判断会一直用旧的（代价只是几十 KB 写盘）。
        val bundle = File(dir, "ca-bundle.pem")
        try {
            bundle.writeText(pemText)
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
                // pickImages：图片压缩后再入库；pickFiles：文件附件按原样。
                "pickImages" -> launchPicker(arrayOf("image/*", "video/*"), true, result)
                "pickFiles" -> launchPicker(null, false, result)
                // SAF 逐次授权：用户选文件 → 取持久 URI 权限 → 复制到 <workspace>/_grants。
                "grantFiles" -> {
                    val root: String? = call.argument<String>("workspaceRoot")
                    if (root.isNullOrBlank()) {
                        result.error("no_workspace", "workspace root unavailable", null)
                    } else {
                        launchPicker(null, false, result, grantRoot = root)
                    }
                }
                // P2P 接收到的文件存进系统「下载」目录（见 saveFileToDownloads）。
                "saveFile" -> saveFileToDownloads(call, result)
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
    private fun launchPicker(
        mimeTypes: Array<String>?,
        compressImages: Boolean,
        result: MethodChannel.Result,
        grantRoot: String? = null,
    ) {
        if (pickResult != null) {
            result.success(emptyList<Map<String, Any>>())
            return
        }
        pickMimeTypes = mimeTypes
        pickCompressImages = compressImages
        pickGrantRoot = grantRoot
        pickResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = if (mimeTypes != null && mimeTypes.size == 1) mimeTypes[0] else "*/*"
                if (mimeTypes != null && mimeTypes.size > 1) {
                    putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
                }
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                // 持久 URI 授权：只有带了这两个标志，takePersistableUriPermission 才生效。
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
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
        // ---- SAF 逐次授权（grantFiles）----
        val grantRoot = pickGrantRoot
        pickGrantRoot = null
        if (grantRoot != null) {
            pending.success(grantIntoSaf(uris, grantRoot))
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
        // 记住本次是否要压缩图片：pickImages=true / pickFiles=false。
        val compressImages = pickCompressImages
        for (uri in uris) {
            try {
                val declaredName = displayName(uri)
                val declaredSize = sizeOf(uri)
                if (declaredSize > 0 && total + declaredSize > MAX_PICK_TOTAL_BYTES) {
                    pending.error(
                        "too_large",
                        "selected files exceed " + MAX_PICK_TOTAL_BYTES + " bytes",
                        null,
                    )
                    return
                }
                val declaredType = contentResolver.getType(uri) ?: "application/octet-stream"
                // 图片走压缩路径（1.9.24）：解码 → EXIF 旋转 → 限最长边 → JPEG；
                // 解不出（GIF/视频/损坏/超大解码失败）就原样复制，交给内核预算兜底。
                val compressed: PickedImage? =
                    if (compressImages && declaredType.startsWith("image/")) {
                        compressImage(uri, declaredName, dir)
                    } else {
                        null
                    }
                val target: File
                val name: String
                val mimeType: String
                if (compressed != null) {
                    target = compressed.file
                    name = compressed.name
                    mimeType = "image/jpeg"
                } else {
                    // 同名冲突加序号：同一张图选两次也不会互相覆盖。
                    name = declaredName
                    target = File(dir, uniqueName(dir, name))
                    val input = contentResolver.openInputStream(uri)
                    if (input == null) continue
                    input.use { src ->
                        target.outputStream().use { dst -> src.copyTo(dst, 64 * 1024) }
                    }
                    mimeType = declaredType
                }
                total += target.length()
                out.add(
                    linkedMapOf(
                        "uri" to uri.toString(),
                        "name" to name,
                        "size" to target.length(),
                        "mimeType" to mimeType,
                        "path" to target.absolutePath,
                    ),
                )
            } catch (_: Throwable) {
                // 单个失败不影响其余：跳过即可。
            }
        }
        pickCompressImages = false
        pending.success(out)
    }

    /** 压缩后落盘的结果：文件名与文件本身。 */
    private class PickedImage(val file: File, val name: String)


    /**
     * 把一张图片压缩后写进 [dir]（1.9.24 真机 CONTEXT_WINDOW_EXCEEDED）。
     *
     * 流程：只读尺寸做采样解码 → EXIF 旋转 → 限最长边 1568 → JPEG（质量 80 起，
     * 仍超 300 KB 就逐级降质量到 45，再不达标就每轮缩到 80% 再压，最多 4 轮）。
     * alpha 图（PNG/WebP）铺白底再转 JPEG；GIF/动图解不出多帧、HEIC 可能解不出，
     * 一律返回 null 让调用方原样复制（内核的图片总预算仍会兜住）。
     *
     * @returns 落盘的文件与建议名（扩展名 .jpg）；无法安全压缩时返回 null。
     */
    private fun compressImage(uri: Uri, originalName: String, dir: File): PickedImage? {
        val bitmap = decodeBounded(uri) ?: return null
        var oriented: Bitmap? = null
        try {
            oriented = applyExifOrientation(uri, bitmap)
            val base = if (oriented !== bitmap) oriented else bitmap
            var current = base
            var currentScaleIsOurs = false
            var round = 0
            var encoded: ByteArray
            while (true) {
                encoded = encodeJpeg(current, IMAGE_JPEG_QUALITY_START)
                if (encoded.size <= IMAGE_TARGET_BYTES) break
                var quality = IMAGE_JPEG_QUALITY_START - 15
                var hit = false
                while (quality >= IMAGE_JPEG_QUALITY_FLOOR) {
                    encoded = encodeJpeg(current, quality)
                    if (encoded.size <= IMAGE_TARGET_BYTES) {
                        hit = true
                        break
                    }
                    quality -= 15
                }
                if (hit) break
                if (round >= IMAGE_SHRINK_ROUNDS) break
                val w = maxOf(1, current.width * IMAGE_SHRINK_STEP_PCT / 100)
                val h = maxOf(1, current.height * IMAGE_SHRINK_STEP_PCT / 100)
                val next = Bitmap.createScaledBitmap(current, w, h, true)
                // 上一轮若是我们自己缩出来的图，缩完就可以回收；原图要留到 finally。
                if (currentScaleIsOurs && current !== base) current.recycle()
                current = next
                currentScaleIsOurs = true
                round++
            }
            val stem = originalName.substringBeforeLast('.', originalName)
            val name = uniqueName(dir, sanitize(stem) + ".jpg")
            val file = File(dir, name)
            file.outputStream().use { it.write(encoded) }
            return PickedImage(file, name)
        } finally {
            if (oriented != null && oriented !== bitmap) oriented.recycle()
            bitmap.recycle()
        }
    }

    /**
     * 只按尺寸采样解码，避免把 8000px 的原图整张读进内存。
     *
     * 先用 inJustDecodeBounds 读宽高，再按 [IMAGE_MAX_EDGE_PX] 算 inSampleSize（2 的幂）。
     */
    private fun decodeBounded(uri: Uri): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        try {
            contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, bounds)
            }
        } catch (_: Throwable) {
            return null
        }
        val w = bounds.outWidth
        val h = bounds.outHeight
        if (w <= 0 || h <= 0) return null
        var sample = 1
        val longest = maxOf(w, h)
        while (longest / (sample * 2) >= IMAGE_MAX_EDGE_PX) sample *= 2
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val decoded = try {
            contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
        } catch (_: Throwable) {
            null
        } ?: return null
        // 采样后若最长边仍超上限，再精确缩一次（采样只能按 2 的幂，可能不够）。
        val lw = maxOf(decoded.width, decoded.height)
        if (lw <= IMAGE_MAX_EDGE_PX) return decoded
        val scale = IMAGE_MAX_EDGE_PX.toFloat() / lw.toFloat()
        val nw = maxOf(1, (decoded.width * scale).toInt())
        val nh = maxOf(1, (decoded.height * scale).toInt())
        val scaled = Bitmap.createScaledBitmap(decoded, nw, nh, true)
        if (scaled !== decoded) decoded.recycle()
        return scaled
    }

    /** 按 EXIF 方向旋转/翻转（手机竖拍的照片像素是横的，不转会躺倒）。 */
    private fun applyExifOrientation(uri: Uri, bitmap: Bitmap): Bitmap {
        val orientation = try {
            contentResolver.openInputStream(uri)?.use { stream ->
                ExifInterface(stream).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL,
                )
            } ?: ExifInterface.ORIENTATION_NORMAL
        } catch (_: Throwable) {
            ExifInterface.ORIENTATION_NORMAL
        }
        val matrix = android.graphics.Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.postScale(-1f, 1f)
            }
            else -> return bitmap
        }
        return try {
            Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
        } catch (_: Throwable) {
            bitmap
        }
    }

    /**
     * 编码成 JPEG；带 alpha 的图先铺白底（JPEG 没有透明通道，否则透明处变黑）。
     *
     * @param quality 0..100 的 JPEG 质量。
     * @returns 编码后的字节。
     */
    private fun encodeJpeg(source: Bitmap, quality: Int): ByteArray {
        val opaque = source.hasAlpha()
        val out = java.io.ByteArrayOutputStream()
        if (opaque) {
            val flattened = Bitmap.createBitmap(
                source.width, source.height, Bitmap.Config.ARGB_8888,
            )
            val canvas = Canvas(flattened)
            canvas.drawColor(Color.WHITE)
            canvas.drawBitmap(source, 0f, 0f, null)
            flattened.compress(Bitmap.CompressFormat.JPEG, quality, out)
            flattened.recycle()
        } else {
            source.compress(Bitmap.CompressFormat.JPEG, quality, out)
        }
        return out.toByteArray()
    }


    /**
     * SAF 逐次授权：把用户选中的文档复制进 `<workspace>/_grants/`，并记下持久 URI 权限。
     *
     * 为什么要复制而不是只记 URI：内核的 read/glob/grep 走普通文件系统路径，
     * `content://` URI 它们读不了；复制一份到工作区里，agent 就能用相对路径 ' _grants/… '
     * 读到内容，且 App 重启后副本仍在。
     *
     * 权限面：只拿用户通过系统选择器**显式选中**的文档的读授权
     * （DocumentsProvider 暴露的范围，通常是 Downloads、相册、其他 App 导出的文件）；
     * 不遍历、不只读不选、不碰系统或其他 App 的私有目录。
     *
     * @param uris 系统选择器返回的文档 URI。
     * @param workspaceRoot 会话工作区的绝对路径（Dart 侧取 DshClient.currentWorkspacePath）。
     */
    private fun grantIntoSaf(uris: List<Uri>, workspaceRoot: String): List<Map<String, Any>> {
        val grantedDir = uniqueGrantDir(File(workspaceRoot, GRANT_DIR_NAME))
        val out = mutableListOf<Map<String, Any>>()
        for (uri in uris) {
            val name = displayName(uri)
            try {
                // 持久授权：只有 DocumentsProvider 且发起时带了 FLAG_GRANT_PERSISTABLE 才成功；
                // 失败不影响本次复制（只是下次重进 App 时不能再直接读原 URI）。
                try {
                    contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION,
                    )
                } catch (_: SecurityException) {
                    // 忽略：不是持久授权型 URI（例如部分厂商的临时 provider）。
                }
                val target = File(grantedDir, uniqueName(grantedDir, name))
                val input = contentResolver.openInputStream(uri)
                if (input == null) {
                    out.add(grantErrorRow(uri, name, "open_failed"))
                    continue
                }
                input.use { src -> target.outputStream().use { dst -> src.copyTo(dst, 64 * 1024) } }
                out.add(
                    linkedMapOf(
                        "uri" to uri.toString(),
                        "name" to target.name,
                        "size" to target.length(),
                        "mimeType" to (contentResolver.getType(uri) ?: "application/octet-stream"),
                        "path" to target.absolutePath,
                        "status" to "ok",
                    ),
                )
            } catch (e: Throwable) {
                out.add(grantErrorRow(uri, name, e.javaClass.simpleName))
            }
        }
        return out
    }

    /** 授权失败的一行回执（不抛出，UI 据此给出清晰提示）。 */
    private fun grantErrorRow(uri: Uri, name: String, code: String): Map<String, Any> =
        linkedMapOf(
            "uri" to uri.toString(),
            "name" to name,
            "size" to 0,
            "mimeType" to "",
            "path" to "",
            "status" to ("error:" + code),
        )

    /** 每次授权写一个新目录（同一 workspace 多次授权互不覆盖；旧授权保持原样）。 */
    private fun uniqueGrantDir(base: File): File {
        var dir = base
        var n = 0
        while (dir.exists()) {
            n += 1
            dir = File(base.parentFile, base.name + "-" + n)
        }
        dir.mkdirs()
        return dir
    }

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

    // ---------------------------------------------------------------- 保存文件

    /** `saveFile`：把 `sourcePath` 的字节保存到「下载/DSH」。
     *
     * args: `{name, sourcePath}`；返回真正落盘的**显示路径**（同名已存在时会去重
     * 加「(2)」后缀，所以调用方不能自己拼路径）。
     *
     * API 29+ 走 MediaStore.Downloads（Scoped Storage，无需写权限）；
     * API < 29 回退到应用私有的外部下载目录（同样无需权限）。
     */
    private fun saveFileToDownloads(call: MethodCall, result: MethodChannel.Result) {
        val rawName: String? = call.argument<String>("name")
        val sourcePath: String? = call.argument<String>("sourcePath")
        if (rawName.isNullOrBlank() || sourcePath.isNullOrBlank()) {
            result.error("bad_arguments", "name and sourcePath are required", null)
            return
        }
        val source = File(sourcePath)
        if (!source.isFile) {
            result.error("no_source", "source file missing: $sourcePath", null)
            return
        }
        val displayName = sanitizeFileName(rawName)
        try {
            val written: String = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                saveViaMediaStore(source, displayName)
            } else {
                saveToPrivateDownloads(source, displayName)
            }
            result.success(written)
        } catch (e: Exception) {
            result.error("save_failed", e.message ?: "save failed", null)
        }
    }

    /** 文件名净化：只取最后一段、去控制字符、非法字符替下划线；空名/点号回退。 */
    private fun sanitizeFileName(raw: String): String {
        var name = raw.replace('\\', '/')
        name = name.substring(name.lastIndexOf('/') + 1)
        name = name.filter { it.code >= 0x20 && it.code != 0x7f }
        name = name.replace(Regex("[<>:\"|?*]"), "_").trim()
        if (name.isEmpty() || name == "." || name == "..") name = "dsh-file"
        if (name.length > 200) {
            val dot = name.lastIndexOf('.')
            name = if (dot > 0 && name.length - dot <= 8) {
                name.substring(0, 200 - (name.length - dot)) + name.substring(dot)
            } else {
                name.substring(0, 200)
            }
        }
        return name
    }


    /** API 29+：MediaStore.Downloads（Scoped Storage 的标准做法）。
     *
     * 同名文件的**去重由系统完成**（部分 ROM 会改名成「(1)」），所以返回路径必须
     * 回查插入后的实际 DISPLAY_NAME，不能按请求名拼。
     */
    private fun saveViaMediaStore(source: File, displayName: String): String {
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, displayName)
            put(MediaStore.Downloads.MIME_TYPE, guessMimeType(displayName))
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/DSH")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(collection, values)
            ?: throw IOException("MediaStore rejected the insert")
        try {
            val out = contentResolver.openOutputStream(uri)
                ?: throw IOException("openOutputStream returned null")
            out.use { o -> source.inputStream().use { input -> input.copyTo(o) } }
            val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
            contentResolver.update(uri, done, null, null)
        } catch (e: Exception) {
            // 半截文件不能留在下载目录里。
            runCatching { contentResolver.delete(uri, null, null) }
            throw e
        }
        // 落盘名以**系统实际给的**为准：部分 ROM 在插入时会自动改名（如「(1)」），
        // 直接按请求的 displayName 拼路径会与真实文件对不上。插完回查 DISPLAY_NAME。
        val actualName = queryDisplayName(uri) ?: displayName
        val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "DSH")
        return File(dir, actualName).absolutePath
    }

    /** 插入后回查 MediaStore 实际落盘的 DISPLAY_NAME；查不到返回 null（调用方回退）。 */
    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(
                uri,
                arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(MediaStore.Downloads.DISPLAY_NAME)
                    if (idx >= 0) cursor.getString(idx) else null
                } else {
                    null
                }
            }
        } catch (e: Exception) {
            // 查不到就当系统按原名保存；不因此让整次保存失败。
            null
        }
    }

    /** API < 29：应用私有的外部下载目录（无需运行时权限）；重名时复用既有 `uniqueName`（`_1` 风格）。 */
    private fun saveToPrivateDownloads(source: File, displayName: String): String {
        val base = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
        val dir = File(base, "DSH").apply { mkdirs() }
        val target = File(dir, uniqueName(dir, displayName))
        source.inputStream().use { input ->
            target.outputStream().use { out -> input.copyTo(out) }
        }
        return target.absolutePath
    }

    /** 按扩展名给个粗粒度 MIME；认不出就是 octet-stream。 */
    private fun guessMimeType(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "txt", "md" -> "text/plain"
        "json" -> "application/json"
        "png" -> "image/png"
        "jpg", "jpeg" -> "image/jpeg"
        "pdf" -> "application/pdf"
        "zip" -> "application/zip"
        else -> "application/octet-stream"
    }
}
