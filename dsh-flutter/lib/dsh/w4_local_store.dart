/// 轻量键值持久化 + 「上次打开的页面」恢复模型 + 文件树刷新触发源。
///
/// 为什么自己带一层存储：本仓 `pubspec.yaml` 没有 `shared_preferences`
/// （只有 ffi / web_socket_channel / intl / material_ui / xterm / webview /
/// pdfx / url_launcher）。原版这些浏览记录走 store 的 `persist:` 键
/// （`dsh-client-ui-sidebar-browser/src/client/browser/store.ts:23`
/// 的 `dsh.sidebar-browser.v1`），这里把同一份 JSON 写到文件，
/// 由调用方注入读写函数 —— 不新增依赖、也能在测试里替换成内存实现。
///
/// 原版依据：
///   * 浏览器恢复：`view/BrowserBody.tsx:51-59,118-125`（restore 卡：
///     `restore.previous` / restoreTitle / restoreUrl / `restore.action`），
///     恢复只由显式点击触发（`browser/BrowserController.ts:91-102`：
///     「Consume initial navigation once; a saved checkpoint alone never starts a page」）；
///   * 记录形状：`browser/BrowserPersistence.ts:18-33`（entries / index），
///     checkpoint 只存一个地址（`browserAddressCheckpoint`，`:41-44`）；
///   * 标题：`browser/url.ts:8-9,42`（title 默认取 hostname）。
library;

import 'dart:convert';

import 'w4_locale.dart';

/// 键值持久化接口。生产实现是 [W4FileKeyValueStore]（写一个 JSON 文件）；
/// 测试与内存场景用 [W4MemoryKeyValueStore]。
abstract class W4KeyValueStore {
  /// 整段读出；不存在时返回空 map。
  Future<Map<String, Object?>> readAll();

  /// 整段写回（覆盖）。
  Future<void> writeAll(Map<String, Object?> value);
}

/// 内存实现：只在本进程内保存。
class W4MemoryKeyValueStore implements W4KeyValueStore {
  Map<String, Object?> _value = <String, Object?>{};

  @override
  Future<Map<String, Object?>> readAll() async =>
      jsonDecode(jsonEncode(_value)) as Map<String, Object?>;

  @override
  Future<void> writeAll(Map<String, Object?> value) async {
    _value = jsonDecode(jsonEncode(value)) as Map<String, Object?>;
  }
}

/// 以两个异步函数为后端的实现：`read` 读整段文本（null 表示还没有文件），
/// `write` 整段覆盖写。调用方接 `DshPaths.appSupportDir()` + `File`。
class W4FileKeyValueStore implements W4KeyValueStore {
  W4FileKeyValueStore({required this.read, required this.write});

  final Future<String?> Function() read;
  final Future<void> Function(String text) write;

  @override
  Future<Map<String, Object?>> readAll() async {
    final String? text = await read();
    if (text == null || text.trim().isEmpty) return <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is Map<String, Object?>) return decoded;
      if (decoded is Map) return _asStringMap(decoded);
      return <String, Object?>{};
    } catch (_) {
      // 文件坏了就当没存过：原版 store 反序列化失败也是静默回落到初值。
      return <String, Object?>{};
    }
  }

  @override
  Future<void> writeAll(Map<String, Object?> value) async {
    await write(jsonEncode(value));
  }
}

/// 把任意 map 摊成字符串键的 map（JSON 解码后的键都是 String）。
Map<String, Object?> _asStringMap(Object? raw) {
  if (raw is! Map) return <String, Object?>{};
  return <String, Object?>{
    for (final MapEntry<Object?, Object?> e in raw.entries)
      '${e.key}': e.value,
  };
}

/// 原版浏览记录里的一个地址（`url.ts:8-9`）。
class W4BrowserTarget {
  const W4BrowserTarget({required this.url, required this.title});

  final String url;

  /// 页面标题；原版 checkpoint 的 title 缺省取 hostname（`url.ts:42`）。
  final String title;

  /// 由 URL 建一个 target，title 取 hostname（`url.ts:42`）。
  factory W4BrowserTarget.fromUrl(String url) {
    final Uri? uri = Uri.tryParse(url);
    return W4BrowserTarget(url: url, title: uri?.host ?? url);
  }

  Map<String, Object?> toJson() => <String, Object?>{'url': url, 'title': title};

