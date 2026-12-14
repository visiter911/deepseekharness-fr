/// CSS 词法分析器（tokenizer）。
///
/// 职责：
/// - 丢弃注释（斜杠星号包裹的块注释，含跨行），不进入 token 流。
/// - 识别字符串，解码反斜杠转义，text 为去掉引号后的内容。
/// - 识别数字、带单位数字与百分比：12px、1.5em、.5rem、50%、0、-3.5s、1e3。
/// - 识别颜色 #fff / #ffffff / #ffffffff（3、4、6、8 位十六进制）；其它 hash 为普通 hash。
/// - 识别标识符与函数名（calc(、var(、rgba( 的函数名 token 已吞掉左括号）。
/// - 识别标点 { } ( ) : ; , > + ~ * / [ ] = !。
/// - 识别 at-rule 名：@media 的 text 为 media（不含 @），raw 保留 @media。
///
/// 每个 token 同时保留源码区间 start/end，语法分析器据此无损还原声明值
/// （空格、斜杠、逗号等原样保留）。
///
/// 本层不支持 / 不处理：
/// - 不做任何语义、级联或合法性判断（属性名是否已知、颜色是否在色域内都不检查）。
/// - 不支持双斜杠行注释（CSS 规范里没有）。
/// - url(...) 不做特殊处理：按函数名 + 字符串/标识符序列切分。
/// - 不规范化 Unicode：除反斜杠转义外，字符逐个保留。
/// - 未闭合的注释会吞掉到文件末尾；未闭合字符串在换行处终止。
library;

/// CSS token 类型。
enum CssTokenType {
  /// 标识符：div、--custom、-webkit-box。
  ident,

  /// 函数名：calc、var、rgba；左括号已并入 token，不单独产出。
  function,

  /// at-rule 名：@media 产出 media。
  atKeyword,

  /// 普通 hash，例如 #root（不是合法颜色位数）。
  hash,

  /// 颜色 hash，例如 #fff、#ffffff、#ffffffff。
  color,

  /// 字符串字面量，text 已解码、不含引号。
  string,

  /// 裸数字（无单位、非百分比）。
  number,

  /// 带单位数字，例如 12px；unit 为 px。
  dimension,

  /// 百分比，例如 50%；unit 为 %。
  percentage,

  /// 单字符标点。
  punctuation,

  /// 输入结束。
  eof,
}

/// 一个 CSS token。
class CssToken {
  const CssToken({
    required this.type,
    required this.text,
    required this.raw,
    required this.start,
    required this.end,
    required this.line,
    required this.column,
    this.number,
    this.unit,
  });

  /// token 类型。
  final CssTokenType type;

  /// 规范化文本：字符串为解码内容，at-rule 名不含 @，函数名不含左括号。
  final String text;

  /// 源码原文切片。
  final String raw;

  /// 源码起始偏移（含）。
  final int start;

  /// 源码结束偏移（不含）。
  final int end;

  /// 1 基行号。
  final int line;

  /// 1 基列号。
  final int column;

  /// 数字 / 尺寸 / 百分比的数值；非数值 token 为 null。
  final double? number;

  /// 尺寸单位或 %；裸数字为 null。
  final String? unit;

  /// 是否为结束 token。
  bool get isEof => type == CssTokenType.eof;

  /// 是否为指定标点。
  bool isPunctuation(String value) => type == CssTokenType.punctuation && text == value;

  @override
  String toString() => 'CssToken(${type.name}, ${raw.isEmpty ? text : raw})';
}

/// 把 CSS 文本切分为 [CssToken] 列表。
class CssTokenizer {
  CssTokenizer(this.source);

  /// 完整 CSS 源文本。
  final String source;

  int _pos = 0;
  int _line = 1;
  int _column = 1;

  /// 切分全部 token，末尾一定会有一个 [CssTokenType.eof]。
  List<CssToken> tokenize() {
    final tokens = <CssToken>[];
    while (true) {
      _skipWhitespaceAndComments();
      if (_pos >= source.length) {
        tokens.add(
          CssToken(
            type: CssTokenType.eof,
            text: '',
            raw: '',
            start: _pos,
            end: _pos,
            line: _line,
            column: _column,
          ),
        );
        return tokens;
      }
      tokens.add(_nextToken());
    }
  }

