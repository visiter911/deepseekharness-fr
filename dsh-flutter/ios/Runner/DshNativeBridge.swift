import AVFoundation
import Dispatch
import Flutter
import Foundation
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// 原生半边（iOS）：路径 / 权限 / 系统选择器。
///
/// 与 Android `MainActivity.kt` 的三个 MethodChannel 一一对应，**方法名、参数、
/// 返回 JSON 的 key 全部对齐**，避免 Dart 侧解析崩：
///   * `dsh/paths`       —— appSupportDir / externalFilesDir / sharedStorageRoot / sslDebug / hasAllFilesAccess
///   * `dsh/files`       —— pickImages / pickFiles / grantFiles（workspaceRoot）
///   * `dsh/permissions` —— openAllFilesAccessSettings / getPermissionStatus / requestPermissions
///
/// 返回契约（与 Android 一致）：
///   选择结果 = `[["uri": String, "name": String, "size": Int, "mimeType": String, "path": String]]`；
///   **取消 = 空数组**（不是 error）；选择器不可用 = error(code: "picker_unavailable")；
///   权限结果 = `["granted": Bool, "results": [String: Bool]]`。
final class DshNativeBridge: NSObject {

  // MARK: - 常量（与 Android 侧同口径）

  private static let pickedDirName = "picked"
  private static let grantDirName = "_grants"
  /// 单次选择的总字节上限：防止把缓存写爆（Android 同值）。
  private static let maxPickTotalBytes: Int64 = 512 * 1024 * 1024
  /// 图片最长边上限（Android 同值，1.9.24 真机 CONTEXT_WINDOW_EXCEEDED）。
  private static let imageMaxEdgePx: CGFloat = 1568
  private static let imageJPEGQualityStart: CGFloat = 0.8
  private static let imageTargetBytes = 300 * 1024
  private static let imageJPEGQualityFloor: CGFloat = 0.45
  private static let imageShrinkStepPct: CGFloat = 0.8
  private static let imageShrinkRounds = 4