  static W4BrowserTarget? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? url = raw['url'];
    if (url is! String || url.isEmpty) return null;
    final Object? title = raw['title'];
    return W4BrowserTarget(
      url: url,
      title: title is String && title.isNotEmpty ? title : url,
    );
  }
}

/// 一个浏览器 tab 的持久化记录（`BrowserPersistence.ts:18-24` 的可序列化子集：
/// 只保留 entries / index，request / navigation / failure 是运行态）。
class W4BrowserTabState {
  const W4BrowserTabState({
    required this.entries,
    required this.index,
  });

  /// 地址历史；原版恢复卡只读当前索引那一条。
  final List<W4BrowserTarget> entries;

  /// 当前索引。
  final int index;

  /// `currentBrowserTarget`（`BrowserPersistence.ts:31-33`）：
  /// 没有记录或索引越界时返回 null。
  W4BrowserTarget? get current {
    if (index < 0 || index >= entries.length) return null;
    return entries[index];
  }

  /// `browserAddressCheckpoint`（`BrowserPersistence.ts:41-44`）：只留一个地址。
  factory W4BrowserTabState.checkpoint(W4BrowserTarget target) =>
      W4BrowserTabState(entries: <W4BrowserTarget>[target], index: 0);

  Map<String, Object?> toJson() => <String, Object?>{
        'entries': <Object?>[for (final W4BrowserTarget t in entries) t.toJson()],
        'index': index,
      };

  static W4BrowserTabState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? entriesRaw = raw['entries'];
    if (entriesRaw is! List) return null;
    final List<W4BrowserTarget> entries = <W4BrowserTarget>[];
    for (final Object? item in entriesRaw) {
      final W4BrowserTarget? t = W4BrowserTarget.fromJson(item);
      if (t != null) entries.add(t);
    }
    final Object? indexRaw = raw['index'];
    final int rawIndex = indexRaw is int ? indexRaw : 0;
    // 持久文件被截断/手改时 index 可能越界：这里夹进合法区间（审核 #83）。
    // 空表没有合法下标，给 0 并靠 current 的越界判空返回 null；
    // 夹取之后上游再取 entries[index] 也不会 RangeError。
    final int index =
        entries.isEmpty ? 0 : rawIndex.clamp(0, entries.length - 1);
    return W4BrowserTabState(entries: entries, index: index);
  }
}

/// 浏览器持久化 store 的键，逐字照抄 `browser/store.ts:23` 的 persist 值。
const String kW4BrowserPersistKey = 'dsh.sidebar-browser.v1';

/// 「上次打开的页面」：把浏览器 tab 记录读写到持久层。
///
/// 原版是 Session 级 store（一个会话一份 byTab）；手机上侧栏没有多 tab，
/// 用一个固定 tab id 即可，键里仍保留「会话 + tab」两段，语义与持久键一致。
class W4BrowserRestoreStore {
  W4BrowserRestoreStore(this.store, {this.sessionKey = 'default'});

  final W4KeyValueStore store;

  /// 会话标识；沿用原版「按会话存一份」的形状。
  final String sessionKey;

  /// 读取某 tab 的记录；没有记录时返回 null。
  ///
  /// 也排进同一条写队列（审核 #80）：读不插队就不会在某个 write 的
  /// readAll/writeAll 之间看到旧值，读到的永远是某次写入完成后的整份快照。
  /// read 本身不写，所以与 write 交替排队也不会互相等待。
  Future<W4BrowserTabState?> read(String tabId) =>
      _serialize<W4BrowserTabState?>(() => _readNow(tabId));

  Future<W4BrowserTabState?> _readNow(String tabId) async {
    final Map<String, Object?> all = await store.readAll();
    final Object? ns = all[kW4BrowserPersistKey];
    if (ns is! Map) return null;
    final Object? bySession = ns[sessionKey];
    if (bySession is! Map) return null;
    return W4BrowserTabState.fromJson(bySession[tabId]);
  }

