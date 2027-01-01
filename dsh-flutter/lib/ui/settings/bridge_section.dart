import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/attachment_picker.dart'
    show AttachmentPicker, PickOutcome, PickedAttachment;
import '../../dsh/bridge_transport.dart' show DshBridgeTransport;
import '../../dsh/p2p_connect.dart';
import '../../dsh/p2p_file_transfer.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../chat_page.dart';
import '../../dsh/bridge_transport.dart';
import 'settings_data.dart';
import 'settings_rows.dart';
import 'settings_save_footer.dart';

/// 「电脑连接」section（原版没有这一段，是手机端补的）。
///
/// 内核已有 `bridge/status`、`bridge/probe`、`bridge/pair`、`bridge/ticket`、
/// `bridge/rekey` 五个无参端点（见 `dsh-core-cpp/src/core/engine.cc` 里同名
/// Engine::BridgeStatus / BridgeProbe / BridgePair / BridgeTicket /
/// Engine::BridgeRekey），参数全部从设置层 `bridge` namespace（或 home 目录的
/// device.json）现读现用。所以这里不做任何网络请求拼装：六个字段照 schema
/// 读写，端点原样调用。
///
/// 与其它 section 的差异只有「读哪个命名空间」和「额外调几个 RPC」，
/// 视觉一律复用 [SettingsRow] / [SettingsTextField]，不新造样式。
///
/// 界面上刻意只暴露三个动作：配对（bridge/pair）、换票（bridge/ticket）、
/// 重新配对（bridge/rekey）。**不做定时换票**：后台轮询会在用户不知情时
/// 把凭据续期，出问题时更难查，所以只有用户点了才换。
///
/// 刻意**不做**「搬到电脑」入口：那条路的内核端点还没做完，先摆按钮
/// 只会让用户点到一个必然失败的东西。
class BridgeSection extends StatefulWidget {
  /// 可注入的 P2P 连接器（测试用假实现；生产走默认）。
  final P2pConnector? connector;

  const BridgeSection({
    super.key,
    required this.pal,
    required this.client,
    this.connector,
  });

  final DshPalette pal;
  final DshClient client;

  /// 远控传输的刷票回调（测试入口；生产路径同一实现见 _connectRemote）。
  ///
  /// 必须带 force:true —— lan-bridge 的票是电脑端进程内 HMAC，电脑一重启旧票
  /// 在电脑侧即作废，而默认的 bridge/ticket 会「未过期就复用」把它原样还回来。
  static Future<Map<String, dynamic>> Function() remoteRefreshTicketForTest(
    DshClient client,
  ) =>
      () async =>
          client.rpc('bridge/ticket', const <String, dynamic>{'force': true});

  @override
  State<BridgeSection> createState() => _BridgeSectionState();
}

/// 一个桥接字段的静态描述（key 与内核 `bridge` schema 的 dict 同名）。
class _BridgeField {
  const _BridgeField(this.key, this.title, this.hint, this.fallbackDescription);

  final String key;
  final String title;
  final String hint;

  /// `settings/describe` 里读不到 description 时的兜底文案。
  final String fallbackDescription;
}

/// 顺序与内核 `settings/endpoints.cc` 的 bridge dict 一致。
const List<_BridgeField> _fields = <_BridgeField>[
  _BridgeField(
    'host',
    '电脑 IP',
    '例如 192.168.1.114',
    '电脑侧局域网 IP，手机内核会主动连这个地址',
  ),
  _BridgeField(
    'port',
    '端口',
    '默认 53900',
    '桥接端口；留空表示用默认 53900',
  ),
  _BridgeField(
    'device_id',
    '设备 id',
    'phone-<uuid>',
    '配对设备 id，由电脑侧 /bridge/auth 分配',
  ),
  _BridgeField(
    'ticket',
    'ticket',
    '粘贴 ticket',
    '桥接 ticket（/bridge/auth 换得，15 分钟过期；因此不隐藏，方便核对）',
  ),
  _BridgeField(
    'ca_file',
    '钉住的 CA 文件',
    '/path/to/bridge-ca.pem',
    '钉住的自签 CA 文件（PEM 路径），证书按逐字节比对，不按链校验',
  ),
  _BridgeField(
    'server_name',
    'TLS 主机名校验名',
    'localhost',
    'TLS 主机名校验名：host 填 IP 时必须填（填证书里的 DNS 名，'
        '如 localhost / dsh-lan-bridge），否则握手会 verify=62',
  ),
];

/// P2P 直连（实验）的字段：**仍然落在 `bridge` 命名空间**，只是键是新的。
///
/// 为什么不新建 core schema 命名空间：这些字段读写走的还是同一个
/// `settings/describe` + `settings/update`（CAS + 现有权限链路），新增字段对内核
/// 是纯数据（schema 里没有的键照样能存，`settings/describe` 只是不返回 description），
/// 因此**不需要动 core**。
const List<_BridgeField> _p2pFields = <_BridgeField>[
  _BridgeField('p2p_rendezvous_url', 'Rendezvous 地址',
      'http://203.0.113.10:7443', '候选交换用的 broker 地址（只转发信令，不看数据）'),
  _BridgeField('p2p_stun', 'STUN 服务器', 'stun.example.com:3478',
      '取 srflx 候选；同网段可留空'),
  _BridgeField('p2p_local_peer_id', '本机 peer id', 'phone-<随机>',
      '在 rendezvous 上的登记名，需与电脑端看到的一致'),
  _BridgeField('p2p_peer_id', '电脑 peer id', 'pc-<随机>', '电脑端的登记名'),
  _BridgeField('p2p_psk', '预共享密钥（PSK）', '64 个十六进制字符',
      '32 字节 hex，由电脑端生成；填错会握手 AUTH_FAILED'),
];

/// 所有需要输入框的字段（普通桥接 + P2P）。
const List<_BridgeField> _allFields = <_BridgeField>[..._fields, ..._p2pFields];

class _BridgeSectionState extends State<BridgeSection> {
  late final SettingsData _data = SettingsData(widget.client);

  late final P2pConnector _connector = widget.connector ?? P2pConnector();

  /// key -> 输入框控制器；失焦/回车才写回，避免每敲一个字刷一次 CAS 写。
  final Map<String, TextEditingController> _ctl = <String, TextEditingController>{};

  Map<String, dynamic>? _status;
  String? _statusError;

  Map<String, dynamic>? _probe;
  String? _probeError;
  bool _probing = false;

  /// 配对 / 换票 / 重新配对三个动作各自的进行中标记。
  ///
  /// 分开三个而不是共用一个 _busy：三个按钮要各自转自己的圈，
  /// 且要能独立防连点（与自检的 _probing 同一套做法）。
  bool _pairing = false;
  bool _ticketing = false;
  bool _rekeying = false;

  /// P2P 连接进行中（防连点 + 转圈）。
  bool _p2pConnecting = false;
  P2pConnection? _p2p;

  // ---- P2P 传文件的状态 ----

