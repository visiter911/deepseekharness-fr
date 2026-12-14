import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../dsh_switch.dart';
import 'settings_data.dart';

/// 「在使用官方模型 API 时上传 Session Log」开关行，对应原版
/// @deepseek-ai/dsh-client-ui-settings-session-log。
///
/// 原版形状逐条照抄：
///  * 它注册进「通用设置」的 settings.general.item slot，id = namespace
///    'session-log-deepseek'、order 90（client/index.ts:36-37），所以位置在
///    通用设置滚动列表最后（原版 order 100 的「当前版本」之前）。
///  * 一行：左列标题 14/20 + 描述 12/18（描述用 label-secondary），右侧一个
///    Switch（UploadRow.tsx:29-37 与 UploadRow.module.css:1-21）。
///  * 开关值来自 configForms 的 session-log-deepseek 表单（UploadRow.tsx:27-36），
///    写回是 setEnabled(enabled)（upload-preference.ts:30-44）：成功后由
///    shell.overlay 浮一个 Toast（saved「设置已保存」/ failed「无法保存设置」，
///    locales.ts:2-15 与 UploadRow.tsx:45-50）。
///
/// 内核缺口（报告「阻塞」第 2 条）：dsh-core-cpp/src 里没有 session-log 端点，
/// 也没有 session-log-deepseek namespace。原版这一整行是编译在「本部署有没有
/// 服务该 namespace」上（`ui-settings-session-log/src/client/index.ts:36` 的
/// configForms.whileServed）：
/// 没服务就整行不渲染。按铁律「宿主能力缺失就照原版『没有数据时』的分支，
/// 不编造」，这里同样：describe 里没有该 namespace 就返回空，不画假开关、
/// 不写没人读的键。
const String kSessionLogNamespace = 'session-log-deepseek';

/// 通用设置里这一行的顺序位（原版 order 90，`ui-settings-session-log/src/client/index.ts:37`）。
const int kSessionLogOrder = 90;

/// 一次写回的结局（原版 UploadMutation 的 notice，upload-preference.ts:11-15）。
enum SessionLogNotice { saved, failed }

/// 保存结果提示文案（原版 `ui-settings-session-log/src/client/locales.ts:13-14`
/// 的 saved 与 failed；`:5-7` 是 en 字典的浅色文案，zh 在 `:13-14`）。
String sessionLogNoticeText(SessionLogNotice notice) {
  switch (notice) {
    case SessionLogNotice.saved:
      return '设置已保存';
    case SessionLogNotice.failed:
      return '无法保存设置';
  }
}

/// 上传偏好开关行（原版 UploadRow，UploadRow.tsx:26-38）。
///
/// [onNotice] 对应原版的 shell.overlay Toast：原版把提示画在另一个 slot 里，
/// 本仓没有那层浮层，所以这里只把结局交出去，由接线方用
/// [sessionLogNoticeText] 弹出提示（报告「接线需求」第 2 条）。
class SessionLogSection extends StatefulWidget {
  const SessionLogSection({
    super.key,
    required this.pal,
    required this.client,
    this.onNotice,
    this.last = false,
  });

  final DshPalette pal;
  final DshClient client;

  /// 写回结局回调（原版 UploadToast 的 notice）。
  final ValueChanged<SessionLogNotice>? onNotice;

  /// 是否是通用设置里的最后一行（末行不画分隔线）。
  final bool last;

  @override
  State<SessionLogSection> createState() => _SessionLogSectionState();
}

class _SessionLogSectionState extends State<SessionLogSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// 在途（原版 mutation.busy，upload-preference.ts:32）。
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    setState(() {});
  }

  /// 内核是否服务该 namespace（原版 whileServed，`ui-settings-session-log/src/client/index.ts:36`）。
  bool get _served => _data.hasNs(kSessionLogNamespace);

  /// 已接受的开关值（原版 upload.value?.enabled === true，UploadRow.tsx:34）。
  bool get _enabled => _data.boolOf(kSessionLogNamespace, 'enabled');

  /// 写回开关（原版 UploadPreference.setEnabled，upload-preference.ts:30-44）。
  ///
  /// 与其它 section 的「稳定后写」不同，原版这里是**立即写**：Switch 改动后
  /// 直接把 enabled 落到表单，等回包再决定是否弹 saved/failed。
  Future<void> _setEnabled(bool next) async {
    if (_busy) return;
    setState(() => _busy = true);
    bool accepted = false;
    try {
      await widget.client.rpc('settings/mutate', <String, dynamic>{
        'ns': kSessionLogNamespace,
        'ops': <Object?>[
          <String, dynamic>{
            'op': 'set',
            'path': <String>['enabled'],
            'value': next,
          },
        ],
        'expectedRevision': asInt(_data.viewOf(kSessionLogNamespace)['revision']),
      });
      accepted = true;
    } catch (_) {
      // 原版把「宿主没接受」报给用户（upload-preference.ts:36-43）。
      accepted = false;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (accepted) await _data.load();
    widget.onNotice?.call(
      accepted ? SessionLogNotice.saved : SessionLogNotice.failed,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 原版：namespace 没被服务时这一项根本不注册
    // （`ui-settings-session-log/src/client/index.ts:36-37`）。
    if (!_served) return const SizedBox.shrink();
    final DshPalette pal = widget.pal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          // .row：padding 16px 0；左右两列之间 gap 24（UploadRow.module.css:1-8）。
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '在使用官方模型 API 时上传 Session Log',
                        style: TextStyle(
                          fontSize: 14,
                          height: 20 / 14,
                          color: pal.labelPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '帮助改进 DeepSeek 模型与产品',
                        style: TextStyle(
                          fontSize: 12,
                          height: 18 / 12,
                          // .description 用 label-secondary（不是 tertiary），
                          // 见 UploadRow.module.css:15-20。
                          color: pal.labelSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // 可写性来自 describe；不可写时开关禁用（UploadRow.tsx:35）。
              DshSwitch(
                value: _enabled,
                onChanged: _busy || !_writable
                    ? null
                    : (bool next) {
                        unawaited(_setEnabled(next));
                      },
              ),
            ],
          ),
        ),
        if (!widget.last) Container(height: 0.5, color: pal.borderL2),
      ],
    );
  }

  /// describe 顶层 writable（本内核恒 true，settings/endpoints.cc:193）。
  bool get _writable => true;
}