  int _peek([int offset = 0]) {
    final index = _pos + offset;
    return index < source.length ? source.codeUnitAt(index) : -1;
  }

  void _advance() {
    if (_pos >= source.length) {
      return;
    }
    if (source.codeUnitAt(_pos) == 0x0A) {
      _line++;
      _column = 1;
    } else {
      _column++;
    }
    _pos++;
  }

  void _skipWhitespaceAndComments() {
    while (_pos < source.length) {
      final c = _peek();
      if (_isWhitespace(c)) {
        _advance();
        continue;
      }
      if (c == 0x2F && _peek(1) == 0x2A) {
        _advance();
        _advance();
        while (_pos < source.length) {
          if (_peek() == 0x2A && _peek(1) == 0x2F) {
            _advance();
            _advance();
            break;
          }
          _advance();
        }
        continue;
      }
      return;
    }
  }

  CssToken _nextToken() {
    final start = _pos;
    final startLine = _line;
    final startColumn = _column;
    final c = _peek();

    if (c == 0x22 || c == 0x27) {
      return _scanString(c, start, startLine, startColumn);
    }
    if (c == 0x23) {
      return _scanHash(start, startLine, startColumn);
    }
    if (c == 0x40) {
      return _scanAtKeyword(start, startLine, startColumn);
    }
    if (_isNumberStart()) {
      return _scanNumber(start, startLine, startColumn);
    }
    if (_isIdentStart(c) || (c == 0x2D && (_isIdentStart(_peek(1)) || _peek(1) == 0x2D))) {
      return _scanIdent(start, startLine, startColumn);
    }

    _advance();
    return CssToken(
      type: CssTokenType.punctuation,
      text: String.fromCharCode(c),
      raw: source.substring(start, _pos),
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
    );
  }

  CssToken _scanString(int quote, int start, int startLine, int startColumn) {
    _advance();
    final buffer = StringBuffer();
    while (_pos < source.length) {
      final c = _peek();
      if (c == quote) {
        _advance();
        break;
      }
      if (c == 0x5C) {
        buffer.write(_consumeEscape());
        continue;
      }
      if (_isNewline(c)) {
        break;
      }
      buffer.write(String.fromCharCode(c));
      _advance();
    }
    return CssToken(
      type: CssTokenType.string,
      text: buffer.toString(),
      raw: source.substring(start, _pos),
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
    );
  }

  CssToken _scanHash(int start, int startLine, int startColumn) {
    _advance();
    // hash 名按标识符字符扫描（#fff、#root、#app 都要整体成一个 token），
    // 之后再按「全十六进制且长度为 3/4/6/8」判定它是不是颜色。
    while (_isIdentChar(_peek()) || _isHex(_peek())) {
      _advance();
    }
    final raw = source.substring(start, _pos);
    final digits = raw.substring(1);
    final isColor = digits.isNotEmpty &&
        digits.codeUnits.every(_isHex) &&
        (digits.length == 3 || digits.length == 4 || digits.length == 6 || digits.length == 8);
    return CssToken(
      type: isColor ? CssTokenType.color : CssTokenType.hash,
      text: raw,
      raw: raw,
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
    );
  }

  CssToken _scanAtKeyword(int start, int startLine, int startColumn) {
    _advance();
    // 允许供应商前缀：@-webkit-keyframes。
    final startsIdent = _isIdentStart(_peek()) ||
        (_peek() == 0x2D && (_isIdentStart(_peek(1)) || _peek(1) == 0x2D));
    if (!startsIdent) {
      return CssToken(
        type: CssTokenType.punctuation,
        text: '@',
        raw: '@',
        start: start,
        end: _pos,
        line: startLine,
        column: startColumn,
      );
    }
    final name = _scanIdentText();
    return CssToken(
      type: CssTokenType.atKeyword,
      text: name,
      raw: source.substring(start, _pos),
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
    );
  }

  CssToken _scanIdent(int start, int startLine, int startColumn) {
    final name = _scanIdentText();
    if (_peek() == 0x28) {
      _advance();
      return CssToken(
        type: CssTokenType.function,
        text: name,
        raw: source.substring(start, _pos),
        start: start,
        end: _pos,
        line: startLine,
        column: startColumn,
      );
    }
    return CssToken(
      type: CssTokenType.ident,
      text: name,
      raw: source.substring(start, _pos),
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
    );
  }