  private weak var registrar: FlutterPluginRegistrar?
  private var pendingPick: FlutterResult?
  private var pendingPickGrantRoot: String?

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    super.init()
  }

  /// 注册三个通道（幂等）。由 AppDelegate 的 didInitializeImplicitFlutterEngine 调用。
  func register(with registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    let paths = FlutterMethodChannel(name: "dsh/paths", binaryMessenger: registrar.messenger())
    paths.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handlePaths(call, result)
    }
    let files = FlutterMethodChannel(name: "dsh/files", binaryMessenger: registrar.messenger())
    files.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handleFiles(call, result)
    }
    let permissions = FlutterMethodChannel(name: "dsh/permissions", binaryMessenger: registrar.messenger())
    permissions.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handlePermissions(call, result)
    }
  }

  // MARK: - 目录

  /// 内核 homeDir 的父级，等价 Android `filesDir.parent/dsh`。
  private var appSupportDir: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    return base.appendingPathComponent("dsh", isDirectory: true)
  }

  /// 等价 Android `getExternalFilesDir(null)/dsh`；Info.plist 开了 UIFileSharingEnabled，
  /// 用户在「文件」App 里能看到这个目录。
  private var documentsDshDir: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("dsh", isDirectory: true)
  }

  @discardableResult
  private func ensureDir(_ url: URL) -> String {
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
  }

  // MARK: - dsh/paths

  private func handlePaths(_ call: FlutterMethodCall, _ result: FlutterResult) {
    switch call.method {
    case "appSupportDir":
      result(ensureDir(appSupportDir))
    case "externalFilesDir":
      result(ensureDir(documentsDshDir))
    case "sharedStorageRoot":
      // 返回 nil（Dart 侧 `DshPaths.sharedStorageRoot()` 是 String?，null 表示「本平台没有」）。
      // 为什么不返回 Documents：g1 的 `_useFullAccess` 会把它当 workspaceRoot 发给远程 host，
      // 而 iOS 沙盒路径在 host 上并不存在 —— 会给 agent 一个不存在的坏工作区。
      result(nil)
    case "sslDebug":
      // iOS 用系统 Security.framework，没有可列的 ssl 库；保持与 Android 同形的字符串。
      let sslDir = appSupportDir.appendingPathComponent("ssl", isDirectory: true)
      try? FileManager.default.createDirectory(at: sslDir, withIntermediateDirectories: true)
      let items = (try? FileManager.default.contentsOfDirectory(atPath: sslDir.path)) ?? []
      let joined = items.map { name -> String in
        let path = sslDir.appendingPathComponent(name).path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return name + ":" + String(size)
      }.joined(separator: ",")
      result(joined + " | dir=" + sslDir.path)
    case "hasAllFilesAccess":
      // iOS 没有「所有文件访问」权限：沙盒内始终可读，与 Android >= 30 的语义对齐。
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - dsh/permissions

  private func handlePermissions(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "openAllFilesAccessSettings":
      // iOS 没有「所有文件访问」设置页：打开本 App 的系统设置，语义与 Android 引导一致，且不抛。
      DispatchQueue.main.async {
        if let url = URL(string: UIApplication.openSettingsURLString) {
          UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
      }
      result(true)
    case "getPermissionStatus":
      result(permissionStatus())
    case "requestPermissions":
      let args = call.arguments as? [String: Any]
      let names = (args?["permissions"] as? [String]) ?? []
      requestPermissions(names, result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 快照。key 与 Android `permissionStatus()` 同形：短名 → 是否已授权。
  private func permissionStatus() -> [String: Any] {
    var results: [String: Bool] = [:]
    results["camera"] = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    results["microphone"] = AVAudioSession.sharedInstance().recordPermission == .granted
    let photoStatus = photoAuthorizationStatus()
    results["photos"] = (photoStatus == .authorized || photoStatus == .limited)
    results["notifications"] = notificationGrantedCache ?? false
    results["files"] = true  // 沙盒：没有「所有文件」权限概念
    return ["granted": results.values.allSatisfy { $0 }, "results": results]
  }

  private func photoAuthorizationStatus() -> PHAuthorizationStatus {
    PHPhotoLibrary.authorizationStatus(for: .readWrite)
  }

  /// 通知授权是异步查询，这里缓存最近一次结果（AppDelegate 启动时刷新）。
  private var notificationGrantedCache: Bool?

  func refreshNotificationCache() {
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let granted = (settings.authorizationStatus == .authorized
        || settings.authorizationStatus == .provisional)
      DispatchQueue.main.async { [weak self] in self?.notificationGrantedCache = granted }
    }
  }

  /// 逐个请求；全部完成后回 `["granted": Bool, "results": [String: Bool]]`。
  /// `names` 为空 = 请求全部功能相关权限（与 Android「应多尽多申请」一致）。
  private func requestPermissions(_ names: [String], _ result: @escaping FlutterResult) {
    let wanted = names.isEmpty ? ["camera", "microphone", "photos", "notifications"] : names
    var results: [String: Bool] = [:]
    var remaining = wanted.count
    func done(_ key: String, _ granted: Bool) {
      results[key] = granted
      remaining -= 1
      if remaining == 0 {
        result(["granted": results.values.allSatisfy { $0 }, "results": results])
      }
    }
    if remaining == 0 {
      result(["granted": true, "results": [String: Bool]()])
      return
    }
    for name in wanted {
      switch name {
      case "camera", "microphone":
        let media: AVMediaType = (name == "camera") ? .video : .audio
        AVCaptureDevice.requestAccess(for: media) { granted in
          DispatchQueue.main.async { done(name, granted) }
        }
      case "photos":
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
          let granted = (status == .authorized || status == .limited)
          DispatchQueue.main.async { done(name, granted) }
        }
      case "notifications":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
          DispatchQueue.main.async { done(name, granted) }
        }
      default:
        done(name, false)
      }
    }
  }
  // MARK: - dsh/files

  private func handleFiles(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "pickImages":
      presentPicker(wantsImages: true, grantRoot: nil, result: result)
    case "pickFiles":
      presentPicker(wantsImages: false, grantRoot: nil, result: result)
    case "grantFiles":
      let args = call.arguments as? [String: Any]
      let root = args?["workspaceRoot"] as? String
      guard let root, !root.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        result(FlutterError(code: "no_workspace", message: "workspace root unavailable", details: nil))
        return
      }
      presentPicker(wantsImages: false, grantRoot: root, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// `wantsImages` = true 走 PHPicker（图片/视频，压缩后入库）；否则走 UIDocumentPicker（任意文件）。
  private func presentPicker(wantsImages: Bool, grantRoot: String?, result: @escaping FlutterResult) {
    guard pendingPick == nil else {
      // 已有选择在进行：与 Android 一致，回空数组（不叠窗、不报错）。
      result([])
      return
    }
    pendingPick = result
    pendingPickGrantRoot = grantRoot
    DispatchQueue.main.async { [weak self] in
      guard let self, let host = self.topViewController() else {
        self?.pendingPick = nil
        self?.pendingPickGrantRoot = nil
        result(FlutterError(code: "picker_unavailable", message: "no system file picker available", details: nil))
        return
      }
      if wantsImages {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0  // 0 = 不限（允许多选）
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        host.present(picker, animated: true)
      } else {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        host.present(picker, animated: true)
      }
    }
  }

  private func topViewController() -> UIViewController? {
    let root = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }?
      .rootViewController
    var top = root
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  // MARK: - 落盘与 JSON

  /// 把内容写进 `dir`，返回与 Android 同形的 map；失败返回空 map（调用方跳过）。
  ///
  /// `uri` 指向**最终落盘文件**（改名/去重后仍与 `path` 一致），与 Android 的
  /// `uri.toString()` 语义同源；原始来源（content:// 或 file://）只作为诊断信息。
  private func store(data: Data, suggestedName: String, mimeType: String,
                     uriDescription: String, dir: URL) -> [String: Any] {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let name = uniqueName(in: dir, preferred: sanitize(suggestedName))
    let target = dir.appendingPathComponent(name)
    do { try data.write(to: target, options: .atomic) } catch { return [:] }
    _ = uriDescription  // 仅诊断用；对外契约里的 uri 是落盘后的文件 URL
    return [
      "uri": target.absoluteString,
      "name": name,
      "size": data.count,
      "mimeType": mimeType,
      "path": target.path,
    ]
  }

  private func mimeType(for url: URL) -> String {
    if let type = UTType(filenameExtension: url.pathExtension), let mime = type.preferredMIMEType {
      return mime
    }
    return "application/octet-stream"
  }

  /// 按**文件字节魔数**判定真实图片类型；识别不出返回 nil。
  ///
  /// 为什么不能只看扩展名：PHPicker 给的临时文件常是无扩展名的 UUID，扩展名不可靠；
  /// 而内核（ImageRefFromJson / DetectImage）是按字节判类型的，MIME 与字节不符会直接
  /// `IMAGE_TYPE_MISMATCH`，整条上传失败。
  private func sniffImageMime(_ data: Data) -> String? {
    let head = data.prefix(16)
    if head.count >= 3 {
      let b0 = head[head.startIndex]
      let b1 = head[head.startIndex + 1]
      let b2 = head[head.startIndex + 2]
      if b0 == 0xFF, b1 == 0xD8, b2 == 0xFF { return "image/jpeg" }
      if b0 == 0x89, b1 == 0x50, b2 == 0x4E { return "image/png" }  // \x89PNG
      if b0 == 0x47, b1 == 0x49, b2 == 0x46 { return "image/gif" }   // GIF
    }
    // WebP = RIFF 容器 + 第 8..11 字节 "WEBP"（只判 RIFF 会把 WAV/AVI 也误认成 webp）。
    let head12w = data.prefix(12)
    if head12w.count >= 12 {
      let bytes = [UInt8](head12w)
      if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
         bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
        return "image/webp"
      }
    }
    let head12 = data.prefix(12)
    if head12.count >= 12 {
      let brand = head12.subdata(in: head12.startIndex.advanced(by: 8)..<head12.startIndex.advanced(by: 12))
      let brandText = String(data: brand, encoding: .ascii) ?? ""
      if brandText.hasPrefix("heic") || brandText.hasPrefix("heix")
        || brandText.hasPrefix("mif1") || brandText.hasPrefix("hevc") { return "image/heic" }
    }
    return nil
  }

  /// 由 MIME 取一致的文件扩展名（原样回退时保证「扩展名 / MIME / 字节」三者同源）。
  private func fileExtension(forMime mime: String) -> String {
    if let type = UTType(mimeType: mime), let ext = type.preferredFilenameExtension {
      return ext
    }
    return "bin"
  }

  /// 确保文件名扩展与 mime 一致：扩展不符时按 mime 重写扩展（无扩展名则追加）。
  private func nameWithExtension(_ name: String, matching mime: String) -> String {
    let wanted = fileExtension(forMime: mime)
    let current = (name as NSString).pathExtension.lowercased()
    if !current.isEmpty, let type = UTType(filenameExtension: current),
       let currentMime = type.preferredMIMEType,
       currentMime.lowercased() == mime.lowercased() {
      return name
    }
    let stem = (name as NSString).deletingPathExtension
    let base = stem.isEmpty ? "image" : stem
    return base + "." + wanted
  }

  /// 只留纯文件名，防路径穿越：`..`、`.`、空名、带分隔符的名字一律收敛到安全值。
  private func sanitize(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let nonEmpty = trimmed.isEmpty ? "file" : trimmed
    let base = (nonEmpty as NSString).lastPathComponent
    // lastPathComponent 对 ".." / "." 会原样返回，必须再挡一次。
    if base == "." || base == ".." || base.isEmpty { return "file" }
    // 目录分隔符与控制字符不进文件名。
    var safe = base.replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: ":", with: "_")
    safe = safe.components(separatedBy: .controlCharacters).joined()
    if safe == "." || safe == ".." || safe.isEmpty { return "file" }
    return safe
  }

  /// 同名冲突加序号：同一文件选两次也不会互相覆盖（与 Android `uniqueName` 一致）。
  private func uniqueName(in dir: URL, preferred name: String) -> String {
    let fm = FileManager.default
    if !fm.fileExists(atPath: dir.appendingPathComponent(name).path) { return name }
    let stem = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    var index = 1
    while true {
      let candidate = ext.isEmpty ? stem + "(" + String(index) + ")"
        : stem + "(" + String(index) + ")." + ext
      if !fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) { return candidate }
      index += 1
    }
  }

  /// 图片压缩（与 Android `compressImage` 同口径：限最长边 + JPEG 有损 + 降质量/缩边两段降）。
  private func compressImage(data: Data, originalName: String, dir: URL) -> [String: Any]? {
    guard let source = UIImage(data: data) else { return nil }
    var current = source
    let longest = max(source.size.width, source.size.height)
    if longest > DshNativeBridge.imageMaxEdgePx {
      let scale = DshNativeBridge.imageMaxEdgePx / longest
      current = renderResized(source, width: max(1, source.size.width * scale),
                              height: max(1, source.size.height * scale))
    }
    guard var encoded = current.jpegData(compressionQuality: DshNativeBridge.imageJPEGQualityStart) else { return nil }
    var round = 0
    while encoded.count > DshNativeBridge.imageTargetBytes {
      var quality = DshNativeBridge.imageJPEGQualityStart - 0.15
      var hit = false
      while quality >= DshNativeBridge.imageJPEGQualityFloor {
        if let candidate = current.jpegData(compressionQuality: quality),
           candidate.count <= DshNativeBridge.imageTargetBytes {
          encoded = candidate
          hit = true
          break
        }
        quality -= 0.15
      }
      if hit { break }
      if round >= DshNativeBridge.imageShrinkRounds { break }
      current = renderResized(current,
                              width: max(1, current.size.width * DshNativeBridge.imageShrinkStepPct),
                              height: max(1, current.size.height * DshNativeBridge.imageShrinkStepPct))
      if let again = current.jpegData(compressionQuality: DshNativeBridge.imageJPEGQualityStart) {
        encoded = again
      }
      round += 1
    }
    let stem = (originalName as NSString).deletingPathExtension
    let name = stem.isEmpty ? "image.jpg" : stem + ".jpg"
    return store(data: encoded, suggestedName: name, mimeType: "image/jpeg",
                 uriDescription: "file://" + dir.path + "/" + name, dir: dir)
  }

  /// 缩放到目标尺寸；PNG/HEIC 的 alpha 铺白底再转 JPEG（与 Android 一致）。
  private func renderResized(_ image: UIImage, width: CGFloat, height: CGFloat) -> UIImage {
    let target = CGSize(width: width, height: height)
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = true
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
      UIColor.white.setFill()
      UIBezierPath(rect: CGRect(origin: .zero, size: target)).fill()
      image.draw(in: CGRect(origin: .zero, size: target))
    }
  }

}