  /// 写入队列：所有「读改写」排成一条 Future 链，串行执行（审核 #80）。
  ///
  /// 为什么必须串行：write() 是 readAll → 改 → writeAll 的三步读改写。两个
  /// 并发调用（地址连续变化、或两个 tab）会交错成 readA/readB/…/writeB/writeA，
  /// 后写的整段快照把先写的那条覆盖掉（丢更新）。排成链后每个调用都建立在
  /// 前一个写完的基础上，不会互相覆盖。
  ///
  /// 不用锁（dart:async 没有内建的互斥量），也不用 sync 重入锁：链尾只记
  /// 「最后一个调用完成的时刻」，下一个调用 await 它即可，读与写都在同一个
  /// 队列位置里做，不存在读等写、写等读的交叉等待——所以不会死锁。
  /// 前一个调用抛错也不断链：链上挂一个吞掉错误的续接，让队列继续往前走，
  /// 真实异常仍抛给**发起该次调用**的调用方。
  /// 队列尾按**底层 KV 实例**共享：同一个人物可能被两个 store 包起来
  /// （不同 sessionKey 各一个），各自一条链的话整段快照仍会互相覆盖。
  static final Map<W4KeyValueStore, Future<void>> _queueTails =
      <W4KeyValueStore, Future<void>>{};

  Future<void> get _queueTail =>
      _queueTails[store] ?? (_queueTails[store] = Future<void>.value());

  /// 把一个读改写动作排到队尾执行，返回**该动作本身**的结果。
  Future<T> _serialize<T>(Future<T> Function() action) {
    final Future<T> next = _queueTail.then((_) => action());
    // 链尾只关心「这件事结束了」，不关心成败。
    _queueTails[store] = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// 写入某 tab 的记录（整段读改写；经 [_serialize] 串行化）。
  Future<void> write(String tabId, W4BrowserTabState state) {
    return _serialize<void>(() async {
      final Map<String, Object?> all = await store.readAll();
      final Map<String, Object?> ns = _asStringMap(all[kW4BrowserPersistKey]);
      final Map<String, Object?> bySession = _asStringMap(ns[sessionKey]);
      bySession[tabId] = state.toJson();
      ns[sessionKey] = bySession;
      all[kW4BrowserPersistKey] = ns;
      await store.writeAll(all);
    });
  }

  /// 记一个观察到的地址（原版 provider 每次地址确认都 persist，
  /// `electron/ElectronWebViewImpl.ts:83,231-238`）。about:blank 不记：
  /// 它不是「上次打开的页面」。
  Future<void> recordUrl(String tabId, String url) async {
    if (url.isEmpty || url.startsWith('about:')) return;
    await write(tabId, W4BrowserTabState.checkpoint(W4BrowserTarget.fromUrl(url)));
  }
}

/// 恢复卡的显示数据（`BrowserBody.tsx:118-125`）。
class W4RestoreCard {
  const W4RestoreCard({required this.target});

  /// 要恢复的地址；null 表示不显示恢复卡。
  final W4BrowserTarget? target;

  /// 上面的标签「上次打开」（`locales.ts:19`）。
  String get label => kW4RestorePrevious;

  /// 标题行（restoreTitle，`Browser.module.css:169-175` 字号 13 / 500）。
  String get title => target?.title ?? '';

  /// 地址行（restoreUrl，字号 12、次要色）。
  String get url => target?.url ?? '';

  /// 按钮文案「恢复页面」（`locales.ts:20`）。
  String get action => kW4RestoreAction;

  bool get visible => target != null;
}

/// 由持久记录得到恢复卡（`BrowserBody.tsx:58` 的 currentBrowserTarget(initial)）。
W4RestoreCard w4RestoreCardOf(W4BrowserTabState? saved) =>
    W4RestoreCard(target: saved?.current);

/// 文件树刷新触发源：内核没有 `workspaceFiles.changes` 时，用
/// 「面板重新可见 / 生命周期恢复」两种等价于 ready/change 的伪帧。
///
/// 约束（与原版一致的那一点）：伪帧**只**表达「可能变了」，读到的永远是
/// 当下最新一次列举；它不会把旧数据写回，也不会与 automatic 开关冲突
/// （关了开关就不重列，`directory-node.ts:135`）。
class W4TreeRefreshPump {
  W4TreeRefreshPump(this.onFrame);

  /// 每次收到一帧就调一次；接 `W4DirectoryNode.refresh`。
  final void Function() onFrame;

  /// 面板重新可见（切回文件 tab、从后台回前台、从预览页返回）。
  void visible() => onFrame();

  /// 生命周期恢复（AppLifecycleState.resumed）。
  void resumed() => onFrame();

  /// 用户点了顶栏刷新（原版 `face.ts:717-721` 的 refresh 到 refreshTree）。
  void manual() => onFrame();
}