  CssToken _scanNumber(int start, int startLine, int startColumn) {
    final numberStart = _pos;
    if (_peek() == 0x2B || _peek() == 0x2D) {
      _advance();
    }
    while (_isDigit(_peek())) {
      _advance();
    }
    if (_peek() == 0x2E && _isDigit(_peek(1))) {
      _advance();
      while (_isDigit(_peek())) {
        _advance();
      }
    }
    final hasExponent = (_peek() == 0x45 || _peek() == 0x65) &&
        (_isDigit(_peek(1)) ||
            ((_peek(1) == 0x2B || _peek(1) == 0x2D) && _isDigit(_peek(2))));
    if (hasExponent) {
      _advance();
      if (_peek() == 0x2B || _peek() == 0x2D) {
        _advance();
      }
      while (_isDigit(_peek())) {
        _advance();
      }
    }
    final numberRaw = source.substring(numberStart, _pos);
    final value = double.tryParse(numberRaw) ?? 0;

    if (_peek() == 0x25) {
      _advance();
      final raw = source.substring(start, _pos);
      return CssToken(
        type: CssTokenType.percentage,
        text: raw,
        raw: raw,
        start: start,
        end: _pos,
        line: startLine,
        column: startColumn,
        number: value,
        unit: '%',
      );
    }
    if (_isIdentStart(_peek())) {
      final unit = _scanIdentText();
      final raw = source.substring(start, _pos);
      return CssToken(
        type: CssTokenType.dimension,
        text: raw,
        raw: raw,
        start: start,
        end: _pos,
        line: startLine,
        column: startColumn,
        number: value,
        unit: unit,
      );
    }
    final raw = source.substring(start, _pos);
    return CssToken(
      type: CssTokenType.number,
      text: raw,
      raw: raw,
      start: start,
      end: _pos,
      line: startLine,
      column: startColumn,
      number: value,
    );
  }

  String _scanIdentText() {
    final buffer = StringBuffer();
    while (_pos < source.length) {
      final c = _peek();
      if (_isIdentChar(c)) {
        buffer.write(String.fromCharCode(c));
        _advance();
        continue;
      }
      if (c == 0x5C) {
        buffer.write(_consumeEscape());
        continue;
      }
      break;
    }
    return buffer.toString();
  }

  String _consumeEscape() {
    _advance();
    if (_pos >= source.length) {
      return '';
    }
    final c = _peek();
    if (_isNewline(c)) {
      _advance();
      return '';
    }
    if (_isHex(c)) {
      var value = 0;
      var count = 0;
      while (count < 6 && _isHex(_peek())) {
        value = value * 16 + _hexValue(_peek());
        _advance();
        count++;
      }
      if (_isWhitespace(_peek())) {
        _advance();
      }
      if (value == 0 || value > 0x10FFFF) {
        return '\uFFFD';
      }
      return String.fromCharCode(value);
    }
    final character = String.fromCharCode(c);
    _advance();
    return character;
  }

  bool _isNumberStart() {
    final c = _peek();
    if (_isDigit(c)) {
      return true;
    }
    if (c == 0x2E) {
      return _isDigit(_peek(1));
    }
    if (c == 0x2B || c == 0x2D) {
      if (_isDigit(_peek(1))) {
        return true;
      }
      return _peek(1) == 0x2E && _isDigit(_peek(2));
    }
    return false;
  }

  static bool _isWhitespace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C || c == 0xFEFF;

  static bool _isNewline(int c) => c == 0x0A || c == 0x0D || c == 0x0C;

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  static bool _isHex(int c) =>
      _isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);

  static int _hexValue(int c) {
    if (_isDigit(c)) {
      return c - 0x30;
    }
    if (c >= 0x41 && c <= 0x46) {
      return c - 0x41 + 10;
    }
    return c - 0x61 + 10;
  }

  static bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x5C ||
      c >= 0x80;

  static bool _isIdentChar(int c) => _isIdentStart(c) || _isDigit(c) || c == 0x2D;
}