// MARK: - PHPickerViewControllerDelegate（pickImages）

extension DshNativeBridge: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    let pending = pendingPick
    pendingPick = nil
    pendingPickGrantRoot = nil
    guard let pending else { return }
    if results.isEmpty { pending([]); return }  // 取消 = 空数组（与 Android 一致）
    let dir = appSupportDir.appendingPathComponent(DshNativeBridge.pickedDirName, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let group = DispatchGroup()
    let lock = NSLock()
    var items: [[String: Any]] = []
    var total: Int64 = 0
    for provider in results {
      group.enter()
      // **按 provider 实际支持的类型选 identifier**：
      // PHPicker 允许 .images + .videos，统一用 UTType.image 去 load 视频会直接失败并被
      // 静默跳过（选视频后什么也拿不到）。这里先按一致性判断，再退回可加载的那一个。
      let wantsImage = provider.itemProvider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
      let wantsMovie = provider.itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
      let typeIdentifier: String = wantsImage
        ? UTType.image.identifier
        : (wantsMovie ? UTType.movie.identifier : UTType.audiovisualContent.identifier)
      // 建议文件名：优先 PHPicker 的 suggestedName（真名），临时文件名是 UUID 无意义。
      let suggested = provider.itemProvider.suggestedName
      let fallbackName = wantsImage ? "image.jpg" : "video.mov"
      provider.itemProvider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
        defer { group.leave() }
        guard let self, let url, let data = try? Data(contentsOf: url) else { return }
        lock.lock(); defer { lock.unlock() }
        if total + Int64(data.count) > DshNativeBridge.maxPickTotalBytes { return }
        total += Int64(data.count)
        let sourceURI = url.absoluteString
        let name = suggested ?? fallbackName
        if wantsImage, let map = self.compressImage(data: data, originalName: name, dir: dir),
           !map.isEmpty {
          items.append(map)
        } else {
          // 视频 / 压缩失败的图片：原样落盘（不做 JPEG 重编码，否则视频会被毁掉）。
          //
          // **MIME 必须与真实字节一致**：PNG/HEIC/GIF 回退时若仍写 image/jpeg，内核
          // ImageRefFromJson / DetectImage 会 IMAGE_TYPE_MISMATCH，整条上传失败。
          // 优先级：字节魔数（最可靠）→ 临时文件扩展名 → provider 声明类型 → 兜底。
          let mime: String = (wantsImage ? self.sniffImageMime(data) : nil)
            ?? (self.mimeType(for: url) != "application/octet-stream" ? self.mimeType(for: url) : nil)
            ?? typeIdentifier
          let mappedName = wantsImage ? self.nameWithExtension(name, matching: mime) : name
          let map = self.store(data: data, suggestedName: mappedName,
                               mimeType: mime, uriDescription: sourceURI, dir: dir)
          if !map.isEmpty { items.append(map) }
        }
      }
    }
    group.notify(queue: .main) { pending(items) }
  }
}

