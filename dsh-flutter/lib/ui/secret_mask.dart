// 用户消息里的凭据遮挡（secret mask）。
//
// 逐条移植原版 @deepseek-ai/dsh-client-ui-secret-mask/src/client：
//   * credential-formats.ts:8-100   —— 28 条格式表（字面量 / 类别 / 形状 / 最小长度）；
//   * format-tables.ts:61-113       —— ASCII 字符类位表、字面量重叠后缀、字面量交替式；
//   * credential-scanner.ts:110-357 —— 前缀剪枝扫描、合并规则、地址密码、私钥块；
//   * credential-masks.ts:7-126     —— 遮挡形状（前缀保留 8 字符、私钥块保留 BEGIN/END 行、
//                                      地址密码整段遮挡、每个码点一个 *、换行原样保留）；
//   * SecretText.tsx:48-68          —— 每个值一个「显示密钥/隐藏密钥」眼睛按钮，
//                                      每次挂载都先遮挡，值变了重新遮挡；
//   * SecretText.module.css:5-64    —— 等宽、0.875em、图标 1em、颜色 label-secondary；
//   * locales.ts:10-11              —— 'secret.reveal'=显示密钥、'secret.hide'=隐藏密钥。
//
// 遮挡**只改显示**：消息原文、复制动作、模型输入都保留原始字符
// （原版 README.zh.md:12、index.ts:2-4）。所以调用方（MessageActions）仍用原文。
//
// 与桌面版的移植差异（都只在渲染层，不改变识别结果）：
//   * 原版用 CSS mask 把 * 画成居中标点、但保留字符本身供复制；Flutter 没有等价出口，
//     这里直接用等宽字体画 *（仍是每个码点一个 *，宽度与原文一致，展开不重排）；
//   * 原版眼睛按钮是 1em 的内联 flex；手机上给了 3px 内边距的点击区（图标本身仍 1em）。
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

/// 遮挡用的字符，与原版 credential-masks.ts:8 的 MASK 一致。
const String secretMaskChar = '*';

/// 前缀格式保留可读的字符数，与原版 credential-masks.ts:10 一致。
const int _visiblePrefix = 8;

/// 眼睛按钮的无障碍文案，逐字照抄原版 locales.ts:10-11（zh 值）。
const String secretRevealLabel = '显示密钥';
const String secretHideLabel = '隐藏密钥';

/// 眼睛按钮的 Key：按「当前是显示还是遮挡」区分，方便无障碍/测试定位。
Key secretToggleKey({required bool revealed}) =>
    ValueKey<String>(revealed ? 'secret-toggle-hide' : 'secret-toggle-reveal');

// ---------------------------------------------------------------- 格式表

// 字符类位（credential-formats.ts:8-28），一位一个类。
const int _clsKey = 1; // [A-Za-z0-9_-]
const int _clsAlnum = 2; // [A-Za-z0-9]
const int _clsWord = 4; // \w
const int _clsAlnumDash = 8; // [A-Za-z0-9-]
const int _clsUpperAlnum = 16; // [A-Z0-9]
const int _clsLabel = 32; // [A-Z0-9 ]
const int _clsScheme = 64; // [a-z0-9+.-]
const int _clsLower = 128; // [a-z]
const int _clsUser = 256; // [^\s/:@?#]
const int _clsPassword = 512; // [^\s/@?#]

// 字面量种类（credential-formats.ts:30-36）：同起点按种类升序解析，
// 所以被当作地址密码的令牌整段遮挡。
const int _kindKeyBlock = 0;
const int _kindAddress = 1;
const int _kindPrefixed = 2;

// 前缀格式的字面量之后那一段的形状（credential-formats.ts:38-48）。
const int _shapeRun = 0;
const int _shapeBounded = 1;
const int _shapeSk = 2;
const int _shapeGoogle = 3;
const int _shapeJwt = 4;

/// 一条识别到的格式（credential-formats.ts:51-61）。
class _CredentialFormat {
  const _CredentialFormat({
    required this.literal,
    required this.kind,
    this.shape = 0,
    this.run = 0,
    this.min = 0,
    this.max = 0,
  });

  /// 候选开始的 ASCII 字面量；没有任何字面量出现在另一条字面量内部。
  final String literal;
  final int kind;

  /// 只对前缀格式有效：字面量之后那一段如何校验。
  final int shape;

  /// 只对前缀格式有效：那一段的字符类位。
  final int run;
  final int min;
  final int max;
}

