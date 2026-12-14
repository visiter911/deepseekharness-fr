/// B2 批次：把「上次打开的页面」恢复记录真正落到磁盘的入口。
///
/// 为什么需要这个文件而不是直接在 `ui/right_panel.dart` 里写 `File`：
/// UI 层（`lib/ui/**`）不持有平台 IO 依赖，落盘路径、容错与原子性都归
/// `lib/dsh/**` 这一层（与 `lib/dsh/paths.dart`、`lib/dsh/w4_local_store.dart`
/// 同一分工）。`right_panel.dart` 只注入本文件导出的
/// [b2BrowserRestoreStore]，不碰 `dart:io`。
///
/// 原版依据：
///   * 持久键 `dsh.sidebar-browser.v1` ——
///     dsh-client-ui-sidebar-browser/src/client/browser/store.ts:23（`persist` 字段）；
///   * 记录形状 entries / index —— browser/BrowserPersistence.ts:18-33；
///   * checkpoint 只存一个地址 —— browserAddressCheckpoint，同文件 :41-44；
///   * 恢复只由显式点击触发 —— browser/BrowserController.ts:91-102
///     （「Consume initial navigation once; a saved checkpoint alone never starts a page」）；
///     所以本文件只负责**存取**，不负责「读回来就等于已恢复」——画不画恢复卡、
///     什么时候真正 load，仍由 `ui/browser_panel.dart` 按原版判据决定。
///
/// 落盘语义（逐条对应 [W4FileKeyValueStore] 的约定）：
///   * 读：文件不存在 → null（= 没存过，不是失败）；
///   * 写：整段覆盖写；先写同目录临时文件再 rename，避免进程被杀时留下半截
///     JSON（半截 JSON 读回来会被 W4FileKeyValueStore 当「坏文件 = 没存过」，
///     不会伪造出「已恢复」的状态）；
///   * 目录：`<appSupportDir>/w4/`，文件名 `sidebar-browser.json`（与持久键同名，
///     一眼能对上原版）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'w4_local_store.dart';

/// 浏览器恢复记录在 appSupportDir 下的文件名。
///
/// 与持久键 `dsh.sidebar-browser.v1` 同名（store.ts:23）：原版的键是「这一份
/// 记录」的名字，落盘后文件名延续同一身份，便于人工核对。
const String kB2BrowserRestoreFileName = 'sidebar-browser.json';

/// 浏览器恢复记录的目录名（appSupportDir 下的一级子目录）。
const String kB2W4StoreDirName = 'w4';

/// 浏览器 tab 在持久记录里的固定 id。
///
/// 手机侧栏只有一个浏览器 tab（原版是 `byTab` 多 tab，store.ts:8-9）；
/// 键里仍保留「会话 + tab」两段（`W4BrowserRestoreStore.sessionKey` +
/// 本 id），与原版按会话分片的形状一致。
const String kB2BrowserTabId = 'browser';

/// 解析持久文件路径：`<appSupportDir>/w4/sidebar-browser.json`。
///
/// `DshPaths.appSupportDir()` 在 Android 上走原生 MethodChannel 拿
/// `/data/user/0/<pkg>/dsh`（paths.dart:16-24），桌面调试回落到
/// systemTemp/dsh；两种情况都是持久目录，不会随缓存清理消失。
Future<String> b2BrowserRestoreFilePath() async =>
    '${await DshPaths.appSupportDir()}/$kB2W4StoreDirName/$kB2BrowserRestoreFileName';

/// 读整段文本：文件不存在返回 null（= 从没存过）。
///
/// 只把「文件不存在」当「没有记录」；读权限错误、IO 错误一律抛给上层，
/// 由 [W4FileKeyValueStore.readAll] 之外的调用方决定怎么提示——不把读失败
/// 伪装成「没有记录」以外的任何成功态。
Future<String?> b2ReadJsonText(String path) async {
  final File file = File(path);
  if (!await file.exists()) return null;
  return file.readAsString();
}

/// 整段覆盖写：先写 `.tmp` 再 rename（尽力做到原子，避免半截文件）。
///
/// rename 失败时（极少数文件系统不允许覆盖改名）退化为直接覆盖写——
/// 那一步至少不会留下「改名把旧文件删了、新文件没到位」的中间态。
Future<void> b2WriteJsonText(String path, String text) async {
  final File target = File(path);
  final Directory dir = target.parent;
  if (!await dir.exists()) await dir.create(recursive: true);
  final File temp = File('${target.path}.tmp');
  await temp.writeAsString(text, flush: true);
  try {
    if (await target.exists()) await target.delete();
    await temp.rename(target.path);
  } catch (_) {
    // 退化为直接写：内容仍是一次性整段覆盖，不会出现「只写了一半」的路径。
    await target.writeAsString(text, flush: true);
    if (await temp.exists()) await temp.delete();
  }
}

/// 生产用浏览器恢复记录（原版 `dsh.sidebar-browser.v1` 的等价物）。
///
/// `read` 读回整段文本（缺失 = null），`write` 整段覆盖；两者都是懒的，
/// 每次读写都会重新取路径，所以 appSupportDir 在运行期变化（如切换存储）
/// 也不会拿到旧路径。
W4BrowserRestoreStore b2BrowserRestoreStore({String? sessionKey}) {
  final W4FileKeyValueStore store = W4FileKeyValueStore(
    read: () async => b2ReadJsonText(await b2BrowserRestoreFilePath()),
    write: (String text) async =>
        b2WriteJsonText(await b2BrowserRestoreFilePath(), text),
  );
  return sessionKey == null
      ? W4BrowserRestoreStore(store)
      : W4BrowserRestoreStore(store, sessionKey: sessionKey);
}

/// 把一份记录按原版形状序列化再反序列化一次（测试与诊断用）。
///
/// 它不产生任何「新数据」：输入什么、输出就是同一份 JSON 的忠实回读。
/// 存在的意义是让「落盘 → 读回」这条链在测试里可断言，而不是只看内存对象。
String b2EncodeTabState(W4BrowserTabState state) => jsonEncode(state.toJson());