  final TextEditingController _p2pRemotePath = TextEditingController();
  bool _p2pTransferring = false;
  String? _p2pProgressText;
  String? _p2pTransferResult;
  bool _p2pTransferFailed = false;

  /// 正在处理取消（按钮显示「正在取消…」并禁用）。
  bool _p2pCancelling = false;

  /// 当前在途传输的取消入口（L5）。null = 没有东西可取消。
  ///
  /// 存的是**这一次**的句柄而不是整页共用一个：`_transporter` 每次调用都新建
  /// `P2pFileTransfer`（连接对象里的 transport 才是共享的），所以只有发起时
  /// 拿到的那一个实例才持有这次传输的取消闸门。
  Future<bool> Function()? _p2pCancelHandle;

  /// 测试注入的传输实现；生产为 null（此时直接用 `P2pFileTransfer`）。
  P2pFileTransporter? p2pTransporterForTest;

  /// 测试钩子：让面板以为「P2P 已连接」（面板只在连接存在时渲染）。
  ///
  /// 为什么不用假的 `P2pConnection`：它的 `session` 字段是真 `P2PSession` 且
  /// 必填，测试造不出来（`P2PSession.forTesting` 要一个真 socket）。所以这一页
  /// **只**关心「连上没连上」，把判定本身做成可注入的。生产路径不会碰它。
  @visibleForTesting
  bool Function()? p2pConnectedForTest;

  bool get _p2pConnected =>
      p2pConnectedForTest?.call() ?? _p2p != null;

  /// 测试钩子：注入状态后强制重建（字段赋值本身不会触发 build）。
  @visibleForTesting
  void debugRebuild() {
    if (mounted) setState(() {});
  }

  /// 文件选择器（测试可替换）。
  AttachmentPicker p2pPicker = const AttachmentPicker();

  /// 电脑侧展示的一次性 6 位配对码（原版 1.9.21 审计要求「配对必须带一次性码」）。
  ///
  /// 电脑打开配对窗口时会打印「code XXXXXX（一次性、单次使用、N 秒后失效）」；
  /// 用户把这 6 位数字抄到这里，点击「配对」时随 `bridge/pair` 一起发给电脑。
  /// 码错/缺失会被电脑拒绝并按来源 IP 计一次失败。
  final TextEditingController _pairCode = TextEditingController();

  /// 「凭据」行展示用的 bridge/ticket 快照（原样存 `bridge/ticket` 的返回值）。
  ///
  /// 为什么单独存一份而不从 _data 读：`bridge/status` 不回 expiresAt，
  /// 而「票还有没有效」只有拿 expiresAt 和本机时钟比才知道。
  /// 写入者只有配对/换票/重新配对三个动作的回调：这一行是**只读展示**，
  /// 进页面不会自己发 `bridge/ticket`（那会顺手换票、甚至替用户续期）。
  Map<String, dynamic>? _ticketView;

  /// 服务端值只补一次（describe 回来后），之后用户输入优先。
  bool _syncedFromServer = false;

  /// 页脚保存：进行中 / 上一次失败 / 上一次成功。
  bool _saving = false;
  bool _saveFailed = false;
  bool _saveOk = false;

  /// 在途的会话级写（配对/换票/重新配对写进去的 ticket 镜像）。
  ///
  /// 它不属于「本地草稿」：那是内核刚签出的真凭据，不能等用户点保存。
  /// 点「保存」时先等它落地，免得同一条 patch 与它各自写一次、把 revision 撞掉。
  Future<void> _pendingWrite = Future<void>.value();

  /// 某个字段当前是否与落盘值不同（用来判断有没有草稿）。
  bool _isDirty(String key) {
    final String want = _ctl[key]?.text.trim() ?? '';
    return want != _data.stringOf('bridge', key);
  }

  /// 有草稿的字段（顺序与 [_allFields] 一致）。
  List<String> get _dirtyKeys =>
      <String>[for (final _BridgeField f in _allFields) if (_isDirty(f.key)) f.key];

  /// 任何输入框一改就重建一次：页脚的「有无草稿」是从输入框读出来的，
  /// 不重建就永远停在上一帧的判断上（失焦自写拆掉后这成了唯一的重建源）。
  void _onFieldChanged() {
    if (mounted) setState(() {});
  }



  @override
  void initState() {
    super.initState();
    // 用当前值初始化：此刻 describe 还没回来，拿到的是空默认值；
    // 真正的服务端值在 _onData 里补一次（见 [_syncControllers]）。
    for (final f in _allFields) {
      _ctl[f.key] = TextEditingController(text: _data.stringOf('bridge', f.key))
        ..addListener(_onFieldChanged);
    }
    _data.addListener(_onData);
    unawaited(_data.load());
    // 状态与设置是两条独立的数据面：设置还没读回来也能先问一次连接状态。
    unawaited(_refreshStatus());
  }

  @override
  void dispose() {
    // L5：离开页面必须停掉后台传输。早先只释放控制器，正在传的文件会继续跑
    // （对端失联时最久拖到 2 分钟），用户既看不到进度也没法取消。
    // 这里只「点火」不 await：dispose 不能异步，取消主体在传输对象内部自己
    // 收尾（抛 P2pFileCancelled → 清 .part → 发 cancel）。
    final Future<bool> Function()? cancelHandle = _p2pCancelHandle;
    _p2pCancelHandle = null;
    if (cancelHandle != null) {
      unawaited(cancelHandle().catchError((Object _) => false));
    }
    for (final c in _ctl.values) {
      c.removeListener(_onFieldChanged);
      c.dispose();
    }
    _pairCode.dispose();
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    _syncControllers();
    setState(() {});
  }

  void _syncControllers() {
    // 只做一次「初始铺值」：describe 结果回来之前不能消耗这个标记，否则
    // 第一次 notify（loading=true）就把机会用光，字段永远停在空串，
    // 页脚会以为“没有草稿”（`_isDirty` 拿 空串 ≠ 空串 比不出差异）。
    if (_syncedFromServer || _data.loading || !_data.hasNs('bridge')) return;
    _syncedFromServer = true;
    for (final f in _allFields) {
      final c = _ctl[f.key];
      final v = _data.stringOf('bridge', f.key);
      // 输入框现在就是「草稿」本身：describe 回来只填空框（首次进页面，
      // 或用户已经点过保存清空过的框）。凡是服务端真有值的，一律原样铺进去
      // —— 慢网下一次 describe 不能把用户的草稿吞掉，也不能把旧值盖上去。
      if (c == null) continue;
      if (c.text.isEmpty || c.text.trim() == v) c.text = v;
    }
  }

  /// 字段描述：优先读 schema 里的 description，读不到用本文件的兜底文案。
  String _descriptionOf(_BridgeField f) {
    final desc = asMap(_data.dictOf('bridge')[f.key])['description'];
    if (desc is String && desc.trim().isNotEmpty) return desc;
    return f.fallbackDescription;
  }