// MARK: - UIDocumentPickerDelegate（pickFiles / grantFiles）

extension DshNativeBridge: UIDocumentPickerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    controller.dismiss(animated: true)
    let pending = pendingPick
    let grantRoot = pendingPickGrantRoot
    pendingPick = nil
    pendingPickGrantRoot = nil
    guard let pending else { return }
    if urls.isEmpty { pending([]); return }
    // grantFiles：复制进 <workspaceRoot>/_grants，返回与 Android 同形的 item。
    let dir: URL
    if let grantRoot, !grantRoot.isEmpty {
      dir = URL(fileURLWithPath: grantRoot).appendingPathComponent(DshNativeBridge.grantDirName, isDirectory: true)
    } else {
      dir = appSupportDir.appendingPathComponent(DshNativeBridge.pickedDirName, isDirectory: true)
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var items: [[String: Any]] = []
    var total: Int64 = 0
    for url in urls {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      guard let data = try? Data(contentsOf: url) else { continue }
      if total + Int64(data.count) > DshNativeBridge.maxPickTotalBytes { continue }
      total += Int64(data.count)
      let map = store(data: data, suggestedName: url.lastPathComponent,
                      mimeType: mimeType(for: url), uriDescription: url.absoluteString, dir: dir)
      if !map.isEmpty { items.append(map) }
    }
    pending(items)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    controller.dismiss(animated: true)
    let pending = pendingPick
    pendingPick = nil
    pendingPickGrantRoot = nil
    pending?([])  // 取消 = 空数组
  }
}
