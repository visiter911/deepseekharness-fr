// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-primitives/blocks.js —— ui-primitives 的「内容块 / 图标 /
// 代码块 / 设置表单」这一半在 QuickJS 插件宿主里的实现。
//
// 原版位置：packages/client/ui-primitives/src/{TerminalBlock,ReadBlock,DiffBlock,
// SearchBlock,WebBlock,CommandText,CodeToolbar,DetailDocument,FileTypeIcon,LinkIcon,
// PermissionIcon,ReferenceIcon,SiteGlyph,plugin-artwork,guide-artwork}.tsx
//   以及 src/markdown/{CodeBlock,FenceBlocks,JsonTree}、src/settings-form/*、
//   src/icons/shared-artwork.tsx、packages/util/code-language。
//
// ============================================================================
// 为什么是「宿主树」而不是 DOM
// ============================================================================
// 内核（serialize.cc）只把 JS 的 React 元素树序列化成纯 JSON 给 Flutter：
//   { type, key, props, children }，文本是 {type:'#text', props:{value}}。
// 函数 props 会变成 {"__fn":"fn:N"} 并由 Dart 侧回灌 plugin/invoke。所以这一层的
// 组件只产出**元素描述**，不碰 document/window/ResizeObserver，也不做真实高亮。
//
// ============================================================================
// 已实现 / 退化
// ============================================================================
// | 导出 | 状态 | 说明 |
// |---|---|---|
// | TerminalBlock | 已实现 | 原版 DOM 结构 + head/tail 截断 + ANSI SGR 解析 |
// | DEFAULT_TERMINAL_MAX_LINES | 已实现 | 16 |
// | ReadBlock / DEFAULT_READ_MAX_LINES | 已实现 | 行号 gutter + 窗口注记 + 截断 |
// | DiffBlock / DEFAULT_DIFF_MAX_LINES / diffTotals / diffHunks | 已实现 | 内置行级 LCS diff，替代 npm 的 diff.structuredPatch |
// | SearchBlock / SearchMatchesBlock / SearchPathsBlock / DEFAULT_SEARCH_MAX_LINES | 已实现 | 分组、行号、文件头、复制正文 |
// | WebBlock / WebSearchBlock / WebFetchBlock | 已实现 | 安全 href（仅 http(s)）、来源序号、截断注记 |
// | CodeBlock / FenceCodeBlock / FenceMathBlock | 已实现 | 纯文本 pre/code；diff fence 行着色 |
// | CodeToolbar | 已实现 | 语言/标题/状态 + 换行/复制按钮（Tooltip 退化成 title） |
// | CommandText | 已实现 | 可横向滚动的命令文本（溢出量测退化：始终不加 tabIndex） |
// | JsonTree | 已实现 | 展开/折叠、字符串截断展开、预览值；复制菜单退化 |
// | DetailDocument | 已实现 | loading/found/none/error 四态；MarkdownText 缺失时退化成纯文本 |
// | 图标（Permission*/Reference*/Link*/FileType/CodeFile/SiteGlyph/PluginArtwork*/GuideArtwork*/shared-artwork） | 已实现（SVG path 逐条照抄原版） | CodeFileIcon 的全彩 48 类内嵌 art 未搬，退化成通用文件底 + 类型配色 |
// | diffTotals / diffHunks / languageForPath / CODE_HIGHLIGHT_EXTENSIONS | 已实现 | 语言表照抄 @deepseek-ai/dsh-util-code-language |
// | useCodeHighlighter | **退化** | 返回 () => undefined，调用方渲染纯文本 span（原版走 shiki） |
// | CodeBlock/FenceMathBlock 的 KaTeX | **退化** | 公式以 data-math 纯文本节点呈现 |
// | 复制按钮 | **退化** | onClick 调 global.__dshClipboard.write（宿主可注入）；没有就静默 |
// | SettingsForm / SettingsValueField / SettingsSecretField | 已实现 | 框架、两种控件、卸载即丢弃草稿 |
// | SettingsFormModel / settingsNumberField / settingsTextField | 已实现 | 照抄 form-model.ts；createSnapshotStore 换成极简实现 |
// | Pill / Tag / StateDot / Tooltip / MarkdownText | 替身 | 属于基础控件那一半；bindControls() 可用真实现覆盖 |
// | Menu / Modal | 不实现 | 属于基础控件那一半；JsonTree 的复制菜单因此省略 |
//
// 聚合入口 blocks-index.js：把本文件与基础控件 shim 的导出合成一份 namespace，
// 再把真控件回灌进本文件的替身位（Pill/Tag/StateDot/Tooltip/MarkdownText）。
//
// ============================================================================
// CSS module 类名
// ============================================================================
// QuickJS 里没有构建期 CSS Modules，类名由 localCss(module, locals) 生成
// <Module>_<local>（例：TerminalBlock_block）。local 名与原版 .module.css 完全一致，
// 并登记进 global.__dshCssModules，宿主用它可以按原 .module.css 的 local 名反查。
// 不带构建哈希：宿主侧解析原 CSS 时按同一规则前缀即可对上。
//
// 模块协议（与 loader.js / jsx-runtime.js 一致）：
//   Node 直测：module.exports = api
//   QuickJS：global.__dshRegister('@deepseek-ai/dsh-client-ui-primitives', ...)
// 本文件注册主入口与 '/blocks'；主入口留给 blocks-index.js 用合并后的 namespace 覆盖。
(function (global) {
  'use strict';

  // ---------------------------------------------------------------- 宿主依赖

  var hasOwn = Object.prototype.hasOwnProperty;

  /// 元素工厂：优先用 js-react-shim 的自动运行时；退路是本文件内的等价实现。
  function resolveJsx() {
    if (global.__dshJsxRuntime) return global.__dshJsxRuntime;
    if (typeof require === 'function') {
      try { return require('../jsx-runtime.js'); } catch (error) { /* 非 Node 装载：走全局 */ }
    }
    if (typeof global.__dshRequire === 'function') {
      try { return global.__dshRequire('react/jsx-runtime'); } catch (error) { /* 还没有注册 */ }
    }
    return null;
  }

  function resolveReact() {
    if (global.__dshReact) return global.__dshReact;
    if (typeof require === 'function') {
      try { return require('../react.js'); } catch (error) { /* 非 Node 装载 */ }
    }
    if (typeof global.__dshRequire === 'function') {
      try { return global.__dshRequire('react'); } catch (error) { /* 还没有注册 */ }
    }
    return null;
  }

  var ELEMENT = typeof Symbol === 'function' ? Symbol.for('react.element') : '@@react.element';
  var FRAGMENT = typeof Symbol === 'function' ? Symbol.for('react.fragment') : '@@react.fragment';

  /// 最小元素构造（React 19 自动运行时形状）：key 不在 props 里，ref 两边都有。
  function bareElement(type, props, key) {
    var out = {};
    var ref = null;
    if (props) {
      for (var name in props) {
        if (!hasOwn.call(props, name)) continue;
        if (name === 'key') continue;
        if (name === 'ref') { ref = props[name]; out.ref = ref; }
        out[name] = props[name];
      }
    }
    return { $$typeof: ELEMENT, type: type, key: key === undefined ? null : String(key), ref: ref, props: out };
  }

  var cachedJsx = null;
  function jsx(type, props, key) {
    if (cachedJsx === null) cachedJsx = resolveJsx();
    if (cachedJsx) return cachedJsx.jsx(type, props, key);
    return bareElement(type, props, key);
  }
  function jsxs(type, props, key) {
    if (cachedJsx === null) cachedJsx = resolveJsx();
    if (cachedJsx) return cachedJsx.jsxs(type, props, key);
    return bareElement(type, props, key);
  }

  var React = null;
  function react() {
    if (React === null) React = resolveReact();
    return React;
  }

  /// hooks：宿主没装 react 时给出「单次渲染」的等价物，保证本文件能独立加载。
  function useState(initial) {
    var R = react();
    if (R) return R.useState(initial);
    return [typeof initial === 'function' ? initial() : initial, function () {}];
  }
  function useMemo(factory, deps) {
    var R = react();
    if (R) return R.useMemo(factory, deps);
    return factory();
  }
  function useRef(initial) {
    var R = react();
    if (R) return R.useRef(initial);
    return { current: initial };
  }
  function useCallback(fn) {
    var R = react();
    if (R) return R.useCallback(fn, []);
    return fn;
  }
  function useId() {
    var R = react();
    if (R && typeof R.useId === 'function') return R.useId();
    return 'dsh-ui-' + (++idSequence);
  }
  var idSequence = 0;

  var h = function (type, props) {
    var kids = [];
    for (var i = 2; i < arguments.length; i++) kids.push(arguments[i]);
    var merged = {};
    if (props) for (var k in props) if (hasOwn.call(props, k)) merged[k] = props[k];
    if (kids.length === 1) merged.children = kids[0];
    else if (kids.length > 1) merged.children = kids;
    return jsx(type, merged, props && props.key);
  };

  // ---------------------------------------------------------------- clsx

  // clsx 由基础控件那一半 shim 注册，可能晚于本文件；失败不缓存，下次渲染再试。
  var cachedClsx = null;
  function clsx() {
    if (typeof cachedClsx !== 'function' && typeof global.__dshRequire === 'function') {
      try { cachedClsx = global.__dshRequire('clsx'); } catch (error) { cachedClsx = null; }
    }
    if (typeof cachedClsx === 'function') return cachedClsx.apply(null, arguments);
    var out = [];
    for (var i = 0; i < arguments.length; i++) collectClass(arguments[i], out);
    return out.join(' ');
  }
  function collectClass(value, out) {
    if (value === null || value === undefined || value === false || value === '') return;
    if (typeof value === 'string' || typeof value === 'number') { out.push(value); return; }
    if (Array.isArray(value)) {
      for (var i = 0; i < value.length; i++) collectClass(value[i], out);
      return;
    }
    if (typeof value === 'object') {
      for (var key in value) if (hasOwn.call(value, key) && value[key]) out.push(key);
    }
  }

  // ------------------------------------------------------------ CSS modules

  /// 已登记的 CSS module 局部名 -> 生成类名；宿主据此把原 .module.css 投影成样式表。
  var cssModules = global.__dshCssModules || (global.__dshCssModules = {});

  /// 生成一个 module 的类名表：local 名原样保留，加 <Module>_ 前缀。
  function localCss(moduleName, locals) {
    var table = {};
    for (var i = 0; i < locals.length; i++) table[locals[i]] = moduleName + '_' + locals[i];
    cssModules[moduleName] = table;
    return table;
  }

  // ------------------------------------------------------------ 通用小工具

  /// head/tail 折叠算术（照抄 head-tail-cap.ts）。
  function headTailCap(total, maxLines, expanded) {
    var hidden = total - maxLines;
    var headLines = Math.ceil(maxLines / 2);
    return { hidden: hidden, capped: hidden > 0 && !expanded, headLines: headLines, tailLines: maxLines - headLines };
  }

  /// 行切分：末尾一个换行是终止符而不是额外空行（原版 TerminalBlock 的规则）。
  function splitTerminated(text) {
    if (text === '') return [];
    var body = text.charAt(text.length - 1) === '\n' ? text.slice(0, -1) : text;
    return body.split('\n');
  }

  /// 复制：宿主没注入 __dshClipboard 时静默失败（纯展示 shim 不抛错）。
  function copyTextToHost(text) {
    var board = global.__dshClipboard;
    if (board && typeof board.write === 'function') {
      try { board.write(String(text)); } catch (error) { /* 宿主拒绝：不打断渲染 */ }
    }
  }

  // ---------------------------------------------------------------- ANSI SGR

  // 16 色 ANSI 调色板。原版由 ui-theme 的 --dsw-ansi-* 变量提供，宿主树里没有
  // CSS 变量可继承，所以这里给固定值，Dart 侧按普通颜色处理。
  var ANSI_COLORS = [
    '#3b4048', '#e05561', '#8cc265', '#d18f52', '#4aa5f0', '#c162de', '#42b3c2', '#d0d0d0',
    '#6b727f', '#ff616e', '#a5e075', '#f0a45d', '#4dc4ff', '#de73ff', '#4cd1e0', '#ffffff',
  ];

  /// 解析一行里的 SGR 转义，返回 [{text, style?}]。
  function parseAnsiLine(line) {
    var spans = [];
    var style = null;
    var buffer = '';
    var i = 0;
    var flush = function () {
      if (buffer === '') return;
      spans.push(style === null ? { text: buffer } : { text: buffer, style: style });
      buffer = '';
    };
    while (i < line.length) {
      var ch = line.charAt(i);
      if (ch !== '\u001b' || line.charAt(i + 1) !== '[') { buffer += ch; i++; continue; }
      var end = line.indexOf('m', i + 2);
      if (end < 0) { buffer += line.slice(i); break; }
      flush();
      var codes = line.slice(i + 2, end).split(';');
      style = applySgr(style, codes);
      i = end + 1;
    }
    flush();
    return spans;
  }

  function applySgr(style, codes) {
    var next = style === null ? null : {};
    if (style !== null) for (var key in style) if (hasOwn.call(style, key)) next[key] = style[key];
    for (var i = 0; i < codes.length; i++) {
      var raw = codes[i];
      var code = raw === '' ? 0 : Number(raw);
      if (!isFinite(code)) continue;
      if (code === 0) { next = null; continue; }
      if (next === null) next = {};
      if (code === 1) { next.fontWeight = 600; continue; }
      if (code === 2) { next.opacity = 0.65; continue; }
      if (code === 3) { next.fontStyle = 'italic'; continue; }
      if (code === 4) { next.textDecoration = 'underline'; continue; }
      if (code === 22) { delete next.fontWeight; delete next.opacity; continue; }
      if (code === 23) { delete next.fontStyle; continue; }
      if (code === 24) { delete next.textDecoration; continue; }
      if (code === 39) { delete next.color; continue; }
      if (code >= 30 && code <= 37) { next.color = ANSI_COLORS[code - 30]; continue; }
      if (code >= 90 && code <= 97) { next.color = ANSI_COLORS[code - 90 + 8]; continue; }
      if (code >= 40 && code <= 47) { next.background = ANSI_COLORS[code - 40]; continue; }
      if (code >= 100 && code <= 107) { next.background = ANSI_COLORS[code - 100 + 8]; continue; }
      if (code === 49) { delete next.background; continue; }
    }
    return next;
  }

  /// 整段输出 -> 行 -> span 数组；末尾终止换行不算一行（与原版一致）。
  function parseAnsiLines(text) {
    var lines = splitTerminated(text);
    var out = [];
    for (var i = 0; i < lines.length; i++) out.push(parseAnsiLine(lines[i]));
    return out;
  }

  /// 行内是否全是空白（含只有转义的情况）。
  function lineIsBlank(line) {
    for (var i = 0; i < line.length; i++) {
      if (line[i].text.replace(/\s+/g, '') !== '') return false;
    }
    return true;
  }

  // ------------------------------------------------- 语言表 / 代码高亮降级

  // 照抄 packages/util/code-language/src/index.ts 的 LANGUAGE_EXTENSIONS。
  var LANGUAGE_EXTENSIONS = {
    typescript: ['ts', 'tsx', 'mts', 'cts'],
    javascript: ['js', 'jsx', 'mjs', 'cjs'],
    shellscript: ['sh', 'bash', 'zsh'],
    fish: ['fish'],
    json: ['json', 'jsonc', 'jsonl', 'ndjson', 'ipynb'],
    csv: ['csv'],
    python: ['py', 'pyw', 'pyi'],
    ruby: ['rb', 'rake', 'gemspec'],
    go: ['go'],
    rust: ['rs'],
    java: ['java'],
    c: ['c', 'h'],
    cpp: ['cc', 'cpp', 'cxx', 'hh', 'hpp', 'hxx'],
    csharp: ['cs'],
    kotlin: ['kt', 'kts'],
    swift: ['swift'],
    php: ['php'],
    yaml: ['yaml', 'yml'],
    toml: ['toml'],
    ini: ['ini', 'conf', 'cfg', 'properties'],
    dotenv: ['env'],
    log: ['log'],
    diff: ['diff', 'patch'],
    http: ['http'],
    markdown: ['md', 'markdown'],
    mdx: ['mdx'],
    rst: ['rst'],
    latex: ['tex', 'sty', 'cls'],
    bibtex: ['bib'],
    asciidoc: ['adoc'],
    html: ['html', 'htm', 'xhtml'],
    css: ['css'],
    scss: ['scss'],
    less: ['less'],
    sql: ['sql'],
    xml: ['xml', 'xsd', 'xsl', 'xslt', 'plist', 'svg'],
    lua: ['lua'],
    bat: ['bat', 'cmd'],
    powershell: ['ps1', 'psm1', 'psd1'],
    r: ['r'],
    julia: ['jl'],
    dart: ['dart'],
    scala: ['scala'],
    clojure: ['clj', 'cljs', 'edn'],
    erlang: ['erl', 'hrl'],
    elixir: ['ex', 'exs'],
    haskell: ['hs'],
    fsharp: ['fs', 'fsi', 'fsx'],
    vb: ['vb'],
    perl: ['pl', 'pm'],
    verilog: ['v'],
    'system-verilog': ['sv', 'svh'],
    graphql: ['graphql', 'gql'],
    proto: ['proto'],
    hcl: ['tf', 'tfvars', 'hcl'],
    nix: ['nix'],
    vue: ['vue'],
    svelte: ['svelte'],
    make: ['makefile', 'mk'],
    cmake: ['cmake'],
    groovy: ['gradle', 'groovy'],
  };

  var LANGUAGES = (function () {
    var map = {};
    for (var language in LANGUAGE_EXTENSIONS) {
      if (!hasOwn.call(LANGUAGE_EXTENSIONS, language)) continue;
      var list = LANGUAGE_EXTENSIONS[language];
      for (var i = 0; i < list.length; i++) map[list[i]] = language;
    }
    return map;
  })();

  /// 每个可识别后缀（原版 CODE_HIGHLIGHT_EXTENSIONS 是数组）。
  var CODE_HIGHLIGHT_EXTENSIONS = (function () {
    var out = [];
    for (var extension in LANGUAGES) if (hasOwn.call(LANGUAGES, extension)) out.push(extension);
    return out;
  })();

  function extensionForPath(path) {
    var slash = Math.max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
    var base = path.slice(slash + 1);
    var dot = base.lastIndexOf('.');
    if (dot < 0) return undefined;
    return base.slice(dot + 1).toLowerCase();
  }

  /// 文件名 / 路径 -> 语法高亮语言 id；未知返回 undefined。
  function languageForPath(path) {
    if (typeof path !== 'string') return undefined;
    var extension = extensionForPath(path);
    if (extension === undefined) return undefined;
    return hasOwn.call(LANGUAGES, extension) ? LANGUAGES[extension] : undefined;
  }

  /// **退化**：原版按语言懒加载 shiki 语法并返回 token 行；这里一律返回 undefined，
  /// 调用方（ReadBlock/CodeBlock）据此渲染纯文本 span。
  ///
  /// 刻意不调 useCallback：owner 也会在渲染之外调用它，而 hook 只能在组件体内执行；
  /// 同一语言复用同一个函数对象，身份稳定性由缓存保证。
  var highlighterCache = {};
  function useCodeHighlighter(language) {
    var key = language === undefined ? '' : String(language);
    if (highlighterCache[key] === undefined) {
      highlighterCache[key] = function () { return undefined; };
    }
    return highlighterCache[key];
  }


  // ---------------------------------------------------------------- 标签合并

  /// 用调用方给的 labels 覆盖默认英文文案；缺的键保留默认（原版是必填，宿主这里
  /// 有兜底免得插件少传一个键就崩）。
  function mergeLabels(base, override) {
    if (override === null || override === undefined) return base;
    var out = {};
    for (var key in base) if (hasOwn.call(base, key)) out[key] = base[key];
    for (var name in override) if (hasOwn.call(override, name) && override[name] !== undefined) out[name] = override[name];
    return out;
  }

  // ==========================================================================
  // TerminalBlock —— 命令行卡片
  // ==========================================================================
  //
  // 原版结构（TerminalBlock.tsx 的 return）：
  //   div.block[data-terminal][data-running][data-body]
  //     div.header[data-terminal-banner]
  //       div.prompt > (span.runStateLabel) + div.promptLine* (span.cwd + CommandText.command)
  //       Pill.status?  button.copyButton?
  //     div.empty | div.output > (div.line* , button.expand?, div.line*)

  var TERMINAL_CSS = localCss('TerminalBlock', [
    'block', 'header', 'prompt', 'promptLine', 'runState', 'runStateLabel', 'cwd',
    'command', 'status', 'copyButton', 'output', 'line', 'expand', 'empty',
  ]);

  /// 输出行数上限的默认值，与原版一致。
  var DEFAULT_TERMINAL_MAX_LINES = 16;

  var DEFAULT_TERMINAL_LABELS = {
    commandLine: function (line) { return 'Command line ' + line; },
    signal: function (signal) { return String(signal); },
    exitCode: function (code) { return 'exit ' + code; },
    noExitCode: 'no exit code',
    running: 'Running',
    failed: 'Failed',
    done: 'Done',
    copy: 'Copy',
    copied: 'Copied',
    noOutput: 'No output',
    collapseAria: 'Collapse output',
    collapse: 'Collapse',
    expandAria: function (hidden) { return 'Expand ' + hidden + ' hidden lines'; },
    expand: function (hidden) { return '… ' + hidden + ' more lines'; },
  };

  /// 工作目录的提示符：命中 home 折叠成 ~，否则取最后一段（两种分隔符都认）。
  function promptLabel(cwd, home) {
    var trimmed = cwd.replace(/[/\\]+$/, '');
    if (home !== undefined && home !== null && trimmed === home.replace(/[/\\]+$/, '')) return '~';
    var segment = trimmed.split(/[/\\]/).pop();
    return segment === undefined || segment === '' ? cwd : segment;
  }

  /// 结算徽标的文案；正常退出返回 undefined（不画徽标）。
  function terminalStatusText(exitCode, signal, labels) {
    if (signal !== undefined && signal !== null) return labels.signal(signal);
    if (exitCode === null) return labels.noExitCode;
    if (exitCode !== undefined && exitCode !== 0) return labels.exitCode(exitCode);
    return undefined;
  }

  /// 运行态：running / error / done（StateDot 的三个可达状态）。
  function terminalRunState(running, exitCode, signal, labels) {
    if (running) return { state: 'ongoing', label: labels.running };
    if (terminalStatusText(exitCode, signal, labels) !== undefined) return { state: 'error', label: labels.failed };
    return { state: 'done', label: labels.done };
  }

  /// 一行输出：无 SGR 的行直接给裸文本，避免无颜色的输出包一层 span。
  function renderAnsiLine(line, index) {
    var children = [];
    for (var i = 0; i < line.length; i++) {
      var span = line[i];
      if (span.style === undefined) children.push(span.text);
      else children.push(jsx('span', { style: span.style, children: span.text }, 's' + i));
    }
    return jsx('div', { className: TERMINAL_CSS.line, children: children }, 'l' + index);
  }

  /// 命令文本（CommandText 的宿主版：不做溢出量测，因此永远不是 tab stop）。
  function CommandText(props) {
    return jsx('span', {
      className: clsx(COMMAND_TEXT_CSS.text, props.className),
      'data-command-text': '',
      children: props.text,
    });
  }
  var COMMAND_TEXT_CSS = localCss('CommandText', ['text']);

  /**
   * 渲染一条 shell 命令的终端面。
   * @param props.command 命令行（多行命令每行一个提示符行）。
   * @param props.output 输出原文（可含 ANSI SGR）。
   * @param props.exitCode 结算退出码；null 表示结算但没有退出码。
   * @param props.signal 结算信号名（优先于退出码）。
   * @param props.maxLines 折叠阈值，默认 {@link DEFAULT_TERMINAL_MAX_LINES}。
   */
  function TerminalBlock(props) {
    var labels = mergeLabels(DEFAULT_TERMINAL_LABELS, props.labels);
    var outputText = props.output === undefined || props.output === null ? '' : String(props.output);
    var maxLines = props.maxLines === undefined ? DEFAULT_TERMINAL_MAX_LINES : props.maxLines;
    var running = props.running === true;
    var background = props.background === true;

    var lines = useMemo(function () {
      var parsed = parseAnsiLines(outputText);
      // 只有转义/控制字节的收尾行不算一行（原版按解析后的 span 判断）。
      if (parsed.length > 1 && lineIsBlank(parsed[parsed.length - 1])) return parsed.slice(0, -1);
      return parsed;
    }, [outputText]);

    var statePair = useState(false);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var copiedPair = useState(false);
    var copied = copiedPair[0];
    var setCopied = copiedPair[1];

    var commandText = String(props.command === undefined || props.command === null ? '' : props.command);
    var commandLines = useMemo(function () {
      var text = commandText.charAt(commandText.length - 1) === '\n' ? commandText.slice(0, -1) : commandText;
      return text.split('\n');
    }, [commandText]);

    var status = background ? undefined : terminalStatusText(props.exitCode, props.signal, labels);
    var runState = terminalRunState(running, props.exitCode, props.signal, labels);
    var showState = props.runStateDot !== false && (!background || running);
    var empty = lines.length === 0 ? true : lines.every(lineIsBlank);
    var cap = headTailCap(lines.length, maxLines, expanded);
    var body = !background && (!running || !empty);

    var onCopy = useCallback(function () {
      copyTextToHost(props.copyText === undefined ? outputText : props.copyText);
      setCopied(true);
      if (typeof setTimeout === 'function') {
        setTimeout(function () { setCopied(false); }, 1000);
      }
    }, [props.copyText, outputText]);

    var onToggle = useCallback(function () { setExpanded(!expanded); }, [expanded]);

    var promptRows = [];
    for (var index = 0; index < commandLines.length; index++) {
      var rowChildren = [];
      if (index === 0 && showState) rowChildren.push(jsx(StateDot, { state: runState.state, className: TERMINAL_CSS.runState }));
      rowChildren.push(jsx('span', {
        className: TERMINAL_CSS.cwd,
        'data-terminal-prompt': '',
        children: index > 0 || props.cwd === undefined ? '$' : promptLabel(String(props.cwd), props.home),
      }));
      rowChildren.push(jsx(CommandText, {
        className: TERMINAL_CSS.command,
        text: commandLines[index],
        label: labels.commandLine(index + 1),
      }));
      promptRows.push(jsx('div', { className: TERMINAL_CSS.promptLine, children: rowChildren }, 'c' + index));
    }

    var headerChildren = [
      jsx('div', {
        className: TERMINAL_CSS.prompt,
        children: [
          showState ? jsx('span', { className: TERMINAL_CSS.runStateLabel, 'data-terminal-state-label': '', children: runState.label }) : null,
        ].concat(promptRows),
      }),
      status === undefined ? null : jsx(Pill, { className: TERMINAL_CSS.status, children: status }),
      (props.copyText !== undefined || (!background && !running && !empty))
        ? jsx('button', { type: 'button', className: TERMINAL_CSS.copyButton, onClick: onCopy, children: copied ? labels.copied : labels.copy })
        : null,
    ];

    var outputChildren = [];
    if (!empty) {
      var head = cap.capped ? lines.slice(0, cap.headLines) : lines;
      for (var h = 0; h < head.length; h++) outputChildren.push(renderAnsiLine(head[h], h));
      if (cap.hidden > 0) {
        outputChildren.push(jsx('button', {
          type: 'button',
          className: TERMINAL_CSS.expand,
          'aria-expanded': expanded,
          'aria-label': expanded ? labels.collapseAria : labels.expandAria(cap.hidden),
          onClick: onToggle,
          children: expanded ? labels.collapse : labels.expand(cap.hidden),
        }));
      }
      if (cap.capped) {
        var tail = lines.slice(lines.length - cap.tailLines);
        for (var t = 0; t < tail.length; t++) outputChildren.push(renderAnsiLine(tail[t], lines.length - cap.tailLines + t));
      }
    }

    return jsx('div', {
      className: clsx(TERMINAL_CSS.block, props.className),
      'data-terminal': '',
      'data-running': running ? '' : undefined,
      'data-body': body ? '' : undefined,
      children: [
        jsx('div', { className: TERMINAL_CSS.header, 'data-terminal-banner': '', children: headerChildren }),
        body
          ? (empty
            ? jsx('div', { className: TERMINAL_CSS.empty, children: labels.noOutput })
            : jsx('div', { className: TERMINAL_CSS.output, 'data-terminal-output': '', children: outputChildren }))
          : null,
      ],
    });
  }

  // ==========================================================================
  // 基础控件的宿主替身
  // ==========================================================================
  //
  // TerminalBlock/CodeToolbar 依赖 Pill、StateDot、Tag、Tooltip，ReadBlock 还要
  // MarkdownText。这些属于「基础控件」那一半 shim；为了让本文件**单独**也能加载
  // 并渲染，这里给出结构等价的最小替身，并由 bindControls() 允许聚合入口
  // （blocks-index.js）或基础控件 shim 用真实现覆盖。
  //
  // 替身与原版保持同一 DOM 结构与同一 className，只去掉交互与动画。

  var PILL_CSS = localCss('Pill', ['pill', 'interactive', 'active']);
  var TAG_CSS = localCss('Tag', ['tag']);
  var STATE_DOT_CSS = localCss('StateDot', ['dot', 'spinner', 'spinnerMotion', 'spinnerTrack', 'spinnerArc', 'step']);

  /// Pill 替身：给 onClick 时是 button，否则是 span（与原版同一判定）。
  function PillFallback(props) {
    var className = clsx(PILL_CSS.pill, props.active === true && PILL_CSS.active, props.onClick !== undefined && PILL_CSS.interactive, props.className);
    if (props.onClick === undefined) return jsx('span', { className: className, children: props.children });
    return jsx('button', { type: 'button', className: className, onClick: props.onClick, children: props.children });
  }

  /// Tag 替身：data-tone 驱动配色，类名同一个。
  function TagFallback(props) {
    return jsx('span', {
      className: clsx(TAG_CSS.tag, props.className),
      'data-tone': props.tone === undefined ? 'outline' : props.tone,
      children: props.children,
    });
  }

  /// StateDot 替身：ongoing 画环（静态），其余画圆点；结构与原版一致。
  function StateDotFallback(props) {
    var edge = props.size === undefined ? (props.state === 'ongoing' ? 14 : 10) : props.size;
    if (props.state === 'ongoing') {
      return jsx('svg', {
        className: clsx(STATE_DOT_CSS.spinner, props.className),
        'data-state': 'ongoing',
        width: edge,
        height: edge,
        viewBox: '0 0 24 24',
        'aria-hidden': 'true',
        children: jsx('g', {
          className: STATE_DOT_CSS.spinnerMotion,
          children: [
            jsx('circle', { className: STATE_DOT_CSS.spinnerTrack, cx: 12, cy: 12, r: 9.5 }),
            jsx('circle', { className: STATE_DOT_CSS.spinnerArc, cx: 12, cy: 12, r: 9.5 }),
          ],
        }),
      });
    }
    return jsx('span', {
      className: clsx(props.appearance === 'step' ? STATE_DOT_CSS.step : STATE_DOT_CSS.dot, props.className),
      'data-state': props.state,
      style: { width: edge, height: edge },
      'aria-hidden': 'true',
      children: props.appearance === 'step' && props.state === 'done'
        ? jsx(IconCheckOutlineRegular, { size: edge - 2 })
        : undefined,
    });
  }

  /// Tooltip 替身：宿主树没有悬浮层，只把 label 挂成 title / aria-label。
  function TooltipFallback(props) {
    if (props.children === undefined || props.children === null) return null;
    return jsx('span', { title: props.label, 'data-tooltip-label': props.label, children: props.children });
  }

  /// MarkdownText 替身（**退化**）：没有 markdown 管线，只给纯文本行。
  function MarkdownTextFallback(props) {
    var text = props.text === undefined || props.text === null ? '' : String(props.text);
    var rows = text.split('\n');
    return jsx('div', {
      className: 'MarkdownText_fallback',
      'data-markdown-fallback': '',
      children: rows.map(function (row, index) { return jsx('div', { children: row }, 'r' + index); }),
    });
  }

  var controls = {
    Pill: PillFallback,
    Tag: TagFallback,
    StateDot: StateDotFallback,
    Tooltip: TooltipFallback,
    MarkdownText: MarkdownTextFallback,
  };

  /**
   * 用真实现覆盖替身；未提供的键保持原样。
   * @param overrides 控件名 -> 组件函数。
   * @returns 最终生效的控件表。
   */
  function bindControls(overrides) {
    if (overrides === null || overrides === undefined) return controls;
    for (var key in overrides) {
      if (!hasOwn.call(overrides, key)) continue;
      if (typeof overrides[key] === 'function') controls[key] = overrides[key];
    }
    return controls;
  }

  // 组件体在渲染时读 controls.*，所以覆盖顺序不影响已注册的导出。
  function Pill(props) { return controls.Pill(props); }
  function Tag(props) { return controls.Tag(props); }
  function StateDot(props) { return controls.StateDot(props); }
  function Tooltip(props) { return controls.Tooltip(props); }
  function MarkdownText(props) { return controls.MarkdownText(props); }

  // ==========================================================================
  // ReadBlock —— 带行号的文件窗口
  // ==========================================================================
  //
  // 原版结构：div.card.block[data-read][data-code-wrap] (CodeToolbar, div.body >
  //   div.line*(span.gutter + span.content), FoldToggle, div.line*)

  var READ_CSS = localCss('ReadBlock', ['line', 'gutter', 'content', 'block', 'expand']);
  var CARD_CSS = localCss('CodeCard', ['card', 'header', 'heading', 'language', 'title', 'actions', 'status', 'action', 'body']);

  /// 内容行折叠阈值，与原版一致。
  var DEFAULT_READ_MAX_LINES = 16;

  var DEFAULT_READ_LABELS = {
    codeLabel: 'Code',
    wrapLabel: 'Wrap lines',
    unwrapLabel: 'Do not wrap lines',
    window: function (shown, total) { return 'Showing ' + shown + ' of ' + total + ' lines'; },
    copy: 'Copy',
    copied: 'Copied',
    collapseAria: 'Collapse lines',
    collapse: 'Collapse',
    expandAria: function (hidden) { return 'Expand ' + hidden + ' hidden lines'; },
    expand: function (hidden) { return '… ' + hidden + ' more lines'; },
  };

  /**
   * 渲染 read 工具的结果：行号 + 可选高亮（这里恒为纯文本）。
   * @param props.lines [{number, text}]，number 是文件里的 1 基行号。
   * @param props.totalLines 文件总行数，用于「显示 X / Y 行」注记。
   */
  function ReadBlock(props) {
    var labels = mergeLabels(DEFAULT_READ_LABELS, props.labels);
    var lines = props.lines || [];
    var maxLines = props.maxLines === undefined ? DEFAULT_READ_MAX_LINES : props.maxLines;
    var statePair = useState(false);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var copiedPair = useState(false);
    var copied = copiedPair[0];
    var setCopied = copiedPair[1];
    var wrapPair = useState(false);
    var wrapped = wrapPair[0];
    var setWrapped = wrapPair[1];

    var raw = useMemo(function () {
      var out = [];
      for (var i = 0; i < lines.length; i++) out.push(lines[i].text);
      return out.join('\n');
    }, [lines]);

    var onCopy = useCallback(function () {
      copyTextToHost(raw);
      setCopied(true);
      if (typeof setTimeout === 'function') setTimeout(function () { setCopied(false); }, 1000);
    }, [raw]);

    var onToggle = useCallback(function () { setExpanded(!expanded); }, [expanded]);

    var cap = headTailCap(lines.length, maxLines, expanded);
    var windowed = lines.length < (props.totalLines === undefined ? lines.length : props.totalLines);

    var gutterDigits = 3;
    for (var g = 0; g < lines.length; g++) {
      var digits = String(lines[g].number).length;
      if (digits > gutterDigits) gutterDigits = digits;
    }

    var renderRows = function (slice) {
      var rows = [];
      for (var i = 0; i < slice.length; i++) {
        var line = slice[i];
        rows.push(jsx('div', {
          className: READ_CSS.line,
          children: [
            jsx('span', { className: READ_CSS.gutter, 'aria-hidden': 'true', children: String(line.number) }),
            jsx('span', { className: READ_CSS.content, children: line.text }),
          ],
        }, 'r' + line.number));
      }
      return rows;
    };

    var bodyChildren = [];
    bodyChildren = bodyChildren.concat(renderRows(cap.capped ? lines.slice(0, cap.headLines) : lines));
    if (cap.hidden > 0) {
      bodyChildren.push(jsx('button', {
        type: 'button',
        className: READ_CSS.expand,
        'aria-expanded': expanded,
        'aria-label': expanded ? labels.collapseAria : labels.expandAria(cap.hidden),
        onClick: onToggle,
        children: expanded ? labels.collapse : labels.expand(cap.hidden),
      }));
    }
    if (cap.capped) bodyChildren = bodyChildren.concat(renderRows(lines.slice(lines.length - cap.tailLines)));

    return jsx('div', {
      className: clsx(CARD_CSS.card, READ_CSS.block, props.className),
      'data-read': '',
      'data-code-wrap': wrapped ? 'true' : 'false',
      style: { '--dsl-read-gutter': gutterDigits + 'ch' },
      children: [
        jsx(CodeToolbar, {
          lang: props.lang,
          title: props.label,
          status: windowed ? labels.window(lines.length, props.totalLines) : undefined,
          labels: labels,
          copyLabel: labels.copy,
          copiedLabel: labels.copied,
          copied: copied,
          wrapped: wrapped,
          onCopy: lines.length > 0 ? onCopy : undefined,
          onWrap: function () { setWrapped(!wrapped); },
        }),
        jsx('div', { className: CARD_CSS.body, children: bodyChildren }),
      ],
    });
  }

  // ==========================================================================
  // CodeToolbar —— 代码卡片头部（语言 / 标题 / 状态 + 换行 / 复制）
  // ==========================================================================

  var DEFAULT_TOOLBAR_CODES = { codeLabel: 'Code' };

  /**
   * 渲染代码卡片共享的头部；Tooltip 退化成 title 属性。
   */
  function CodeToolbar(props) {
    var labels = mergeLabels({
      codeLabel: DEFAULT_TOOLBAR_CODES.codeLabel,
      wrapLabel: 'Wrap lines',
      unwrapLabel: 'Do not wrap lines',
    }, props.labels);
    var wrapLabel = props.wrapped ? labels.unwrapLabel : labels.wrapLabel;
    var clipboardLabel = props.copied ? props.copiedLabel : props.copyLabel;
    // 原版的 supportsHighlighting(lang) 判定依赖 shiki 语法表；宿主没有 shiki，
    // 而插件传的是 fence info string（'ts' / 'bash'）而非语法 id（'typescript'），
    // 因此一律按传进来的 lang 显示，缺省回落到 codeLabel。
    var languageLabel = props.lang === undefined || props.lang === null ? labels.codeLabel : props.lang;
    var wrapButton = props.onWrap === undefined ? null : jsx(Tooltip, {
      label: wrapLabel,
      children: jsx('button', {
        type: 'button',
        className: CARD_CSS.action,
        'aria-label': labels.wrapLabel,
        'aria-pressed': props.wrapped === true,
        onClick: props.onWrap,
        children: props.wrapped ? jsx(IconNowrapFillRegular, { size: 14 }) : jsx(IconWrapFillRegular, { size: 14 }),
      }),
    });
    var copyButton = props.onCopy === undefined ? null : jsx(Tooltip, {
      label: clipboardLabel,
      children: jsx('button', {
        type: 'button',
        className: CARD_CSS.action,
        'aria-label': clipboardLabel,
        onClick: props.onCopy,
        children: props.copied ? jsx(IconCheckOutlineRegular, { size: 14 }) : jsx(IconCopyOutlineRegular, { size: 14 }),
      }),
    });
    return jsx('div', {
      className: CARD_CSS.header,
      'data-code-block-banner': '',
      children: [
        jsx('div', {
          className: CARD_CSS.heading,
          children: [
            jsx('span', { className: CARD_CSS.language, children: languageLabel }),
            props.title === undefined ? null : jsx('span', { className: CARD_CSS.title, title: props.title, children: props.title }),
          ],
        }),
        jsx('div', {
          className: CARD_CSS.actions,
          children: [
            props.status === undefined ? null : jsx('span', { className: CARD_CSS.status, children: props.status }),
            wrapButton,
            copyButton,
          ],
        }),
      ],
    });
  }
  // ==========================================================================
  // DiffBlock —— 文件变更的内联 diff
  // ==========================================================================
  //
  // 原版用 npm 的 diff.structuredPatch 生成 hunk；这里内置行级 LCS，产出同一种
  // 「带 3 行上下文、合并相邻修改」的 hunk 列表，diffTotals 与 DiffBlock 共用它，
  // 所以统计与显示永远一致。
  //
  // 这里内置行级 LCS，产出同一种「带 3 行上下文、合并相邻修改」的 hunk 列表；
  // diffTotals 与 DiffBlock 共用它，所以统计与显示永远一致。

  var DIFF_CSS = localCss('DiffBlock', ['block', 'body', 'line', 'path', 'gap', 'del', 'add', 'context', 'expand']);

  /// 折叠阈值，与原版一致。
  var DEFAULT_DIFF_MAX_LINES = 16;

  var DEFAULT_DIFF_LABELS = {
    codeLabel: 'Diff',
    wrapLabel: 'Wrap lines',
    unwrapLabel: 'Do not wrap lines',
    copy: 'Copy',
    copied: 'Copied',
    collapseAria: 'Collapse diff',
    collapse: 'Collapse',
    expandAria: function (hidden) { return 'Expand ' + hidden + ' hidden lines'; },
    expand: function (hidden) { return '… ' + hidden + ' more lines'; },
  };

  /// 行切分：空串是 0 行，末尾换行是终止符（同原版 contentLines）。
  function contentLines(text) {
    if (text === '' || text === null || text === undefined) return [];
    var body = text.charAt(text.length - 1) === '\n' ? text.slice(0, -1) : text;
    return body.split('\n');
  }

  /// 行级 LCS 对齐；规模超限时退化成「全删 + 全加」（与原版 maxEditLength 超限同义）。
  function lineDiffOps(oldLines, newLines) {
    var n = oldLines.length;
    var m = newLines.length;
    var ops = [];
    if (n * m > 4000000) {
      for (var d = 0; d < n; d++) ops.push({ kind: '-', text: oldLines[d] });
      for (var a = 0; a < m; a++) ops.push({ kind: '+', text: newLines[a] });
      return ops;
    }
    var table = [];
    for (var i = 0; i <= n; i++) {
      var row = new Array(m + 1);
      for (var j = 0; j <= m; j++) row[j] = 0;
      table.push(row);
    }
    for (var x = n - 1; x >= 0; x--) {
      for (var y = m - 1; y >= 0; y--) {
        table[x][y] = oldLines[x] === newLines[y]
          ? table[x + 1][y + 1] + 1
          : Math.max(table[x + 1][y], table[x][y + 1]);
      }
    }
    var p = 0;
    var q = 0;
    while (p < n && q < m) {
      if (oldLines[p] === newLines[q]) { ops.push({ kind: ' ', text: oldLines[p] }); p++; q++; continue; }
      if (table[p + 1][q] >= table[p][q + 1]) { ops.push({ kind: '-', text: oldLines[p] }); p++; continue; }
      ops.push({ kind: '+', text: newLines[q] }); q++;
    }
    while (p < n) { ops.push({ kind: '-', text: oldLines[p] }); p++; }
    while (q < m) { ops.push({ kind: '+', text: newLines[q] }); q++; }
    return ops;
  }

  /**
   * 把对齐序列切成带上下文的 hunk（默认 3 行上下文，相邻修改合并）。
   * @param diff {path, oldText, newText}
   * @param context 上下文行数，缺省 3。
   * @returns [{lines: [' 原文' | '-删除' | '+新增']}]；无修改返回空数组。
   */
  function diffHunksFrom(diff, context) {
    var radius = context === undefined ? 3 : context;
    var oldText = diff.oldText === null || diff.oldText === undefined ? '' : diff.oldText;
    var ops = lineDiffOps(contentLines(oldText), contentLines(diff.newText));
    var changed = [];
    for (var i = 0; i < ops.length; i++) if (ops[i].kind !== ' ') changed.push(i);
    if (changed.length === 0) return [];
    var ranges = [];
    var start = Math.max(0, changed[0] - radius);
    var end = Math.min(ops.length - 1, changed[0] + radius);
    for (var c = 1; c < changed.length; c++) {
      var nextStart = Math.max(0, changed[c] - radius);
      var nextEnd = Math.min(ops.length - 1, changed[c] + radius);
      if (nextStart <= end + 1) {
        if (nextEnd > end) end = nextEnd;
        continue;
      }
      ranges.push([start, end]);
      start = nextStart;
      end = nextEnd;
    }
    ranges.push([start, end]);
    var hunks = [];
    for (var r = 0; r < ranges.length; r++) {
      var lines = [];
      for (var k = ranges[r][0]; k <= ranges[r][1]; k++) lines.push(ops[k].kind + ops[k].text);
      hunks.push({ lines: lines });
    }
    return hunks;
  }

  /**
   * 一个 hunk 的本地补丁列表（无修改返回空数组）。
   * @param diff {path, oldText, newText}
   */
  function diffHunks(diff) {
    return diffHunksFrom(diff);
  }

  /**
   * 统计增删行数（上下文不计入，与原版 diffTotals 同语义）。
   * @param diffs [{path, oldText, newText}]
   * @returns {added, removed}
   */
  function diffTotals(diffs) {
    var added = 0;
    var removed = 0;
    var list = diffs || [];
    for (var i = 0; i < list.length; i++) {
      var hunks = diffHunksFrom(list[i]);
      for (var h = 0; h < hunks.length; h++) {
        for (var l = 0; l < hunks[h].lines.length; l++) {
          if (hunks[h].lines[l].charAt(0) === '+') added++;
          if (hunks[h].lines[l].charAt(0) === '-') removed++;
        }
      }
    }
    return { added: added, removed: removed };
  }

  /// 把 hunk 摊平成渲染行（path / gap / del / add / context）。
  function buildDiffRows(diffs) {
    var rows = [];
    var prevPath;
    for (var i = 0; i < diffs.length; i++) {
      var diff = diffs[i];
      if (diff.path !== prevPath) rows.push({ kind: 'path', text: diff.path });
      else rows.push({ kind: 'gap', text: '⋯' });
      prevPath = diff.path;
      var hunks = diffHunksFrom(diff);
      for (var h = 0; h < hunks.length; h++) {
        if (h > 0) rows.push({ kind: 'gap', text: '⋯' });
        for (var l = 0; l < hunks[h].lines.length; l++) {
          var line = hunks[h].lines[l];
          var kind = line.charAt(0) === '-' ? 'del' : line.charAt(0) === '+' ? 'add' : 'context';
          rows.push({ kind: kind, text: line.slice(1) });
        }
      }
    }
    return rows;
  }

  /// 行类型 -> class（path/gap 是 chrome，del/add 用 diff 自己的颜色）。
  var DIFF_ROW_CLASS = {
    path: DIFF_CSS.path,
    gap: DIFF_CSS.gap,
    del: DIFF_CSS.del,
    add: DIFF_CSS.add,
    context: DIFF_CSS.context,
  };

  /// 复制正文：删除行加 '- '、新增行加 '+ '、上下文两个空格，路径与 ⋯ 原样。
  function diffCopyText(rows) {
    var out = [];
    for (var i = 0; i < rows.length; i++) {
      var row = rows[i];
      if (row.kind === 'del') out.push('- ' + row.text);
      else if (row.kind === 'add') out.push('+ ' + row.text);
      else if (row.kind === 'context') out.push('  ' + row.text);
      else out.push(row.text);
    }
    return out.join('\n')
  }

  /**
   * 渲染文件变更的内联 diff 卡片。
   * @param props.diffs [{path, oldText, newText}]
   * @param props.maxLines 折叠阈值，默认 {@link DEFAULT_DIFF_MAX_LINES}。
   */
  function DiffBlock(props) {
    var labels = mergeLabels(DEFAULT_DIFF_LABELS, props.labels);
    var diffs = props.diffs || [];
    var maxLines = props.maxLines === undefined ? DEFAULT_DIFF_MAX_LINES : props.maxLines;
    var rows = useMemo(function () { return buildDiffRows(diffs); }, [diffs]);
    var statePair = useState(false);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var copiedPair = useState(false);
    var copied = copiedPair[0];
    var setCopied = copiedPair[1];
    var wrapPair = useState(false);
    var wrapped = wrapPair[0];
    var setWrapped = wrapPair[1];

    var language = useMemo(function () {
      if (diffs.length === 0) return undefined;
      var first = languageForPath(diffs[0].path);
      for (var i = 1; i < diffs.length; i++) {
        if (languageForPath(diffs[i].path) !== first) return undefined;
      }
      return first;
    }, [diffs]);

    var onCopy = useCallback(function () {
      copyTextToHost(diffCopyText(rows));
      setCopied(true);
      if (typeof setTimeout === 'function') setTimeout(function () { setCopied(false); }, 1000);
    }, [rows]);
    var onToggle = useCallback(function () { setExpanded(!expanded); }, [expanded]);

    if (rows.length === 0) return null;

    var cap = headTailCap(rows.length, maxLines, expanded);
    var head = cap.capped ? rows.slice(0, cap.headLines) : rows;
    var tail = cap.capped ? rows.slice(rows.length - cap.tailLines) : [];

    var renderRow = function (row, index) {
      return jsx('div', { className: clsx(DIFF_CSS.line, DIFF_ROW_CLASS[row.kind]), children: row.text }, 'd' + index);
    };
    var bodyChildren = [];
    for (var i = 0; i < head.length; i++) bodyChildren.push(renderRow(head[i], i));
    if (cap.hidden > 0) {
      bodyChildren.push(jsx('button', {
        type: 'button',
        className: DIFF_CSS.expand,
        'aria-expanded': expanded,
        'aria-label': expanded ? labels.collapseAria : labels.expandAria(cap.hidden),
        onClick: onToggle,
        children: expanded ? labels.collapse : labels.expand(cap.hidden),
      }));
    }
    for (var t = 0; t < tail.length; t++) bodyChildren.push(renderRow(tail[t], head.length + t));

    return jsx('div', {
      className: clsx(CARD_CSS.card, DIFF_CSS.block, props.className),
      'data-diff': '',
      'data-code-wrap': wrapped ? 'true' : 'false',
      children: [
        jsx(CodeToolbar, {
          lang: language,
          labels: labels,
          copyLabel: labels.copy,
          copiedLabel: labels.copied,
          copied: copied,
          wrapped: wrapped,
          onCopy: onCopy,
          onWrap: function () { setWrapped(!wrapped); },
        }),
        jsx('div', { className: DIFF_CSS.body, children: bodyChildren }),
      ],
    });
  }

  // ==========================================================================
  // SearchBlock / SearchMatchesBlock / SearchPathsBlock —— 搜索结果卡片
  // ==========================================================================
  //
  // 原版结构：div.block[data-search="matches"|"paths"]
  //   div.header > span.summary + button.copyButton?
  //   div.empty | div.body > (div.line | button.fileHeader)* , button.expand?

  var SEARCH_CSS = localCss('SearchBlock', [
    'block', 'header', 'summary', 'copyButton', 'body', 'line', 'lineNumber',
    'fileHeader', 'filePath', 'fileCount', 'expand', 'empty',
  ]);

  /// 折叠阈值，与原版一致（与 TerminalBlock 同一个切点）。
  var DEFAULT_SEARCH_MAX_LINES = 16;

  var DEFAULT_SEARCH_LABELS = {
    pathsSummary: function (shown, total, truncated) { return truncated ? 'Showing ' + shown + ' of ' + total + ' paths' : shown + ' paths'; },
    matchesSummary: function (shown, total, files, truncated) { return truncated ? 'Showing ' + shown + ' of ' + total + ' matches · ' + files + ' files' : shown + ' matches · ' + files + ' files'; },
    copy: 'Copy',
    copied: 'Copied',
    noResults: 'No results',
    collapseAria: 'Collapse results',
    collapse: 'Collapse',
    expandAria: function (hidden) { return 'Expand ' + hidden + ' hidden rows'; },
    expand: function (hidden) { return '… ' + hidden + ' more rows'; },
  };

  /// 卡片持有的结果数：paths 是路径数，matches 是全部命中行数。
  function searchShownCount(props) {
    if (props.kind === 'paths') return (props.paths || []).length;
    var files = props.files || [];
    var sum = 0;
    for (var i = 0; i < files.length; i++) sum += (files[i].matches || []).length;
    return sum;
  }

  /// 复制正文：与卡片显示与否无关，始终是完整结构。
  function searchCopyText(props) {
    if (props.kind === 'paths') return (props.paths || []).join('\n');
    var files = props.files || [];
    var blocks = [];
    for (var i = 0; i < files.length; i++) {
      var rows = [files[i].path];
      for (var m = 0; m < files[i].matches.length; m++) {
        rows.push(files[i].matches[m].lineNumber + ': ' + files[i].matches[m].line);
      }
      blocks.push(rows.join('\n'));
    }
    return blocks.join('\n\n');
  }

  /// 把卡片形状摊平成渲染行（折叠的文件组不展开命中行）。
  function searchRows(props, collapsed) {
    var rows = [];
    if (props.kind === 'paths') {
      var paths = props.paths || [];
      for (var i = 0; i < paths.length; i++) rows.push({ type: 'path', path: paths[i] });
      return rows;
    }
    var files = props.files || [];
    for (var f = 0; f < files.length; f++) {
      var file = files[f];
      var isCollapsed = collapsed[f] === true;
      rows.push({ type: 'file', path: file.path, count: file.matches.length, index: f, collapsed: isCollapsed });
      if (isCollapsed) continue;
      for (var m = 0; m < file.matches.length; m++) {
        rows.push({ type: 'match', lineNumber: file.matches[m].lineNumber, line: file.matches[m].line, fileIndex: f });
      }
    }
    return rows;
  }

  /// 一条渲染行的稳定 key（类型前缀 + 组内序号）。
  function searchRowKey(row) {
    if (row.type === 'match') return 'match:' + row.fileIndex + ':' + row.lineNumber;
    if (row.type === 'file') return 'file:' + row.index;
    return 'path:' + row.path;
  }

  /**
   * 渲染一次完成的搜索：按文件分组（grep）或平铺路径（glob）。
   * @param props.kind 'matches' | 'paths'
   * @param props.maxLines 折叠阈值，默认 {@link DEFAULT_SEARCH_MAX_LINES}。
   */
  function SearchBlock(props) {
    var labels = mergeLabels(DEFAULT_SEARCH_LABELS, props.labels);
    var maxLines = props.maxLines === undefined ? DEFAULT_SEARCH_MAX_LINES : props.maxLines;
    var statePair = useState(false);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var collapsedPair = useState({});
    var collapsed = collapsedPair[0];
    var setCollapsed = collapsedPair[1];
    var copiedPair = useState(false);
    var copied = copiedPair[0];
    var setCopied = copiedPair[1];

    var rows = searchRows(props, collapsed);
    var shown = searchShownCount(props);
    var empty = rows.length === 0;
    var summary = props.kind === 'paths'
      ? labels.pathsSummary(shown, props.total, props.truncated === true)
      : labels.matchesSummary(shown, props.total, (props.files || []).length, props.truncated === true);

    var onCopy = useCallback(function () {
      copyTextToHost(searchCopyText(props));
      setCopied(true);
      if (typeof setTimeout === 'function') setTimeout(function () { setCopied(false); }, 1000);
    }, [props]);
    var onToggle = useCallback(function () { setExpanded(!expanded); }, [expanded]);
    var toggleFile = useCallback(function (index) {
      var next = {};
      for (var key in collapsed) if (hasOwn.call(collapsed, key)) next[key] = collapsed[key];
      if (next[index] === true) delete next[index];
      else next[index] = true;
      setCollapsed(next);
    }, [collapsed]);

    var cap = headTailCap(rows.length, maxLines, expanded);
    var head = cap.capped ? rows.slice(0, cap.headLines) : rows;
    var naturalTail = cap.capped ? rows.slice(rows.length - cap.tailLines) : [];
    // tail 的第一行若是命中行、且它的文件头不在 head 里，就得把文件头补回 tail 顶部；
    // 补进来的头占一个 tail 槽位，所以丢掉 tail 第一行（它正是这个头的命中行）。
    var tailLead = naturalTail[0];
    var tailHeader;
    if (tailLead !== undefined && tailLead.type === 'match') {
      var headHasHeader = false;
      for (var i = 0; i < head.length; i++) {
        if (head[i].type === 'file' && head[i].index === tailLead.fileIndex) { headHasHeader = true; break; }
      }
      if (!headHasHeader) {
        for (var r = 0; r < rows.length; r++) {
          if (rows[r].type === 'file' && rows[r].index === tailLead.fileIndex) { tailHeader = rows[r]; break; }
        }
      }
    }
    var tail = tailHeader === undefined ? naturalTail : naturalTail.slice(1);

    var renderRow = function (row) {
      if (row.type === 'path') return jsx('div', { className: SEARCH_CSS.line, children: row.path });
      if (row.type === 'match') {
        return jsx('div', {
          className: SEARCH_CSS.line,
          children: [
            jsx('span', { className: SEARCH_CSS.lineNumber, children: row.lineNumber + ': ' }),
            row.line,
          ],
        });
      }
      return jsx('button', {
        type: 'button',
        className: SEARCH_CSS.fileHeader,
        'aria-expanded': !row.collapsed,
        onClick: function () { toggleFile(row.index); },
        children: [
          jsx('span', { className: SEARCH_CSS.filePath, children: row.path }),
          jsx('span', { className: SEARCH_CSS.fileCount, children: String(row.count) }),
        ],
      });
    };

    var bodyChildren = [];
    for (var h = 0; h < head.length; h++) {
      bodyChildren.push(jsx('div', { children: renderRow(head[h]) }, searchRowKey(head[h])));
    }
    if (cap.hidden > 0) {
      bodyChildren.push(jsx('button', {
        type: 'button',
        className: SEARCH_CSS.expand,
        'aria-expanded': expanded,
        'aria-label': expanded ? labels.collapseAria : labels.expandAria(cap.hidden),
        onClick: onToggle,
        children: expanded ? labels.collapse : labels.expand(cap.hidden),
      }));
    }
    if (tailHeader !== undefined) {
      bodyChildren.push(jsx('div', { children: renderRow(tailHeader) }, 'tail:' + searchRowKey(tailHeader)));
    }
    for (var t = 0; t < tail.length; t++) {
      bodyChildren.push(jsx('div', { children: renderRow(tail[t]) }, 'tail:' + searchRowKey(tail[t])));
    }

    return jsx('div', {
      className: clsx(SEARCH_CSS.block, props.className),
      'data-search': props.kind,
      children: [
        jsx('div', {
          className: SEARCH_CSS.header,
          children: [
            jsx('span', { className: SEARCH_CSS.summary, children: summary }),
            empty ? null : jsx('button', {
              type: 'button',
              className: SEARCH_CSS.copyButton,
              onClick: onCopy,
              children: copied ? labels.copied : labels.copy,
            }),
          ],
        }),
        empty
          ? jsx('div', { className: SEARCH_CSS.empty, children: labels.noResults })
          : jsx('div', { className: SEARCH_CSS.body, children: bodyChildren }),
      ],
    });
  }

  /// 按文件分组的 grep 结果卡片（等价于原版 kind='matches'）。
  function SearchMatchesBlock(props) {
    var merged = {};
    for (var key in props) if (hasOwn.call(props, key)) merged[key] = props[key];
    merged.kind = 'matches';
    return SearchBlock(merged);
  }

  /// 平铺路径的 glob 结果卡片（等价于原版 kind='paths'）。
  function SearchPathsBlock(props) {
    var merged = {};
    for (var key in props) if (hasOwn.call(props, key)) merged[key] = props[key];
    merged.kind = 'paths';
    return SearchBlock(merged);
  }

  // ==========================================================================
  // WebBlock / WebSearchBlock / WebFetchBlock —— 网页检索结果
  // ==========================================================================
  //
  // 原版结构：div.block[data-web="search"|"fetch"]
  //   search: div.answer > MarkdownText, ol.sources > li.source > a.sourceLink, div.truncated
  //   fetch : a.fetchUrl, div.fetchMeta > span.status, span.truncated

  var WEB_CSS = localCss('WebBlock', [
    'block', 'answer', 'sources', 'source', 'sourceLink', 'linkIcon', 'snippet',
    'published', 'truncated', 'empty', 'fetch', 'fetchUrl', 'fetchMeta', 'status',
  ]);

  var DEFAULT_WEB_LABELS = {
    noResults: 'No results found.',
    sourcesTruncated: 'Source list truncated',
    http: 'HTTP',
    contentTruncated: 'Content truncated',
    markdown: {},
  };

  /// 只有绝对 http(s) 才变成可点外部链接；其它协议与解析失败一律纯文本。
  function safeHref(url) {
    if (typeof url !== 'string') return undefined;
    if (!/^https?:\/\//i.test(url)) return undefined;
    return url;
  }

  /// 链接可见文案：优先标题，其次 hostname，最后原 URL（保证不空）。
  function webLinkLabel(url, title) {
    if (title !== undefined && title !== null && title !== '') return title;
    var match = /^https?:\/\/([^/?#]+)/i.exec(url);
    return match === null ? url : match[1];
  }

  /// 一个 URL 的安全链接节点；不可链接时退化成 span。
  function SafeLink(props) {
    var href = safeHref(props.url);
    if (href === undefined) return jsx('span', { className: props.className, children: props.label });
    return jsx('a', {
      className: props.className,
      href: href,
      target: '_blank',
      rel: 'noopener noreferrer',
      children: [
        jsx(LinkIconMedium, { kind: 'url', href: href, className: WEB_CSS.linkIcon }),
        props.label,
      ],
    });
  }

  /// web_search 卡片：可选答案 + 带序号的来源列表。
  function WebSearchBlock(props) {
    var labels = mergeLabels(DEFAULT_WEB_LABELS, props.labels);
    var sources = props.sources || [];
    var answer = props.answer;
    var empty = (answer === undefined || answer === '') && sources.length === 0;
    var items = [];
    for (var i = 0; i < sources.length; i++) {
      var source = sources[i];
      var extra = [];
      if (source.snippet !== undefined && source.snippet !== '') {
        extra.push(jsx('div', { className: WEB_CSS.snippet, children: source.snippet }));
      }
      if (source.publishedAt !== undefined && source.publishedAt !== '') {
        extra.push(jsx('div', { className: WEB_CSS.published, children: source.publishedAt }));
      }
      // li 的 value 显式钉住 1 基序号，滚动容器里也不会错位。
      items.push(jsx('li', {
        className: WEB_CSS.source,
        value: i + 1,
        children: [
          jsx(SafeLink, {
            url: source.url,
            label: webLinkLabel(source.url, source.title),
            className: WEB_CSS.sourceLink,
          }),
        ].concat(extra),
      }, 'src' + i));
    }
    return jsx('div', {
      className: clsx(WEB_CSS.block, props.className),
      'data-web': 'search',
      children: [
        answer === undefined || answer === ''
          ? null
          : jsx('div', {
            className: WEB_CSS.answer,
            children: jsx(MarkdownText, { text: answer, labels: labels.markdown }),
          }),
        empty
          ? jsx('div', { className: WEB_CSS.empty, children: labels.noResults })
          : jsx('ol', { className: WEB_CSS.sources, children: items }),
        props.truncated === true
          ? jsx('div', { className: WEB_CSS.truncated, children: labels.sourcesTruncated })
          : null,
      ],
    });
  }

  /// web_fetch 卡片：链接后的最终 URL 与 HTTP 状态。
  function WebFetchBlock(props) {
    var labels = mergeLabels(DEFAULT_WEB_LABELS, props.labels);
    return jsx('div', {
      className: clsx(WEB_CSS.block, WEB_CSS.fetch, props.className),
      'data-web': 'fetch',
      children: [
        jsx(SafeLink, { url: props.url, label: props.url, className: WEB_CSS.fetchUrl }),
        jsx('div', {
          className: WEB_CSS.fetchMeta,
          children: [
            jsx('span', { className: WEB_CSS.status, children: labels.http + ' ' + props.statusCode }),
            props.truncated === true
              ? jsx('span', { className: WEB_CSS.truncated, children: labels.contentTruncated })
              : null,
          ],
        }),
      ],
    });
  }

  /// 网页卡片入口，按 kind 分派。
  function WebBlock(props) {
    return props.kind === 'fetch' ? WebFetchBlock(props) : WebSearchBlock(props);
  }

  // ==========================================================================
  // CodeBlock / FenceCodeBlock / FenceMathBlock —— 代码块与公式
  // ==========================================================================
  //
  // 原版结构：div.block.md-code-block[data-line-numbers][data-code-wrap]
  //   div.bannerWrap > CodeToolbar | div.banner
  //   div.content > pre[.shiki|.plain] > code > span.line*
  //
  // **退化**：没有 shiki，所以永远是 pre.plain + 纯文本行；diff fence 仍然按
  // marker 着色（那是结构，不是高亮）。

  var CODE_CSS = localCss('CodeBlock', [
    'block', 'bannerWrap', 'banner', 'infostring', 'action', 'copyButton', 'content',
    'plain', 'numbered', 'diffFence', 'card', 'diffLine', 'diffMarker',
    'diffAdd', 'diffDel', 'diffContext', 'diffHunk', 'diffMeta',
  ]);

  /// 渲染成统一 diff 行的 fence 信息串（大小写不敏感）。
  function isDiffFenceLanguage(lang) {
    if (lang === undefined || lang === null) return false;
    var lower = String(lang).toLowerCase();
    return lower === 'diff' || lower === 'patch';
  }

  /// 文件级 chrome 前缀（与 diff-fence.ts 的 DIFF_META_PREFIXES 一致）。
  var DIFF_META_PREFIXES = [
    'diff --git ', 'index ', 'old mode ', 'new mode ', 'new file mode ', 'deleted file mode ',
    'similarity index ', 'dissimilarity index ', 'rename from ', 'rename to ', 'copy from ', 'copy to ',
    'Binary files ', 'GIT binary patch', String.fromCharCode(92) + ' No newline',
  ];

  var HUNK_HEADER = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;

  function isDiffMetaLine(raw) {
    for (var i = 0; i < DIFF_META_PREFIXES.length; i++) {
      if (raw.indexOf(DIFF_META_PREFIXES[i]) === 0) return true;
    }
    return false;
  }

  /// 解析 unified diff 为行（kind/marker/body/raw），与 diff-fence.ts 同规则。
  function parseDiffFence(code) {
    var rows = [];
    var inHunk = false;
    var remainder;
    var lines = code.split('\n');
    for (var i = 0; i < lines.length; i++) {
      var raw = lines[i];
      if (raw.indexOf('diff --git ') === 0) {
        inHunk = false;
        remainder = undefined;
        rows.push({ kind: 'meta', marker: '', body: '', raw: raw });
        continue;
      }
      if (raw.indexOf('@@') === 0) {
        var header = HUNK_HEADER.exec(raw);
        remainder = header === null
          ? { old: Infinity, new: Infinity }
          : {
            old: header[2] === undefined ? 1 : Number(header[2]),
            new: header[4] === undefined ? 1 : Number(header[4]),
          };
        inHunk = true;
        rows.push({ kind: 'hunk', marker: '', body: '', raw: raw });
        continue;
      }
      if (!inHunk && isDiffMetaLine(raw)) {
        rows.push({ kind: 'meta', marker: '', body: '', raw: raw });
        continue;
      }
      var first = raw.charAt(0);
      if (first === '+' || first === '-' || first === ' ') {
        var kind = first === '+' ? 'add' : first === '-' ? 'del' : 'context';
        rows.push({ kind: kind, marker: first, body: raw.slice(1), raw: raw });
        if (remainder !== undefined) {
          if (kind === 'context') {
            if (remainder.old > 0) remainder.old--;
            if (remainder.new > 0) remainder.new--;
          } else if (kind === 'del') {
            if (remainder.old > 0) remainder.old--;
          } else if (remainder.new > 0) {
            remainder.new--;
          }
          if (remainder.old <= 0 && remainder.new <= 0) {
            inHunk = false;
            remainder = undefined;
          }
        }
        continue;
      }
      rows.push({ kind: 'meta', marker: '', body: '', raw: raw });
    }
    return { rows: rows };
  }

  /// diff 行类型 -> class（上下文行保持块的默认墨色）。
  var CODE_DIFF_ROW_CLASS = {
    add: CODE_CSS.diffAdd,
    del: CODE_CSS.diffDel,
    hunk: CODE_CSS.diffHunk,
    meta: CODE_CSS.diffMeta,
    context: CODE_CSS.diffContext,
  };

  /// 一行代码的 span.line（纯文本，**无高亮**）。
  function renderCodeLine(line, index) {
    return jsx('span', { className: 'line', children: line }, 'ln' + index);
  }

  /// 一行 diff：marker 列 + 正文；hunk/meta 直接画原行。
  function renderDiffRow(row, index) {
    var content = row.kind === 'add' || row.kind === 'del' || row.kind === 'context';
    return jsx('span', {
      className: clsx('line', CODE_CSS.diffLine, CODE_DIFF_ROW_CLASS[row.kind]),
      children: content
        ? [jsx('span', { className: CODE_CSS.diffMarker, children: row.marker }), row.body]
        : row.raw,
    }, 'dr' + index);
  }

  /**
   * 渲染一个代码块。
   * @param props.code 源文本（末尾换行按显示规则裁掉）。
   * @param props.lang 语言提示；diff/patch 走统一 diff 行渲染。
   * @param props.toolbarLabels 给了就用共享卡片工具栏，否则用简版 banner。
   */
  function CodeBlock(props) {
    var code = String(props.code === undefined || props.code === null ? '' : props.code);
    var trimmed = code.charAt(code.length - 1) === '\n' ? code.slice(0, -1) : code;
    var diff = props.diff === undefined ? isDiffFenceLanguage(props.lang) : props.diff === true;
    var sourceLines = props.lineNumbers === true ? trimmed.split('\n') : undefined;
    var copiedPair = useState(false);
    var copied = copiedPair[0];
    var setCopied = copiedPair[1];
    var wrapPair = useState(true);
    var localWrapped = wrapPair[0];
    var setWrapped = wrapPair[1];
    var wrapped = props.wrap === undefined ? localWrapped : props.wrap;
    var showHeader = props.showHeader !== false;

    var onCopy = useCallback(function () {
      copyTextToHost(trimmed);
      setCopied(true);
      if (typeof setTimeout === 'function') setTimeout(function () { setCopied(false); }, 1000);
    }, [trimmed]);

    var toolbarLabels = props.toolbarLabels;
    var header = null;
    if (showHeader) {
      header = jsx('div', {
        className: CODE_CSS.bannerWrap,
        children: toolbarLabels === undefined
          ? jsx('div', {
            className: CODE_CSS.banner,
            'data-code-block-banner': '',
            children: [
              jsx('div', {
                className: CODE_CSS.infostring,
                'data-text-interaction-exclude': '',
                children: props.lang === undefined ? '' : props.lang,
              }),
              jsx('div', {
                className: CODE_CSS.action,
                children: jsx('button', {
                  type: 'button',
                  className: CODE_CSS.copyButton,
                  onClick: onCopy,
                  children: copied ? props.copiedLabel : props.copyLabel,
                }),
              }),
            ],
          })
          : jsx(CodeToolbar, {
            lang: props.lang,
            labels: toolbarLabels,
            copyLabel: props.copyLabel,
            copiedLabel: props.copiedLabel,
            copied: copied,
            wrapped: wrapped,
            onCopy: onCopy,
            onWrap: props.wrap === undefined ? function () { setWrapped(!localWrapped); } : undefined,
          }),
      });
    }

    var bodyChildren;
    if (diff) {
      bodyChildren = parseDiffFence(trimmed).rows.map(function (row, index) { return renderDiffRow(row, index); });
    } else if (sourceLines !== undefined) {
      bodyChildren = sourceLines.map(function (line, index) { return renderCodeLine(line, index); });
    } else {
      bodyChildren = [trimmed];
    }

    return jsx('div', {
      className: clsx(
        CODE_CSS.block,
        'md-code-block',
        props.lineNumbers === true && CODE_CSS.numbered,
        diff && props.lineNumbers !== true && CODE_CSS.diffFence,
        toolbarLabels !== undefined && CODE_CSS.card,
        props.className,
      ),
      'data-line-numbers': props.lineNumbers === true ? '' : undefined,
      'data-code-wrap': toolbarLabels === undefined ? undefined : (wrapped ? 'true' : 'false'),
      style: sourceLines === undefined
        ? undefined
        : { '--dsl-code-block-line-number-width': Math.max(2, String(sourceLines.length).length) + 'ch' },
      children: [
        header,
        jsx('div', {
          className: CODE_CSS.content,
          'data-code-block-content': '',
          // 原版 plain 分支的 <pre> 不带 tabIndex（只有 shiki 的 pre 有），由 owner 决定可聚焦性。
          children: jsx('pre', {
            className: CODE_CSS.plain,
            children: jsx('code', { children: bodyChildren }),
          }),
        }),
      ],
    });
  }

  /**
   * Markdown fence 预设：一个 fence 体的代码块。
   * @param props.code fence 体（不含收尾换行）。
   */
  function FenceCodeBlock(props) {
    var labels = props.labels || {};
    return jsx(CodeBlock, {
      code: String(props.code) + '\n',
      lang: props.lang,
      diff: props.diff,
      lineNumbers: false,
      copyLabel: labels.copyLabel,
      copiedLabel: labels.copiedLabel,
      toolbarLabels: labels.toolbarLabels,
    });
  }

  /**
   * Markdown 的 math fence：**退化**成纯文本公式（原版走 KaTeX 排版）。
   */
  function FenceMathBlock(props) {
    return jsx('div', {
      className: 'FenceMathBlock_math',
      'data-math': 'display',
      'data-math-fallback': '',
      children: jsx('pre', { className: 'FenceMathBlock_source', children: String(props.code) + '\n' }),
    });
  }

  // ==========================================================================
  // JsonTree —— 可折叠的 JSON 检视树
  // ==========================================================================
  //
  // 原版是 28 KB 的交互树（键盘导航、悬停复制菜单、字符串高度量测）。宿主树版
  // 保留结构（role=tree/treeitem/group、expander、预览值、字符串展开），去掉：
  // 悬停复制菜单、roving tabindex、字符串真实高度测量（量测不到，默认折叠）。

  var JSON_CSS = localCss('JsonTree', [
    'root', 'container', 'expandedTopLevel', 'expandedTopLevelContainer', 'children', 'row',
    'topLevelBracket', 'label', 'clickableLabel', 'stringValue', 'stringField', 'stringText',
    'stringRaw', 'stringActions', 'stringToggleSlot', 'stringToggle', 'summary', 'numberValue',
    'keywordValue', 'otherValue', 'punctuation', 'preview', 'previewProperty', 'previewEllipsis',
    'copySlot', 'actionButton', 'expander', 'collapseIcon', 'collapsedContent',
  ]);

  var OBJECT_PREVIEW_LIMIT = 4;
  var ARRAY_PREVIEW_LIMIT = 5;
  var PREVIEW_DEPTH_LIMIT = 2;

  var DEFAULT_JSON_TREE_LABELS = {
    copyValue: 'Copy value',
    copyJson: 'Copy JSON',
    copyPath: 'Copy path',
    copyPrettyJson: 'Copy pretty JSON',
    copyCompactJson: 'Copy compact JSON',
    copied: 'Copied',
    copyFailed: 'Copy failed',
    collapseNode: 'Collapse',
    expandNode: 'Expand',
    copyButtonTitle: function (action) { return action; },
  };

  /// 可展开：对象或数组，且不是 Date（原版同判定）。
  function isExpandableValue(value) {
    return typeof value === 'object' && value !== null && !(value instanceof Date);
  }

  /// 对象/数组 -> [key, value] 列表。
  function entriesOf(value) {
    var out = [];
    if (Array.isArray(value)) {
      for (var i = 0; i < value.length; i++) out.push([String(i), value[i]]);
      return out;
    }
    var keys = Object.keys(value);
    for (var k = 0; k < keys.length; k++) out.push([keys[k], value[keys[k]]]);
    return out;
  }

  /// 容器括号：数组 []，对象 {}。
  function bracketOf(value) {
    return Array.isArray(value) ? ['[', ']'] : ['{', '}'];
  }

  /// 原始值的着色 span。
  function primitiveValue(value) {
    if (value === null) return jsx('span', { className: JSON_CSS.keywordValue, children: 'null' });
    if (typeof value === 'string') return jsx('span', { className: JSON_CSS.stringValue, children: JSON.stringify(value) });
    if (typeof value === 'boolean') return jsx('span', { className: JSON_CSS.keywordValue, children: String(value) });
    if (typeof value === 'number') return jsx('span', { className: JSON_CSS.numberValue, children: String(value) });
    if (typeof value === 'bigint') return jsx('span', { className: JSON_CSS.numberValue, children: value.toString() + 'n' });
    if (value instanceof Date) return jsx('span', { className: JSON_CSS.otherValue, children: value.toISOString() });
    if (typeof value === 'function') return jsx('span', { className: JSON_CSS.otherValue, children: 'function() { }' });
    if (typeof value === 'undefined') return jsx('span', { className: JSON_CSS.otherValue, children: 'undefined' });
    return jsx('span', { className: JSON_CSS.otherValue, children: String(value) });
  }

  /// 折叠态预览：最多 N 项、深度 2 层，超出打省略号。
  function previewValue(value, depth) {
    if (!isExpandableValue(value)) return primitiveValue(value);
    var array = Array.isArray(value);
    var entries = entriesOf(value);
    var limit = array ? ARRAY_PREVIEW_LIMIT : OBJECT_PREVIEW_LIMIT;
    var brackets = bracketOf(value);
    var children = [jsx('span', { className: JSON_CSS.punctuation, children: brackets[0] })];
    if (depth >= PREVIEW_DEPTH_LIMIT) {
      children.push(jsx('span', { className: JSON_CSS.previewEllipsis, children: '…' }));
    } else {
      var visible = entries.slice(0, limit);
      for (var i = 0; i < visible.length; i++) {
        var parts = [];
        if (i > 0) parts.push(jsx('span', { className: JSON_CSS.punctuation, children: ', ' }));
        if (!array) {
          parts.push(jsx('span', { className: JSON_CSS.previewProperty, children: visible[i][0] }));
          parts.push(jsx('span', { className: JSON_CSS.punctuation, children: ': ' }));
        }
        parts.push(previewValue(visible[i][1], depth + 1));
        children.push(jsx('span', { children: parts }, 'p' + i));
      }
      if (entries.length > limit) {
        children.push(jsx('span', { className: JSON_CSS.previewEllipsis, children: ', …' }));
      }
    }
    children.push(jsx('span', { className: JSON_CSS.punctuation, children: brackets[1] }));
    return jsx('span', { children: children });
  }

  /// 字段名展示：空串显示成 ""。
  function fieldText(field) {
    return field === '' ? '""' : field;
  }

  /**
   * 字符串节点单独成一个组件：展开状态是它自己的 hook 槽，不能和对象节点的
   * 槽位混在同一个组件里（否则同一位置上 string <-> object 切换会错位）。
   */
  function JsonStringNode(props) {
    var statePair = useState(false);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var fieldSpan = props.field === undefined ? null : jsx('span', {
      className: JSON_CSS.label,
      children: fieldText(props.field) + ':',
    });
    var comma = props.lastElement === true ? null : jsx('span', { className: JSON_CSS.punctuation, children: ',' });
    if (expanded) {
      return jsx('div', {
        className: JSON_CSS.stringField,
        'data-expanded': '',
        children: [
          fieldSpan,
          jsx('pre', { className: JSON_CSS.stringRaw, 'data-wrap': 'false', tabIndex: 0, children: props.value }),
          comma,
        ],
      });
    }
    return jsx('span', {
      className: JSON_CSS.stringField,
      'data-expanded': 'false',
      children: jsx('span', {
        className: JSON_CSS.stringText,
        children: [
          jsx('span', {
            className: JSON_CSS.stringToggleSlot,
            children: jsx('button', {
              type: 'button',
              className: JSON_CSS.stringToggle,
              'aria-label': props.expandLabel,
              'aria-expanded': false,
              onClick: function () { setExpanded(true); },
              children: [jsx('span', { 'aria-hidden': 'true', children: '…' }), props.expandLabel],
            }),
          }),
          fieldSpan,
          primitiveValue(props.value),
          comma,
        ],
      }),
    });
  }

  /**
   * 一个 JSON 节点（递归）。
   * @param props.field 该节点的键名；根节点没有。
   * @param props.initialExpanded 初始是否展开。
   */
  function JsonTreeNode(props) {
    var value = props.value;
    var container = isExpandableValue(value);
    var entries = container ? entriesOf(value) : [];
    var expandable = entries.length > 0;
    var statePair = useState(props.initialExpanded === true);
    var expanded = statePair[0];
    var setExpanded = statePair[1];
    var toggle = function () { setExpanded(!expanded); };

    if (typeof value === 'string') {
      return jsx('div', {
        className: JSON_CSS.row,
        role: 'treeitem',
        children: jsx(JsonStringNode, {
          field: props.field,
          value: value,
          lastElement: props.lastElement,
          expandLabel: props.expandLabel,
        }),
      });
    }

    var quoted = container ? bracketOf(value) : null;
    var fieldSpan = props.field === undefined ? null : jsx('span', {
      className: clsx(JSON_CSS.label, expandable && JSON_CSS.clickableLabel),
      onClick: expandable ? toggle : undefined,
      children: fieldText(props.field) + ':',
    });
    var comma = props.lastElement === true ? null : jsx('span', { className: JSON_CSS.punctuation, children: ',' });

    if (!container) {
      return jsx('div', {
        className: JSON_CSS.row,
        role: 'treeitem',
        children: [fieldSpan, primitiveValue(value), comma],
      });
    }

    if (!expandable) {
      return jsx('div', {
        className: JSON_CSS.row,
        role: 'treeitem',
        children: [
          fieldSpan,
          jsx('span', { className: JSON_CSS.punctuation, children: quoted[0] }),
          jsx('span', { className: JSON_CSS.punctuation, children: quoted[1] }),
          comma,
        ],
      });
    }

    var childNodes = expanded
      ? jsx('ul', {
        role: 'group',
        className: JSON_CSS.children,
        children: entries.map(function (entry, index) {
          return jsx(JsonTreeNode, {
            field: entry[0],
            value: entry[1],
            lastElement: index === entries.length - 1,
            initialExpanded: false,
            expandLabel: props.expandLabel,
          }, String(entry[0]));
        }),
      })
      : null;

    return jsx('div', {
      className: JSON_CSS.row,
      role: 'treeitem',
      'aria-expanded': expanded,
      children: [
        jsx('span', {
          className: clsx(JSON_CSS.expander, expanded ? JSON_CSS.collapseIcon : undefined),
          'data-json-expander': '',
          role: 'button',
          'aria-label': expanded ? props.collapseLabel : props.expandLabel,
          'aria-expanded': expanded,
          tabIndex: 0,
          onClick: toggle,
        }),
        jsx('span', {
          className: JSON_CSS.summary,
          children: [
            fieldSpan,
            jsx('span', { className: JSON_CSS.preview, children: previewValue(value, 0) }),
            comma,
          ],
        }),
        childNodes,
      ],
    });
  }

  /**
   * 渲染只读 JSON 树。
   * @param props.data 已解析的 JSON 对象或数组。
   * @param props.label 树的可访问名称（挂在 role=tree 的节点上）。
   */
  function JsonTree(props) {
    var labels = mergeLabels(DEFAULT_JSON_TREE_LABELS, props.labels);
    var data = props.data;
    var collapsedStringLines = props.collapsedStringLines === undefined ? 3 : props.collapsedStringLines;
    var rootEntries = entriesOf(data);
    var brackets = bracketOf(data);
    var treeStyle = { '--json-tree-collapsed-lines': collapsedStringLines };

    var treeBody;
    if (props.expandTopLevel !== false) {
      treeBody = jsx('div', {
        className: JSON_CSS.expandedTopLevel,
        children: [
          jsx('div', {
            className: clsx(JSON_CSS.row, JSON_CSS.topLevelBracket),
            'data-json-root-row': '',
            children: jsx('span', { className: JSON_CSS.punctuation, children: brackets[0] }),
          }),
          jsx('div', {
            'aria-label': props.label,
            className: clsx(JSON_CSS.container, JSON_CSS.expandedTopLevelContainer),
            role: 'tree',
            children: rootEntries.map(function (entry, index) {
              return jsx(JsonTreeNode, {
                field: entry[0],
                value: entry[1],
                lastElement: index === rootEntries.length - 1,
                initialExpanded: false,
                expandLabel: labels.expandNode,
                collapseLabel: labels.collapseNode,
              }, String(entry[0]));
            }),
          }),
          jsx('div', {
            className: clsx(JSON_CSS.row, JSON_CSS.topLevelBracket),
            children: jsx('span', { className: JSON_CSS.punctuation, children: brackets[1] }),
          }),
        ],
      });
    } else {
      treeBody = jsx('div', {
        'aria-label': props.label,
        className: JSON_CSS.container,
        role: 'tree',
        children: jsx(JsonTreeNode, {
          value: data,
          lastElement: true,
          initialExpanded: true,
          expandLabel: labels.expandNode,
          collapseLabel: labels.collapseNode,
        }),
      });
    }

    return jsx('div', {
      className: clsx(JSON_CSS.root, props.className),
      style: treeStyle,
      children: treeBody,
    });
  }

  /**
   * 一个可折叠的 JSON 块（原版 markdown/JsonBlock.tsx）：按钮 + pre。
   * @param props.payload 任意值；打开后才序列化并受 20000 字符上限约束。
   */
  function JsonBlock(props) {
    var MAX_CHARS = 20000;
    var statePair = useState(props.defaultOpen === true);
    var open = statePair[0];
    var setOpen = statePair[1];
    var body = useMemo(function () {
      if (!open) return '';
      var text;
      try {
        text = JSON.stringify(props.payload, null, 2);
        if (text === undefined) text = String(props.payload);
      } catch (error) {
        text = String(props.payload);
      }
      if (text.length > MAX_CHARS) {
        var label = props.truncatedLabel === undefined
          ? function (total) { return '… ' + total + ' characters'; }
          : props.truncatedLabel;
        return text.slice(0, MAX_CHARS) + '\n' + label(text.length);
      }
      return text;
    }, [open, props.payload]);

    return jsx('div', {
      className: JSON_BLOCK_CSS.root,
      children: [
        jsx('button', {
          type: 'button',
          className: JSON_BLOCK_CSS.toggle,
          onClick: function () { setOpen(!open); },
          children: (open ? '▾ ' : '▸ ') + String(props.label),
        }),
        open ? jsx('pre', { className: JSON_BLOCK_CSS.body, children: body }) : null,
      ],
    });
  }
  var JSON_BLOCK_CSS = localCss('JsonBlock', ['root', 'toggle', 'body']);

  // ==========================================================================
  // DetailDocument —— 长 Markdown 描述的加载 / 失败 / 文档三态
  // ==========================================================================
  //
  // 原版结构：section.section[data-detail-document] > div.document[role=region] |
  //   div.failure > p.error[role=alert] + Button | div.skeleton[role=status] > span.bar*

  var DETAIL_CSS = localCss('DetailDocument', [
    'section', 'document', 'failure', 'error', 'skeleton', 'bar', 'long', 'short',
  ]);

  /**
   * 把 owner 的读取状态归一成要显示的状态（原版 detailDocumentState）。
   * @param read undefined | {status:'loading'} | {status:'ready', markdown} | {status:'error', message}
   */
  function detailDocumentState(read) {
    if (read !== undefined && read !== null && read.status === 'ready') {
      return read.markdown === undefined
        ? { status: 'none' }
        : { status: 'found', markdown: read.markdown };
    }
    if (read !== undefined && read !== null && read.status === 'error') return read;
    return { status: 'loading' };
  }

  /**
   * 渲染一段长 Markdown 描述：加载中三行骨架、找到就渲染、失败给重试，none 不渲染。
   * 注意 MarkdownText 在宿主里可能只是纯文本替身。
   */
  function DetailDocument(props) {
    var state = props.state;
    if (state !== undefined && state.status === 'none') return null;
    var labels = props.labels || {};
    var markdown = labels.markdown || {};
    var body;
    if (state !== undefined && state.status === 'found') {
      body = jsx('div', {
        className: DETAIL_CSS.document,
        role: 'region',
        'aria-label': labels.title,
        tabIndex: 0,
        children: jsx(MarkdownText, { text: state.markdown, labels: markdown, omitHtml: true }),
      });
    } else if (state !== undefined && state.status === 'error') {
      body = jsx('div', {
        className: DETAIL_CSS.failure,
        children: [
          jsx('p', {
            className: DETAIL_CSS.error,
            role: 'alert',
            children: [jsx(StateDot, { state: 'error' }), state.message],
          }),
          jsx('button', {
            type: 'button',
            className: 'DetailDocument_retry',
            onClick: props.onRetry,
            children: labels.retry,
          }),
        ],
      });
    } else {
      body = jsx('div', {
        className: DETAIL_CSS.skeleton,
        role: 'status',
        'aria-label': labels.loading,
        'aria-busy': 'true',
        children: [
          jsx('span', { className: clsx(DETAIL_CSS.bar, DETAIL_CSS.long) }),
          jsx('span', { className: clsx(DETAIL_CSS.bar, DETAIL_CSS.long) }),
          jsx('span', { className: clsx(DETAIL_CSS.bar, DETAIL_CSS.short) }),
        ],
      });
    }
    return jsx('section', { className: DETAIL_CSS.section, 'data-detail-document': '', children: body });
  }

  // ==========================================================================
  // settings-form —— 插件设置表单
  // ==========================================================================
  //
  // 原版由三部分组成：SettingsForm（框架 + 保存）、fields.tsx（两种控件）、
  // form-model.ts（暂存模型）。宿主版保留全部三者，因为模型是纯 JS（无 DOM 依赖）：
  // 只有 createSnapshotStore 是 @deepseek-ai/dsh-client-store 的东西，这里用
  // 最小实现代替（getSnapshot/set/subscribe）。

  var SETTINGS_FORM_CSS = localCss('SettingsForm', ['form', 'readOnly', 'unavailable', 'footer', 'failed', 'save']);
  var SETTINGS_FIELD_CSS = localCss('fields', [
    'field', 'head', 'label', 'labelGroup', 'helpButton', 'help', 'badges', 'reset',
    'input', 'invalid', 'hint',
  ]);

  var DEFAULT_SETTINGS_FORM_LABELS = {
    unavailable: 'Settings are not available',
    readOnly: 'Settings are read-only',
    saveFailed: 'Save failed',
    save: 'Save',
    saving: 'Saving…',
  };

  /**
   * 渲染一个插件的设置表单（框架 + 保存 + 卸载时丢弃草稿）。
   * @param props.state SettingsFormShell
   * @param props.onSave 写入全部暂存编辑
   * @param props.onDiscard 丢弃全部草稿
   */
  function SettingsForm(props) {
    var labels = mergeLabels(DEFAULT_SETTINGS_FORM_LABELS, props.labels);
    var state = props.state || {};
    if (state.available === false) {
      return jsx('p', { className: SETTINGS_FORM_CSS.unavailable, role: 'status', children: labels.unavailable });
    }
    var blocked = !state.dirty || state.invalid === true || state.saving === true;
    return jsx('div', {
      className: SETTINGS_FORM_CSS.form,
      children: [
        state.writable === false
          ? jsx('p', { className: SETTINGS_FORM_CSS.readOnly, role: 'status', children: labels.readOnly })
          : null,
        props.children,
        jsx('div', {
          className: SETTINGS_FORM_CSS.footer,
          children: [
            state.failed === true
              ? jsx('p', { className: SETTINGS_FORM_CSS.failed, role: 'status', children: labels.saveFailed })
              : null,
            jsx('button', {
              type: 'button',
              className: SETTINGS_FORM_CSS.save,
              disabled: blocked,
              onClick: props.onSave,
              children: state.saving === true ? labels.saving : labels.save,
            }),
          ],
        }),
      ],
    });
  }

  /**
   * 一个值型设置控件（原版 SettingsValueField）：标签 + 覆盖徽标 + 输入 + 提示。
   */
  function SettingsValueField(props) {
    var statePair = useState(false);
    var helpOpen = statePair[0];
    var setHelpOpen = statePair[1];
    var helpId = props.id + '-help';
    var messageId = props.id + '-message';
    var hasMessage = props.invalid === true || Boolean(props.hint);
    var describedBy = [];
    if (hasMessage) describedBy.push(messageId);
    if (helpOpen) describedBy.push(helpId);

    var inputProps = {
      id: props.id,
      className: SETTINGS_FIELD_CSS.input,
      type: 'text',
      value: props.text,
      placeholder: props.placeholder === undefined ? '' : props.placeholder,
      disabled: props.disabled === true,
      onChange: function (event) { props.onEdit(event.target.value); },
    };
    if (props.numeric === true) inputProps.inputMode = 'numeric';
    if (props.invalid === true) inputProps['aria-invalid'] = true;
    if (describedBy.length > 0) inputProps['aria-describedby'] = describedBy.join(' ');

    var headChildren = [
      jsx('div', {
        className: SETTINGS_FIELD_CSS.labelGroup,
        children: [
          jsx('label', { className: SETTINGS_FIELD_CSS.label, htmlFor: props.id, children: props.label }),
          props.help === undefined
            ? null
            : jsx('button', {
              type: 'button',
              className: SETTINGS_FIELD_CSS.helpButton,
              'aria-label': props.help.label,
              'aria-expanded': helpOpen,
              'aria-controls': helpId,
              onClick: function () { setHelpOpen(!helpOpen); },
              children: jsx(IconInfoOutlineRegular, { size: 12 }),
            }),
        ],
      }),
    ];
    if (props.overridden === true) {
      headChildren.push(jsx('span', {
        className: SETTINGS_FIELD_CSS.badges,
        children: [
          jsx(Tag, { tone: 'neutral', children: props.overriddenLabel }),
          jsx('button', {
            type: 'button',
            className: SETTINGS_FIELD_CSS.reset,
            disabled: props.disabled === true,
            onClick: props.onReset,
            children: props.resetLabel,
          }),
        ],
      }));
    }

    var body = [
      jsx('div', { className: SETTINGS_FIELD_CSS.head, children: headChildren }),
      jsx('input', inputProps),
    ];
    if (hasMessage) {
      body.push(jsx('p', {
        id: messageId,
        className: props.invalid === true ? SETTINGS_FIELD_CSS.invalid : SETTINGS_FIELD_CSS.hint,
        children: props.invalid === true ? props.invalidLabel : props.hint,
      }));
    }
    if (props.help !== undefined && helpOpen) {
      body.push(jsx('div', {
        id: helpId,
        className: SETTINGS_FIELD_CSS.help,
        role: 'region',
        'aria-label': props.help.label,
        children: props.help.content,
      }));
    }
    return jsx('div', { className: SETTINGS_FIELD_CSS.field, children: body });
  }

  /**
   * 只写的凭据控件（原版 SettingsSecretField）：值从不回读，草稿为空就什么都不写。
   */
  function SettingsSecretField(props) {
    return jsx('div', {
      className: SETTINGS_FIELD_CSS.field,
      children: [
        jsx('div', {
          className: SETTINGS_FIELD_CSS.head,
          children: [
            jsx('label', { className: SETTINGS_FIELD_CSS.label, htmlFor: props.id, children: props.label }),
            jsx('span', {
              className: SETTINGS_FIELD_CSS.badges,
              children: jsx(Tag, { tone: props.configured === true ? 'neutral' : 'quiet', children: props.stateLabel }),
            }),
          ],
        }),
        jsx('input', {
          id: props.id,
          className: SETTINGS_FIELD_CSS.input,
          type: 'password',
          autoComplete: 'new-password',
          value: props.text === undefined ? '' : props.text,
          disabled: props.disabled === true,
          onChange: function (event) { props.onEdit(event.target.value); },
        }),
        jsx('p', { className: SETTINGS_FIELD_CSS.hint, children: props.hint }),
      ],
    });
  }

  /// 极简 snapshot store（替代 @deepseek-ai/dsh-client-store 的 createSnapshotStore）。
  function createSnapshotStore(initial) {
    var value = initial;
    var listeners = [];
    return {
      get: function () { return value; },
      set: function (next) {
        if (Object.is(value, next)) return;
        value = next;
        var snapshot = listeners.slice();
        for (var i = 0; i < snapshot.length; i++) snapshot[i]();
      },
      subscribe: function (listener) {
        listeners.push(listener);
        var self = this;
        return function () {
          var index = listeners.indexOf(listener);
          if (index >= 0) listeners.splice(index, 1);
        };
      },
    };
  }

  /**
   * 一个整数设置字段：空草稿清除，非法数字让保存失败。
   * @param field 命名空间段里的字段名。
   * @returns SettingsFieldSpec
   */
  function settingsNumberField(field) {
    return {
      field: field,
      format: function (value) { return typeof value === 'number' ? String(value) : ''; },
      parse: function (text) {
        var trimmed = text.trim();
        if (trimmed === '') return { kind: 'clear' };
        var parsed = Number(trimmed);
        return Number.isFinite(parsed) ? { kind: 'set', value: parsed } : undefined;
      },
    };
  }

  /**
   * 一个自由文本设置字段：空草稿即清除（与「重置」同一语义）。
   * @param field 命名空间段里的字段名。
   * @returns SettingsFieldSpec
   */
  function settingsTextField(field) {
    return {
      field: field,
      format: function (value) { return typeof value === 'string' ? value : ''; },
      parse: function (text) {
        var trimmed = text.trim();
        return trimmed === '' ? { kind: 'clear' } : { kind: 'set', value: trimmed };
      },
    };
  }

  /**
   * 一张插件卡片的暂存表单模型（照抄 form-model.ts 的 SettingsFormModel）。
   *
   * 语义要点：
   *   * 只有 save 会写；离开页面丢弃草稿（原版在 SettingsForm 卸载时调 discard）。
   *   * 字段「是否 override」看用户层**有没有这个键**，不比值。
   *   * 写失败的草稿保留，用户可以改而不是重输。
   *
   * 与原版的差异：没有 snapshot-store 的选择器绑定，bind() 只是把一个投影函数
   * 包成 store；语义（订阅后重新投影）保持一致。
   */
  function SettingsFormModel(scope, specs, secrets) {
    this.scope = scope;
    this.specs = {};
    this.secretSpecs = {};
    this.staged = {};
    this.stagedOrder = [];
    this.listeners = [];
    this.baseline = undefined;
    this.saving = false;
    this.failed = false;
    var self = this;
    var list = specs || [];
    for (var i = 0; i < list.length; i++) this.specs[list[i].field] = list[i];
    var secretList = secrets || [];
    for (var s = 0; s < secretList.length; s++) this.secretSpecs[secretList[s].field] = secretList[s];
    this.unsubscribe = typeof scope.subscribe === 'function'
      ? scope.subscribe(function () { self.publish(); })
      : function () {};
  }

  /// 发布一次投影：让所有 bind() 出来的 store 重新计算。
  SettingsFormModel.prototype.publish = function () {
    var snapshot = this.listeners.slice();
    for (var i = 0; i < snapshot.length; i++) snapshot[i]();
  };

  /// 绑定一个投影函数，返回可订阅的 store。
  SettingsFormModel.prototype.bind = function (project) {
    var store = createSnapshotStore(project());
    this.listeners.push(function () { store.set(project()); });
    return store;
  };

  /// 卡片级状态：宿主是否提供、是否可写、保存会做什么。
  SettingsFormModel.prototype.shell = function () {
    var snapshot = this.scope.getSnapshot();
    var plan = this.plan();
    var invalid = false;
    for (var i = 0; i < plan.length; i++) {
      if (plan[i].run === undefined && plan[i].op === undefined) { invalid = true; break; }
    }
    return {
      available: snapshot.status === 'ready',
      writable: snapshot.writable === true,
      dirty: plan.length > 0,
      invalid: invalid,
      saving: this.saving,
      failed: this.failed,
    };
  };

  /// 单个控件的状态：草稿文本、保存后是否留 override、是否非法。
  SettingsFormModel.prototype.field = function (field) {
    var staged = this.staged[field];
    if (hasOwn.call(this.secretSpecs, field)) {
      return { text: staged === undefined ? '' : staged.text, overridden: false, invalid: false };
    }
    var spec = this.spec(field);
    if (staged === undefined) {
      return { text: spec.format(this.sectionValue(field)), overridden: this.stored(field), invalid: false };
    }
    var write = staged.clear ? { kind: 'clear' } : spec.parse(staged.text);
    return {
      text: staged.text,
      overridden: write !== undefined && write.kind === 'set',
      invalid: write === undefined,
    };
  };

  /// 构造卡片注入的四个动作：edit / resetField / save / discard。
  SettingsFormModel.prototype.actions = function () {
    var self = this;
    return {
      edit: function (field, text) { self.stage(field, { text: text, clear: false }); },
      resetField: function (field) {
        self.stage(field, { text: self.spec(field).format(self.baseValue(field)), clear: true });
      },
      save: function () { self.save(); },
      discard: function () {
        if (self.stagedOrder.length === 0 && !self.failed) return;
        self.staged = {};
        self.stagedOrder = [];
        self.baseline = undefined;
        self.failed = false;
        self.publish();
      },
    };
  };

  /// 写入全部暂存编辑，然后按宿主接受的结果重新播种。
  SettingsFormModel.prototype.save = function () {
    var self = this;
    var plan = this.plan();
    if (plan.length === 0 || this.saving || this.scope.getSnapshot().writable !== true) {
      return Promise.resolve();
    }
    for (var i = 0; i < plan.length; i++) {
      if (plan[i].run === undefined && plan[i].op === undefined) return Promise.resolve();
    }
    this.saving = true;
    this.failed = false;
    this.publish();
    var ops = [];
    for (var p = 0; p < plan.length; p++) if (plan[p].op !== undefined) ops.push(plan[p].op);
    var baseline = this.baseline === undefined ? undefined : this.baseline.revision;
    var landed = Promise.resolve(true);
    if (ops.length > 0) landed = Promise.resolve(this.scope.mutate(ops, baseline));
    return landed.then(function (ok) {
      if (!ok) { self.failed = true; return false; }
      var chain = Promise.resolve(true);
      for (var k = 0; k < plan.length; k++) {
        (function (item) {
          if (item.run === undefined) return;
          chain = chain.then(function (value) { return Promise.resolve(item.run()).then(function (next) { return value && next; }); });
        })(plan[k]);
      }
      return chain.then(function (finalOk) {
        if (finalOk) { self.staged = {}; self.stagedOrder = []; self.baseline = undefined; }
        self.failed = !finalOk;
        return finalOk;
      });
    }).catch(function () {
      self.failed = true;
      return false;
    }).then(function (result) {
      self.saving = false;
      self.publish();
      return result;
    });
  };

  /// 释放订阅。
  SettingsFormModel.prototype.dispose = function () {
    this.unsubscribe();
    this.listeners = [];
  };

  /// 保存会写入的每一条编辑（草稿非法时该条不带写，save 因此拒绝）。
  SettingsFormModel.prototype.plan = function () {
    var plan = [];
    var self = this;
    for (var i = 0; i < this.stagedOrder.length; i++) {
      var field = this.stagedOrder[i];
      var staged = this.staged[field];
      if (staged === undefined) continue;
      if (hasOwn.call(this.secretSpecs, field)) {
        var secret = this.secretSpecs[field];
        var value = staged.text.trim();
        if (value !== '') {
          plan.push({ field: field, run: (function (target, text) {
            return function () { return target.write(text); };
          })(secret, value) });
        }
        continue;
      }
      var spec = this.spec(field);
      if (staged.clear) {
        if (this.stored(field)) plan.push({ field: field, op: { op: 'unset', path: [field] } });
        continue;
      }
      if (staged.text === spec.format(this.sectionValue(field))) continue;
      var write = spec.parse(staged.text);
      if (write === undefined) plan.push({ field: field });
      else if (write.kind === 'clear') plan.push({ field: field, op: { op: 'unset', path: [field] } });
      else plan.push({ field: field, op: { op: 'set', path: [field], value: write.value } });
    }
    return plan;
  };

  SettingsFormModel.prototype.stage = function (field, edit) {
    if (this.baseline === undefined) this.baseline = this.scope.getSnapshot();
    if (!hasOwn.call(this.staged, field)) this.stagedOrder.push(field);
    this.staged[field] = edit;
    this.failed = false;
    this.publish();
  };

  SettingsFormModel.prototype.spec = function (field) {
    var spec = this.specs[field];
    // 调用点都写了自己声明的字段；缺一个就是接线错误，不能退化成静默失效的控件。
    if (spec === undefined) throw new Error('plugin card has no field ' + field);
    return spec;
  };

  SettingsFormModel.prototype.sectionValue = function (field) {
    var value = this.scope.getSnapshot().value;
    return value === undefined || value === null ? undefined : value[field];
  };

  SettingsFormModel.prototype.baseValue = function (field) {
    var base = this.scope.getSnapshot().base;
    return base === undefined || base === null ? undefined : base[field];
  };

  SettingsFormModel.prototype.stored = function (field) {
    var user = this.scope.getSnapshot().user;
    return user !== undefined && user !== null && Object.prototype.hasOwnProperty.call(user, field);
  };

  /// simple-icons 的品牌 path（24 单位框）；原版用这个包，QuickJS 里没有 npm，
  /// 所以把用到的 path 内联成常量表（CC0-1.0，与原版同一份数据）。
  var SITE_ICON_PATHS = {
    siGithub: "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12",
    siGitlab: "m23.6004 9.5927-.0337-.0862L20.3.9814a.851.851 0 0 0-.3362-.405.8748.8748 0 0 0-.9997.0539.8748.8748 0 0 0-.29.4399l-2.2055 6.748H7.5375l-2.2057-6.748a.8573.8573 0 0 0-.29-.4412.8748.8748 0 0 0-.9997-.0537.8585.8585 0 0 0-.3362.4049L.4332 9.5015l-.0325.0862a6.0657 6.0657 0 0 0 2.0119 7.0105l.0113.0087.03.0213 4.976 3.7264 2.462 1.8633 1.4995 1.1321a1.0085 1.0085 0 0 0 1.2197 0l1.4995-1.1321 2.4619-1.8633 5.006-3.7489.0125-.01a6.0682 6.0682 0 0 0 2.0094-7.003z",
    siNpm: "M1.763 0C.786 0 0 .786 0 1.763v20.474C0 23.214.786 24 1.763 24h20.474c.977 0 1.763-.786 1.763-1.763V1.763C24 .786 23.214 0 22.237 0zM5.13 5.323l13.837.019-.009 13.836h-3.464l.01-10.382h-3.456L12.04 19.17H5.113z",
    siPypi: "M23.922 13.58v3.912L20.55 18.72l-.078.055.052.037 3.45-1.256.026-.036v-3.997l-.053-.036-.025.092z M23.621 5.618l-3.04 1.107v3.912l3.339-1.215V5.509zM23.92 13.457V9.544l-3.336 1.215v3.913zM20.47 14.71V10.8L17.17 12v3.913zM17.034 19.996v-3.912l-3.313 1.206v3.912zM17.17 16.057v3.868l3.314-1.206V14.85l-3.314 1.206zm2.093 1.882c-.367.134-.663-.074-.663-.463s.296-.814.663-.947c.365-.133.662.075.662.464s-.297.814-.662.946z M13.225 9.315l.365-.132-3.285-1.197-3.323 1.21.102.037 3.184 1.16zM20.507 10.664V6.751L17.17 7.965v3.913zM17.058 11.918V8.005l-3.302 1.202v3.912zM13.643 9.246l-3.336 1.215v3.913l3.336-1.215zM6.907 13.165l3.322 1.209v-3.913L6.907 9.252z M10.34 7.873l3.281 1.193V5.198l-3.28-1.193zM20.507 2.715L17.19 3.922v3.913l3.317-1.207zM16.95 3.903L13.724 2.73l-3.269 1.19 3.225 1.174zM15.365 4.606l-1.624.592v3.868l3.317-1.207V3.991l-1.693.615zm-.391 2.778c-.367.134-.662-.074-.662-.464s.295-.813.662-.946c.366-.133.663.074.663.464s-.297.813-.663.946z M10.229 18.41v-3.914l-3.322-1.209V17.2zM13.678 17.182v-3.913l-3.371 1.227v3.913z M13.756 17.154l3.3-1.2V12.04l-3.3 1.2zM13.678 21.217l-3.371 1.227v-3.912h-.078v3.912l-3.322-1.209v-3.913l-.053-.058-.025-.06-3.336-1.21v-3.948l.034.013 3.287 1.196.015-.078-3.261-1.187 3.26-1.187v-.109L3.876 9.62l-.307-.112 3.26-1.188v.877l.079-.055V6.769l3.257 1.185.058-.061L7.084 6.75l-.102-.037 3.24-1.179v-.083L6.854 6.677v.018l-.025.018v1.523L3.44 9.47v.02l-.025.017v4.007l-3.39 1.233v.019L0 14.784v3.995l.025.037 3.4 1.237.008-.006.007.01 3.4 1.238.008-.006.006.01 3.4 1.237.014-.009.012.01 3.45-1.256.026-.037-.078-.027zM3.493 9.563l3.257 1.185-3.257 1.187V9.562zM3.4 19.96L.078 18.752v-3.913l2.361.86.96.349v3.913zm.015-3.99L.335 14.85l-.182-.066 3.262-1.187v2.374zm3.399 5.231l-3.321-1.209v-3.912l3.321 1.209v3.912zM23.791 5.434l-3.21-1.17v2.338zM20.387 2.643l-3.24-1.18-3.27 1.19 3.247 1.182z",
    siStackoverflow: "M15.725 0l-1.72 1.277 6.39 8.588 1.716-1.277L15.725 0zm-3.94 3.418l-1.369 1.644 8.225 6.85 1.369-1.644-8.225-6.85zm-3.15 4.465l-.905 1.94 9.702 4.517.904-1.94-9.701-4.517zm-1.85 4.86l-.44 2.093 10.473 2.201.44-2.092-10.473-2.203zM1.89 15.47V24h19.19v-8.53h-2.133v6.397H4.021v-6.396H1.89zm4.265 2.133v2.13h10.66v-2.13H6.154Z",
    siMdnwebdocs: "m21.538 1.1-6.745 21.8h-2.77L18.77 1.1ZM24 1.1v21.8h-2.462V1.1Zm-12 0v21.8H9.538V1.1Zm-2.462 0L2.77 22.9H0L6.746 1.1Z",
    siWikipedia: "M12.09 13.119c-.936 1.932-2.217 4.548-2.853 5.728-.616 1.074-1.127.931-1.532.029-1.406-3.321-4.293-9.144-5.651-12.409-.251-.601-.441-.987-.619-1.139-.181-.15-.554-.24-1.122-.271C.103 5.033 0 4.982 0 4.898v-.455l.052-.045c.924-.005 5.401 0 5.401 0l.051.045v.434c0 .119-.075.176-.225.176l-.564.031c-.485.029-.727.164-.727.436 0 .135.053.33.166.601 1.082 2.646 4.818 10.521 4.818 10.521l.136.046 2.411-4.81-.482-1.067-1.658-3.264s-.318-.654-.428-.872c-.728-1.443-.712-1.518-1.447-1.617-.207-.023-.313-.05-.313-.149v-.468l.06-.045h4.292l.113.037v.451c0 .105-.076.15-.227.15l-.308.047c-.792.061-.661.381-.136 1.422l1.582 3.252 1.758-3.504c.293-.64.233-.801.111-.947-.07-.084-.305-.22-.812-.24l-.201-.021c-.052 0-.098-.015-.145-.051-.045-.031-.067-.076-.067-.129v-.427l.061-.045c1.247-.008 4.043 0 4.043 0l.059.045v.436c0 .121-.059.178-.193.178-.646.03-.782.095-1.023.439-.12.186-.375.589-.646 1.039l-2.301 4.273-.065.135 2.792 5.712.17.048 4.396-10.438c.154-.422.129-.722-.064-.895-.197-.172-.346-.273-.857-.295l-.42-.016c-.061 0-.105-.014-.152-.045-.043-.029-.072-.075-.072-.119v-.436l.059-.045h4.961l.041.045v.437c0 .119-.074.18-.209.18-.648.03-1.127.18-1.443.421-.314.255-.557.616-.736 1.067 0 0-4.043 9.258-5.426 12.339-.525 1.007-1.053.917-1.503-.031-.571-1.171-1.773-3.786-2.646-5.71l.053-.036z",
    siYcombinator: "M0 24V0h24v24H0zM6.951 5.896l4.112 7.708v5.064h1.583v-4.972l4.148-7.799h-1.749l-2.457 4.875c-.372.745-.688 1.434-.688 1.434s-.297-.708-.651-1.434L8.831 5.896h-1.88z",
    siYoutube: "M23.498 6.186a3.016 3.016 0 0 0-2.122-2.136C19.505 3.545 12 3.545 12 3.545s-7.505 0-9.377.505A3.017 3.017 0 0 0 .502 6.186C0 8.07 0 12 0 12s0 3.93.502 5.814a3.016 3.016 0 0 0 2.122 2.136c1.871.505 9.376.505 9.376.505s7.505 0 9.377-.505a3.015 3.015 0 0 0 2.122-2.136C24 15.93 24 12 24 12s0-3.93-.502-5.814zM9.545 15.568V8.432L15.818 12l-6.273 3.568z",
    siX: "M14.234 10.162 22.977 0h-2.072l-7.591 8.824L7.251 0H.258l9.168 13.343L.258 24H2.33l8.016-9.318L16.749 24h6.993zm-2.837 3.299-.929-1.329L3.076 1.56h3.182l5.965 8.532.929 1.329 7.754 11.09h-3.182z",
    siBilibili: "M17.813 4.653h.854c1.51.054 2.769.578 3.773 1.574 1.004.995 1.524 2.249 1.56 3.76v7.36c-.036 1.51-.556 2.769-1.56 3.773s-2.262 1.524-3.773 1.56H5.333c-1.51-.036-2.769-.556-3.773-1.56S.036 18.858 0 17.347v-7.36c.036-1.511.556-2.765 1.56-3.76 1.004-.996 2.262-1.52 3.773-1.574h.774l-1.174-1.12a1.234 1.234 0 0 1-.373-.906c0-.356.124-.658.373-.907l.027-.027c.267-.249.573-.373.92-.373.347 0 .653.124.92.373L9.653 4.44c.071.071.134.142.187.213h4.267a.836.836 0 0 1 .16-.213l2.853-2.747c.267-.249.573-.373.92-.373.347 0 .662.151.929.4.267.249.391.551.391.907 0 .355-.124.657-.373.906zM5.333 7.24c-.746.018-1.373.276-1.88.773-.506.498-.769 1.13-.786 1.894v7.52c.017.764.28 1.395.786 1.893.507.498 1.134.756 1.88.773h13.334c.746-.017 1.373-.275 1.88-.773.506-.498.769-1.129.786-1.893v-7.52c-.017-.765-.28-1.396-.786-1.894-.507-.497-1.134-.755-1.88-.773zM8 11.107c.373 0 .684.124.933.373.25.249.383.569.4.96v1.173c-.017.391-.15.711-.4.96-.249.25-.56.374-.933.374s-.684-.125-.933-.374c-.25-.249-.383-.569-.4-.96V12.44c0-.373.129-.689.386-.947.258-.257.574-.386.947-.386zm8 0c.373 0 .684.124.933.373.25.249.383.569.4.96v1.173c-.017.391-.15.711-.4.96-.249.25-.56.374-.933.374s-.684-.125-.933-.374c-.25-.249-.383-.569-.4-.96V12.44c.017-.391.15-.711.4-.96.249-.249.56-.373.933-.373Z",
    siZhihu: "M5.721 0C2.251 0 0 2.25 0 5.719V18.28C0 21.751 2.252 24 5.721 24h12.56C21.751 24 24 21.75 24 18.281V5.72C24 2.249 21.75 0 18.281 0zm1.964 4.078c-.271.73-.5 1.434-.68 2.11h4.587c.545-.006.445 1.168.445 1.171H9.384a58.104 58.104 0 01-.112 3.797h2.712c.388.023.393 1.251.393 1.266H9.183a9.223 9.223 0 01-.408 2.102l.757-.604c.452.456 1.512 1.712 1.906 2.177.473.681.063 2.081.063 2.081l-2.794-3.382c-.653 2.518-1.845 3.607-1.845 3.607-.523.468-1.58.82-2.64.516 2.218-1.73 3.44-3.917 3.667-6.497H4.491c0-.015.197-1.243.806-1.266h2.71c.024-.32.086-3.254.086-3.797H6.598c-.136.406-.158.447-.268.753-.594 1.095-1.603 1.122-1.907 1.155.906-1.821 1.416-3.6 1.591-4.064.425-1.124 1.671-1.125 1.671-1.125zM13.078 6h6.377v11.33h-2.573l-2.184 1.373-.401-1.373h-1.219zm1.313 1.219v8.86h.623l.263.937 1.455-.938h1.456v-8.86z",
    siJuejin: "m12 14.316 7.454-5.88-2.022-1.625L12 11.1l-.004.003-5.432-4.288-2.02 1.624 7.452 5.88Zm0-7.247 2.89-2.298L12 2.453l-.004-.005-2.884 2.318 2.884 2.3Zm0 11.266-.005.002-9.975-7.87L0 12.088l.194.156 11.803 9.308 7.463-5.885L24 12.085l-2.023-1.624Z",
    siCsdn: "M4.693 13.638c-.497.568-1.363.63-1.712.63-.648 0-1.144-.164-1.474-.488-.313-.307-.478-.76-.489-1.346-.025-1.358.744-2.762 2.074-2.762.635 0 1.124.455 1.311.644a.337.337 0 0 0 .282.099.38.38 0 0 0 .241-.159c.068-.087.135-.237.138-.401s-.057-.344-.243-.49a2.642 2.642 0 0 0-1.668-.591c-.819 0-1.627.376-2.218 1.033-.621.691-.953 1.63-.935 2.646.015.815.282 1.5.773 1.982.528.518 1.3.791 2.235.791 1.097 0 1.776-.325 2.154-.597a.584.584 0 0 0 .24-.456.702.702 0 0 0-.208-.497c-.23-.248-.448-.101-.503-.037ZM9.663 11.488a7.471 7.471 0 0 0-.698-.248c-.157-.048-.309-.091-.45-.131-.922-.26-1.027-.5-1.017-.68.022-.363.515-.853 1.352-.792.607.045 1.015.509 1.205.781.149.214.371.135.434.095a.602.602 0 0 0 .309-.514.626.626 0 0 0-.209-.488 2.654 2.654 0 0 0-3.347-.273c-.456.323-.744.772-.77 1.202-.064 1.061 1.015 1.366 1.803 1.588.214.061.429.127.667.202 1.14.357 1.173.717 1.092 1.267-.082.556-.696.834-1.685.761-1.029-.076-1.464-.61-1.612-.901-.05-.098-.205-.248-.413-.156-.514.229-.473.731-.26.993.339.416 1.15 1.035 2.667 1.035 1.734 0 2.255-.875 2.378-1.64.092-.572-.022-1.028-.348-1.396-.236-.267-.592-.495-1.101-.706ZM16.44 9.323c-.598-.431-1.393-.61-2.36-.532-.712.058-1.274.243-1.335.263l-.006.002a.437.437 0 0 0-.297.379l-.47 5.201a.337.337 0 0 0 .247.35l.072.02.066.018.086.021a7.914 7.914 0 0 0 1.64.183c.972 0 1.765-.23 2.36-.684.764-.583 1.141-1.5 1.118-2.725-.021-1.135-.398-1.974-1.121-2.495Zm-.662 4.461c-.836.639-2.09.562-2.677.481a.128.128 0 0 1-.109-.137l.397-4.248a.113.113 0 0 1 .086-.1c.999-.241 1.777-.168 2.312.218.189.137.348.331.471.568.176.339.277.765.286 1.234.017.916-.24 1.583-.765 1.984ZM23.967 10.41a1.92 1.92 0 0 0-.432-.919c-.399-.465-1.029-.689-1.848-.689-.734 0-1.372.228-1.947.799.007-.086.019-.159.018-.223s-.017-.116-.066-.163c-.048-.045-.077-.067-.127-.077-.05-.01-.122-.008-.256-.006a.587.587 0 0 0-.589.54s-.325 3.874-.428 5.165a.308.308 0 0 0 .073.228.36.36 0 0 0 .26.131h.387a.224.224 0 0 0 .226-.205l.273-2.929.014-.147a1.902 1.902 0 0 1 .082-.412c.014-.045.03-.092.047-.14.245-.694.803-1.72 1.971-1.694.84.018 1.449.455 1.385 1.114-.101 1.034-.266 3.1-.358 4.14-.019.209.182.273.252.273h.304a.442.442 0 0 0 .444-.404s.185-2.127.294-3.352l.048-.532a1.959 1.959 0 0 0-.026-.5Z",
    siGoogle: "M12.48 10.92v3.28h7.84c-.24 1.84-.853 3.187-1.787 4.133-1.147 1.147-2.933 2.4-6.053 2.4-4.827 0-8.6-3.893-8.6-8.72s3.773-8.72 8.6-8.72c2.6 0 4.507 1.027 5.907 2.347l2.307-2.307C18.747 1.44 16.133 0 12.48 0 5.867 0 .307 5.387.307 12s5.56 12 12.173 12c3.573 0 6.267-1.173 8.373-3.36 2.16-2.16 2.84-5.213 2.84-7.667 0-.76-.053-1.467-.173-2.053H12.48z",
    siBaidu: "M9.154 0C7.71 0 6.54 1.658 6.54 3.707c0 2.051 1.171 3.71 2.615 3.71 1.446 0 2.614-1.659 2.614-3.71C11.768 1.658 10.6 0 9.154 0zm7.025.594C14.86.58 13.347 2.589 13.2 3.927c-.187 1.745.25 3.487 2.179 3.735 1.933.25 3.175-1.806 3.422-3.364.252-1.555-.995-3.364-2.362-3.674a1.218 1.218 0 0 0-.261-.03zM3.582 5.535a2.811 2.811 0 0 0-.156.008c-2.118.19-2.428 3.24-2.428 3.24-.287 1.41.686 4.425 3.297 3.864 2.617-.561 2.262-3.68 2.183-4.362-.125-1.018-1.292-2.773-2.896-2.75zm16.534 1.753c-2.308 0-2.617 2.119-2.617 3.616 0 1.43.121 3.425 2.988 3.362 2.867-.063 2.553-3.238 2.553-3.988 0-.745-.62-2.99-2.924-2.99zm-8.264 2.478c-1.424.014-2.708.925-3.323 1.947-1.118 1.868-2.863 3.05-3.112 3.363-.25.309-3.61 2.116-2.864 5.42.746 3.301 3.365 3.237 3.365 3.237s1.93.19 4.171-.31c2.24-.495 4.17.123 4.17.123s5.233 1.748 6.665-1.616c1.43-3.364-.808-5.109-.808-5.109s-2.99-2.306-4.736-4.798c-1.072-1.665-2.348-2.268-3.528-2.257zm-2.234 3.84l1.542.024v8.197H7.758c-1.47-.291-2.055-1.292-2.13-1.462-.072-.173-.488-.976-.268-2.343.635-2.049 2.447-2.196 2.447-2.196h1.81zm3.964 2.39v3.881c.096.413.612.488.612.488h1.614v-4.343h1.689v5.782h-3.915c-1.517-.39-1.59-1.465-1.59-1.465v-4.317zm-5.458 1.147c-.66.197-.978.708-1.05.928-.076.22-.247.78-.1 1.269.294 1.095 1.248 1.144 1.248 1.144h1.37v-3.34z",
    siDuckduckgo: "M12 0C5.37 0 0 5.37 0 12s5.37 12 12 12 12-5.37 12-12S18.63 0 12 0zm0 .984C18.083.984 23.016 5.916 23.016 12S18.084 23.016 12 23.016.984 18.084.984 12C.984 5.917 5.916.984 12 .984zm0 .938C6.434 1.922 1.922 6.434 1.922 12c0 4.437 2.867 8.205 6.85 9.55-.237-.82-.776-2.753-1.6-6.052-1.184-4.741-2.064-8.606 2.379-9.813.047-.011.064-.064.03-.093-.514-.467-1.382-.548-2.233-.38a.06.06 0 0 1-.07-.058c0-.011 0-.023.011-.035.205-.286.572-.507.822-.64a1.843 1.843 0 0 0-.607-.335c-.059-.022-.059-.12-.006-.144.006-.006.012-.012.024-.012 1.749-.233 3.586.292 4.49 1.448.011.011.023.017.035.023 2.968.635 3.509 4.837 3.328 5.998a9.607 9.607 0 0 0 2.346-.576c.746-.286 1.008-.222 1.101-.053.1.193-.018.513-.28.81-.496.567-1.393 1.01-2.974 1.137-.546.044-1.029.024-1.445.006-.789-.035-1.339-.059-1.633.39-.192.298-.041.998 1.487 1.22 1.09.157 2.078.047 2.798-.034.643-.07 1.073-.118 1.172.069.21.402-.996 1.207-3.066 1.224-.158 0-.315-.006-.467-.011-1.283-.065-2.227-.414-2.816-.735a.094.094 0 0 1-.035-.017c-.105-.059-.31.045-.188.267.07.134.444.478 1.004.776-.058.466.087 1.184.338 2l.088-.016c.041-.009.087-.019.134-.025.507-.082.775.012.926.175.717-.536 1.913-1.294 2.03-1.154.583.694.66 2.332.53 2.99-.004.012-.017.024-.04.035-.274.117-1.783-.296-1.783-.511-.059-1.075-.26-1.173-.493-1.225h-.156c.006.006.012.018.018.03l.052.12c.093.257.24 1.063.13 1.26-.112.199-.835.297-1.284.303-.443.006-.543-.158-.637-.408-.07-.204-.103-.675-.103-.95a.857.857 0 0 1 .012-.216c-.134.058-.333.193-.397.281-.017.262-.017.682.123 1.149.07.221-1.518 1.164-1.74.99-.227-.181-.634-1.952-.459-2.67-.187.017-.338.075-.42.191-.367.508.093 2.933.582 3.248.257.169 1.54-.553 2.176-1.095.105.145.305.158.553.158.326-.012.782-.06 1.103-.158.192.45.423.972.613 1.388 4.47-1.032 7.803-5.037 7.803-9.82 0-5.566-4.512-10.078-10.078-10.078zm1.791 5.646c-.42 0-.678.146-.795.332-.023.047.047.094.094.07.14-.075.357-.161.701-.156.328.006.516.09.67.159l.023.01c.041.017.088-.03.059-.065-.134-.18-.332-.35-.752-.35zm-5.078.198a1.24 1.24 0 0 0-.522.082c-.454.169-.67.526-.67.76 0 .051.112.057.141.011.081-.123.21-.31.617-.478.408-.17.73-.146.951-.094.047.012.083-.041.041-.07a.989.989 0 0 0-.558-.211zm5.434 1.423a.651.651 0 0 0-.655.647.652.652 0 0 0 1.307 0 .646.646 0 0 0-.652-.647zm.283.262h.008a.17.17 0 0 1 .17.17c0 .093-.077.17-.17.17a.17.17 0 0 1-.17-.17c0-.09.072-.165.162-.17zm-5.358.076a.752.752 0 0 0-.758.758c0 .42.338.758.758.758s.758-.337.758-.758a.756.756 0 0 0-.758-.758zm.328.303h.01c.112 0 .2.089.2.2 0 .11-.088.197-.2.197a.195.195 0 0 1-.197-.198c0-.107.082-.194.187-.199z",
    siTiktok: "M12.525.02c1.31-.02 2.61-.01 3.91-.02.08 1.53.63 3.09 1.75 4.17 1.12 1.11 2.7 1.62 4.24 1.79v4.03c-1.44-.05-2.89-.35-4.2-.97-.57-.26-1.1-.59-1.62-.93-.01 2.92.01 5.84-.02 8.75-.08 1.4-.54 2.79-1.35 3.94-1.31 1.92-3.58 3.17-5.91 3.21-1.43.08-2.86-.31-4.08-1.03-2.02-1.19-3.44-3.37-3.65-5.71-.02-.5-.03-1-.01-1.49.18-1.9 1.12-3.72 2.58-4.96 1.66-1.44 3.98-2.13 6.15-1.72.02 1.48-.04 2.96-.04 4.44-.99-.32-2.15-.23-3.02.37-.63.41-1.11 1.04-1.36 1.75-.21.51-.15 1.07-.14 1.61.24 1.64 1.82 3.02 3.5 2.87 1.12-.01 2.19-.66 2.77-1.61.19-.33.4-.67.41-1.06.1-1.79.06-3.57.07-5.36.01-4.03-.01-8.05.02-12.07z",
    siNetflix: "m5.398 0 8.348 23.602c2.346.059 4.856.398 4.856.398L10.113 0H5.398zm8.489 0v9.172l4.715 13.33V0h-4.715zM5.398 1.5V24c1.873-.225 2.81-.312 4.715-.398V14.83L5.398 1.5z",
    siSpotify: "M12 0C5.4 0 0 5.4 0 12s5.4 12 12 12 12-5.4 12-12S18.66 0 12 0zm5.521 17.34c-.24.359-.66.48-1.021.24-2.82-1.74-6.36-2.101-10.561-1.141-.418.122-.779-.179-.899-.539-.12-.421.18-.78.54-.9 4.56-1.021 8.52-.6 11.64 1.32.42.18.479.659.301 1.02zm1.44-3.3c-.301.42-.841.6-1.262.3-3.239-1.98-8.159-2.58-11.939-1.38-.479.12-1.02-.12-1.14-.6-.12-.48.12-1.021.6-1.141C9.6 9.9 15 10.561 18.72 12.84c.361.181.54.78.241 1.2zm.12-3.36C15.24 8.4 8.82 8.16 5.16 9.301c-.6.179-1.2-.181-1.38-.721-.18-.601.18-1.2.72-1.381 4.26-1.26 11.28-1.02 15.721 1.621.539.3.719 1.02.419 1.56-.299.421-1.02.599-1.559.3z",
    siFacebook: "M9.101 23.691v-7.98H6.627v-3.667h2.474v-1.58c0-4.085 1.848-5.978 5.858-5.978.401 0 .955.042 1.468.103a8.68 8.68 0 0 1 1.141.195v3.325a8.623 8.623 0 0 0-.653-.036 26.805 26.805 0 0 0-.733-.009c-.707 0-1.259.096-1.675.309a1.686 1.686 0 0 0-.679.622c-.258.42-.374.995-.374 1.752v1.297h3.919l-.386 2.103-.287 1.564h-3.246v8.245C19.396 23.238 24 18.179 24 12.044c0-6.627-5.373-12-12-12s-12 5.373-12 12c0 5.628 3.874 10.35 9.101 11.647Z",
    siInstagram: "M7.0301.084c-1.2768.0602-2.1487.264-2.911.5634-.7888.3075-1.4575.72-2.1228 1.3877-.6652.6677-1.075 1.3368-1.3802 2.127-.2954.7638-.4956 1.6365-.552 2.914-.0564 1.2775-.0689 1.6882-.0626 4.947.0062 3.2586.0206 3.6671.0825 4.9473.061 1.2765.264 2.1482.5635 2.9107.308.7889.72 1.4573 1.388 2.1228.6679.6655 1.3365 1.0743 2.1285 1.38.7632.295 1.6361.4961 2.9134.552 1.2773.056 1.6884.069 4.9462.0627 3.2578-.0062 3.668-.0207 4.9478-.0814 1.28-.0607 2.147-.2652 2.9098-.5633.7889-.3086 1.4578-.72 2.1228-1.3881.665-.6682 1.0745-1.3378 1.3795-2.1284.2957-.7632.4966-1.636.552-2.9124.056-1.2809.0692-1.6898.063-4.948-.0063-3.2583-.021-3.6668-.0817-4.9465-.0607-1.2797-.264-2.1487-.5633-2.9117-.3084-.7889-.72-1.4568-1.3876-2.1228C21.2982 1.33 20.628.9208 19.8378.6165 19.074.321 18.2017.1197 16.9244.0645 15.6471.0093 15.236-.005 11.977.0014 8.718.0076 8.31.0215 7.0301.0839m.1402 21.6932c-1.17-.0509-1.8053-.2453-2.2287-.408-.5606-.216-.96-.4771-1.3819-.895-.422-.4178-.6811-.8186-.9-1.378-.1644-.4234-.3624-1.058-.4171-2.228-.0595-1.2645-.072-1.6442-.079-4.848-.007-3.2037.0053-3.583.0607-4.848.05-1.169.2456-1.805.408-2.2282.216-.5613.4762-.96.895-1.3816.4188-.4217.8184-.6814 1.3783-.9003.423-.1651 1.0575-.3614 2.227-.4171 1.2655-.06 1.6447-.072 4.848-.079 3.2033-.007 3.5835.005 4.8495.0608 1.169.0508 1.8053.2445 2.228.408.5608.216.96.4754 1.3816.895.4217.4194.6816.8176.9005 1.3787.1653.4217.3617 1.056.4169 2.2263.0602 1.2655.0739 1.645.0796 4.848.0058 3.203-.0055 3.5834-.061 4.848-.051 1.17-.245 1.8055-.408 2.2294-.216.5604-.4763.96-.8954 1.3814-.419.4215-.8181.6811-1.3783.9-.4224.1649-1.0577.3617-2.2262.4174-1.2656.0595-1.6448.072-4.8493.079-3.2045.007-3.5825-.006-4.848-.0608M16.953 5.5864A1.44 1.44 0 1 0 18.39 4.144a1.44 1.44 0 0 0-1.437 1.4424M5.8385 12.012c.0067 3.4032 2.7706 6.1557 6.173 6.1493 3.4026-.0065 6.157-2.7701 6.1506-6.1733-.0065-3.4032-2.771-6.1565-6.174-6.1498-3.403.0067-6.156 2.771-6.1496 6.1738M8 12.0077a4 4 0 1 1 4.008 3.9921A3.9996 3.9996 0 0 1 8 12.0077",
    siReddit: "M12 0C5.373 0 0 5.373 0 12c0 3.314 1.343 6.314 3.515 8.485l-2.286 2.286C.775 23.225 1.097 24 1.738 24H12c6.627 0 12-5.373 12-12S18.627 0 12 0Zm4.388 3.199c1.104 0 1.999.895 1.999 1.999 0 1.105-.895 2-1.999 2-.946 0-1.739-.657-1.947-1.539v.002c-1.147.162-2.032 1.15-2.032 2.341v.007c1.776.067 3.4.567 4.686 1.363.473-.363 1.064-.58 1.707-.58 1.547 0 2.802 1.254 2.802 2.802 0 1.117-.655 2.081-1.601 2.531-.088 3.256-3.637 5.876-7.997 5.876-4.361 0-7.905-2.617-7.998-5.87-.954-.447-1.614-1.415-1.614-2.538 0-1.548 1.255-2.802 2.803-2.802.645 0 1.239.218 1.712.585 1.275-.79 2.881-1.291 4.64-1.365v-.01c0-1.663 1.263-3.034 2.88-3.207.188-.911.993-1.595 1.959-1.595Zm-8.085 8.376c-.784 0-1.459.78-1.506 1.797-.047 1.016.64 1.429 1.426 1.429.786 0 1.371-.369 1.418-1.385.047-1.017-.553-1.841-1.338-1.841Zm7.406 0c-.786 0-1.385.824-1.338 1.841.047 1.017.634 1.385 1.418 1.385.785 0 1.473-.413 1.426-1.429-.046-1.017-.721-1.797-1.506-1.797Zm-3.703 4.013c-.974 0-1.907.048-2.77.135-.147.015-.241.168-.183.305.483 1.154 1.622 1.964 2.953 1.964 1.33 0 2.47-.81 2.953-1.964.057-.137-.037-.29-.184-.305-.863-.087-1.795-.135-2.769-.135Z",
    siTelegram: "M11.944 0A12 12 0 0 0 0 12a12 12 0 0 0 12 12 12 12 0 0 0 12-12A12 12 0 0 0 12 0a12 12 0 0 0-.056 0zm4.962 7.224c.1-.002.321.023.465.14a.506.506 0 0 1 .171.325c.016.093.036.306.02.472-.18 1.898-.962 6.502-1.36 8.627-.168.9-.499 1.201-.82 1.23-.696.065-1.225-.46-1.9-.902-1.056-.693-1.653-1.124-2.678-1.8-1.185-.78-.417-1.21.258-1.91.177-.184 3.247-2.977 3.307-3.23.007-.032.014-.15-.056-.212s-.174-.041-.249-.024c-.106.024-1.793 1.14-5.061 3.345-.48.33-.913.49-1.302.48-.428-.008-1.252-.241-1.865-.44-.752-.245-1.349-.374-1.297-.789.027-.216.325-.437.893-.663 3.498-1.524 5.83-2.529 6.998-3.014 3.332-1.386 4.025-1.627 4.476-1.635z",
    siWechat: "M8.691 2.188C3.891 2.188 0 5.476 0 9.53c0 2.212 1.17 4.203 3.002 5.55a.59.59 0 0 1 .213.665l-.39 1.48c-.019.07-.048.141-.048.213 0 .163.13.295.29.295a.326.326 0 0 0 .167-.054l1.903-1.114a.864.864 0 0 1 .717-.098 10.16 10.16 0 0 0 2.837.403c.276 0 .543-.027.811-.05-.857-2.578.157-4.972 1.932-6.446 1.703-1.415 3.882-1.98 5.853-1.838-.576-3.583-4.196-6.348-8.596-6.348zM5.785 5.991c.642 0 1.162.529 1.162 1.18a1.17 1.17 0 0 1-1.162 1.178A1.17 1.17 0 0 1 4.623 7.17c0-.651.52-1.18 1.162-1.18zm5.813 0c.642 0 1.162.529 1.162 1.18a1.17 1.17 0 0 1-1.162 1.178 1.17 1.17 0 0 1-1.162-1.178c0-.651.52-1.18 1.162-1.18zm5.34 2.867c-1.797-.052-3.746.512-5.28 1.786-1.72 1.428-2.687 3.72-1.78 6.22.942 2.453 3.666 4.229 6.884 4.229.826 0 1.622-.12 2.361-.336a.722.722 0 0 1 .598.082l1.584.926a.272.272 0 0 0 .14.047c.134 0 .24-.111.24-.247 0-.06-.023-.12-.038-.177l-.327-1.233a.582.582 0 0 1-.023-.156.49.49 0 0 1 .201-.398C23.024 18.48 24 16.82 24 14.98c0-3.21-2.931-5.837-6.656-6.088V8.89c-.135-.01-.27-.027-.407-.03zm-2.53 3.274c.535 0 .969.44.969.982a.976.976 0 0 1-.969.983.976.976 0 0 1-.969-.983c0-.542.434-.982.97-.982zm4.844 0c.535 0 .969.44.969.982a.976.976 0 0 1-.969.983.976.976 0 0 1-.969-.983c0-.542.434-.982.969-.982z",
    siQq: "M21.395 15.035a40 40 0 0 0-.803-2.264l-1.079-2.695c.001-.032.014-.562.014-.836C19.526 4.632 17.351 0 12 0S4.474 4.632 4.474 9.241c0 .274.013.804.014.836l-1.08 2.695a39 39 0 0 0-.802 2.264c-1.021 3.283-.69 4.643-.438 4.673.54.065 2.103-2.472 2.103-2.472 0 1.469.756 3.387 2.394 4.771-.612.188-1.363.479-1.845.835-.434.32-.379.646-.301.778.343.578 5.883.369 7.482.189 1.6.18 7.14.389 7.483-.189.078-.132.132-.458-.301-.778-.483-.356-1.233-.646-1.846-.836 1.637-1.384 2.393-3.302 2.393-4.771 0 0 1.563 2.537 2.103 2.472.251-.03.581-1.39-.438-4.673",
    siWhatsapp: "M17.472 14.382c-.297-.149-1.758-.867-2.03-.967-.273-.099-.471-.148-.67.15-.197.297-.767.966-.94 1.164-.173.199-.347.223-.644.075-.297-.15-1.255-.463-2.39-1.475-.883-.788-1.48-1.761-1.653-2.059-.173-.297-.018-.458.13-.606.134-.133.298-.347.446-.52.149-.174.198-.298.298-.497.099-.198.05-.371-.025-.52-.075-.149-.669-1.612-.916-2.207-.242-.579-.487-.5-.669-.51-.173-.008-.371-.01-.57-.01-.198 0-.52.074-.792.372-.272.297-1.04 1.016-1.04 2.479 0 1.462 1.065 2.875 1.213 3.074.149.198 2.096 3.2 5.077 4.487.709.306 1.262.489 1.694.625.712.227 1.36.195 1.871.118.571-.085 1.758-.719 2.006-1.413.248-.694.248-1.289.173-1.413-.074-.124-.272-.198-.57-.347m-5.421 7.403h-.004a9.87 9.87 0 01-5.031-1.378l-.361-.214-3.741.982.998-3.648-.235-.374a9.86 9.86 0 01-1.51-5.26c.001-5.45 4.436-9.884 9.888-9.884 2.64 0 5.122 1.03 6.988 2.898a9.825 9.825 0 012.893 6.994c-.003 5.45-4.437 9.884-9.885 9.884m8.413-18.297A11.815 11.815 0 0012.05 0C5.495 0 .16 5.335.157 11.892c0 2.096.547 4.142 1.588 5.945L.057 24l6.305-1.654a11.882 11.882 0 005.683 1.448h.005c6.554 0 11.89-5.335 11.893-11.893a11.821 11.821 0 00-3.48-8.413Z",
    siSinaweibo: "M10.098 20.323c-3.977.391-7.414-1.406-7.672-4.02-.259-2.609 2.759-5.047 6.74-5.441 3.979-.394 7.413 1.404 7.671 4.018.259 2.6-2.759 5.049-6.737 5.439l-.002.004zM9.05 17.219c-.384.616-1.208.884-1.829.602-.612-.279-.793-.991-.406-1.593.379-.595 1.176-.861 1.793-.601.622.263.82.972.442 1.592zm1.27-1.627c-.141.237-.449.353-.689.253-.236-.09-.313-.361-.177-.586.138-.227.436-.346.672-.24.239.09.315.36.18.601l.014-.028zm.176-2.719c-1.893-.493-4.033.45-4.857 2.118-.836 1.704-.026 3.591 1.886 4.21 1.983.64 4.318-.341 5.132-2.179.8-1.793-.201-3.642-2.161-4.149zm7.563-1.224c-.346-.105-.57-.18-.405-.615.375-.977.42-1.804 0-2.404-.781-1.112-2.915-1.053-5.364-.03 0 0-.766.331-.571-.271.376-1.217.315-2.224-.27-2.809-1.338-1.337-4.869.045-7.888 3.08C1.309 10.87 0 13.273 0 15.348c0 3.981 5.099 6.395 10.086 6.395 6.536 0 10.888-3.801 10.888-6.82 0-1.822-1.547-2.854-2.915-3.284v.01zm1.908-5.092c-.766-.856-1.908-1.187-2.96-.962-.436.09-.706.511-.616.932.09.42.511.691.932.602.511-.105 1.067.044 1.442.465.376.421.466.977.316 1.473-.136.406.089.856.51.992.405.119.857-.105.992-.512.33-1.021.12-2.178-.646-3.035l.03.045zm2.418-2.195c-1.576-1.757-3.905-2.419-6.054-1.968-.496.104-.812.587-.706 1.081.104.496.586.813 1.082.707 1.532-.331 3.185.15 4.296 1.383 1.112 1.246 1.429 2.943.947 4.416-.165.48.106 1.007.586 1.157.479.165.991-.104 1.157-.586.675-2.088.241-4.478-1.338-6.235l.03.045z",
    siTaobao: "M21.3099 9.9008c.5285 0 .9584.4284.9584.9589 0 .5276-.4299.958-.9584.958-.5276 0-.9585-.4304-.9585-.958 0-.5305.4309-.959.9585-.959zm2.3899 3.0462h-10.408v-.9595h4.15V9.7591h-2.8869v-.768h2.8868v-.9234h-2.508v.2034h-1.6418V5.3733h1.6418v.3497c.4945-.0607 1.463-.1814 2.5175-.2956v-.8257h1.8522v.6408c.9249-.0807 1.753-.1312 2.211-.1112 1.489.0716 2.4449.2816 2.485 1.273.0356.989-1.4244 1.9043-1.4244 1.9043l-.4509-.4338v.1929h-2.8116v.9233h3.229v.768h-3.229v2.2285h4.3873v.9595zM21.5259 7.299l-.0115-.0115s1.3722-.7595.3427-1.272c-.8633-.43-5.5346.3056-6.9234.6257v.6578h6.5922zM1.8822 6.4166c.5515 0 .9985-.449.9985-1 0-.5531-.447-.9995-.9985-.9995a.9984.9984 0 00-1.001.9995c0 .551.4463 1 1.001 1zm3.4094-.8596c.252-.4364.3717-.7195.3717-.7195l-1.466-.4123S3.6068 6.3546 2.5527 7.253c0 0 1.0195.5897 1.0095.5732a9.6444 9.6444 0 00.782-.8793c.2345-.1017.4585-.198.6794-.2876-.2715.487-.7094 1.219-1.1478 1.6809l.6178.5385s.4198-.4033.8792-.8907h.5246v.8993H3.8557v.7204h2.0416v1.7235c-.025 0-.0521 0-.0782-.002-.224-.0106-.5751-.0476-.7124-.265-.1678-.2636-.044-.7496-.0346-1.0457H3.6608l-.0496.026s-.517 2.3142 1.489 2.2621c1.8793.0521 2.9544-.523 3.4725-.9178l.2064.7645 1.1583-.4825-.785-1.9183-.941.292.1764.6574c-.2415.1809-.518.3157-.8187.4134V9.6076h1.995v-.7204h-1.995v-.8993h2.003v-.72h-3.557c.2565-.3111.4589-.5982.5095-.78L5.9058 6.32c2.6603-.9519 4.1408-.7886 4.1278.773v4.1128s.1568 1.4124-1.461 1.3107l-.8757-.188-.207.8307s3.7822 1.0812 4.0913-1.8246c.3096-2.9058-.0767-4.7576-.0767-4.7576s-.3451-2.6824-6.213-1.02zM.0582 12.1534l1.5867.9905c1.0967-2.3813 1.0265-2.0657 1.302-2.92.2832-.8737.3453-1.54-.1362-2.023-.6172-.6197-.6844-.6773-1.6017-1.3582L.5487 7.8562l1.2164.7576s.8141.4153.4274 1.1903c-.3617.7375-2.1343 2.3493-2.1343 2.3493zm19.94 6.8484s-.0186.523-.6704.523c-.5892 0-.6363-.4113-.6363-.4113-.2485.2996-.6207.4549-1.0696.4549-.7606 0-1.2961-.5135-1.2961-1.2896 0-.786.5576-1.28 1.3983-1.28.3832 0 .725.1462.9258.4037.0066-.0706.0136-.1362.0136-.1968 0-.5622-.3092-.8127-1.01-.8127-.3382 0-.6659.0486-1.0136.1408.1107-.219.1924-.3793.2971-.4574.1202-.0972.4294-.1408.9419-.1408 1.269 0 1.742.4259 1.742 1.4279v1.2024c0 .3161.033.4359.3772.4359zm-1.3272-.745c0-.4815-.2555-.747-.6378-.747-.4043 0-.6668.2825-.6668.7595 0 .467.2775.7615.6533.7615.3882 0 .6513-.275.6513-.774zm5.2706-.501c0 1.1528-.6924 1.8271-1.7786 1.8271-1.0957 0-1.7766-.6743-1.7766-1.8271 0-1.1584.6809-1.8252 1.7766-1.8252 1.0862 0 1.7786.6719 1.7786 1.8252zm-1.0867 0c0-.8693-.237-1.2997-.692-1.2997-.4734 0-.6938.4304-.6938 1.2997 0 .8662.2204 1.299.6939 1.299.467 0 .6919-.4328.6919-1.299zm-7.1313-.0441c0 1.1703-.6534 1.8567-1.5767 1.8567-.4233 0-.8056-.1633-1.0466-.47 0 0-.1082.4264-.6618.4264-.6884 0-.6644-.523-.6644-.523.3868.0165.3758-.2145.3758-.436v-2.8862c0-.3552-.0742-.4795-.4269-.4865.0136-.1072.0777-.5376.6789-.5376.8156 0 .7615.9149.7615.9149v.786c.229-.268.5516-.3942.9905-.3942.9624 0 1.5697.6447 1.5697 1.7495zm-1.0937.0806c0-.8983-.2716-1.3557-.7616-1.3557-.4393 0-.74.3968-.74 1.1047v.3602c0 .7205.3152 1.1168.7631 1.1168.477 0 .7385-.4134.7385-1.226zm-3.2425-.0365c0 1.1528-.688 1.8271-1.7806 1.8271-1.0937 0-1.7726-.6743-1.7726-1.8271 0-1.1584.6789-1.8252 1.7726-1.8252 1.0927 0 1.7806.6719 1.7806 1.8252zm-1.0832 0c0-.8693-.236-1.2997-.6974-1.2997-.467 0-.6874.4304-.6874 1.2997 0 .8662.2205 1.299.6874 1.299.469 0 .6974-.4328.6974-1.299zm-5.9895-2.716c-.268.0782-.7901.0972-1.5516.0972-.925 0-1.5391-.039-1.8543-.039-.5195 0-.7254.1342-.9088.6592.3006-.1017.6729-.1087 1.1353-.1087.3512 0 .4108.0431.4108.2941V18.846c0 .2821.1178.6789.7255.6789.7104 0 .8346-.526.8346-.526-.3552-.007-.4248-.1313-.4248-.4865V15.952c0-.2675.1012-.2795.471-.2795.1252 0 .2094.007.2605.007.545 0 .6883-.1047.9018-.6398zm3.1303 3.962s-.018.523-.6664.523c-.556 0-.6403-.4113-.6403-.4113-.248.2996-.6207.4549-1.0656.4549-.7655 0-1.2996-.5135-1.2996-1.2896 0-.786.557-1.28 1.3993-1.28.3843 0 .7274.1462.9258.4037.0036-.0706.0106-.1362.0106-.1968 0-.5622-.3051-.8127-1.007-.8127-.3382 0-.6669.0486-1.015.1408.1131-.219.1923-.3793.2945-.4574.1293-.0972.4329-.1408.9469-.1408 1.265 0 1.746.4259 1.746 1.4279v1.2024c0 .3161.0276.4359.3708.4359zm-1.3262-.745c0-.4815-.2555-.747-.6378-.747-.4013 0-.6668.2825-.6668.7595 0 .467.279.7615.6513.7615.3893 0 .6533-.275.6533-.774z",
    siAliexpress: "M5.166 9.096a.022.022 0 0 0-.022.021c0 .396-.32.717-.713.717a.021.021 0 0 0-.021.022c0 .012.01.021.021.021.394 0 .713.322.713.718 0 .012.01.021.022.021.011 0 .021-.01.021-.021A.717.717 0 0 1 5.9 9.88a.021.021 0 0 0 0-.043.716.716 0 0 1-.713-.718v-.002a.021.021 0 0 0-.006-.015.022.022 0 0 0-.015-.006zm-3.693.526L0 13.462h.48l.355-.922h1.782l.354.922h.481L1.98 9.622zm2.264.002v3.838h.491V9.624zm2.375 0v3.838h2.413v-.502H6.613v-1.19H8.19v-.477H6.613v-1.166h1.773v-.502zm-4.386.592l.698 1.82H1.028zm14.689.402a1.466 1.466 0 0 0-.966.366V10.7h-.491v2.763h.49c.002-.477 0-.955.002-1.433a.969.969 0 0 1 .965-.918zm4.18.007c-.053 0-.105.003-.158.01-.315.031-.606.175-.753.377a.689.689 0 0 0-.14.465c.007.2.066.357.233.496.184.147.42.2.657.259.311.067.426.095.546.186.08.07.133.127.136.27 0 .25-.221.372-.42.41a.89.89 0 0 1-.894-.344l-.371.288c.33.382.777.505 1.09.5.54-.01.891-.217 1.029-.534.066-.153.063-.309.063-.38a.677.677 0 0 0-.267-.545c-.228-.177-.583-.228-.636-.242-.437-.078-.658-.196-.697-.341-.043-.192.102-.35.297-.411a.76.76 0 0 1 .857.277l.367-.247a1.166 1.166 0 0 0-.939-.494zm2.387 0c-.052 0-.105.003-.157.01-.316.031-.607.175-.753.377a.689.689 0 0 0-.14.465c.006.2.065.357.233.496.183.147.42.2.657.259.31.067.426.095.545.186.081.07.134.127.136.27.001.25-.221.372-.42.41a.89.89 0 0 1-.894-.344l-.371.288c.33.382.777.505 1.09.5.541-.01.891-.217 1.03-.534.065-.153.062-.309.062-.38a.677.677 0 0 0-.267-.545c-.227-.177-.583-.228-.636-.242-.437-.078-.658-.196-.696-.341-.043-.192.101-.35.297-.411a.76.76 0 0 1 .857.277l.367-.247a1.167 1.167 0 0 0-.94-.494zm-9.84.002a1.461 1.461 0 0 0-1.42 1.117 1.305 1.305 0 0 0-.041.327v2.833h.491v-1.813c.17.18.487.42.96.454a1.447 1.447 0 0 0 1.208-.627 1.457 1.457 0 0 0-1.199-2.292zm4.804 0a1.448 1.448 0 0 0-1.288 2.08c.255.53.811.87 1.412.833a1.452 1.452 0 0 0 1.012-.51l-.363-.291a.968.968 0 0 1-1.106.273 1.01 1.01 0 0 1-.602-.69h2.239l.002-.427a1.295 1.295 0 0 0-1.306-1.268zm-9.2.08l1.062 1.377-1.062 1.378h.581l.779-1.01.778 1.01h.581l-1.062-1.378 1.062-1.378h-.581l-.778 1.01-.779-1.01zm-3.825.015v2.74h.49v-2.74zm8.233.37a.96.96 0 0 1 .95.993.963.963 0 0 1-.863.998.962.962 0 0 1-1.034-.739c-.074-.382 0-.746.307-1.019a.959.959 0 0 1 .64-.233zm4.79.015a.823.823 0 0 1 .819.755h-1.76a.964.964 0 0 1 .94-.755z",
    siEbay: "M6.056 12.132v-4.92h1.2v3.026c.59-.703 1.402-.906 2.202-.906 1.34 0 2.828.904 2.828 2.855 0 .233-.015.457-.06.668.24-.953 1.274-1.305 2.896-1.344.51-.018 1.095-.018 1.56-.018v-.135c0-.885-.556-1.244-1.53-1.244-.72 0-1.245.3-1.305.81h-1.275c.136-1.29 1.5-1.62 2.686-1.62 1.064 0 1.995.27 2.415 1.02l-.436-.84h1.41l2.055 4.125 2.055-4.126H24l-3.72 7.305h-1.346l1.07-2.04-2.33-4.38c.13.255.2.555.2.93v2.46c0 .346.01.69.04 1.005H16.8a6.543 6.543 0 01-.046-.765c-.603.734-1.32.96-2.32.96-1.48 0-2.272-.78-2.272-1.695 0-.15.015-.284.037-.405-.3 1.246-1.36 2.086-2.767 2.086-.87 0-1.694-.315-2.2-.93 0 .24-.015.494-.04.734h-1.18c.02-.39.04-.855.04-1.245v-1.05h-4.83c.065 1.095.818 1.74 1.853 1.74.718 0 1.355-.3 1.568-.93h1.24c-.24 1.29-1.61 1.725-2.79 1.725C.95 15.009 0 13.822 0 12.232c0-1.754.982-2.91 3.116-2.91 1.688 0 2.93.886 2.94 2.806v.005zm9.137.183c-1.095.034-1.77.233-1.77.95 0 .465.36.97 1.305.97 1.26 0 1.935-.69 1.935-1.814v-.13c-.45 0-.99.006-1.484.022h.012zm-6.06 1.875c1.11 0 1.876-.806 1.876-2.02s-.768-2.02-1.893-2.02c-1.11 0-1.89.806-1.89 2.02s.765 2.02 1.875 2.02h.03zm-4.35-2.514c-.044-1.125-.854-1.546-1.725-1.546-.944 0-1.694.474-1.815 1.546z",
    siQuora: "M7.3799.9483A11.9628 11.9628 0 0 1 21.248 19.5397l2.4096 2.4225c.7322.7362.21 1.9905-.8272 1.9905l-10.7105.01a12.52 12.52 0 0 1-.304 0h-.02A11.9628 11.9628 0 0 1 7.3818.9503Zm7.3217 4.428a7.1717 7.1717 0 1 0-5.4873 13.2512 7.1717 7.1717 0 0 0 5.4883-13.2511Z",
    siV2ex: "M.671 1.933h13.821a1.342 1.342 0 0 1 .98.425l8.166 8.725a1.342 1.342 0 0 1 0 1.834l-8.166 8.724a1.342 1.342 0 0 1-.98.426H.673A.671.671 0 0 1 0 21.395v-6.878h13.19l2.276-2.28a.336.336 0 0 0 0-.474l-2.276-2.28H0V2.604a.671.671 0 0 1 .671-.671Z",
    siApple: "M12.152 6.896c-.948 0-2.415-1.078-3.96-1.04-2.04.027-3.91 1.183-4.961 3.014-2.117 3.675-.546 9.103 1.519 12.09 1.013 1.454 2.208 3.09 3.792 3.039 1.52-.065 2.09-.987 3.935-.987 1.831 0 2.35.987 3.96.948 1.637-.026 2.676-1.48 3.676-2.948 1.156-1.688 1.636-3.325 1.662-3.415-.039-.013-3.182-1.221-3.22-4.857-.026-3.04 2.48-4.494 2.597-4.559-1.429-2.09-3.623-2.324-4.39-2.376-2-.156-3.675 1.09-4.61 1.09zM15.53 3.83c.843-1.012 1.4-2.427 1.245-3.83-1.207.052-2.662.805-3.532 1.818-.78.896-1.454 2.338-1.273 3.714 1.338.104 2.715-.688 3.559-1.701",
  };

  /// 域名后缀 -> 品牌 path 名（最长后缀优先匹配）；与原版 SITE_HOSTS 一一对应。
  var SITE_HOST_PATHS = {
    "github.com": SITE_ICON_PATHS.siGithub,
    "github.io": SITE_ICON_PATHS.siGithub,
    "raw.githubusercontent.com": SITE_ICON_PATHS.siGithub,
    "gitlab.com": SITE_ICON_PATHS.siGitlab,
    "npmjs.com": SITE_ICON_PATHS.siNpm,
    "pypi.org": SITE_ICON_PATHS.siPypi,
    "stackoverflow.com": SITE_ICON_PATHS.siStackoverflow,
    "developer.mozilla.org": SITE_ICON_PATHS.siMdnwebdocs,
    "wikipedia.org": SITE_ICON_PATHS.siWikipedia,
    "news.ycombinator.com": SITE_ICON_PATHS.siYcombinator,
    "youtube.com": SITE_ICON_PATHS.siYoutube,
    "youtu.be": SITE_ICON_PATHS.siYoutube,
    "x.com": SITE_ICON_PATHS.siX,
    "twitter.com": SITE_ICON_PATHS.siX,
    "bilibili.com": SITE_ICON_PATHS.siBilibili,
    "zhihu.com": SITE_ICON_PATHS.siZhihu,
    "juejin.cn": SITE_ICON_PATHS.siJuejin,
    "csdn.net": SITE_ICON_PATHS.siCsdn,
    "google.com": SITE_ICON_PATHS.siGoogle,
    "baidu.com": SITE_ICON_PATHS.siBaidu,
    "duckduckgo.com": SITE_ICON_PATHS.siDuckduckgo,
    "tiktok.com": SITE_ICON_PATHS.siTiktok,
    "netflix.com": SITE_ICON_PATHS.siNetflix,
    "spotify.com": SITE_ICON_PATHS.siSpotify,
    "facebook.com": SITE_ICON_PATHS.siFacebook,
    "instagram.com": SITE_ICON_PATHS.siInstagram,
    "reddit.com": SITE_ICON_PATHS.siReddit,
    "telegram.org": SITE_ICON_PATHS.siTelegram,
    "t.me": SITE_ICON_PATHS.siTelegram,
    "weixin.qq.com": SITE_ICON_PATHS.siWechat,
    "qq.com": SITE_ICON_PATHS.siQq,
    "whatsapp.com": SITE_ICON_PATHS.siWhatsapp,
    "wa.me": SITE_ICON_PATHS.siWhatsapp,
    "weibo.com": SITE_ICON_PATHS.siSinaweibo,
    "taobao.com": SITE_ICON_PATHS.siTaobao,
    "aliexpress.com": SITE_ICON_PATHS.siAliexpress,
    "ebay.com": SITE_ICON_PATHS.siEbay,
    "quora.com": SITE_ICON_PATHS.siQuora,
    "v2ex.com": SITE_ICON_PATHS.siV2ex,
    "apple.com": SITE_ICON_PATHS.siApple,
  };

  // 图标 —— SVG path 逐条照抄原版
  // ==========================================================================
  //
  // 所有图标都是 {size, className} 的纯函数，产出 <svg viewBox=...><path d=.../></svg>。
  // 描边类图标继承 strokeWidth（Regular=1 / Medium=1.3），填充类图标用 fill。

  // ---------------------------------------------------------- 产品图标（少量）

  // 只搬本文件真正用到的 4 个产品图标（copy/check/wrap/info）。其余 200 多个
  // ic_ds_* 属于基础图标集，由宿主 sprite 提供，不在这个 shim 的职责里。

  /// 复制图标：两个叠放的圆角方框。
  function IconCopyOutlineRegular(props) {
    var size = props.size === undefined ? 16 : props.size;
    return strokeSvg(size, props.className, ICON_REGULAR_STROKE, [
      jsx('rect', {
        vectorEffect: 'non-scaling-stroke',
        x: '1.52075', y: '4.07373', width: '10.3932', height: '10.3932', rx: '2',
        stroke: 'currentColor',
      }),
      jsx('path', {
        d: 'M11.9792 1.53296C13.36 1.53296 14.4792 2.65225 14.4792 4.03296V9.42847C14.4792 10.3756 13.9521 11.1987 13.1755 11.6228V10.3298C13.3652 10.0787 13.4792 9.7674 13.4792 9.42847V4.03296C13.4792 3.20453 12.8077 2.53296 11.9792 2.53296H6.58374C6.27966 2.53301 5.99684 2.6235 5.7605 2.77905H4.42358C4.85652 2.03463 5.66056 1.53304 6.58374 1.53296H11.9792Z',
        fill: 'currentColor',
      }),
    ]);
  }

  /// 对勾图标。
  function IconCheckOutlineRegular(props) {
    var size = props.size === undefined ? 16 : props.size;
    return strokeSvg(size, props.className, ICON_REGULAR_STROKE, [
      strokePath('M2.25 8.5L5.49732 11.7473C5.90519 12.1552 6.57263 12.1344 6.95426 11.7018L13.75 4'),
    ]);
  }

  /// 自动换行图标（填充类）。
  function IconWrapFillRegular(props) {
    var size = props.size === undefined ? 16 : props.size;
    return fillSvg(size, props.className, [
      jsx('path', { d: 'M10.9999 8C10.9999 6.89543 10.1046 6 9 6H4.5V5H9C10.6568 5 11.9999 6.34315 11.9999 8C11.9999 9.65685 10.6568 11 9 11H6.20703L6.85351 11.6465L6.14648 12.3535L4.64652 10.8536C4.45126 10.6583 4.45126 10.3417 4.64652 10.1464L6.14648 8.64648L6.85351 9.35352L6.20703 10H9C10.1046 10 10.9999 9.10457 10.9999 8Z', fill: 'currentColor' }),
      jsx('path', { d: 'M2 15H1V1H2V15Z', fill: 'currentColor' }),
      jsx('path', { d: 'M15 15H14V1H15V15Z', fill: 'currentColor' }),
    ]);
  }

  /// 不换行图标（填充类）。
  function IconNowrapFillRegular(props) {
    var size = props.size === undefined ? 16 : props.size;
    return fillSvg(size, props.className, [
      jsx('path', { d: 'M2 15H1V1H2V15Z', fill: 'currentColor' }),
      jsx('path', { d: 'M12.3535 7.64645C12.5487 7.84171 12.5487 8.15829 12.3535 8.35355L9.85352 10.8535L9.14648 10.1465L10.793 8.5H3.5V7.5H10.793L9.14648 5.85352L9.85352 5.14648L12.3535 7.64645Z', fill: 'currentColor' }),
      jsx('path', { d: 'M15 15H14V1H15V15Z', fill: 'currentColor' }),
    ]);
  }

  /// 信息图标（14px 默认）。
  function IconInfoOutlineRegular(props) {
    var size = props.size === undefined ? 14 : props.size;
    return strokeSvg(size, props.className, ICON_REGULAR_STROKE, [
      jsx('circle', { vectorEffect: 'non-scaling-stroke', cx: '8', cy: '8', r: '6.5', stroke: 'currentColor' }),
      strokePath('M8 7V11M8 4.5V5.5'),
    ]);
  }

  var ICON_REGULAR_STROKE = 1;
  var ICON_MEDIUM_STROKE = 1.3;

  /// 描边图标的外壳：viewBox 16×16、fill=none、strokeWidth 由外层给。
  function strokeSvg(size, className, strokeWidth, children, viewBox) {
    return jsx('svg', {
      width: size,
      height: size,
      className: className,
      viewBox: viewBox === undefined ? '0 0 16 16' : viewBox,
      fill: 'none',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      strokeWidth: strokeWidth,
      children: children,
    });
  }

  /// 一根 non-scaling 描边路径（原版每条 path 都带 vectorEffect）。
  function strokePath(d, extra) {
    var props = { vectorEffect: 'non-scaling-stroke', d: d, stroke: 'currentColor' };
    if (extra) for (var key in extra) if (hasOwn.call(extra, key)) props[key] = extra[key];
    return jsx('path', props);
  }

  /// 填充图标的外壳（16×16，fill=none，路径自带 fill）。
  function fillSvg(size, className, children, viewBox) {
    return jsx('svg', {
      width: size,
      height: size,
      className: className,
      viewBox: viewBox === undefined ? '0 0 16 16' : viewBox,
      fill: 'none',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      children: children,
    });
  }

  // ---------------------------------------------------------------- 权限图标

  /// 只读权限图形：盾牌 + 勾。
  function ReadOnlyArtwork(props) {
    return strokeSvg(props.size, props.className, props.strokeWidth, [
      strokePath('M5.08545 8.13775L7.18455 10.2368C7.26636 10.3187 7.4003 10.3142 7.47649 10.2271L11.5148 5.61194'),
      strokePath('M6.59624 2.14853C7.50155 1.80917 8.49914 1.80919 9.40444 2.14859L14 4V7.11961C14 11.6089 10.5565 13.5975 8.00035 14.5779C5.44423 13.5975 2 11.6089 2 7.11961V4L6.59624 2.14853Z', { strokeLinejoin: 'round' }),
    ]);
  }

  /// 工作区写权限图形：盾牌 + 文字行 + 笔。
  function WorkspaceWriteArtwork(props) {
    return strokeSvg(props.size, props.className, props.strokeWidth, [
      strokePath('M14 6.68994V4L9.40444 2.14859C8.49914 1.80919 7.50155 1.80917 6.59624 2.14853L2 4V7.11961C2 11.6089 5.44423 13.5975 8.00035 14.5779C8.404 14.4231 8.8303 14.2432 9.264 14.035', { strokeLinejoin: 'round' }),
      strokePath('M5.5 6.5H10.5M5.5 10H8.5'),
      strokePath('M10.37865 13.47795L14.23015 8.23882M12.5 13H15.5'),
    ]);
  }

  /// 完全访问权限图形：盾牌 + 感叹号。
  function FullAccessArtwork(props) {
    return strokeSvg(props.size, props.className, props.strokeWidth, [
      strokePath('M6.59624 2.14853C7.50155 1.80917 8.49914 1.80919 9.40444 2.14859L14 4V7.11961C14 11.6089 10.5565 13.5975 8.00035 14.5779C5.44423 13.5975 2 11.6089 2 7.11961V4L6.59624 2.14853Z', { strokeLinejoin: 'round' }),
      strokePath('M8 4.5V10'),
      strokePath('M8 11V12'),
    ]);
  }

  /// 自动复核权限图形：盾牌 + A。
  function AutoReviewArtwork(props) {
    return strokeSvg(props.size, props.className, props.strokeWidth, [
      strokePath('M6.59624 2.14853C7.50155 1.80917 8.49914 1.80919 9.40444 2.14859L14 4V7.11961C14 11.6089 10.5565 13.5975 8.00035 14.5779C5.44423 13.5975 2 11.6089 2 7.11961V4L6.59624 2.14853Z', { strokeLinejoin: 'round' }),
      strokePath('M5.75 10.15L8 4.95L10.25 10.15M6.5 8.5H9.5', { strokeLinecap: 'round', strokeLinejoin: 'round' }),
    ]);
  }

  function PermissionIconReadOnlyRegular(props) {
    return jsx(ReadOnlyArtwork, { size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE });
  }
  function PermissionIconReadOnlyMedium(props) {
    return jsx(ReadOnlyArtwork, { size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE });
  }
  function PermissionIconWorkspaceWriteRegular(props) {
    return jsx(WorkspaceWriteArtwork, { size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE });
  }
  function PermissionIconWorkspaceWriteMedium(props) {
    return jsx(WorkspaceWriteArtwork, { size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE });
  }
  function PermissionIconFullAccessRegular(props) {
    return jsx(FullAccessArtwork, { size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE });
  }
  function PermissionIconFullAccessMedium(props) {
    return jsx(FullAccessArtwork, { size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE });
  }
  function PermissionIconAutoReviewRegular(props) {
    return jsx(AutoReviewArtwork, { size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE });
  }
  function PermissionIconAutoReviewMedium(props) {
    return jsx(AutoReviewArtwork, { size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE });
  }

  // ------------------------------------------------- 共享几何（reference/link）

  /// 会话引用：气泡 + 两行文字。
  function ChatLinesOutlineArtwork(props) {
    var size = props.size === undefined ? 16 : props.size;
    return strokeSvg(size, props.className, props.strokeWidth, [
      strokePath('M5 6.75H11'),
      strokePath('M5 9H8'),
      strokePath('M2.37067 11.2497C1.5872 9.89252 1.32042 8.29798 1.61945 6.7597C1.91847 5.22141 2.76317 3.84293 3.99801 2.87809C5.23285 1.91325 6.7747 1.427 8.33964 1.50888C9.90458 1.59076 11.3873 2.23526 12.5147 3.32369C13.6422 4.41232 14.3384 5.8717 14.4751 7.43304C14.6118 8.99438 14.1797 10.5525 13.2585 11.8205C12.3372 13.0885 10.9889 13.9809 9.4617 14.3334C8.18666 14.6277 6.8587 14.529 5.64964 14.0601C5.17095 13.8745 4.76937 13.4929 4.26509 13.3963C3.67389 13.2832 2.95232 13.5595 2.0377 14.3334'),
    ]);
  }

  /// 链接：地球。
  function GlobeOutlineArtwork(props) {
    var size = props.size === undefined ? 14 : props.size;
    return strokeSvg(size, props.className, props.strokeWidth, [
      strokePath('M7.99986 14.0887C11.3626 14.0887 14.0886 11.3627 14.0886 7.99998C14.0886 4.63727 11.3626 1.91125 7.99986 1.91125C4.63715 1.91125 1.91113 4.63727 1.91113 7.99998C1.91113 11.3627 4.63715 14.0887 7.99986 14.0887Z'),
      strokePath('M2.34619 8H13.6538', { strokeLinecap: 'square' }),
      strokePath('M7.99976 14.0889C9.23509 14.0889 10.1743 11.3629 10.1743 8.00006C10.1743 4.63739 9.23509 1.91138 7.99976 1.91138'),
      strokePath('M7.99973 14.0889C6.76445 14.0889 5.8252 11.3629 5.8252 8.00006C5.8252 4.63739 6.76445 1.91138 7.99973 1.91138'),
    ]);
  }

  /// 代码链接：尖括号 + 斜杠。
  function CodeBracketsArtwork(props) {
    var size = props.size === undefined ? 14 : props.size;
    return strokeSvg(size, props.className, props.strokeWidth, [
      strokePath('M4.67398 4.25061L1.36094 7.86484C1.29085 7.9413 1.29085 8.05866 1.36094 8.13513L4.67398 11.7494'),
      strokePath('M11.3262 4.25061L14.6392 7.86484C14.7093 7.9413 14.7093 8.05866 14.6392 8.13513L11.3262 11.7494'),
      strokePath('M9.56222 3.62573L6.43774 12.3743'),
    ]);
  }

  /// 文档引用：带文字行的页面。
  function BrowseOutlineArtwork(props) {
    var size = props.size === undefined ? 16 : props.size;
    return strokeSvg(size, props.className, props.strokeWidth, [
      strokePath('M4.9375 5.90295H11.0625'),
      strokePath('M4.9375 9.02991H8.27841'),
      jsx('path', {
        d: 'M12.5 1.32617C13.3039 1.32617 14 1.95171 14 2.77637V13.2246C13.9996 14.0489 13.3036 14.6738 12.5 14.6738H3.5C2.69637 14.6738 2.00042 14.0489 2 13.2246V2.77637C2 1.95171 2.69613 1.32617 3.5 1.32617H12.5ZM3.5 2.32617C3.1993 2.32617 3 2.55186 3 2.77637V13.2246C3.00044 13.4489 3.19963 13.6738 3.5 13.6738H12.5C12.8004 13.6738 12.9996 13.4489 13 13.2246V2.77637C13 2.55186 12.8007 2.32617 12.5 2.32617H3.5Z',
        fill: 'currentColor',
      }),
    ]);
  }

  /// 关闭的文件夹。
  function FolderCloseArtwork(props) {
    var size = props.size === undefined ? 16 : props.size;
    return strokeSvg(size, props.className, props.strokeWidth, [
      strokePath('M1.50439 3.11059C1.50439 2.55831 1.95211 2.1106 2.50439 2.1106H5.43389C5.67773 2.1106 5.91318 2.19969 6.09593 2.36113L7.71649 3.79265C7.89924 3.95409 8.1347 4.04319 8.3785 4.04319H13.4958C14.0481 4.04319 14.4958 4.4909 14.4958 5.04319V12.8894C14.4958 13.4417 14.0481 13.8894 13.4958 13.8894H2.50439C1.95211 13.8894 1.50439 13.4417 1.50439 12.8894V4.04319V3.11059Z'),
      strokePath('M3.63501 7.66614H12.3647'),
    ]);
  }

  // ------------------------------------------------------- 引用 / 链接图标

  /**
   * 一个内联引用图标的图形入口（原版 ReferenceIconArtwork）。
   * @param props.kind 'session' | 'file' | 'folder'
   */
  function ReferenceIconArtwork(props) {
    var size = props.size === undefined ? 16 : props.size;
    var weighted = { size: size, className: props.className, strokeWidth: props.strokeWidth };
    if (props.kind === 'session') return jsx(ChatLinesOutlineArtwork, weighted);
    if (props.kind === 'folder') return jsx(FolderCloseArtwork, weighted);
    return jsx(BrowseOutlineArtwork, weighted);
  }

  /// 常规（1px）引用图标。
  function ReferenceIconRegular(props) {
    return jsx(ReferenceIconArtwork, {
      kind: props.kind, size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE,
    });
  }

  /// 中粗（1.3px）引用图标。
  function ReferenceIconMedium(props) {
    return jsx(ReferenceIconArtwork, {
      kind: props.kind, size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE,
    });
  }

  /// 站点品牌 mark（simple-icons 的 24 单位框，内缩 2 单位留边距）。
  /// 原版导出名是 siteGlyph；SiteGlyph 是给按组件名调用方的别名。
  function siteGlyph(props) {
    if (props.href === undefined || props.href === null) return undefined;
    var url = safeHttpUrl(props.href);
    if (url === undefined) return undefined;
    var host = url.hostname.toLowerCase();
    var match;
    var matched = 0;
    for (var suffix in SITE_HOST_PATHS) {
      if (!hasOwn.call(SITE_HOST_PATHS, suffix)) continue;
      if (host !== suffix && host.slice(-(suffix.length + 1)) !== '.' + suffix) continue;
      if (suffix.length > matched) { match = SITE_HOST_PATHS[suffix]; matched = suffix.length; }
    }
    if (match === undefined) return undefined;
    return jsx('svg', {
      width: props.size,
      height: props.size,
      className: props.className,
      viewBox: '-2 -2 28 28',
      fill: 'none',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      children: jsx('path', { d: match, fill: 'currentColor' }),
    });
  }

  /// 解析绝对 http(s) URL；失败返回 undefined（绝对不用 try/catch 之外的兜底）。
  function safeHttpUrl(href) {
    if (typeof href !== 'string') return undefined;
    var match = /^(https?):\/\/([^/?#]+)([^#]*)/i.exec(href);
    if (match === null) return undefined;
    // QuickJS 有 URL，但宿主的 URL 实现不一定齐全；这里只用正则取 hostname。
    var host = match[2];
    var at = host.lastIndexOf('@');
    if (at >= 0) host = host.slice(at + 1);
    var colon = host.lastIndexOf(':');
    if (colon >= 0) host = host.slice(0, colon);
    return { protocol: match[1].toLowerCase() + ':', hostname: host, href: href };
  }

  /// 图片链接图形：相框 + 山 + 圆点。
  function PhotoGlyph(props) {
    return strokeSvg(props.size === undefined ? 14 : props.size, props.className, props.strokeWidth, [
      strokePath('M12.4326 2.38086H3.56763C2.46306 2.38086 1.56763 3.27629 1.56763 4.38086V11.6192C1.56763 12.7237 2.46306 13.6192 3.56763 13.6192H12.4326C13.5372 13.6192 14.4326 12.7237 14.4326 11.6192V4.38086C14.4326 3.27629 13.5372 2.38086 12.4326 2.38086Z'),
      strokePath('M10.536 7.03286C11.1948 7.03286 11.7288 6.49884 11.7288 5.8401C11.7288 5.18136 11.1948 4.64734 10.536 4.64734C9.87728 4.64734 9.34326 5.18136 9.34326 5.8401C9.34326 6.49884 9.87728 7.03286 10.536 7.03286Z'),
      strokePath('M1.5979 9.28409L4.17738 7.37514C4.57462 7.08117 5.12701 7.12145 5.47741 7.46992L8.3322 10.309C8.6572 10.6323 9.1605 10.6931 9.5532 10.4566L10.8859 9.65399C11.2531 9.43289 11.7205 9.47039 12.0477 9.74729L14.2823 11.6379'),
    ]);
  }

  /// 文档链接图形：带折角与两行文字的页面。
  function PaperDocGlyph(props) {
    return strokeSvg(props.size === undefined ? 14 : props.size, props.className, props.strokeWidth, [
      strokePath('M3.51919 14.5069H12.4807C13.0679 14.5069 13.5438 14.031 13.5438 13.4438V5.97499C13.5438 5.68818 13.428 5.41352 13.2226 5.21341L9.71251 1.79459C9.51402 1.60124 9.24781 1.49304 8.97075 1.49304H3.51919C2.93204 1.49304 2.45605 1.96902 2.45605 2.55618V13.4438C2.45605 14.031 2.93203 14.5069 3.51919 14.5069Z'),
      strokePath('M8.90454 1.6095V4.87091C8.90454 5.45806 9.38051 5.93405 9.96768 5.93405H13.4953'),
      strokePath('M4.31152 8.7561H7.83046'),
      strokePath('M4.31152 11.3651H9.36598'),
    ]);
  }

  /// 其它链接图形：只有折角的空白页。
  function PaperGlyph(props) {
    return strokeSvg(props.size === undefined ? 14 : props.size, props.className, props.strokeWidth, [
      strokePath('M3.75275 14.271H12.2473C12.7749 14.271 13.2027 13.8433 13.2027 13.3156V5.91732C13.2027 5.65958 13.0985 5.41276 12.9139 5.23293L9.59477 2.00011C9.4164 1.82636 9.17717 1.72913 8.9282 1.72913H3.75275C3.22511 1.72913 2.79736 2.15686 2.79736 2.68451V13.3156C2.79736 13.8433 3.22511 14.271 3.75275 14.271Z'),
      strokePath('M8.84888 1.83838V4.94133C8.84888 5.46896 9.2766 5.89671 9.80426 5.89671H13.157'),
    ]);
  }

  /**
   * 一个可点链接的分类图标（原版 LinkIconArtwork）。
   * @param props.kind 'url' | 'folder' | 'code' | 'image' | 'document' | 'other'
   * @param props.href url 类时可解析出站点 mark
   */
  function LinkIconArtwork(props) {
    var size = props.size === undefined ? 14 : props.size;
    var weighted = { size: size, className: props.className, strokeWidth: props.strokeWidth };
    switch (props.kind) {
      case 'url': {
        var mark = siteGlyph({ href: props.href, size: size, className: props.className });
        return mark === undefined ? jsx(GlobeOutlineArtwork, weighted) : mark;
      }
      case 'folder': return jsx(FolderCloseArtwork, weighted);
      case 'code': return jsx(CodeBracketsArtwork, weighted);
      case 'image': return jsx(PhotoGlyph, weighted);
      case 'document': return jsx(PaperDocGlyph, weighted);
      default: return jsx(PaperGlyph, weighted);
    }
  }

  /// 常规（1px）链接图标。
  function LinkIconRegular(props) {
    return jsx(LinkIconArtwork, {
      kind: props.kind, href: props.href, size: props.size, className: props.className, strokeWidth: ICON_REGULAR_STROKE,
    });
  }

  /// 中粗（1.3px）链接图标。
  function LinkIconMedium(props) {
    return jsx(LinkIconArtwork, {
      kind: props.kind, href: props.href, size: props.size, className: props.className, strokeWidth: ICON_MEDIUM_STROKE,
    });
  }

  // ==========================================================================
  // FileTypeIcon / CodeFileIcon / classifyFileType / fileExtension
  // ==========================================================================
  //
  // code-file-types.ts 的两张表（文件名 / 扩展名）逐条照抄；传统 28px 图形也
  // 照抄 path。**退化**：CodeFileIcon 的 48 类全彩内嵌 art（57 KB）没有搬过来，
  // 统一用「文件底 + 类型配色」的占位图形，类名仍然带 code 前缀。

  var FILE_TYPE_CSS = localCss('FileTypeIcon', [
    'icon', 'code', 'excel', 'folder', 'html', 'image', 'markdown', 'other', 'pdf',
    'ppt', 'video', 'word',
  ]);

  var CODE_FILE_TYPES = [
    'angular', 'c', 'clojure', 'cmake', 'cpp', 'csharp', 'css', 'dart', 'docker', 'elixir',
    'env', 'erlang', 'flutter', 'git', 'go', 'graphql', 'haskell', 'ini', 'java', 'javascript',
    'json', 'kotlin', 'lua', 'makefile', 'node', 'objective-c', 'perl', 'php', 'powershell',
    'protobuf', 'python', 'r', 'react', 'ruby', 'rust', 'scala', 'shell', 'solidity', 'sql',
    'svelte', 'swift', 'toml', 'typescript', 'vue', 'wasm', 'xml', 'yaml', 'zig',
  ];

  var CODE_FILE_TYPE_SET = {};
  for (var ct = 0; ct < CODE_FILE_TYPES.length; ct++) CODE_FILE_TYPE_SET[CODE_FILE_TYPES[ct]] = true;

  /// 精确文件名 -> 代码类型。
  var FILE_NAME_TYPES = {
    '.bash_profile': 'shell', '.bashrc': 'shell', '.env': 'env', '.gitattributes': 'git',
    '.gitconfig': 'git', '.gitignore': 'git', '.gitmodules': 'git', '.mailmap': 'git',
    '.profile': 'shell', '.zprofile': 'shell', '.zshrc': 'shell', 'bsdmakefile': 'makefile',
    'cmakelists.txt': 'cmake', 'commit_editmsg': 'git', 'compose.yaml': 'docker',
    'compose.yml': 'docker', 'docker-compose.yaml': 'docker', 'docker-compose.yml': 'docker',
    'dockerfile': 'docker', 'gemfile': 'ruby', 'gnumakefile': 'makefile', 'guardfile': 'ruby',
    'makefile': 'makefile', 'npm-shrinkwrap.json': 'node', 'package-lock.json': 'node',
    'package.json': 'node', 'podfile': 'ruby', 'rakefile': 'ruby',
  };

  /// 文件名前缀 -> 代码类型。
  var FILE_NAME_PREFIX_TYPES = [['dockerfile.', 'docker'], ['.env.', 'env']];

  /// 文件名后缀 -> 代码类型（比扩展名更具体）。
  var FILE_NAME_SUFFIX_TYPES = [
    ['.component.ts', 'angular'], ['.component.html', 'angular'], ['.directive.ts', 'angular'],
    ['.service.ts', 'angular'], ['.module.ts', 'angular'], ['.pipe.ts', 'angular'],
    ['.guard.ts', 'angular'], ['.interceptor.ts', 'angular'], ['.dockerfile', 'docker'],
  ];

  /// 扩展名 -> 代码类型。
  var CODE_EXTENSION_TYPES = {
    bash: 'shell', c: 'c', 'c++': 'cpp', cc: 'cpp', cfg: 'ini', cjs: 'javascript', clj: 'clojure',
    cljc: 'clojure', cljs: 'clojure', cmake: 'cmake', cpp: 'cpp', cs: 'csharp', csh: 'shell',
    css: 'css', csx: 'csharp', cts: 'typescript', cxx: 'cpp', dart: 'dart', dtd: 'xml',
    edn: 'clojure', env: 'env', erl: 'erlang', es6: 'javascript', escript: 'erlang', ex: 'elixir',
    exs: 'elixir', fish: 'shell', gemspec: 'ruby', go: 'go', gql: 'graphql', graphql: 'graphql',
    h: 'c', 'h++': 'cpp', hh: 'cpp', hpp: 'cpp', hrl: 'erlang', hs: 'haskell', hxx: 'cpp',
    ini: 'ini', ipp: 'cpp', java: 'java', js: 'javascript', json: 'json', json5: 'json',
    jsonc: 'json', jsx: 'react', ksh: 'shell', kt: 'kotlin', kts: 'kotlin', lhs: 'haskell',
    lua: 'lua', m: 'objective-c', mak: 'makefile', mjs: 'javascript', mk: 'makefile',
    mm: 'objective-c', mts: 'typescript', node: 'node', pch: 'objective-c', php: 'php',
    php3: 'php', php4: 'php', php5: 'php', phps: 'php', phtml: 'php', pl: 'perl', plist: 'xml',
    pm: 'perl', pod: 'perl', proto: 'protobuf', ps1: 'powershell', psd1: 'powershell',
    psm1: 'powershell', py: 'python', pyi: 'python', pyw: 'python', pyx: 'python', r: 'r',
    rake: 'ruby', rb: 'ruby', rmd: 'r', rs: 'rust', sc: 'scala', scala: 'scala', sh: 'shell',
    sol: 'solidity', sql: 'sql', svelte: 'svelte', swift: 'swift', t: 'perl', tcsh: 'shell',
    toml: 'toml', tpp: 'cpp', ts: 'typescript', tsx: 'react', vue: 'vue', wasm: 'wasm',
    wast: 'wasm', wat: 'wasm', xml: 'xml', xsd: 'xml', xsl: 'xml', xslt: 'xml', yaml: 'yaml',
    yml: 'yaml', zig: 'zig', zsh: 'shell',
  };

  /// 链接图标沿用「代码」分类的扩展名集合（原版 LINK_CODE_EXTENSIONS）。
  var LINK_CODE_EXTENSIONS = {};
  var LINK_CODE_LIST = [
    'ts', 'tsx', 'js', 'jsx', 'mjs', 'cjs', 'cts', 'mts', 'css', 'scss', 'sass', 'less', 'html',
    'htm', 'vue', 'svelte', 'astro', 'json', 'jsonc', 'json5', 'yaml', 'yml', 'toml', 'xml',
    'ini', 'env', 'sh', 'bash', 'zsh', 'fish', 'ps1', 'bat', 'cmd', 'py', 'pyi', 'rb', 'rs',
    'go', 'java', 'kt', 'kts', 'c', 'cc', 'cpp', 'cxx', 'h', 'hh', 'hpp', 'cs', 'php', 'swift',
    'sql', 'proto', 'graphql', 'gql', 'lua', 'r', 'pl', 'scala', 'clj', 'cljs', 'ex', 'exs',
    'erl', 'hs', 'dart',
  ];
  for (var lc = 0; lc < LINK_CODE_LIST.length; lc++) LINK_CODE_EXTENSIONS[LINK_CODE_LIST[lc]] = true;

  /// 传统（非代码）分类的扩展名。
  var TRADITIONAL_EXTENSION_TYPES = {
    scss: 'code', sass: 'code', less: 'code', vue: 'code', svelte: 'code', astro: 'code',
    bat: 'code', cmd: 'code', csv: 'excel', tsv: 'excel', html: 'html', htm: 'html',
    png: 'image', jpg: 'image', jpeg: 'image', gif: 'image', svg: 'image', webp: 'image',
    avif: 'image', bmp: 'image', ico: 'image', tif: 'image', tiff: 'image', heic: 'image',
    heif: 'image', md: 'markdown', mdx: 'markdown', markdown: 'markdown', pdf: 'pdf',
    ppt: 'ppt', pptx: 'ppt', key: 'ppt', mp4: 'video', mov: 'video', m4v: 'video',
    webm: 'video', mkv: 'video', avi: 'video', mpg: 'video', mpeg: 'video', doc: 'word',
    docx: 'word', rtf: 'word', odt: 'word', pages: 'word', xls: 'excel', xlsx: 'excel',
    xlsm: 'excel', xlsb: 'excel', xlt: 'excel', xltx: 'excel', xltm: 'excel', ods: 'excel',
    ots: 'excel', fods: 'excel', numbers: 'excel',
  };

  /// 无扩展名的约定文件名 -> 传统分类。
  var TRADITIONAL_NAME_TYPES = { changelog: 'markdown', contributing: 'markdown', readme: 'markdown' };

  /// 路径的 basename（两种分隔符都认）。
  function fileBasename(path) {
    return path.slice(Math.max(path.lastIndexOf('/'), path.lastIndexOf('\\')) + 1);
  }

  /**
   * 取路径最后一个后缀（不含点），保留大小写；没有点返回空串。
   * @param path 文件路径或文件名（两种分隔符）。
   */
  function fileExtension(path) {
    var name = fileBasename(path);
    var dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.slice(dot + 1);
  }

  /// 是否为 48 类全彩代码类型之一。
  function isCodeFileType(type) {
    return typeof type === 'string' && CODE_FILE_TYPE_SET[type] === true;
  }

  /// 扩展名是否归属「代码」链接分类（大小写不敏感）。
  function isLinkCodeExtension(extension) {
    return LINK_CODE_EXTENSIONS[String(extension).toLowerCase()] === true;
  }

  /**
   * 按原版优先级解析代码文件类型：精确名 -> 前缀 -> 后缀 -> 扩展名。
   * @param name 小写 basename。
   * @param extension 小写扩展名（不含点）。
   * @param context 可选的项目文件快照（用于 Flutter 判定）。
   * @returns 代码类型，或 null（传统分类接管）。
   */
  function classifyCodeFileType(name, extension, context) {
    if (hasOwn.call(FILE_NAME_TYPES, name)) return FILE_NAME_TYPES[name];
    for (var p = 0; p < FILE_NAME_PREFIX_TYPES.length; p++) {
      if (name.indexOf(FILE_NAME_PREFIX_TYPES[p][0]) === 0) return FILE_NAME_PREFIX_TYPES[p][1];
    }
    for (var s = 0; s < FILE_NAME_SUFFIX_TYPES.length; s++) {
      var suffix = FILE_NAME_SUFFIX_TYPES[s][0];
      if (name.length >= suffix.length && name.slice(-suffix.length) === suffix) return FILE_NAME_SUFFIX_TYPES[s][1];
    }
    if (extension === 'dart' && context !== undefined && context !== null && context.files) {
      var files = context.files;
      for (var path in files) {
        if (!hasOwn.call(files, path)) continue;
        if (fileBasename(path).toLowerCase() !== 'pubspec.yaml') continue;
        var content = files[path];
        if (typeof content === 'string' && content.indexOf('flutter:') >= 0) return 'flutter';
        break;
      }
    }
    return hasOwn.call(CODE_EXTENSION_TYPES, extension) ? CODE_EXTENSION_TYPES[extension] : null;
  }

  /**
   * 解析文件路径的展示分类（原版 classifyFileType）。
   * @param path 文件路径或文件名。
   * @param context 可选项目文件快照。
   */
  function classifyFileType(path, context) {
    var name = fileBasename(path).toLowerCase();
    var extension = fileExtension(name).toLowerCase();
    var code = classifyCodeFileType(name, extension, context);
    if (code !== null) return code;
    if (hasOwn.call(TRADITIONAL_NAME_TYPES, name)) return TRADITIONAL_NAME_TYPES[name];
    if (hasOwn.call(TRADITIONAL_EXTENSION_TYPES, extension)) return TRADITIONAL_EXTENSION_TYPES[extension];
    return 'other';
  }

  /**
   * 从文件路径推导链接图标分类（原版 classifyLinkPath）。
   * @param path 生产工具给出的路径（任一种分隔符）。
   */
  function classifyLinkPath(path) {
    var type = classifyFileType(path);
    var extension = fileExtension(path);
    if (isCodeFileType(type)) return isLinkCodeExtension(extension) ? 'code' : 'other';
    if (extension === '') return 'other';
    if (type === 'code' || type === 'html') return 'code';
    if (type === 'image') return 'image';
    if (type === 'excel' || type === 'pdf' || type === 'ppt' || type === 'word') return 'document';
    return 'other';
  }

  // 传统文件图形的公共几何。
  var FILE_BODY = 'M8.48924 28H19.5108C21.6479 28 22.7165 28 23.5594 27.6509C24.6833 27.1853 25.5762 26.2924 26.0417 25.1685C26.3909 24.3256 26.3909 23.257 26.3909 21.1199V8.79443C26.3909 8.32877 26.3909 8.09593 26.3471 7.87507C26.2887 7.58058 26.173 7.30042 26.0067 7.05048C25.882 6.86303 25.7177 6.69799 25.3893 6.36792L20.0611 1.01354C19.7304 0.681235 19.5651 0.515081 19.3769 0.38885C19.126 0.220541 18.8443 0.103463 18.5481 0.0443412C18.3259 0 18.0915 0 17.6226 0H8.48924C6.35209 0 5.28351 0 4.4406 0.349145C3.31672 0.814671 2.4238 1.70759 1.95828 2.83147C1.60913 3.67438 1.60913 4.74296 1.60913 6.88011V21.1199C1.60913 23.257 1.60913 24.3256 1.95828 25.1685C2.4238 26.2924 3.31672 27.1853 4.4406 27.6509C5.28351 28 6.35209 28 8.48924 28Z';
  var FILE_FOLD = 'M26.3909 7.37445L19.0525 0V3.77445C19.0525 4.89271 19.0525 5.45184 19.2352 5.89289C19.4788 6.48096 19.946 6.94818 20.5341 7.19176C20.9751 7.37445 21.5342 7.37445 22.6525 7.37445H26.3909Z';
  var FILE_MARK_TRANSFORM = 'translate(14 16) scale(1.12) translate(-14 -16)';
  var LARGE_FILE_MARK_TRANSFORM = 'translate(14 16) scale(1.22) translate(-14 -16)';
  var FOLDER_MARK_TRANSFORM = 'translate(14 13.0693) scale(1.12) translate(-14 -13.0693)';

  /// 文件底图形（28×28）：主体 + 折角 + 可选内部标记。
  function FileGlyph(props) {
    var children = [
      jsx('path', { d: FILE_BODY, fill: 'currentColor' }),
      props.muted === true
        ? jsx('path', { d: FILE_FOLD, fill: 'var(--dsw-static-neutral-400)' })
        : jsx('path', { d: FILE_FOLD, fill: 'var(--dsw-static-neutral-00)', fillOpacity: '.7' }),
    ];
    if (props.children !== undefined && props.children !== null) {
      children.push(jsx('g', {
        color: 'var(--dsw-static-neutral-00)',
        'data-file-type-mark': '',
        transform: props.markTransform,
        children: props.children,
      }));
    }
    return jsx('svg', {
      width: props.size,
      height: props.size,
      className: props.className,
      viewBox: '0 0 28 28',
      fill: 'none',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      children: children,
    });
  }

  /// 文件夹图形（28×28）。
  function FolderGlyph(props) {
    return jsx('svg', {
      width: props.size,
      height: props.size,
      className: props.className,
      viewBox: '0 0 28 28',
      fill: 'none',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      children: [
        jsx('path', {
          d: 'M2.80078 10.2112C2.80078 9.52802 2.80078 9.18642 2.85314 8.866C2.98648 8.05 3.36942 7.29538 3.94925 6.70595C4.17694 6.4745 4.45264 6.2728 5.00404 5.86939C5.29197 5.65874 5.43594 5.55342 5.58711 5.46632C5.97089 5.24521 6.39638 5.10618 6.83667 5.05803C7.01011 5.03906 7.18849 5.03906 7.54524 5.03906H11.6543C12.4669 5.03906 12.8732 5.03906 13.2599 5.13697C13.3882 5.16945 13.5143 5.20986 13.6375 5.25795C14.0091 5.40294 14.3398 5.63902 15.0012 6.1112L16.2632 7.01224C16.5526 7.21881 16.6972 7.3221 16.8598 7.38553C16.9137 7.40657 16.9689 7.42425 17.025 7.43846C17.1942 7.4813 17.372 7.4813 17.7275 7.4813H19.8008C22.0506 7.4813 23.1755 7.4813 23.9641 8.05425C24.2188 8.23928 24.4428 8.46326 24.6278 8.71794C25.2008 9.50654 25.2008 10.6315 25.2008 12.8813V18.7283C25.2008 20.9781 25.2008 22.1031 24.6278 22.8917C24.4428 23.1463 24.2188 23.3703 23.9641 23.5554C23.1755 24.1283 22.0506 24.1283 19.8008 24.1283H8.20077C5.95094 24.1283 4.82602 24.1283 4.03743 23.5554C3.78274 23.3703 3.55877 23.1463 3.37373 22.8917C2.80078 22.1031 2.80078 20.9781 2.80078 18.7283V10.2112Z',
          fill: 'currentColor',
        }),
        jsx('g', {
          color: 'var(--dsw-static-neutral-00)',
          'data-file-type-mark': '',
          transform: FOLDER_MARK_TRANSFORM,
          children: jsx('path', { d: 'M6.31445 13.0693H21.6893', stroke: 'currentColor', strokeWidth: 2.38 }),
        }),
      ],
    });
  }

  /// 表格图形：文件底 + 网格。
  function SpreadsheetGlyph(props) {
    return jsx(FileGlyph, {
      size: props.size,
      className: props.className,
      children: jsx('path', {
        d: 'M14 11.5H11.4C10.5599 11.5 10.1399 11.5 9.81901 11.6635C9.53677 11.8073 9.3073 12.0368 9.16349 12.319C9 12.6399 9 13.0599 9 13.9V16.5M14 11.5H16.6C17.4401 11.5 17.8601 11.5 18.181 11.6635C18.4632 11.8073 18.6927 12.0368 18.8365 12.319C19 12.6399 19 13.0599 19 13.9V16.5M14 11.5V21.5M14 21.5H16.6C17.4401 21.5 17.8601 21.5 18.181 21.3365C18.4632 21.1927 18.6927 20.9632 18.8365 20.681C19 20.3601 19 19.9401 19 19.1V16.5M14 21.5H11.4C10.5599 21.5 10.1399 21.5 9.81901 21.3365C9.53677 21.1927 9.3073 20.9632 9.16349 20.681C9 20.3601 9 19.9401 9 19.1V16.5M19 16.5H9',
        stroke: 'currentColor',
        strokeWidth: '1.2',
      }),
    });
  }

  /// 传统分类图形分派（原版 glyph 函数）。
  function traditionalGlyph(type, size, className) {
    switch (type) {
      case 'code':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          children: [
            jsx('path', { d: 'M10.0053 13.126L7.0236 16.3788C6.96052 16.4476 6.96052 16.5532 7.0236 16.622L10.0053 19.8748', stroke: 'currentColor', strokeWidth: '1.35' }),
            jsx('path', { d: 'M17.9941 13.126L20.9759 16.3788C21.039 16.4476 21.039 16.5532 20.9759 16.622L17.9941 19.8748', stroke: 'currentColor', strokeWidth: '1.35' }),
            jsx('path', { d: 'M15.2652 12.957L12.7344 20.0433', stroke: 'currentColor', strokeWidth: '1.35' }),
          ],
        });
      case 'excel': return jsx(SpreadsheetGlyph, { size: size, className: className });
      case 'folder': return jsx(FolderGlyph, { size: size, className: className });
      case 'html':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: FILE_MARK_TRANSFORM,
          children: jsx('path', {
            fillRule: 'evenodd',
            clipRule: 'evenodd',
            d: 'M13.9994 9.68298C17.212 9.68298 19.8167 12.2872 19.8168 15.4997C19.8168 18.7123 17.2121 21.3171 13.9994 21.3171C10.7869 21.3169 8.18274 18.7122 8.18274 15.4997C8.1829 12.2873 10.787 9.68315 13.9994 9.68298ZM9.26213 16.0247C9.47025 17.9241 10.7936 19.4876 12.5639 20.0463C12.42 19.7977 12.2952 19.5152 12.1879 19.2116C11.885 18.3541 11.693 17.2434 11.6424 16.0247H9.26213ZM16.3565 16.0247C16.3059 17.2434 16.1145 18.3542 15.8116 19.2116C15.7044 19.5151 15.5788 19.7971 15.435 20.0456C17.2054 19.487 18.5293 17.9242 18.7374 16.0247H16.3565ZM12.6938 16.0247C12.7439 17.1459 12.9212 18.1334 13.1784 18.8616C13.332 19.2962 13.503 19.61 13.6686 19.805C13.834 19.9996 13.9473 20.0256 13.9994 20.0258C14.0514 20.0258 14.1651 20.0002 14.331 19.805C14.4966 19.61 14.6676 19.2962 14.8211 18.8616C15.0784 18.1334 15.2557 17.1459 15.3058 16.0247H12.6938ZM13.9994 10.733C13.9473 10.7331 13.834 10.7598 13.6686 10.9545C13.503 11.1494 13.3319 11.4633 13.1784 11.8978C12.903 12.6777 12.7188 13.7545 12.6849 14.9747H15.3147C15.2808 13.7545 15.0966 12.6777 14.8211 11.8978C14.6676 11.4633 14.4965 11.1494 14.331 10.9545C14.1651 10.7593 14.0514 10.733 13.9994 10.733ZM15.5888 11.0051C15.6701 11.1756 15.7444 11.3576 15.8116 11.5478C16.1343 12.4613 16.3308 13.6619 16.3647 14.9747H18.7374C18.5352 13.1307 17.2817 11.6036 15.5888 11.0051ZM12.4101 11.0051C10.7174 11.6037 9.46428 13.1308 9.26213 14.9747H11.6349C11.6688 13.6619 11.8652 12.4613 12.1879 11.5478C12.2551 11.3577 12.3288 11.1756 12.4101 11.0051Z',
            fill: 'currentColor',
          }),
        });
      case 'image':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: FILE_MARK_TRANSFORM,
          children: [
            jsx('path', { d: 'M10.4212 15.9204C10.5756 15.6558 10.9579 15.6558 11.1123 15.9204L13.6493 20.2696C13.8048 20.5362 13.6125 20.8711 13.3037 20.8711H8.22974C7.92102 20.8711 7.72868 20.5362 7.88423 20.2696L10.4212 15.9204Z', fill: 'currentColor' }),
            jsx('path', { d: 'M15.4981 13.186C15.6505 12.9117 16.0451 12.9117 16.1975 13.186L20.1368 20.2769C20.2849 20.5435 20.0922 20.8711 19.7872 20.8711H11.9084C11.6034 20.8711 11.4107 20.5435 11.5588 20.2769L15.4981 13.186Z', fill: 'currentColor' }),
            jsx('path', { d: 'M11.8603 11.3997C11.8603 12.286 11.1418 13.0045 10.2555 13.0045C9.36924 13.0045 8.65076 12.286 8.65076 11.3997C8.65076 10.5134 9.36924 9.79492 10.2555 9.79492C11.1418 9.79492 11.8603 10.5134 11.8603 11.3997Z', fill: 'currentColor' }),
          ],
        });
      case 'markdown':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: LARGE_FILE_MARK_TRANSFORM,
          children: jsx('path', {
            d: 'M8.7588 19.5V14.6H9.8998L11.9298 17.932H11.3278L13.3018 14.6H14.4428L14.4568 19.5H13.1828L13.1688 16.539H13.3858L11.9088 19.017H11.2928L9.7738 16.539H10.0398V19.5H8.7588ZM15.4375 19.5V14.6H17.7545C18.2958 14.6 18.7718 14.7003 19.1825 14.901C19.5932 15.1017 19.9128 15.384 20.1415 15.748C20.3748 16.112 20.4915 16.546 20.4915 17.05C20.4915 17.5493 20.3748 17.9833 20.1415 18.352C19.9128 18.716 19.5932 18.9983 19.1825 19.199C18.7718 19.3997 18.2958 19.5 17.7545 19.5H15.4375ZM16.8235 18.394H17.6985C17.9785 18.394 18.2212 18.3427 18.4265 18.24C18.6365 18.1327 18.7998 17.9787 18.9165 17.778C19.0332 17.5727 19.0915 17.33 19.0915 17.05C19.0915 16.7653 19.0332 16.5227 18.9165 16.322C18.7998 16.1213 18.6365 15.9697 18.4265 15.867C18.2212 15.7597 17.9785 15.706 17.6985 15.706H16.8235V18.394Z',
            fill: 'currentColor',
          }),
        });
      case 'other': return jsx(FileGlyph, { size: size, className: className, muted: true });
      case 'pdf':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: LARGE_FILE_MARK_TRANSFORM,
          children: jsx('path', {
            d: 'M6.80616 19.5V14.6H9.04616C9.49416 14.6 9.87916 14.6723 10.2012 14.817C10.5278 14.9617 10.7798 15.1717 10.9572 15.447C11.1345 15.7177 11.2232 16.0397 11.2232 16.413C11.2232 16.7817 11.1345 17.1013 10.9572 17.372C10.7798 17.6427 10.5278 17.8527 10.2012 18.002C9.87916 18.1467 9.49416 18.219 9.04616 18.219H7.57616L8.19216 17.617V19.5H6.80616ZM8.19216 17.764L7.57616 17.127H8.96216C9.2515 17.127 9.46616 17.064 9.60616 16.938C9.75083 16.812 9.82316 16.637 9.82316 16.413C9.82316 16.1843 9.75083 16.007 9.60616 15.881C9.46616 15.755 9.2515 15.692 8.96216 15.692H7.57616L8.19216 15.055V17.764ZM11.8989 19.5V14.6H14.2159C14.7573 14.6 15.2333 14.7003 15.6439 14.901C16.0546 15.1017 16.3743 15.384 16.6029 15.748C16.8363 16.112 16.9529 16.546 16.9529 17.05C16.9529 17.5493 16.8363 17.9833 16.6029 18.352C16.3743 18.716 16.0546 18.9983 15.6439 19.199C15.2333 19.3997 14.7573 19.5 14.2159 19.5H11.8989ZM13.2849 18.394H14.1599C14.4399 18.394 14.6826 18.3427 14.8879 18.24C15.0979 18.1327 15.2613 17.9787 15.3779 17.778C15.4946 17.5727 15.5529 17.33 15.5529 17.05C15.5529 16.7653 15.4946 16.5227 15.3779 16.322C15.2613 16.1213 15.0979 15.9697 14.8879 15.867C14.6826 15.7597 14.4399 15.706 14.1599 15.706H13.2849V18.394ZM17.6821 19.5V14.6H21.5251V15.671H19.0681V19.5H17.6821ZM18.9701 17.82V16.749H21.2311V17.82H18.9701Z',
            fill: 'currentColor',
          }),
        });
      case 'ppt':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: LARGE_FILE_MARK_TRANSFORM,
          children: jsx('path', {
            d: 'M11.0132 20.5V13.5H14.2132C14.8532 13.5 15.4032 13.6033 15.8632 13.81C16.3299 14.0167 16.6899 14.3167 16.9432 14.71C17.1966 15.0967 17.3232 15.5567 17.3232 16.09C17.3232 16.6167 17.1966 17.0733 16.9432 17.46C16.6899 17.8467 16.3299 18.1467 15.8632 18.36C15.4032 18.5667 14.8532 18.67 14.2132 18.67H12.1132L12.9932 17.81V20.5H11.0132ZM12.9932 18.02L12.1132 17.11H14.0932C14.5066 17.11 14.8132 17.02 15.0132 16.84C15.2199 16.66 15.3232 16.41 15.3232 16.09C15.3232 15.7633 15.2199 15.51 15.0132 15.33C14.8132 15.15 14.5066 15.06 14.0932 15.06H12.1132L12.9932 14.15V18.02Z',
            fill: 'currentColor',
          }),
        });
      case 'video':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: FILE_MARK_TRANSFORM,
          children: jsx('path', { d: 'M17.5 14.634C18.1667 15.0189 18.1667 15.9811 17.5 16.366L11.5 19.8301C10.8333 20.215 10 19.7339 10 18.9641L10 12.0359C10 11.2661 10.8333 10.785 11.5 11.1699L17.5 14.634Z', fill: 'currentColor' }),
        });
      case 'word':
        return jsx(FileGlyph, {
          size: size,
          className: className,
          markTransform: LARGE_FILE_MARK_TRANSFORM,
          children: jsx('path', { d: 'M10.5118 20.5L8.24179 13.5H10.2818L12.1918 19.56H11.1618L13.1718 13.5H14.9918L16.8918 19.56H15.9018L17.8718 13.5H19.7618L17.4918 20.5H15.3718L13.7518 15.35H14.3218L12.6318 20.5H10.5118Z', fill: 'currentColor' }),
        });
      default: return jsx(FileGlyph, { size: size, className: className, muted: true });
    }
  }

  /**
   * 48 类全彩代码文件的**退化**图形：文件底 + 类型配色。
   * 原版是每类一份内嵌全彩 SVG（57 KB），宿主侧只用同一个底图加类型色。
   */
  function CodeFileIcon(props) {
    var type = props.type;
    var size = props.size === undefined ? 20 : props.size;
    return jsx('svg', {
      width: size,
      height: size,
      className: props.className,
      viewBox: '0 0 20 20',
      xmlns: 'http://www.w3.org/2000/svg',
      'aria-hidden': 'true',
      'data-code-file-type': type,
      children: [
        jsx('rect', { x: 2.5, y: 1.5, width: 15, height: 17, rx: 2.5, fill: 'currentColor', opacity: '.18' }),
        jsx('path', {
          d: 'M6.6 6.4L3.9 10L6.6 13.6M13.4 6.4L16.1 10L13.4 13.6M11.2 5.2L8.8 14.8',
          stroke: 'currentColor',
          strokeWidth: 1.2,
          fill: 'none',
          strokeLinecap: 'round',
          strokeLinejoin: 'round',
        }),
      ],
    });
  }

  /**
   * 渲染一个装饰性的文件类型图形（原版 FileTypeIcon）。
   * @param props.path 待分类的路径；或 props.kind 直接给出分类。
   */
  function FileTypeIcon(props) {
    var size = props.size === undefined ? 28 : props.size;
    var resolved = props.path !== undefined ? classifyFileType(props.path, props.context) : props.kind;
    if (isCodeFileType(resolved)) return jsx(CodeFileIcon, { type: resolved, size: size, className: props.className });
    return traditionalGlyph(resolved, size, clsx(FILE_TYPE_CSS.icon, FILE_TYPE_CSS[resolved], props.className));
  }

  // ==========================================================================
  // PluginArtwork* / GuideArtwork* —— 固定配色的 36×36 装饰图形
  // ==========================================================================
  //
  // 原版用 useId 给 <defs> 里的 gradient id 加每实例前缀，避免同页多份互相覆盖。
  // 宿主树里 id 只是字符串，仍然保留这个前缀（渲染器按 id 找 defs）。

  function artworkId() {
    return 'dsh_plugin_art_' + String(useId()).replace(/:/g, '');
  }

  /// 终端插件图形：蓝色尖括号 + 下划线。
  function PluginArtworkTerminal(props) {
    var size = props.size === undefined ? 36 : props.size;
    return jsx('svg', {
      width: size, height: size, className: props.className, viewBox: '0 0 36 36',
      fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', { d: 'M10 11L16.606 17.606C16.6841 17.6841 16.6841 17.8107 16.606 17.8888L10 24.4948', stroke: '#679EFE', strokeWidth: '3.5' }),
        jsx('path', { d: 'M20.1211 24.4946H26.8685', stroke: '#679EFE', strokeWidth: '3.5' }),
      ],
    });
  }

  /// agent-loop 插件图形：四片叶子绕中心。
  function PluginArtworkLoop(props) {
    var size = props.size === undefined ? 36 : props.size;
    var uid = artworkId();
    return jsx('svg', {
      width: size, height: size, className: props.className, viewBox: '0 0 36 36',
      fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', { d: 'M18.0486 28.4901C12.0858 28.4901 7.25195 23.6562 7.25195 17.6934C13.2148 17.6934 18.0486 22.5272 18.0486 28.4901Z', fill: '#A797FC' }),
        jsx('path', { d: 'M18.0486 6.89667C12.0858 6.89667 7.25195 11.7305 7.25195 17.6934C13.2148 17.6934 18.0486 12.8595 18.0486 6.89667Z', fill: 'url(#' + uid + 'a)' }),
        jsx('path', { d: 'M18.0485 28.4901C24.0114 28.4901 28.8452 23.6562 28.8452 17.6934C22.8824 17.6934 18.0485 22.5272 18.0485 28.4901Z', fill: '#4561EE' }),
        jsx('path', { d: 'M18.0485 6.89667C24.0114 6.89667 28.8452 11.7305 28.8452 17.6934C22.8824 17.6934 18.0485 12.8595 18.0485 6.89667Z', fill: '#658EFF' }),
        jsx('defs', {
          children: jsx('linearGradient', {
            id: uid + 'a', x1: '16.7911', y1: '16.1655', x2: '8.98192', y2: '8.74289',
            gradientUnits: 'userSpaceOnUse',
            children: [
              jsx('stop', { stopColor: '#A23AE7' }),
              jsx('stop', { offset: '1', stopColor: '#E2E2E2' }),
            ],
          }),
        }),
      ],
    });
  }

  /// subagent 插件图形：两个叠放的圆角方块。
  function PluginArtworkSubagent(props) {
    var size = props.size === undefined ? 36 : props.size;
    var uid = artworkId();
    return jsx('svg', {
      width: size, height: size, className: props.className, viewBox: '0 0 36 36',
      fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('rect', { x: '14.9893', y: '15.1877', width: '12.2365', height: '12.2365', rx: '2', fill: 'url(#' + uid + 'a)', fillOpacity: '0.8' }),
        jsx('rect', { x: '8.87109', y: '9.0697', width: '12.2365', height: '12.2365', rx: '2', fill: 'url(#' + uid + 'b)', fillOpacity: '0.8' }),
        jsx('defs', {
          children: [
            jsx('linearGradient', {
              id: uid + 'a', x1: '21.1075', y1: '15.1877', x2: '21.1075', y2: '27.4243',
              gradientUnits: 'userSpaceOnUse',
              children: [jsx('stop', { stopColor: '#45E7A4' }), jsx('stop', { offset: '1', stopColor: '#05909D' })],
            }),
            jsx('linearGradient', {
              id: uid + 'b', x1: '14.9894', y1: '9.0697', x2: '14.9894', y2: '21.3063',
              gradientUnits: 'userSpaceOnUse',
              children: [jsx('stop', { stopColor: '#69B9FF' }), jsx('stop', { offset: '1', stopColor: '#324DE2' })],
            }),
          ],
        }),
      ],
    });
  }

  /// web-search 插件图形：环 + 手柄（原版用 foreignObject 模拟 conic-gradient，
  /// 宿主树的渲染器不保证支持 foreignObject，环退化成纯 clipPath 塑料环）。
  function PluginArtworkSearch(props) {
    var size = props.size === undefined ? 36 : props.size;
    var uid = artworkId();
    return jsx('svg', {
      width: size, height: size, className: props.className, viewBox: '0 0 36 36',
      fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', { d: 'M26.5362 26.9865L22.3813 22.8317', stroke: '#658EFF', strokeWidth: '3' }),
        jsx('circle', { cx: '15.7661', cy: '16.2159', r: '6.5', stroke: '#41E1AC', strokeWidth: '4', fill: 'none' }),
        jsx('defs', {
          children: jsx('clipPath', {
            id: uid + 'ring',
            children: jsx('path', {
              d: 'M21.9717 16.2159H19.9717C19.9717 18.5386 18.0888 20.4215 15.7661 20.4215V22.4215V24.4215C20.2979 24.4215 23.9717 20.7478 23.9717 16.2159H21.9717ZM15.7661 22.4215V20.4215C13.4434 20.4215 11.5605 18.5386 11.5605 16.2159H9.56055H7.56055C7.56055 20.7478 11.2343 24.4215 15.7661 24.4215V22.4215ZM9.56055 16.2159H11.5605C11.5605 13.8933 13.4434 12.0104 15.7661 12.0104V10.0104V8.01038C11.2343 8.01038 7.56055 11.6841 7.56055 16.2159H9.56055ZM15.7661 10.0104V12.0104C18.0888 12.0104 19.9717 13.8933 19.9717 16.2159H21.9717H23.9717C23.9717 11.6841 20.2979 8.01038 15.7661 8.01038V10.0104Z',
            }),
          }),
        }),
      ],
    });
  }

  /// 无自定义图形的插件默认图形：连接块 + 节点。
  function PluginArtworkDefault(props) {
    var size = props.size === undefined ? 36 : props.size;
    var uid = artworkId();
    return jsx('svg', {
      width: size, height: size, className: props.className, viewBox: '0 0 36 36',
      fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', {
          d: 'M24.6294 8.63696C26.2862 8.63705 27.6294 9.98016 27.6294 11.637V12.7825C27.6292 14.4391 26.2861 15.7824 24.6294 15.7825H23.4839C22.6519 15.7825 21.5454 16.3459 21.5454 17.1778V18.1573C21.5454 18.7757 22.216 19.1966 22.8345 19.1965H24.6294C26.2861 19.1965 27.6292 20.5398 27.6294 22.1965V23.9924C27.6292 25.6491 26.2861 26.9924 24.6294 26.9924H22.8345C21.1778 26.9924 19.8347 25.649 19.8345 23.9924V22.1965C19.8345 21.7148 19.4957 21.2327 19.014 21.2327H16.4792C15.7975 21.2327 15.3374 22.0061 15.3374 22.6877V23.8333C15.3373 25.49 13.9942 26.8333 12.3374 26.8333H11.1919C9.53509 26.8333 8.19198 25.49 8.19189 23.8333V22.6877C8.19189 21.0309 9.53504 19.6877 11.1919 19.6877H12.3374C13.1964 19.6877 14.3999 19.0959 14.3999 18.2369V16.0185C14.3999 14.9518 15.2646 14.0872 16.3312 14.0872H19.435C20.0596 14.0872 20.484 13.4071 20.4839 12.7825V11.637C20.4839 9.98011 21.827 8.63696 23.4839 8.63696H24.6294ZM13.4116 11.2468C13.4116 12.6882 12.2431 13.8567 10.8018 13.8567C9.36037 13.8567 8.19189 12.6882 8.19189 11.2468C8.19189 9.80544 9.36037 8.63696 10.8018 8.63696C12.2431 8.63696 13.4116 9.80544 13.4116 11.2468Z',
          fill: 'url(#' + uid + 'a)',
        }),
        jsx('defs', {
          children: jsx('linearGradient', {
            id: uid + 'a', x1: '15.1481', y1: '9.94188', x2: '15.1481', y2: '13.6375',
            gradientUnits: 'userSpaceOnUse',
            children: [jsx('stop', { stopColor: '#54ECE7' }), jsx('stop', { offset: '1', stopColor: '#658EFF' })],
          }),
        }),
      ],
    });
  }

  /// 侧栏引导条目的浏览器图形（36×36 固定配色）。
  function GuideArtworkBrowser(props) {
    var size = props.size === undefined ? 36 : props.size;
    return jsx('svg', {
      width: size, height: size, className: props.className, 'aria-hidden': 'true',
      viewBox: '0 0 36 36', fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', { d: 'M17.9995 28.1465C23.6034 28.1465 28.1461 23.6038 28.1461 18C28.1461 12.3963 23.6034 7.85352 17.9995 7.85352C12.3958 7.85352 7.85303 12.3963 7.85303 18C7.85303 23.6038 12.3958 28.1465 17.9995 28.1465Z', stroke: '#539CFA', strokeWidth: '2' }),
        jsx('path', { d: 'M8.57764 18H27.4211', stroke: '#539CFA', strokeWidth: '2', strokeLinecap: 'square' }),
        jsx('path', { d: 'M17.999 28.1467C20.0576 28.1467 21.6228 23.6039 21.6228 18C21.6228 12.3963 20.0576 7.85352 17.999 7.85352', stroke: '#539CFA', strokeWidth: '2' }),
        jsx('path', { d: 'M17.9992 28.1467C15.9407 28.1467 14.3755 23.6039 14.3755 18C14.3755 12.3963 15.9407 7.85352 17.9992 7.85352', stroke: '#539CFA', strokeWidth: '2' }),
      ],
    });
  }

  /// 侧栏引导条目的文件图形（36×36 固定配色）。
  function GuideArtworkFiles(props) {
    var size = props.size === undefined ? 36 : props.size;
    return jsx('svg', {
      width: size, height: size, className: props.className, 'aria-hidden': 'true',
      viewBox: '0 0 36 36', fill: 'none', xmlns: 'http://www.w3.org/2000/svg',
      children: [
        jsx('path', { d: 'M10.7603 27.922H24.6817C26.3441 27.922 27.1753 27.922 27.8102 27.5984C28.3687 27.3139 28.8228 26.8598 29.1074 26.3012C29.4309 25.6663 29.4309 24.8351 29.4309 23.1727V15.4936', stroke: '#FFCD78', strokeWidth: '1.97886' }),
        jsx('path', { d: 'M13.1597 8.07812C13.4182 8.07818 13.6727 8.14336 13.8989 8.26855L16.7554 9.84961C16.9817 9.97485 17.2369 10.041 17.4956 10.041H26.106C26.9492 10.0412 27.6323 10.7251 27.6323 11.5684V24.5371C27.6323 25.3805 26.9483 26.0645 26.105 26.0645H8.09619C7.25281 26.0645 6.56884 25.3805 6.56885 24.5371V9.60449C6.56909 8.76133 7.25297 8.07812 8.09619 8.07812H13.1597ZM9.81592 14.5508V16.5293H24.3999V14.5508H9.81592Z', fill: '#FFBC4D' }),
      ],
    });
  }

  // ==========================================================================
  // 导出
  // ==========================================================================

  var api = {
    // ---- 内容块 ----
    TerminalBlock: TerminalBlock,
    DEFAULT_TERMINAL_MAX_LINES: DEFAULT_TERMINAL_MAX_LINES,
    ReadBlock: ReadBlock,
    DEFAULT_READ_MAX_LINES: DEFAULT_READ_MAX_LINES,
    DiffBlock: DiffBlock,
    DEFAULT_DIFF_MAX_LINES: DEFAULT_DIFF_MAX_LINES,
    diffTotals: diffTotals,
    diffHunks: diffHunks,
    SearchBlock: SearchBlock,
    SearchMatchesBlock: SearchMatchesBlock,
    SearchPathsBlock: SearchPathsBlock,
    DEFAULT_SEARCH_MAX_LINES: DEFAULT_SEARCH_MAX_LINES,
    WebBlock: WebBlock,
    WebSearchBlock: WebSearchBlock,
    WebFetchBlock: WebFetchBlock,
    // ---- 代码 ----
    CodeBlock: CodeBlock,
    FenceCodeBlock: FenceCodeBlock,
    FenceMathBlock: FenceMathBlock,
    CodeToolbar: CodeToolbar,
    CommandText: CommandText,
    JsonTree: JsonTree,
    JsonBlock: JsonBlock,
    DetailDocument: DetailDocument,
    detailDocumentState: detailDocumentState,
    // ---- 代码工具 ----
    diffHunksFrom: diffHunksFrom,
    languageForPath: languageForPath,
    CODE_HIGHLIGHT_EXTENSIONS: CODE_HIGHLIGHT_EXTENSIONS,
    useCodeHighlighter: useCodeHighlighter,
    headTailCap: headTailCap,
    parseAnsiLines: parseAnsiLines,
    // ---- 设置表单 ----
    SettingsForm: SettingsForm,
    SettingsValueField: SettingsValueField,
    SettingsSecretField: SettingsSecretField,
    SettingsFormModel: SettingsFormModel,
    settingsNumberField: settingsNumberField,
    settingsTextField: settingsTextField,
    createSnapshotStore: createSnapshotStore,
    // ---- 文件分类 ----
    classifyFileType: classifyFileType,
    classifyLinkPath: classifyLinkPath,
    classifyCodeFileType: classifyCodeFileType,
    fileExtension: fileExtension,
    isCodeFileType: isCodeFileType,
    isLinkCodeExtension: isLinkCodeExtension,
    CODE_FILE_TYPES: CODE_FILE_TYPES,
    // ---- 图标 ----
    PermissionIconReadOnlyRegular: PermissionIconReadOnlyRegular,
    PermissionIconReadOnlyMedium: PermissionIconReadOnlyMedium,
    PermissionIconWorkspaceWriteRegular: PermissionIconWorkspaceWriteRegular,
    PermissionIconWorkspaceWriteMedium: PermissionIconWorkspaceWriteMedium,
    PermissionIconFullAccessRegular: PermissionIconFullAccessRegular,
    PermissionIconFullAccessMedium: PermissionIconFullAccessMedium,
    PermissionIconAutoReviewRegular: PermissionIconAutoReviewRegular,
    PermissionIconAutoReviewMedium: PermissionIconAutoReviewMedium,
    ReferenceIconRegular: ReferenceIconRegular,
    ReferenceIconMedium: ReferenceIconMedium,
    LinkIconRegular: LinkIconRegular,
    LinkIconMedium: LinkIconMedium,
    SiteGlyph: siteGlyph,
    FileTypeIcon: FileTypeIcon,
    CodeFileIcon: CodeFileIcon,
    siteGlyph: siteGlyph,
    PluginArtworkTerminal: PluginArtworkTerminal,
    PluginArtworkLoop: PluginArtworkLoop,
    PluginArtworkSubagent: PluginArtworkSubagent,
    PluginArtworkSearch: PluginArtworkSearch,
    PluginArtworkDefault: PluginArtworkDefault,
    GuideArtworkBrowser: GuideArtworkBrowser,
    GuideArtworkFiles: GuideArtworkFiles,
    // ---- 共享几何（原版 icons/shared-artwork.tsx）----
    ChatLinesOutlineArtwork: ChatLinesOutlineArtwork,
    GlobeOutlineArtwork: GlobeOutlineArtwork,
    CodeBracketsArtwork: CodeBracketsArtwork,
    BrowseOutlineArtwork: BrowseOutlineArtwork,
    FolderCloseArtwork: FolderCloseArtwork,
    // ---- 基础控件替身 / 绑定 ----
    Pill: Pill,
    Tag: Tag,
    StateDot: StateDot,
    Tooltip: Tooltip,
    MarkdownText: MarkdownText,
    bindControls: bindControls,
    // ---- 元信息 ----
    cssModules: cssModules,
    ICON_REGULAR_STROKE: ICON_REGULAR_STROKE,
    ICON_MEDIUM_STROKE: ICON_MEDIUM_STROKE,
  };

  // 注册名：只占本文件负责的那几个名字，主入口由 blocks-index.js 聚合后注册
  // （聚合入口要先把基础控件那一半合并进来）。这里仍注册主入口作兜底——注册表是
  // 后写覆盖，聚合入口随后加载即生效。
  var SUBPATH = '@deepseek-ai/dsh-client-ui-primitives';
  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister(SUBPATH, function (module) { module.exports = api; });
    global.__dshRegister(SUBPATH + '/blocks', function (module) { module.exports = api; });
    global.__dshRegister('ui-primitives/blocks', function (module) { module.exports = api; });
  }
  global.__dshUiPrimitivesBlocks = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