  /// 页脚「保存」：把有草稿的字段一次写进 `bridge` 命名空间。
  ///
  /// 一次 `settings/update` 一条 patch、一个 expectedRevision：半路失败不会留下
  /// 「第一个键已落库、第二个没落」的半套状态（[SettingsData.savePatch] 的语义）。
  Future<void> _saveAll() async {
    if (_saving) return;
    final List<String> keys = _dirtyKeys;
    if (keys.isEmpty) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
      _saveOk = false;
    });
    // 先等会话动作的镜像写落地，免得两次写各自推 revision。
    await _pendingWrite;
    final Map<String, Object?> patch = <String, Object?>{
      for (final String k in keys) k: _ctl[k]!.text.trim(),
    };
    final String? err = await _data.savePatch('bridge', patch);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
      // 沿用本页既有的失败文案（内核错误原文 + 前缀）。
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：$err', maxLines: 3)),
      );
      return;
    }
    setState(() {
      _saving = false;
      _saveOk = true;
    });
    // 落盘后按存储值对齐一次：此时没有草稿可吞。
    _syncControllersFromServer();
    unawaited(_refreshStatus());
  }

  /// 保存成功后无条件把输入框对齐到服务端值。
  void _syncControllersFromServer() {
    for (final _BridgeField f in _allFields) {
      _ctl[f.key]?.text = _data.stringOf('bridge', f.key);
    }
  }

  Future<void> _refreshStatus() async {
    try {
      final v = await widget.client.rpc('bridge/status', const {});
      if (!mounted) return;
      setState(() {
        _status = v;
        _statusError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusError = e.toString();
      });
    }
  }

  /// 自检：`bridge/probe` 的业务失败是 200 + ok:false（不抛），
  /// 所以这里必须读 `ok` 字段，catch 只兜传输层异常。
  Future<void> _runProbe() async {
    setState(() {
      _probing = true;
      _probe = null;
      _probeError = null;
    });
    try {
      final v = await widget.client.rpc('bridge/probe', const {});
      if (!mounted) return;
      setState(() => _probe = v);
    } catch (e) {
      if (!mounted) return;
      setState(() => _probeError = e.toString());
    } finally {
      if (mounted) setState(() => _probing = false);
    }
    if (!mounted) return;
    // probe 会顺手更新内核里的 connected/lastError，状态行跟着刷新。
    unawaited(_refreshStatus());
  }

  // ---------------------------------------------------------- 配对与换票
  //
  // 三个动作对应内核三个无参端点：配对（bridge/pair）、换票（bridge/ticket）、
  // 重新配对（bridge/rekey）。它们的失败都是 **200 + ok:false（不抛）**，
  // 所以每个回调都必须读 `ok` 字段，catch 只兜传输层异常。
  //
  // 刻意不做定时换票：后台轮询会在用户不知情时把凭据续期，出问题时更难查；
  // 只有用户点「配对」或「换票」才换。

  /// 取业务失败原文：`error` 可能是 `{code,message}`，也可能只是字符串。
  ///
  /// 一定要把 code 带出来（如 `pairing-disabled` / `not-paired`），
  /// 只写一句「失败」的话用户在设置页里根本没法排查。
  static String _errorText(Object? raw, String fallback) {
    final Map<String, dynamic> m = asMap(raw);
    if (m.isNotEmpty) {
      final String code = m['code']?.toString() ?? '';
      final String message = m['message']?.toString() ?? '';
      if (code.isEmpty && message.isEmpty) return compactJson(raw);
      if (code.isEmpty) return message;
      if (message.isEmpty) return code;
      return '$code：$message';
    }
    if (raw is String && raw.isNotEmpty) return raw;
    return fallback;
  }

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text, maxLines: 3)),
    );
  }

  /// 剩余分钟（向上取整）；已过期或内核没给 expiresAt 时返回 null。
  static int? _minutesLeft(int expiresAtMs) {
    if (expiresAtMs <= 0) return null;
    final int leftMs = expiresAtMs - DateTime.now().millisecondsSinceEpoch;
    if (leftMs <= 0) return null;
    return (leftMs / 60000).ceil();
  }

  /// 把新票摊到用户能看见的两处：ticket 输入框 + 「凭据」行，并写回设置层。
  ///
  /// **设置层里的 ticket 只是给人看的镜像**：内核真正的凭据落在 home 目录
  /// 的 device.json 里（bridge/pair、bridge/ticket 自己写的），桥接请求根本
  /// 不读设置层这一格。所以这里写回失败不算致命（票在内存/device.json 里仍然
  /// 可用），也绝不反向用设置层的旧值去覆盖内核。
  ///
  /// 返回写回设置层时的错误文本；成功或无票可写时为 null。
  Future<String?> _applyTicket(
    Object? rawTicket,
    Map<String, dynamic>? snapshot,
  ) async {
    final String ticket = rawTicket is String ? rawTicket : '';
    if (mounted) {
      setState(() => _ticketView = snapshot);
      if (ticket.isNotEmpty) _ctl['ticket']?.text = ticket;
    }
    if (ticket.isEmpty) return null;
    // 记在途：页脚「保存」要等它落地，免得两次写互相踩 revision。
    final Future<String?> write = _data.save('bridge', 'ticket', ticket);
    _pendingWrite = write.then<void>((_) {});
    return write;
  }

  /// 配对：内核本地生成（或复用）设备密钥，登记公钥到电脑，立刻换票落盘。
  ///
  /// 端点会**复用**已有密钥，所以按钮可以重复点（换电脑前应先点「重新配对」）；
  /// 仍然用 [_pairing] 防连点，避免一次误触打出一串配对请求。
  Future<void> _runPair() async {
    if (_pairing) return;
    // 电脑侧打开配对窗口时会展示一次性 6 位码；没填就不发请求 —— 发出去也必然
    // 被拒绝（pairing-code-invalid），还会白白消耗一个失败额度。
    final String code = _pairCode.text.trim();
    if (code.isEmpty) {
      _toast('请先输入电脑上显示的 6 位配对码');
      return;
    }
    setState(() => _pairing = true);
    Map<String, dynamic>? v;
    try {
      v = await widget.client.rpc('bridge/pair', <String, dynamic>{'code': code});
    } catch (e) {
      if (!mounted) return;
      setState(() => _pairing = false);
      _toast('配对请求失败：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _pairing = false);
    if (v['ok'] != true) {
      _toast('配对失败：${_errorText(v['error'], '配对被拒')}');
      unawaited(_refreshStatus());
      return;
    }
    final String deviceId = v['deviceId']?.toString() ?? '';
    final String? mirror = await _applyTicket(v['ticket'], v);
    if (!mounted) return;
    _toast(
      mirror == null
          ? '已配对（$deviceId）'
          : '已配对（$deviceId），但设置层 ticket 没写回：$mirror',
    );
    // 配对会改内核里的 connected/lastError，状态行跟着刷新。
    unawaited(_refreshStatus());
  }

  /// 换票：未过期（留 60 秒余量）时内核直接复用，过期才换新票。
  ///
  /// 用返回的 `reused` 区分文案：复用要告诉用户「票还能用多久」，
  /// 换新票则给一句确认；剩余分钟一律按 expiresAt 与本机时钟算。
  Future<void> _runTicket() async {
    if (_ticketing) return;
    setState(() => _ticketing = true);
    Map<String, dynamic>? v;
    try {
      v = await widget.client.rpc('bridge/ticket', const {});
    } catch (e) {
      if (!mounted) return;
      setState(() => _ticketing = false);
      _toast('换票请求失败：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _ticketing = false);
    if (v['ok'] != true) {
      final String code = asMap(v['error'])['code']?.toString() ?? '';
      // not-paired 是最常见的一种：直接告诉用户点哪个按钮，别让他去翻字段。
      if (code == 'not-paired') {
        _toast('还没配对：先点「配对」');
      } else {
        _toast('换票失败：${_errorText(v['error'], '换票被拒')}');
      }
      unawaited(_refreshStatus());
      return;
    }
    final bool reused = v['reused'] == true;
    final String? mirror = await _applyTicket(v['ticket'], v);
    if (!mounted) return;
    final String tail = mirror == null ? '' : '；设置层 ticket 没写回：$mirror';
    if (reused) {
      final int? m = _minutesLeft(asInt(v['expiresAt']));
      // 剩余分钟按 expiresAt 与本机时钟算、向上取整；算出来 <= 0 时说明内核对
      // 「未过期」的判断与手机时钟不一致，这时不能再说「仍有效」，直接说已过期。
      _toast(m == null ? '票已过期$tail' : '票仍有效（还剩 $m 分钟）$tail');
    } else {
      _toast('已换新票$tail');
    }
    unawaited(_refreshStatus());
  }

  /// 重新配对：危险动作。先弹确认框，取消就**不发** bridge/rekey。
  ///
  /// 说明清楚后果：这只清掉本机的设备身份（device.json 里的密钥 + ticket），
  /// 电脑侧 peers.json 的旧行不会、也无法由手机删除；下次要用「配对」重新登记。
  Future<void> _confirmRekey() async {
    if (_rekeying) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) {
        final DshPalette pal = DshPalette.of(ctx);
        return AlertDialog(
          backgroundColor: pal.bgBase,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshRadius.lg),
          ),
          title: Text(
            '重新配对？',
            style: TextStyle(
              fontSize: 15,
              height: 22 / 15,
              fontWeight: FontWeight.w600,
              color: pal.labelPrimary,
            ),
          ),
          content: Text(
            '这会清掉本机的设备身份（device.json 里的设备密钥与 ticket）。'
            '电脑侧的记录不会跟着删，下次要用「配对」重新登记。',
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelSecondary,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('取消', style: TextStyle(color: pal.labelSecondary)),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text(
                '确认清除',
                style: TextStyle(color: DshColors.error),
              ),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;
    await _runRekey();
  }

  Future<void> _runRekey() async {
    setState(() => _rekeying = true);
    Map<String, dynamic>? v;
    try {
      v = await widget.client.rpc('bridge/rekey', const {});
    } catch (e) {
      if (!mounted) return;
      setState(() => _rekeying = false);
      _toast('清除设备身份失败：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _rekeying = false);
    if (v['ok'] != true) {
      _toast('清除设备身份失败：${_errorText(v['error'], '清除被拒')}');
      unawaited(_refreshStatus());
      return;
    }
    // 身份没了，界面上的票与「凭据」行必须一起失效，否则用户会以为票还在。
    setState(() => _ticketView = null);
    _ctl['ticket']?.text = '';
    if (_data.stringOf('bridge', 'ticket').isNotEmpty) {
      await _data.save('bridge', 'ticket', '');
    }
    if (!mounted) return;
    _toast('已清除设备身份，可以重新配对');
    unawaited(_refreshStatus());
  }

  // ---------------------------------------------------------- 远控（连接电脑）
  //
  // 「远控」= 手机直接拿桥接链路去连电脑的会话端：地址 https://host:port、
  // 凭据是配对时签的 deviceId + ticket（TLS 用 ca_file 钉住、server_name 做
  // 主机名校验）。这一格只在**已配对**时出现：未配对给一个必然失败的按钮只会
  // 让人反复点。
  //
  // 所有校验都在**发请求之前**做完：缺 ca_file / server_name / 端口 / ticket
  // 直接给一句能照着做的提示，不碰网络。
  bool _connecting = false;

  /// 已配对才给「连接电脑（远控）」入口（判据与 _statusRow 的「配对」同一来源）。
  bool get _paired => _status?['paired'] == true;


  String? _remoteMissingReason() {
    final String host = _data.stringOf('bridge', 'host').trim();
    if (host.isEmpty) return '电脑 IP';
    final String port = (_status?['port'] is num)
        ? (_status!['port'] as num).toInt().toString()
        : _data.stringOf('bridge', 'port').trim();
    if (port.isEmpty) return '端口';
    final String deviceId =
        _status?['deviceId']?.toString().trim().isNotEmpty == true
            ? _status!['deviceId'].toString().trim()
            : _data.stringOf('bridge', 'device_id').trim();
    if (deviceId.isEmpty) return '设备 ID';
    if (_data.stringOf('bridge', 'ca_file').trim().isEmpty) return 'CA 文件路径';
    if (_data.stringOf('bridge', 'server_name').trim().isEmpty) return 'TLS 主机名校验名';
    if (_data.stringOf('bridge', 'ticket').trim().isEmpty) return 'ticket';
    return null;
  }

  /// 连接电脑（远控）：先在本机换一张可用票，再用桥接传输打开远端的会话页。
  ///
  /// 票刷新回调走的是**本机** client（`widget.client.rpc('bridge/ticket')`）：
  /// 远端 ChatPage 用的是另一条链路，它没有配对本机的能力，续票据此回调。
  Future<void> _connectRemote() async {
    if (_connecting) return;
    if (!_paired) {
      _toast('还没配对：先点「配对」');
      return;
    }
    final String? missing = _remoteMissingReason();
    if (missing != null) {
      _toast('远控需要先填「$missing」（在电脑连接页的字段里）');
      return;
    }
    setState(() => _connecting = true);
    Map<String, dynamic>? ticket;
    try {
      ticket = await widget.client.rpc('bridge/ticket', const {});
    } catch (e) {
      if (!mounted) return;
      setState(() => _connecting = false);
      _toast('换票请求失败：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _connecting = false);
    if (ticket['ok'] != true) {
      _toast('换票失败：${_errorText(ticket['error'], '换票被拒')}');
      unawaited(_refreshStatus());
      return;
    }
    final String fresh = ticket['ticket'] is String ? ticket['ticket'] as String : '';
    if (fresh.isEmpty) {
      _toast('换票失败：内核没有返回 ticket');
      return;
    }
    // 把新票同步回设置层（只影响展示与下次读取；失败不阻断远控）。
    unawaited(_applyTicket(fresh, ticket));

    final String host = _data.stringOf('bridge', 'host').trim();
    final String port = (_status?['port'] is num)
        ? (_status!['port'] as num).toInt().toString()
        : _data.stringOf('bridge', 'port').trim();
    final String deviceId =
        _status?['deviceId']?.toString().trim().isNotEmpty == true
            ? _status!['deviceId'].toString().trim()
            : _data.stringOf('bridge', 'device_id').trim();
    final String caFile = _data.stringOf('bridge', 'ca_file').trim();
    final String serverName = _data.stringOf('bridge', 'server_name').trim();

    final DshBridgeTransport transport = DshBridgeTransport(
      host: host,
      port: int.tryParse(port) ?? 0,
      serverName: serverName,
      caFile: caFile,
      deviceId: deviceId,
      ticket: fresh,
      // 远端页面要续票时回到**本机**：这台手机才是与电脑配对的那一端。
      //
      // 这里必须带 force:true：lan-bridge 的 ticket 是**进程内** HMAC（密钥在
      // 电脑端进程内存里），桥接一重启，旧票在电脑侧就是不认识的 401。而
      // bridge/ticket 默认语义是「未过期就复用」（留 60 秒余量）——照默认调用
      // 会把那张已被电脑作废的票原样再发回来，远控就此卡到 15 分钟自然过期。
      // force 让内核无视本地 expiresAt 重新签一张，才能从「电脑重启」里恢复。
      // （「换票」按钮仍走默认复用语义，见 _runTicket。）
      refreshTicket: BridgeSection.remoteRefreshTicketForTest(widget.client),
    );
    if (!mounted) return;
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => ChatPage(
          baseUrl: 'https://$host:$port',
          token: '',
          bridgeTransport: transport,
        ),
      ),
    );
  }

  /// 「连接电脑（远控）」行：已配对才画；未配对该行整行不出现。
  Widget? _remoteRow(DshPalette pal) {
    if (!_paired) return null;
    final String? missing = _remoteMissingReason();
    return SettingsRow(
      pal: pal,
      title: '连接电脑（远控）',
      description: missing == null
          ? '用配对好的桥接链路直接打开电脑侧的会话（票由本机现换）'
          : '还缺「$missing」，补齐后才能远控',
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _actionButton(
            pal,
            buttonKey: 'bridge-remote-button',
            label: '连接电脑（远控）',
            busyLabel: '连接中…',
            busy: _connecting,
            onTap: () => unawaited(_connectRemote()),
          ),
        ],
      ),
    );
  }
  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    if (_data.loading) {
      return const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
      );
    }
    return ListView(padding: EdgeInsets.zero, children: _rows(pal));
  }

  List<Widget> _rows(DshPalette pal) {
    final rows = <Widget>[_header(pal)];
    for (final f in _fields) {
      rows.add(_fieldRow(pal, f));
    }
    // ---- P2P 直连（实验）----
    // 字段与普通桥接同一套 SettingsRow/SettingsTextField，只是键是 `p2p_*`。
    for (final f in _p2pFields) {
      rows.add(_fieldRow(pal, f,
          // PSK 是长期密钥：遮挡显示（与 api_key 同口径）。
          obscure: f.key == 'p2p_psk'));
    }
    rows.add(_statusRow(pal));
    rows.add(_portRow(pal));
    // 「凭据」紧跟状态：它回答的是同一件事的下一层——有没有一张可用的票。
    rows.add(_credentialRow(pal));
    final Widget? remote = _remoteRow(pal);
    if (remote != null) rows.add(remote);
    rows.add(_pairRow(pal));
    rows.add(_ticketRow(pal));
    rows.add(_probeRow(pal, last: false));
    rows.add(_p2pConnectRow(pal));
    // 危险动作永远排最后，且点之前必须确认（见 [_confirmRekey]）。
    rows.add(_rekeyRow(pal, last: true));
    // 字段草稿的落盘点：与其它配置页同一套页脚（失败行 + 保存按钮）。

    rows.add(SettingsSaveFooter(
      pal: pal,
      dirty: _dirtyKeys.isNotEmpty,
      saving: _saving,
      failed: _saveFailed,
      statusText: _saveOk ? '已保存' : null,
      onSave: _saveAll,
    ));
    return rows;
  }


  /// 一个字段行（普通桥接与 P2P 共用）。
  Widget _fieldRow(DshPalette pal, _BridgeField f, {bool obscure = false}) {
    return SettingsRow(
      pal: pal,
      title: f.title,
      description: _descriptionOf(f),
      // 手机宽度下「标题 + 右侧输入框」会把输入框挤到几十像素，
      // 所以换成 stacked：输入框独占下一行整宽。
      stacked: true,
      // 编辑只落在本地草稿（输入框 + [_isDirty]），点页脚「保存」才落盘：
      // 这里**不再**挂失焦/回车即写——那会让页脚的保存按钮形同虚设，
      // 也会让用户没法一次改一组字段（半套状态）。
      control: SettingsTextField(
        pal: pal,
        controller: _ctl[f.key]!,
        hint: f.hint,
        obscure: obscure,
        onSubmitted: (_) => unawaited(_saveAll()),
      ),
    );
  }

  // ------------------------------------------------------------------ P2P

  /// 通过 P2P 连接电脑：读当前输入 -> 校验 -> connect -> 跳 ChatPage。
  ///
  /// 成功后 ChatPage 的 bridgeTransport 就是这个 transport；DshClient 在
  /// bridgeTransport != null 时不建 HttpClient、不做 cookie 交换，RPC 与 mux 全走 P2P。
  Future<void> _connectViaP2p() async {
    if (_p2pConnecting) return;
    final String stunRaw = _ctl['p2p_stun']!.text.trim();
    final P2pConfig config = P2pConfig(
      rendezvousUrl: _ctl['p2p_rendezvous_url']!.text,
      stunHost: stunRaw.contains(':')
          ? stunRaw.substring(0, stunRaw.lastIndexOf(':'))
          : stunRaw,
      stunPort: stunRaw.contains(':')
          ? int.tryParse(stunRaw.substring(stunRaw.lastIndexOf(':') + 1)) ?? 3478
          : 3478,
      localPeerId: _ctl['p2p_local_peer_id']!.text,
      peerId: _ctl['p2p_peer_id']!.text,
      pskHex: _ctl['p2p_psk']!.text,
    );
    final String? invalid = config.validate();
    if (invalid != null) {
      _toast(P2pConnector.messageFor(invalid));
      return;
    }
    // 连接读的就是输入框里的草稿；但要让**存储层**与草稿一致（否则下次进页面
    // 又回到旧值），所以先把 P2P 字段草稿落盘（失败不挡连接，配置本身已校验过）。
    final Map<String, Object?> p2pPatch = <String, Object?>{
      for (final String k in <String>[
        'p2p_rendezvous_url',
        'p2p_stun',
        'p2p_local_peer_id',
        'p2p_peer_id',
        'p2p_psk',
      ])
        k: _ctl[k]!.text.trim(),
    };
    unawaited(_data.savePatch('bridge', p2pPatch));
    setState(() => _p2pConnecting = true);
    P2pConnection? conn;
    try {
      conn = await _connector.connect(config);
    } on P2pConnectException catch (e) {
      if (!mounted) return;
      setState(() => _p2pConnecting = false);
      // 失败原因原样展示（code 稳定，便于用户/客服对齐）。
      _toast('P2P 连接失败：${e.code} — ${e.message}');
      return;
    }
    if (!mounted) {
      await conn.close();
      return;
    }
    setState(() => _p2pConnecting = false);
    final P2pConnection? old = _p2p;
    setState(() => _p2p = conn);
    if (old != null) unawaited(old.close());
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ChatPage(
        baseUrl: 'http://127.0.0.1',
        token: '',
        bridgeTransport: conn!.transport,
      ),
    ));
    if (mounted) setState(() {});
  }

  /// P2P 区：连接按钮 + 已连接状态与断开。
  Widget _p2pConnectRow(DshPalette pal) {
    final P2pConnection? conn = _p2p;
    return SettingsRow(
      pal: pal,
      title: 'P2P 直连（实验）',
      description: '手机与电脑直连 UDP 数据面（无中转）；填好上面五项后点下面的按钮',
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _actionButton(
            pal,
            buttonKey: 'bridge-p2p-connect-button',
            label: '通过 P2P 连接电脑',
            busyLabel: '正在 P2P 连接…',
            busy: _p2pConnecting,
            onTap: () => unawaited(_connectViaP2p()),
          ),
          if (_p2pConnected) ...[
            const SizedBox(height: 8),
            Text(
              '已连接：${conn?.transport.host ?? '测试注入'}',
              key: const ValueKey<String>('p2p-connected-line'),
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
            const SizedBox(height: 6),
            P2pTransferPanel(
              pal: pal,
              remotePath: _p2pRemotePath,
              busy: _p2pTransferring,
      // L5：传输中才给取消入口；没有在途传输就不显示。
      onCancel: _p2pTransferring ? _p2pCancelTransfer : null,
      cancelling: _p2pCancelling,
              progressText: _p2pProgressText,
              resultText: _p2pTransferResult,
              resultFailed: _p2pTransferFailed,
              onSend: () => unawaited(_p2pSendFile()),
              onReceive: () => unawaited(_p2pReceiveFile()),
            ),
            const SizedBox(height: 6),
            _actionButton(
              pal,
              buttonKey: 'bridge-p2p-disconnect-button',
              label: '断开 P2P 连接',
              busyLabel: '正在断开…',
              busy: false,
              onTap: () {
                final P2pConnection? c = _p2p;
                setState(() => _p2p = null);
                if (c != null) unawaited(c.close());
              },
            ),
          ],
        ],
      ),
    );
  }
  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '电脑连接',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '填好电脑侧 LAN bridge 的参数后，手机内核会主动连回电脑。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
        if (_data.error != null) ...[
          const SizedBox(height: 6),
          Text(
            '读取设置失败：${_data.error}',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: DshColors.error,
            ),
          ),
        ],
      ],
    );
  }

  /// 「连接状态」：connected / paired / lastError 三项都由 bridge/status 给。
  /// paired 的语义是 host+device_id+ticket 三项齐全，由内核判定，这里不另算。
  Widget _statusRow(DshPalette pal) {
    final lines = <String>[];
    Color color;
    final status = _status;
    if (_statusError != null) {
      lines.add('读取失败：${_statusError!}');
      color = DshColors.error;
    } else if (status == null) {
      lines.add('读取中…');
      color = pal.labelTertiary;
    } else {
      final connected = status['connected'] == true;
      final paired = status['paired'] == true;
      final lastError = status['lastError'];
      lines.add('连接：${connected ? '已连接' : '未连接'}');
      lines.add('配对：${paired ? '已配对' : '未配对'}');
      lines.add(
        '最近错误：${(lastError is String && lastError.isNotEmpty) ? lastError : '无'}',
      );
      color = connected ? DshColors.success : pal.labelSecondary;
    }
    return SettingsRow(
      pal: pal,
      title: '连接状态',
      description: '内核最近一次桥接会话的结果（bridge/status）',
      stacked: true,
      control: Text(
        lines.join('\n'),
        style: TextStyle(fontSize: 12, height: 18 / 12, color: color),
      ),
    );
  }

  /// 「实际端口」：显示 bridge/status 返回的 port（未配置时内核给默认 53900）。
  Widget _portRow(DshPalette pal) {
    final port = _status?['port'];
    return SettingsRow(
      pal: pal,
      title: '实际端口',
      description: 'bridge/status 返回的端口；端口留空时是默认 53900',
      control: Text(
        port is num ? '${port.toInt()}' : '—',
        style: TextStyle(
          fontSize: 14,
          height: 22 / 14,
          color: pal.labelPrimary,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  /// 「连通性自检」：按钮 + 原样结果。ok/endpoints/error 都不加工，
  /// 错误保留 code（如 unauthenticated），否则用户只知道「失败」没法排查。
  Widget _probeRow(DshPalette pal, {required bool last}) {
    final lines = <String>[];
    Color color;
    if (_probing) {
      lines.add('正在请求电脑侧 session/list…');
      color = pal.labelTertiary;
    } else if (_probeError != null) {
      lines.add('请求失败：${_probeError!}');
      color = DshColors.error;
    } else if (_probe == null) {
      lines.add('还没自检过');
      color = pal.labelTertiary;
    } else if (_probe!['ok'] == true) {
      lines.add('✓ 自检通过');
      lines.add(_raw(_probe!['endpoints']));
      color = pal.labelPrimary;
    } else {
      lines.add('✗ 自检未通过');
      lines.add(_raw(_probe!['error']));
      color = DshColors.error;
    }
    return SettingsRow(
      pal: pal,
      title: '连通性自检',
      description: '调用 bridge/probe，让电脑侧真的执行一次 session/list',
      last: last,
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: GestureDetector(
              // 请求进行中禁用，避免连点打出一串 probe。
              onTap: _probing ? null : () => unawaited(_runProbe()),
              behavior: HitTestBehavior.opaque,
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: _probing ? pal.modulePlatform : pal.buttonInfoFill,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_probing) ...[
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.6,
                          color: pal.labelSecondary,
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Text(
                      _probing ? '自检中…' : '开始自检',
                      style: TextStyle(
                        fontSize: 14,
                        height: 22 / 14,
                        color: _probing ? pal.labelSecondary : pal.labelOnColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            lines.join('\n'),
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 12,
              height: 18 / 12,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  /// 一个 36 高的填充按钮：配对与换票共用，只换文案。
  ///
  /// 尺寸、底色、转圈都是照抄本文件自检按钮（`_probing` 那段）的做法，
  /// 免得同一种「动作按钮」在同一个页面里长出两套外观。
  ///
  /// busy 为真时按钮不可点并显示转圈，避免连点打出一串请求。
  Widget _actionButton(
    DshPalette pal, {
    required String buttonKey,
    required String label,
    required String busyLabel,
    required bool busy,
    required VoidCallback? onTap,
  }) {
    final bool enabled = !busy && onTap != null;
    return GestureDetector(
      key: ValueKey<String>(buttonKey),
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: busy ? pal.modulePlatform : pal.buttonInfoFill,
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy) ...[
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Text(
              busy ? busyLabel : label,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: busy ? pal.labelSecondary : pal.labelOnColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「凭据」：只读展示这一台手机现在有没有可用的票。
  ///
  /// 这正是用户最容易困惑的状态：`bridge/status` 说「已配对」（host+device_id+
  /// ticket 三项齐全），但 ticket 那格可能早就过期了。这里把「有票但过期」
  /// 与「压根没配对」分成两句完全不同的话说清楚。
  ///
  /// 数据来自 [_ticketView]（最近一次 配对/换票 的返回）或设置层镜像的 ticket；
  /// **不在这里自动换票**，那会变成一次状态查询顺手改凭据。
  Widget _credentialRow(DshPalette pal) {
    final List<String> lines = <String>[];
    Color color = pal.labelTertiary;
    final Map<String, dynamic>? view = _ticketView;
    if (view != null && view['ok'] == true) {
      final int? minutes = _minutesLeft(asInt(view['expiresAt']));
      if (minutes == null) {
        lines.add('票已过期');
        color = DshColors.error;
      } else {
        lines.add(
          '票有效至 ${_timeText(asInt(view['expiresAt']))}（还剩 $minutes 分钟）',
        );
        color = pal.labelPrimary;
      }
    } else if (_status == null) {
      lines.add('读取中…');
    } else if (_status!['paired'] != true) {
      // 这里的「未配对」是内核按 host+device_id+ticket 三项判的，界面不另算。
      lines.add('未配对');
      color = pal.labelTertiary;
    } else if (_data.stringOf('bridge', 'ticket').isNotEmpty) {
      lines.add('设置层有一张 ticket，但不知道它的有效期（点「换票」查一次）');
      color = pal.labelTertiary;
    } else {
      lines.add('已配对，但设置层没有 ticket（点「换票」让内核换一张）');
      color = pal.labelSecondary;
    }
    return SettingsRow(
      pal: pal,
      title: '凭据',
      description: '本机设备身份对应的 ticket 状态（只读展示，不会自动换票）',
      stacked: true,
      control: Text(
        lines.join('\n'),
        style: TextStyle(fontSize: 12, height: 18 / 12, color: color),
      ),
    );
  }

  static String _timeText(int expiresAtMs) {
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(expiresAtMs);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  /// 「配对」行：一键建立设备身份并立刻拿到票。
  Widget _pairRow(DshPalette pal) {
    return SettingsRow(
      pal: pal,
      title: '配对',
      description: '调用 bridge/pair：本机生成（或复用）设备密钥，登记公钥到电脑并立刻换票。'
          '电脑侧打开配对窗口时会显示一个一次性 6 位配对码，填在下面一起提交',
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsTextField(
            pal: pal,
            controller: _pairCode,
            hint: '电脑上显示的 6 位配对码',
            // 一次性码，不在磁盘上额外存储；不 obscure 是让用户能核对数字对不对。
            obscure: false,
            onSubmitted: (_) => unawaited(_runPair()),
          ),
          const SizedBox(height: 8),
          _actionButton(
            pal,
            // 稳定的 key：测试与集成脚本据此点按钮（按文案找会同时命中行标题）。
            buttonKey: 'bridge-pair-button',
            label: '配对',
            busyLabel: '配对中…',
            busy: _pairing,
            onTap: () => unawaited(_runPair()),
          ),
        ],
      ),
    );
  }

  /// 「换票」行：手动换一张票（未过期就直接复用）。
  Widget _ticketRow(DshPalette pal) {
    return SettingsRow(
      pal: pal,
      title: '换票',
      description: '调用 bridge/ticket：未过期（留 60 秒余量）就复用，过期才换新票',
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _actionButton(
            pal,
            buttonKey: 'bridge-ticket-button',
            label: '换票',
            busyLabel: '换票中…',
            busy: _ticketing,
            onTap: () => unawaited(_runTicket()),
          ),
        ],
      ),
    );
  }

  /// 「重新配对」行：危险动作，红色 outline 按钮，点之前一定弹确认框。
  Widget _rekeyRow(DshPalette pal, {required bool last}) {
    return SettingsRow(
      pal: pal,
      title: '重新配对',
      description: '调用 bridge/rekey：清掉本机设备身份（device.json），换电脑时用',
      last: last,
      stacked: true,
      control: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            key: const ValueKey<String>('bridge-rekey-button'),
            // 进行中禁用，避免确认框连弹；真正的危险动作在 [_runRekey] 里。
            onTap: _rekeying ? null : () => unawaited(_confirmRekey()),
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(DshRadius.md),
                border: Border.all(
                  color: DshColors.error.withValues(alpha: 0.45),
                  width: 0.5,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_rekeying) ...[
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.6,
                        color: pal.labelSecondary,
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Text(
                    _rekeying ? '清除中…' : '重新配对',
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: _rekeying ? pal.labelSecondary : DshColors.error,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 返回值原样展示：字符串照抄，其余按 JSON 编码；
  /// 只做这一层是为了保证 code 字段（unauthenticated 等）一定能看见。
  static String _raw(Object? v) {
    if (v == null) return '（无）';
    if (v is String) return v.isEmpty ? '（空）' : v;
    try {
      return jsonEncode(v);
    } catch (_) {
      return v.toString();
    }
  }

  // ------------------------------------------------------------ P2P 传文件

  /// 取当前连接上的传输实现（没有连接时返回 null）。
  ///
  /// 生产直接用 w10 的 `P2pFileTransfer(conn.transport)`；`p2pTransporterForTest`
  /// 只在测试里替身化整条传输。
  P2pFileTransporter? get _transporter {
    final P2pFileTransporter? injected = p2pTransporterForTest;
    if (injected != null) return injected;
    final P2pConnection? conn = _p2p;
    if (conn == null) return null;
    return P2pFileTransfer(conn.transport);
  }

  /// 发送：选一个本机文件 -> 传给电脑；进度与结果落到状态行。
  Future<void> _p2pSendFile() async {
    if (_p2pTransferring) return;
    final P2pFileTransporter? tx = _transporter;
    if (tx == null) {
      _p2pSetResult('传输暂不可用：请先连接电脑', failed: true);
      return;
    }
    final PickOutcome picked = await p2pPicker.pickFiles();
    if (!mounted) return;
    if (picked.error != null) {
      _p2pSetResult('选择文件失败：${picked.error}', failed: true);
      return;
    }
    if (picked.items.isEmpty) return;
    final PickedAttachment file = picked.items.first;
    final String? bad = p2pSendPathError(file.path);
    if (bad != null) {
      _p2pSetResult(bad, failed: true);
      return;
    }
    setState(() {
      _p2pTransferring = true;
      _p2pCancelling = false;
      _p2pCancelHandle = tx.cancel;
      _p2pProgressText = null;
      _p2pTransferResult = '正在发送 ${file.name}…';
      _p2pTransferFailed = false;
    });
    try {
      await tx.sendFile(
        path: file.path,
        name: file.name,
        onProgress: (P2pTransferProgress p) {
          if (mounted) setState(() => _p2pProgressText = p.label);
        },
      );
      if (!mounted) return;
      _p2pSetResult('已发送：${file.name}');
    } catch (e) {
      if (!mounted) return;
      _p2pSetResult(_p2pTransferErrorText(e, '发送失败'), failed: true);
    } finally {
      if (mounted) {
        setState(() {
          _p2pTransferring = false;
          _p2pCancelling = false;
          _p2pCancelHandle = null;
        });
      } else {
        _p2pCancelHandle = null;
      }
    }
  }

  /// 传输失败的用户文案：取消单独说一句，不要把异常对象糊在脸上。
  String _p2pTransferErrorText(Object e, String prefix) {
    if (e is P2pFileException && e.code == 'cancelled') return '已取消传输';
    return '$prefix：$e';
  }

  /// 用户点「取消传输」（L5）：关掉在途 RPC + 给对端发 cancel。
  Future<void> _p2pCancelTransfer() async {
    final Future<bool> Function()? handle = _p2pCancelHandle;
    if (handle == null || _p2pCancelling) return;
    setState(() {
      _p2pCancelling = true;
      _p2pTransferResult = '正在取消…';
      _p2pTransferFailed = false;
    });
    bool cancelled = false;
    try {
      cancelled = await handle();
    } catch (_) {
      cancelled = false;
    }
    if (!mounted) return;
    if (!cancelled) {
      // 例如此刻传输刚好自己结束了：如实告知，不假装取消成功。
      setState(() {
        _p2pCancelling = false;
        _p2pTransferResult = '没有可取消的传输';
        _p2pTransferFailed = true;
      });
    }
    // 传输主体的 finally 会把 _p2pTransferring 收掉并写结果行。
  }

  /// 接收：从电脑按绝对路径取回，落盘到「下载/DSH」。
  Future<void> _p2pReceiveFile() async {
    if (_p2pTransferring) return;
    final String remotePath = _p2pRemotePath.text.trim();
    final String? bad = p2pReceivePathError(remotePath);
    if (bad != null) {
      _p2pSetResult(bad, failed: true);
      return;
    }
    final P2pFileTransporter? tx = _transporter;
    if (tx == null) {
      _p2pSetResult('传输暂不可用：请先连接电脑', failed: true);
      return;
    }
    setState(() {
      _p2pTransferring = true;
      _p2pCancelling = false;
      _p2pCancelHandle = tx.cancel;
      _p2pProgressText = null;
      _p2pTransferResult = '正在从电脑接收…';
      _p2pTransferFailed = false;
    });
    try {
      final String saved = await tx.receiveFile(
        remotePath: remotePath,
        onProgress: (P2pTransferProgress p) {
          if (mounted) setState(() => _p2pProgressText = p.label);
        },
      );
      if (!mounted) return;
      _p2pSetResult('已保存到：$saved');
    } catch (e) {
      if (!mounted) return;
      _p2pSetResult(_p2pTransferErrorText(e, '接收失败'), failed: true);
    } finally {
      if (mounted) {
        setState(() {
          _p2pTransferring = false;
          _p2pCancelling = false;
          _p2pCancelHandle = null;
        });
      } else {
        _p2pCancelHandle = null;
      }
    }
  }

  void _p2pSetResult(String text, {bool failed = false}) {
    setState(() {
      _p2pTransferResult = text;
      _p2pTransferFailed = failed;
      _p2pProgressText = null;
    });
  }
}
/// P2P 传文件面板（发送 / 接收 / 进度 / 结果）。
///
/// 抽成公开组件是为了可测：它只有入参与回调，不碰连接对象；[BridgeSection]
/// 负责把传输状态与动作接进来。
class P2pTransferPanel extends StatelessWidget {
  const P2pTransferPanel({
    super.key,
    required this.pal,
    required this.remotePath,
    required this.busy,
    required this.onSend,
    required this.onReceive,
    this.progressText,
    this.resultText,
    this.resultFailed = false,
    this.onCancel,
    this.cancelling = false,
  });

  final DshPalette pal;
  final TextEditingController remotePath;
  final bool busy;
  final VoidCallback onSend;
  final VoidCallback onReceive;
  final String? progressText;
  final String? resultText;
  final bool resultFailed;

  /// 取消正在进行的传输（L5）。为 null 时不显示取消按钮（例如还没连接）。
  final VoidCallback? onCancel;

  /// 已经点了取消、正在等收尾（按钮改成「正在取消…」并禁用，防连点）。
  final bool cancelling;

  Widget _button({
    required String buttonKey,
    required String label,
    required String busyLabel,
    required bool busy,
    required VoidCallback? onTap,
  }) {
    final bool enabled = !busy && onTap != null;
    return GestureDetector(
      key: ValueKey<String>(buttonKey),
      onTap: enabled ? onTap : null,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: busy ? pal.modulePlatform : pal.buttonInfoFill,
          borderRadius: BorderRadius.circular(DshRadius.md),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (busy) ...[
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Text(
              busy ? busyLabel : label,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: busy ? pal.labelSecondary : pal.labelOnColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          'P2P 传文件',
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        _button(
          buttonKey: 'p2p-send-file-button',
          label: '发送文件到电脑',
          busyLabel: '正在发送…',
          busy: busy,
          onTap: onSend,
        ),
        const SizedBox(height: 8),
        Text(
          '电脑文件绝对路径',
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelTertiary,
          ),
        ),
        const SizedBox(height: 4),
        SettingsTextField(
          key: const ValueKey<String>('p2p-remote-path-field'),
          pal: pal,
          controller: remotePath,
          hint: '例如 D:/work/report.pdf',
          enabled: !busy,
        ),
        const SizedBox(height: 6),
        _button(
          buttonKey: 'p2p-receive-file-button',
          label: '从电脑接收',
          busyLabel: '正在接收…',
          busy: busy,
          onTap: onReceive,
        ),
        // L5：传输中给一条出口。没有它，用户只能盯着进度条等对端超时
        // （实测量级是分钟），离开页面也停不掉。
        if (busy && onCancel != null) ...[
          const SizedBox(height: 8),
          _button(
            buttonKey: 'p2p-cancel-transfer-button',
            label: '取消传输',
            busyLabel: '正在取消…',
            busy: cancelling,
            // busy=true 时 _button 会把 onTap 视作禁用，这里靠 cancelling 表达。
            onTap: cancelling ? null : onCancel,
          ),
        ],
        if (progressText != null) ...[
          const SizedBox(height: 6),
          Text(
            progressText!,
            key: const ValueKey<String>('p2p-transfer-progress'),
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ],
        if (resultText != null) ...[
          const SizedBox(height: 6),
          Text(
            resultText!,
            key: const ValueKey<String>('p2p-transfer-result'),
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: resultFailed ? pal.businessTertiary : pal.labelSecondary,
            ),
          ),
        ],
      ],
    );
  }
}