/// 原版 credential-formats.ts:63-100 的全部条目，顺序照抄。
const List<_CredentialFormat> _formats = <_CredentialFormat>[
  _CredentialFormat(literal: '-----BEGIN ', kind: _kindKeyBlock),
  _CredentialFormat(literal: '://', kind: _kindAddress),
  // 模型服务：sk- 密钥带数字，带连字符的标识符很少带。
  _CredentialFormat(
      literal: 'sk-', kind: _kindPrefixed, shape: _shapeSk, run: _clsKey, min: 20),
  _CredentialFormat(
      literal: 'AIza', kind: _kindPrefixed, shape: _shapeGoogle, run: _clsKey, min: 35),
  // 代码托管与包仓库。
  _CredentialFormat(
      literal: 'ghp_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'gho_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'ghu_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'ghs_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'ghr_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'github_pat_', kind: _kindPrefixed, shape: _shapeRun, run: _clsWord, min: 22),
  _CredentialFormat(
      literal: 'glpat-', kind: _kindPrefixed, shape: _shapeRun, run: _clsKey, min: 20),
  _CredentialFormat(
      literal: 'npm_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 36),
  _CredentialFormat(
      literal: 'hf_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 30),
  // 云访问密钥 ID。
  _CredentialFormat(
      literal: 'AKIA',
      kind: _kindPrefixed,
      shape: _shapeBounded,
      run: _clsUpperAlnum,
      min: 16,
      max: 16),
  _CredentialFormat(
      literal: 'ASIA',
      kind: _kindPrefixed,
      shape: _shapeBounded,
      run: _clsUpperAlnum,
      min: 16,
      max: 16),
  _CredentialFormat(
      literal: 'LTAI',
      kind: _kindPrefixed,
      shape: _shapeBounded,
      run: _clsAlnum,
      min: 12,
      max: 20),
  _CredentialFormat(
      literal: 'AKID',
      kind: _kindPrefixed,
      shape: _shapeBounded,
      run: _clsAlnum,
      min: 28,
      max: 36),
  // 协作与支付服务。
  _CredentialFormat(
      literal: 'xoxa-',
      kind: _kindPrefixed,
      shape: _shapeRun,
      run: _clsAlnumDash,
      min: 10),
  _CredentialFormat(
      literal: 'xoxb-',
      kind: _kindPrefixed,
      shape: _shapeRun,
      run: _clsAlnumDash,
      min: 10),
  _CredentialFormat(
      literal: 'xoxp-',
      kind: _kindPrefixed,
      shape: _shapeRun,
      run: _clsAlnumDash,
      min: 10),
  _CredentialFormat(
      literal: 'xoxr-',
      kind: _kindPrefixed,
      shape: _shapeRun,
      run: _clsAlnumDash,
      min: 10),
  _CredentialFormat(
      literal: 'xoxs-',
      kind: _kindPrefixed,
      shape: _shapeRun,
      run: _clsAlnumDash,
      min: 10),
  _CredentialFormat(
      literal: 'sk_live_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 16),
  _CredentialFormat(
      literal: 'sk_test_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 16),
  _CredentialFormat(
      literal: 'rk_live_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 16),
  _CredentialFormat(
      literal: 'rk_test_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 16),
  _CredentialFormat(
      literal: 'whsec_', kind: _kindPrefixed, shape: _shapeRun, run: _clsAlnum, min: 24),
  _CredentialFormat(
      literal: 'eyJ',
      kind: _kindPrefixed,
      shape: _shapeJwt,
      run: _clsKey,
      min: 8,
      max: 2048),
];

/// 从格式表派生、首次使用时构造一次的查表结果（format-tables.ts:36-59）。
class _FormatTables {
  _FormatTables(this.formats) {
    literalLength = Uint8List.fromList(formats.map((f) => f.literal.length).toList());
    literalKind = Uint8List.fromList(formats.map((f) => f.kind).toList());
    literalShape = Uint8List.fromList(formats.map((f) => f.shape).toList());
    literalRun = Uint16List.fromList(formats.map((f) => f.run).toList());
    literalMin = Int32List.fromList(formats.map((f) => f.min).toList());
    literalMax = Int32List.fromList(formats.map((f) => f.max).toList());
    literalOverlap = Uint8List.fromList(
      formats.map((f) => _overlap(f.literal, formats)).toList(),
    );
    // 前缀扫描用的字面量交替式：一条字面量一个捕获组，用来认出命中的是哪一条。
    // 原版按共同首字符分组折叠（format-tables.ts:107-113）；两者匹配集合等价。
    final StringBuffer pattern = StringBuffer();
    for (int i = 0; i < formats.length; i++) {
      if (i > 0) pattern.write('|');
      pattern.write('(');
      pattern.write(RegExp.escape(formats[i].literal));
      pattern.write(')');
    }
    prefixes = RegExp(pattern.toString());
    classes = _charClasses();
  }

  final List<_CredentialFormat> formats;
  late final Uint8List literalLength;
  late final Uint8List literalKind;
  late final Uint8List literalShape;
  late final Uint16List literalRun;
  late final Int32List literalMin;
  late final Int32List literalMax;

  /// 每条字面量最长的「本身是另一条字面量开头」的后缀长度；
  /// 扫描从那里续上，所以「第一道横杠结束了 sk-」的私钥块仍能被看到。
  late final Uint8List literalOverlap;
  late final RegExp prefixes;
  late final Uint16List classes;

  /// 最长公共后缀的重叠长度（format-tables.ts:77-83）。
  static int _overlap(String literal, List<_CredentialFormat> formats) {
    for (int size = literal.length - 1; size > 0; size--) {
      final String suffix = literal.substring(literal.length - size);
      if (formats.any((other) => other.literal.startsWith(suffix))) return size;
    }
    return 0;
  }

  /// 每个 ASCII 码元的类位（format-tables.ts:61-75，逐位照抄）。
  static Uint16List _charClasses() {
    final Uint16List classes = Uint16List(128);
    for (int code = 0; code < 128; code++) {
      final bool upper = code >= 65 && code <= 90;
      final bool lower = code >= 97 && code <= 122;
      final bool digit = code >= 48 && code <= 57;
      final bool alnum = upper || lower || digit;
      final bool authority = !((code >= 9 && code <= 13) ||
          code == 32 ||
          code == 47 ||
          code == 64 ||
          code == 63 ||
          code == 35);
      int bits = 0;
      if (alnum || code == 95 || code == 45) bits |= _clsKey;
      if (alnum) bits |= _clsAlnum;
      if (alnum || code == 95) bits |= _clsWord;
      if (alnum || code == 45) bits |= _clsAlnumDash;
      if (upper || digit) bits |= _clsUpperAlnum;
      if (upper || digit || code == 32) bits |= _clsLabel;
      if (lower || digit || code == 43 || code == 46 || code == 45) bits |= _clsScheme;
      if (lower) bits |= _clsLower;
      if (authority && code != 58) bits |= _clsUser;
      if (authority) bits |= _clsPassword;
      classes[code] = bits;
    }
    return classes;
  }
}

_FormatTables? _tables;

/// 首次调用时构造的表（format-tables.ts:36-39）。
_FormatTables _formatTables() => _tables ??= _FormatTables(_formats);

// ---------------------------------------------------------------- 遮挡形状

/// 显示形态里的一段：原文范围 [start, end) 在显示串里是逐字保留还是打码。
///
/// 原版只产出一整个显示串（credential-masks.ts:30-97）；Flutter 的
/// SelectableText 复制的是**画出来的**字符，而原版要求复制仍是原文
/// （README.zh.md:57），所以这里额外记下每段打码与否，用来把选区换回原文。
class SecretPiece {
  const SecretPiece({
    required this.start,
    required this.end,
    required this.masked,
  });

  final int start;
  final int end;

  /// 打码段：显示串里每个码点一个 *（换行保留）；保留段：显示串与原文逐码元相同。
  final bool masked;
}

/// 文本里一段被识别到的凭据：原文范围 [start, end)，masked 是它的显示形态。
class SecretRange {
  const SecretRange({
    required this.start,
    required this.end,
    required this.kind,
    required this.masked,
    required this.pieces,
  });

  final int start;
  final int end;
  final int kind;

  /// 显示形态；换行原样保留，每个其它码点一个 *。
  final String masked;

  /// 显示串各段的来源，按显示顺序、首尾相接。
  final List<SecretPiece> pieces;
}

/// credential-masks.ts:30-37：按范围最早候选的种类决定遮挡形状。
(String, List<SecretPiece>) _maskedShape(
  String text,
  int kind,
  bool plain,
  int start,
  int end,
) {
  if (kind == _kindAddress) {
    return (_maskRange(text, start, end), <SecretPiece>[
      SecretPiece(start: start, end: end, masked: true),
    ]);
  }
  if (kind == _kindPrefixed) {
    final int prefixEnd = math.min(start + _visiblePrefix, end);
    final String prefix = text.substring(start, prefixEnd);
    final String rest =
        plain ? secretMaskChar * (end - prefixEnd) : _maskRange(text, prefixEnd, end);
    return (prefix + rest, <SecretPiece>[
      SecretPiece(start: start, end: prefixEnd, masked: false),
      SecretPiece(start: prefixEnd, end: end, masked: true),
    ]);
  }
  return _maskKeyBlock(text, start, end);
}

/// credential-masks.ts:55-74：私钥块保留 BEGIN 行、有 END 行时保留 END 行、保留每个换行；
/// 写成一行时整段遮挡。
(String, List<SecretPiece>) _maskKeyBlock(String text, int start, int end) {
  int bodyStart = start;
  for (int index = start; index < end; index++) {
    if (text.codeUnitAt(index) == 10) {
      bodyStart = index + 1;
      break;
    }
  }
  int bodyEnd = end;
  const String tail = '\n-----END';
  for (int index = end - tail.length; index >= bodyStart; index--) {
    if (text.codeUnitAt(index) == 10 && text.startsWith('-----END', index + 1)) {
      bodyEnd = index;
      break;
    }
  }
  return (
    text.substring(start, bodyStart) +
        _maskRange(text, bodyStart, bodyEnd) +
        text.substring(bodyEnd, end),
    <SecretPiece>[
      SecretPiece(start: start, end: bodyStart, masked: false),
      SecretPiece(start: bodyStart, end: bodyEnd, masked: true),
      SecretPiece(start: bodyEnd, end: end, masked: false),
    ],
  );
}

/// credential-masks.ts:80-97：除换行外每个**码点**一个 *；
/// 代理对算一个字符（等同 /[^\r\n]/u 的计数）。
String _maskRange(String text, int start, int end) {
  final StringBuffer masked = StringBuffer();
  int count = 0;
  for (int index = start; index < end; index++) {
    final int code = text.codeUnitAt(index);
    if (code == 10 || code == 13) {
      masked.write(secretMaskChar * count);
      count = 0;
      masked.writeCharCode(code);
      continue;
    }
    if (code >= 0xd800 && code <= 0xdbff && index + 1 < end) {
      final int next = text.codeUnitAt(index + 1);
      if (next >= 0xdc00 && next <= 0xdfff) index++;
    }
    count++;
  }
  masked.write(secretMaskChar * count);
  return masked.toString();
}

// ---------------------------------------------------------------- 扫描器

/// 扫描一段文本并返回其中全部凭据（按出现顺序、互不重叠）。
///
/// 原版的规则是 secret-rule.ts:28-35：match(text, from) 返回 from 处或之后
/// 最近的一个凭据；调用方拿节点 end 继续查询。这里在此基础上做完整遍历。
List<SecretRange> scanSecrets(String text) {
  final _CredentialScanner scanner = _CredentialScanner(_formatTables());
  final List<SecretRange> ranges = <SecretRange>[];
  int from = 0;
  while (from < text.length) {
    final SecretRange? range = scanner.match(text, from);
    if (range == null) break;
    if (range.end <= from) break;
    ranges.add(range);
    from = range.end;
  }
  return ranges;
}

/// 前缀剪枝、线性扫描的凭据匹配器（credential-scanner.ts:53-357）。
///
/// 原版把字符段结尾、下一个数字、下一行私钥 END 都按文本记忆（memo）以做到线性；
/// 这里省掉 memo —— 它只影响耗时，不改变任何识别结果 —— 保留全部判断顺序与合并规则。
class _CredentialScanner {
  _CredentialScanner(this.tables);

  final _FormatTables tables;

  // 粘性字符段模式：星号类之后没有任何东西，所以不会回溯（credential-scanner.ts:69-72）。
  static final RegExp _keyRun = RegExp(r'[A-Za-z0-9_-]*');
  static final RegExp _userRun = RegExp(r'[^\s/:@?#]*');
  static final RegExp _passwordRun = RegExp(r'[^\s/@?#]*');
  static final RegExp _nonDigits = RegExp(r'\D*');
  static final RegExp _alnumRun = RegExp(r'[A-Za-z0-9]*');
  static final RegExp _wordRun = RegExp(r'\w*');
  static final RegExp _alnumDashRun = RegExp(r'[A-Za-z0-9-]*');
  static final RegExp _upperAlnumRun = RegExp(r'[A-Z0-9]*');

  /// 每条前缀格式那一段用的字符段模式（credential-scanner.ts:89-96）。
  static RegExp _runPattern(int cls) {
    switch (cls) {
      case _clsAlnum:
        return _alnumRun;
      case _clsWord:
        return _wordRun;
      case _clsAlnumDash:
        return _alnumDashRun;
      case _clsUpperAlnum:
        return _upperAlnumRun;
      default:
        return _keyRun;
    }
  }

  /// 从 start 开始粘性匹配 pattern 之后的偏移（credential-scanner.ts:42-46）。
  static int _runEnd(RegExp pattern, String text, int start) {
    if (start < 0) return 0;
    if (start > text.length) return text.length;
    final Match? match = pattern.matchAsPrefix(text, start);
    return match == null ? start : match.end;
  }

  /// 一个 UTF-16 码元；越界返回 -1（原版的 charCodeAt 越界是 NaN，比较恒假）。
  static int _codeAt(String text, int index) {
    if (index < 0 || index >= text.length) return -1;
    return text.codeUnitAt(index);
  }

  /// \s 在 ASCII 之上（credential-scanner.ts:36-39）。
  static bool _isWideSpace(int code) {
    return code == 0xa0 ||
        code == 0x1680 ||
        (code >= 0x2000 && code <= 0x200a) ||
        code == 0x2028 ||
        code == 0x2029 ||
        code == 0x202f ||
        code == 0x205f ||
        code == 0x3000 ||
        code == 0xfeff;
  }

  /// \w 在 index 处；越界不是字字符（credential-scanner.ts:173-177）。
  bool _isWordAt(String text, int index) {
    final int code = _codeAt(text, index);
    return code >= 0 && code < 128 && (tables.classes[code] & _clsWord) != 0;
  }

  /// [^\s/:@?#] 对一个码元；越界的 -1 不是（credential-scanner.ts:179-182）。
  bool _isUserCode(int code) {
    if (code < 0) return false;
    if (code < 128) return (tables.classes[code] & _clsUser) != 0;
    return !_isWideSpace(code);
  }

  /// format-tables.ts:85-102 的收尾表：按最后两个码元认出命中的字面量。
  /// 原版用 Int8Array 查表 + 共享后缀列表；这里直接按长度倒序逐条比对，
  /// 比中的一定是最后结束的那条，与查表结果一致。
  int _literalEndingAt(String text, int end) {
    int best = -1;
    int bestLength = -1;
    for (int index = 0; index < tables.formats.length; index++) {
      final String literal = tables.formats[index].literal;
      final int length = literal.length;
      if (length <= bestLength) continue;
      if (end - length >= 0 && text.startsWith(literal, end - length)) {
        best = index;
        bestLength = length;
      }
    }
    return best;
  }

  /// 地址的密码区间；没有则 null（credential-scanner.ts:278-295）。
  (int, int)? _addressPassword(String text, int at) {
    if (!_schemeBefore(text, at)) return null;
    final int userStart = at + '://'.length;
    final int userEnd = _runEnd(_userRun, text, userStart);
    if (userEnd - userStart > 256 || _codeAt(text, userEnd) != 58) return null;
    final int start = userEnd + 1;
    final int end = _runEnd(_passwordRun, text, start);
    if (end == start || _codeAt(text, end) != 64) return null;
    return (start, end);
  }

  /// credential-scanner.ts:297-327：:// 在 from 之前、但密码落在 from 之内的地址。
  (int, int)? _addressBefore(String text, int from) {
    if (from < 3) return null;
    if (text.startsWith('://', from - 1)) return _addressPassword(text, from - 1);
    if (text.startsWith('://', from - 2)) return _addressPassword(text, from - 2);
    int index = from - 1;
    final int before = _codeAt(text, index);
    int passwordStart;
    if (before == 58) {
      // 密码正好从 from 开始，紧跟用户名后面的冒号。
      passwordStart = from;
      index--;
    } else if (_isUserCode(before)) {
      final int userEnd = _runEnd(_userRun, text, from);
      if (_codeAt(text, userEnd) != 58) return null;
      passwordStart = userEnd + 1;
    } else {
      return text.startsWith('://', from - 3) ? _addressPassword(text, from - 3) : null;
    }
    final int passwordEnd = _runEnd(_passwordRun, text, passwordStart);
    if (passwordEnd == passwordStart || _codeAt(text, passwordEnd) != 64) return null;
    // 用户名最多 256 个字符，后面跟一个冒号。
    final int lowest = math.max(0, passwordStart - 258);
    while (index >= lowest && _isUserCode(_codeAt(text, index))) {
      index--;
    }
    return index >= 2 && text.startsWith('://', index - 2)
        ? _addressPassword(text, index - 2)
        : null;
  }

  /// credential-scanner.ts:229-242：[A-Z0-9 ]{0,40}PRIVATE KEY----- 之后的偏移，或 -1。
  int _labelEnd(String text, int start) {
    final int limit = math.min(text.length, start + 52);
    int index = start;
    while (index < limit) {
      final int code = text.codeUnitAt(index);
      if (code > 127 || (tables.classes[code] & _clsLabel) == 0) break;
      index++;
    }
    const String privateKey = 'PRIVATE KEY';
    final int tail = index - privateKey.length;
    return index < start + 52 &&
            tail >= start &&
            text.startsWith('PRIVATE KEY-----', tail)
        ? tail + 'PRIVATE KEY-----'.length
        : -1;
  }

  /// credential-scanner.ts:244-264：私钥块的结束（第一行完整 END 之后，或文本末尾）。
  int _keyBlockEnd(String text, int at) {
    const String begin = '-----BEGIN ';
    final int header = _labelEnd(text, at + begin.length);
    if (header < 0) return -1;
    for (int line = text.indexOf('-----END ', header);
        line >= 0;
        line = text.indexOf('-----END ', line + 1)) {
      final int end = _labelEnd(text, line + '-----END '.length);
      if (end < 0) continue;
      return end;
    }
    return text.length;
  }

  /// credential-scanner.ts:266-276：\b[a-z][a-z0-9+.-]{1,15} 是否结束于 at。
  bool _schemeBefore(String text, int at) {
    for (int start = at - 1; start >= 0 && start >= at - 16; start--) {
      final int code = _codeAt(text, start);
      final int bits = code >= 0 && code < 128 ? tables.classes[code] : 0;
      if ((bits & _clsScheme) == 0) return false;
      if ((bits & _clsLower) != 0 && at - start >= 2 && !_isWordAt(text, start - 1)) {
        return true;
      }
    }
    return false;
  }

  /// credential-scanner.ts:329-357：字面量起于 at 的前缀凭据的结束偏移，或 -1。
  int _prefixedEnd(String text, int literal, int at) {
    if (_isWordAt(text, at - 1)) return -1;
    final _CredentialFormat format = tables.formats[literal];
    final int start = at + format.literal.length;
    final int min = format.min;
    if (format.shape == _shapeSk) {
      // (?=[A-Za-z0-9_-]{0,255}\d)[A-Za-z0-9_-]{20,}：先在 255 个字符内找到数字，
      // 无数字的 sk- 在量长之前就被拒。
      final int digit = _runEnd(_nonDigits, text, start);
      if (digit - start > 255) return -1;
      final int end = _runEnd(_keyRun, text, start);
      return end - start >= min && digit < end ? end : -1;
    }
    final int end = _runEnd(_runPattern(format.run), text, start);
    final int length = end - start;
    if (length < min) return -1;
    if (format.shape == _shapeRun) return end;
    if (format.shape == _shapeGoogle) return start + min;
    if (format.shape == _shapeBounded) {
      return length <= format.max && !_isWordAt(text, end) ? end : -1;
    }
    // eyJ 之后： [A-Za-z0-9_-]{8,2048} . eyJ [A-Za-z0-9_-]{8,} . [A-Za-z0-9_-]{8,}
    if (length > format.max || !text.startsWith('.eyJ', end)) return -1;
    final int payloadStart = end + '.eyJ'.length;
    final int payloadEnd = _runEnd(_keyRun, text, payloadStart);
    if (payloadEnd - payloadStart < min || _codeAt(text, payloadEnd) != 46) return -1;
    final int signatureEnd = _runEnd(_keyRun, text, payloadEnd + 1);
    return signatureEnd - (payloadEnd + 1) >= min ? signatureEnd : -1;
  }

  /// credential-scanner.ts:110-166：from 处或之后最近的一个凭据。
  ///
  /// 任意格式的重叠候选都并入最早的那个并采用它的遮挡形状，所以不会有凭据只遮一半。
  SecretRange? match(String text, int from) {
    final int length = text.length;
    int start = -1;
    int end = -1;
    int kind = _kindPrefixed;
    bool plain = true;
    (int, int)? deferred = _addressBefore(text, from);
    int deferredStart = deferred?.$1 ?? -1;
    int deferredEnd = deferred?.$2 ?? -1;
    int resume = from;
    // Dart 的 RegExp.firstMatch 没有起始偏移，这里用一次 allMatches 的迭代器；
    // resume 单调递增，所以整段文本只被扫描一遍（与原版的 'g' 全局正则等价）。
    final Iterator<Match> prefixes = tables.prefixes.allMatches(text).iterator;
    Match? prefix;
    while (true) {
      // 跳过结束位置还没到 resume 的命中（原版对全局正则重置 lastIndex 就是同样的效果）。
      prefix = null;
      while (prefixes.moveNext()) {
        if (prefixes.current.end > resume) {
          prefix = prefixes.current;
          break;
        }
      }
      if (prefix == null) break;
      final int literalEnd = prefix.end;
      final int literal = _literalEndingAt(text, literalEnd);
      if (literal < 0) break;
      final int at = literalEnd - tables.literalLength[literal];
      resume = literalEnd - tables.literalOverlap[literal];
      if (deferredStart >= 0 && deferredStart <= at) {
        if (start < 0) {
          start = deferredStart;
          end = deferredEnd;
          kind = _kindAddress;
        } else if (deferredStart >= end) {
          break;
        }
        deferredStart = -1;
      }
      // 候选不会早于它的字面量，所以没有候选越过区间之后再命中；也没有东西能把区间延到文本末尾。
      if (start >= 0 && (at >= end || end == length)) break;
      final int literalKind = tables.literalKind[literal];
      if (literalKind == _kindAddress) {
        deferred = _addressPassword(text, at);
        deferredStart = deferred?.$1 ?? -1;
        deferredEnd = deferred?.$2 ?? -1;
        continue;
      }
      final int candidateEnd = literalKind == _kindKeyBlock
          ? _keyBlockEnd(text, at)
          : _prefixedEnd(text, literal, at);
      if (candidateEnd < 0) continue;
      if (start < 0) {
        start = at;
        end = candidateEnd;
        kind = literalKind;
        plain = literalKind == _kindPrefixed;
      } else if (candidateEnd > end) {
        end = candidateEnd;
        if (literalKind != _kindPrefixed) plain = false;
      }
    }
    if (start < 0 && deferredStart >= 0) {
      start = deferredStart;
      end = deferredEnd;
      kind = _kindAddress;
    }
    if (start < 0) return null;
    final (String masked, List<SecretPiece> pieces) =
        _maskedShape(text, kind, plain, start, end);
    return SecretRange(
      start: start,
      end: end,
      kind: kind,
      masked: masked,
      pieces: pieces,
    );
  }
}

// ---------------------------------------------------------------- 渲染

/// 遮挡后的用户文本，内联「显示密钥/隐藏密钥」眼睛按钮。
///
/// 原版 SecretText.tsx:48-68：遮挡值与眼睛按钮都是内联渲染，交互文本里每个值
/// 都带一个控件；每次挂载、以及在同一个位置换成另一个原文值时，都重新开始遮挡
/// （:49-51 用「已显示的原文值」而不是开关来记住状态）。
class SecretMaskedText extends StatefulWidget {
  const SecretMaskedText({
    super.key,
    required this.text,
    required this.style,
  });

  /// 消息原文（**未遮挡**）：复制动作和模型输入都用它。
  final String text;

  /// 气泡正文样式；凭据段在此基础上换等宽、0.875em。
  final TextStyle style;

  @override
  State<SecretMaskedText> createState() => _SecretMaskedTextState();
}

class _SecretMaskedTextState extends State<SecretMaskedText> {
  List<SecretRange> _ranges = const <SecretRange>[];

  /// 序号 -> 当前显示着原文的那个原文值。
  ///
  /// 存「值」而不是布尔：同一个位置换成另一个凭据时会自动回到遮挡态。
  final Map<int, String> _revealed = <int, String>{};

  @override
  void initState() {
    super.initState();
    _ranges = scanSecrets(widget.text);
  }

  @override
  void didUpdateWidget(covariant SecretMaskedText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _ranges = scanSecrets(widget.text);
      // 原文变了，之前记下的「已显示」不再对得上任何一个值；清掉即可。
      _revealed.clear();
    }
  }

  /// 长按菜单：把默认条目里的「复制」换成复制**原文**，其余原样保留。
  Widget _buildMenu(BuildContext context, EditableTextState state) {
    final List<ContextMenuButtonItem> items = state.contextMenuButtonItems.map((item) {
      if (item.kind != ContextMenuButtonKind.copy) return item;
      return item.copyWith(onPressed: () => _copyOriginal(state));
    }).toList();
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: items,
    );
  }

  /// 把当前选区的显示文本换回原文再进剪贴板。
  ///
  /// 原版的遮挡只改显示、字符本身留作复制（README.zh.md:57）；Flutter 的
  /// EditableText 复制的是画出来的字符，所以这里按 [_displayed] 的映射拼回原文。
  void _copyOriginal(EditableTextState state) {
    final TextSelection selection = state.textEditingValue.selection;
    if (selection.isCollapsed) return;
    final List<String> units = _displayed();
    final StringBuffer copied = StringBuffer();
    for (int offset = selection.start; offset < selection.end && offset < units.length; offset++) {
      copied.write(units[offset]);
    }
    final String text = copied.toString();
    if (text.isNotEmpty) {
      Clipboard.setData(ClipboardData(text: text));
    }
    state.hideToolbar();
  }

  /// 当前渲染出来的**每个 UTF-16 码元**在复制时应写出的字符。
  ///
  /// EditableText 的选区偏移是码元偏移，所以这张表也按码元一格一格排：
  ///   * 眼睛按钮占一格（\uFFFC），原文里没有对应字符，所以是空串；
  ///   * 保留段一格 = 原文那一格；
  ///   * 打码段按原版「每个码点一个 *」（credential-masks.ts:80-97），所以一个 *
  ///     那一格写出它代表的整个码点（代理对是两个码元）。
  List<String> _displayed() {
    final List<String> units = <String>[];

    /// 逐码元追加保留段 [start, end)。
    void addPlain(int start, int end) {
      for (int index = start; index < end; index++) {
        units.add(widget.text.substring(index, index + 1));
      }
    }

    /// 逐码点追加打码段 [start, end)：每个码点一格，换行原样保留。
    void addMasked(int start, int end) {
      int index = start;
      while (index < end) {
        final int code = widget.text.codeUnitAt(index);
        int size = 1;
        if (code >= 0xd800 && code <= 0xdbff && index + 1 < end) {
          final int next = widget.text.codeUnitAt(index + 1);
          if (next >= 0xdc00 && next <= 0xdfff) size = 2;
        }
        units.add(widget.text.substring(index, index + size));
        index += size;
      }
    }

    int cursor = 0;
    for (int i = 0; i < _ranges.length; i++) {
      final SecretRange range = _ranges[i];
      if (range.start > cursor) {
        addPlain(cursor, range.start);
      }
      // 已显示的段画的就是原文，所以按码元逐字排（此时码元数与原文一致）。
      final bool revealed = _revealed[i] == widget.text.substring(range.start, range.end);
      for (final SecretPiece piece in range.pieces) {
        if (revealed) {
          addPlain(piece.start, piece.end);
        } else if (piece.masked) {
          addMasked(piece.start, piece.end);
        } else {
          addPlain(piece.start, piece.end);
        }
      }
      // 眼睛按钮的占位码元：原文里没有对应字符，复制时跳过。
      units.add('');
      cursor = range.end;
    }
    if (cursor < widget.text.length) {
      addPlain(cursor, widget.text.length);
    }
    return units;
  }

  void _toggle(int index, String raw) {
    setState(() {
      if (_revealed[index] == raw) {
        _revealed.remove(index);
      } else {
        _revealed[index] = raw;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final TextStyle base = widget.style;
    final double baseSize = base.fontSize ?? 14;
    // .secret { font-size: 0.875em }（SecretText.module.css:12）。
    final double secretSize = baseSize * 0.875;
    // CSS 里行高是从气泡继承的**长度**（22px + delta），不随 .secret 的字号缩小；
    // Flutter 的 height 是字号倍数，所以这里换算回同一条像素行高。
    final double? baseHeight = base.height;
    final TextStyle secretStyle = base.copyWith(
      fontFamily: DshFonts.code,
      fontSize: secretSize,
      height: baseHeight == null ? null : baseHeight * baseSize / secretSize,
    );
    final List<InlineSpan> children = <InlineSpan>[];
    int cursor = 0;
    for (int i = 0; i < _ranges.length; i++) {
      final SecretRange range = _ranges[i];
      final String raw = widget.text.substring(range.start, range.end);
      final bool revealed = _revealed[i] == raw;
      if (range.start > cursor) {
        children.add(TextSpan(text: widget.text.substring(cursor, range.start)));
      }
      children.add(TextSpan(
        text: revealed ? raw : range.masked,
        style: secretStyle,
      ));
      children.add(WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: _SecretRevealToggle(
          revealed: revealed,
          color: pal.labelSecondary,
          size: secretSize,
          onTap: () => _toggle(i, raw),
        ),
      ));
      cursor = range.end;
    }
    if (cursor < widget.text.length) {
      children.add(TextSpan(text: widget.text.substring(cursor)));
    }
    return SelectableText.rich(
      TextSpan(children: children),
      // 样式挂在 widget 上，与原来 `SelectableText(row.text, style: ...)` 同一口径
      // （气泡字号/行高由 ChatMetrics 算好后从这里流入）。
      style: widget.style,
      // 复制必须拿到**原文**（原版 README.zh.md:57：遮挡只改显示，复制保留原始字符）。
      contextMenuBuilder: (BuildContext context, EditableTextState state) =>
          _buildMenu(context, state),
    );
  }
}

/// 一个值的眼睛按钮（原版 SecretText.tsx:55-65 + SecretText.module.css:38-64）。
class _SecretRevealToggle extends StatelessWidget {
  const _SecretRevealToggle({
    required this.revealed,
    required this.color,
    required this.size,
    required this.onTap,
  });

  final bool revealed;
  final Color color;
  final double size;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // 图标 1em（相对 .secret 的 0.875em 字号）、颜色 label-secondary、
    // 描边 1.3、16 盒子（SecretText.tsx:9-13、SecretText.module.css:45/61-64）。
    // 手机上补 3px 点击内边距，视觉尺寸不变。
    return Semantics(
      container: true,
      button: true,
      label: revealed ? secretHideLabel : secretRevealLabel,
      child: GestureDetector(
        // 语义节点会被 SelectableText 的语义吞并（原版是独立的内联 button），
        // 所以这里同时给一个显式 key，测试与无障碍都能定位。
        key: secretToggleKey(revealed: revealed),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: DshIcon(
            path: revealed ? _eyeOffPath : _eyePath,
            viewBox: const <double>[0, 0, 16, 16],
            size: size,
            color: color,
            strokeWidth: 1.3,
          ),
        ),
      ),
    );
  }
}

/// SecretText.tsx:9 的眼眶。
final Path _eyeContour = Path()
  ..moveTo(1.5, 8)
  ..cubicTo(2.9, 5.25, 5.25, 3.5, 8, 3.5)
  ..cubicTo(10.75, 3.5, 13.1, 5.25, 14.5, 8)
  ..cubicTo(13.1, 10.75, 10.75, 12.5, 8, 12.5)
  ..cubicTo(5.25, 12.5, 2.9, 10.75, 1.5, 8)
  ..close();

/// SecretText.tsx:10：睁眼 = 眼眶 + 瞳孔。
final Path _eyePath = Path()
  ..addPath(_eyeContour, Offset.zero)
  ..moveTo(10, 8)
  ..cubicTo(10, 9.1, 9.1, 10, 8, 10)
  ..cubicTo(6.9, 10, 6, 9.1, 6, 8)
  ..cubicTo(6, 6.9, 6.9, 6, 8, 6)
  ..cubicTo(9.1, 6, 10, 6.9, 10, 8)
  ..close();

/// SecretText.tsx:12：闭眼 = 眼眶 + 一道斜线（去掉瞳孔，小字号下才分得清）。
final Path _eyeOffPath = Path()
  ..addPath(_eyeContour, Offset.zero)
  ..moveTo(2.5, 2.5)
  ..lineTo(13.5, 13.5);
