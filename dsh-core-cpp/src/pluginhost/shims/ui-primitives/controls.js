// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-primitives/controls.js —— ui-primitives 的「基础控件」
// 这一半在 QuickJS 插件宿主里的实现。
//
// 原版位置：packages/client/ui-primitives/src/{Button,Pill,Tag,Switch,Checkbox,Input,
// InlineEditor,SegmentedControl,SegmentedTabs,StateDot,DisclosureRow,TextShimmer,
// Marquee,ShortcutKeys,Tooltip,Modal,RiskConfirmation,MenuSurface,MenuGroup,Menu,
// HoverCard,HoverCardGroup,PathLabel,Toast,ConnectionIndicator,FishLogo,BrandWordmark,
// AnimatedRows,UserMessageBubble,user-text,QuotePreview,ImageLightbox,DraggableImage,
// ZoomControls}.tsx 与 src/{file-size,relative-time,clipboard,focus,input-modality,
// darwin-desktop,tooltip-placement,overlay-top-margin,pointer-grace,keyboard-composition,
// menu-submenu-position,document-zoom,useAnchoredMaxHeight,useDismissOnOutsidePointer,
// useModalLayer,use-clipboard-copy,useRowDragPreview,markdown/plain-text,markdown/quote-text}.ts
// 以及 src/icons/*（208 个图标组件）。
//
// ============================================================================
// 为什么产出「宿主树」
// ============================================================================
// 内核（src/pluginhost/serialize.cc）只把 JS 的 React 元素树序列化成纯 JSON 给
// Dart：{ type, key, props, children }，文本是 {type:'#text', props:{value}}。
// 函数型 props 变成 {"__fn":"fn:N"} 由 Dart 侧经 plugin/invoke 回调。所以本文件
// **不碰** document / window / ResizeObserver / getBoundingClientRect —— 一切需要
// 测量的行为都退化成「数据标记」，由宿主决定怎么画。
//
// ============================================================================
// 已实现 / 退化（对照原版 index.ts 的 143 行导出；运行时命名空间共 327 个名字，
// 聚合入口 index.js 断言 api.__placeholderCount === 0 —— 本批没有真正的占位）
// ============================================================================
// | 导出 | 状态 | 说明 |
// |---|---|---|
// | Button | 已实现 | 原版 4 个 variant（primary/ghost/outline/toolbar）+ md/sm + icon 槽 |
// | Pill | 已实现 | 有 onClick 时是 button，否则 span；active 态 |
// | Tag | 已实现 | data-tone 驱动 8 种配色；结构 span.tag |
// | Switch | 已实现 | button[role=switch][aria-checked] + span.thumb |
// | Checkbox | 已实现 | label > span.control > input + span.mark，含勾图标 |
// | Input | 已实现 | span.wrap > (span.icon) + input，属性透传 |
// | InlineEditor | 已实现 | textarea + Enter 保存 / Shift+Enter 换行 / Esc 取消；IME 229 守卫 |
// | SegmentedControl | 已实现 | role=tablist + indicator + role=tab 按钮，方向键 walk |
// | SegmentedTabs | 已实现 | role=tablist + indicator + Pill 行，方向键 walk |
// | StateDot | 已实现 | ongoing 是环形 svg，其余是 span.dot[data-state]；step 外观 |
// | DisclosureRow | 已实现 | root/header/row/leading + 折叠内容；expandOnRowClick/accessory |
// | TextShimmer | 已实现 | context 驱动的嵌套（装饰层继承活动状态）；无动画 |
// | MarqueeText / useHoverMarquee | 已实现（结构） | 外层 span.text + 内层 span.travel；指针处理函数存在但测量退化 |
// | ShortcutKeys | 已实现 | span.keys + kbd；variant=tooltip 的 + 组合合并 |
// | Tooltip | 退化 | 原版 cloneElement 锚点 + 定位气泡；这里给锚点加 data-tooltip/data-tooltip-side，open 时才输出气泡 |
// | Modal | 已实现 | root/mask/dialog + header/content/footer/close；不 portal（标记 data-modal） |
// | RiskConfirmation | 已实现 | Modal(warning) + Checkbox + 两个 Button |
// | MenuSurface | 已实现 | surface + material + backing（backing 直接在树里，不 portal） |
// | MenuGroup / observeStickyMenuGroups | 已实现 / 退化 | 结构与 data-* 一致；观察器返回空 disposer |
// | Menu / MenuItemButton | 已实现（结构） | root/anchor + MenuSurface(list) + MenuRow（item/itemIcon/itemLabel/shortcut/check） |
// | 子菜单（SubmenuPanel） | **退化** | 只标记 aria-haspopup=menu 与箭头，不渲染侧面板 |
// | HoverCard / HoverCardGroup | 退化 | 悬停计时需要宿主定时器：卡片只在 open/defaultOpen 时渲染；锚点带 data-hover-card |
// | PathLabel | 已实现 | span.path[data-path-label] > text > directory + name；title=全路径 |
// | Toast | 已实现（结构） | role=alert 横幅 + --dsh-toast-hold；定时消失交给宿主 |
// | ConnectionIndicator | 已实现（结构） | 三态（disconnected/connecting/recovered）直接按 props.state 输出 |
// | FishLogo / BrandWordmark / FISH_LOGO_PATH / FISH_LOGO_VIEWBOX | 已实现 | 画稿从原版构建产物提取（generate.mjs） |
// | 图标 208 个（Icon*Regular/Medium） | 已实现 | 与原版同结构：svg[data-icon] > use[href=#id]，由 ui-theme 的 sprite 提供几何 |
// | ICON_SYMBOLS / ICON_REGULAR_STROKE / ICON_MEDIUM_STROKE / SHIELD_OUTLINE_PATH | 已实现 | 同原版；ICON_SYMBOLS 是 ui-theme 建 sprite 的输入 |
// | UserMessageBubble / UserTextRun / ReferenceChip | 已实现 | 结构 + 类名一致 |
// | AnimatedRows | 退化 | 类组件外壳保留，位移/淡入交给宿主（无 getAnimations） |
// | QuotePreview | 实现（结构） | 截断测量退化：始终按未截断输出；removal 按钮保留 |
// | ImageLightbox / DraggableImage / ZoomControls | 退化 | 输出基础容器与 data-*，交互交给宿主 |
// | MarkdownText 等（blocks.js 负责） | blocks 负责 | 聚合入口 blocks-index.js 合并两边 |
// | fileSizeText / relativeTime / writeClipboard / isDarwinDesktop / pointerModality | 已实现 | 纯函数，逐条照抄原版（DOM 相关的部分退化为 no-op/false） |
// | focusWithoutRing / isMobileDevice | 退化 | 无 DOM：focusWithoutRing 设 data-dsh-automatic-focus 标记后立即视为完成；isMobileDevice 认 navigator（无则 false） |
// | observeComposition / useModalLayer / useDismissOnOutsidePointer / useAnchoredMaxHeight / usePointerGrace / useClipboardCopy / useRowDragPreview | 存在但退化 | 无事件系统与定时器：注册表/闭包接口保持原样，效果为空或返回值 0 |
// | closeTopModal / isBehindModal / modalSelector | 已实现（退化） | 模态栈退化为空；modalSelector 常量照抄 |
// | formatQuoteText / extractMarkdownPlainText | 已实现 | 纯文本投影（不引 micromark，规则见函数注释） |
// | DOCUMENT_ZOOM / MENU_TRANSITION_MS | 已实现 | 常量照抄 |
//
// ============================================================================
// CSS module 类名
// ============================================================================
// 与原版构建产物一致的作用域名：<Module>_<local>（例：Button_button）。这套名字
// 由 generate.mjs 从原版 lib/index.js 的 CSS Modules 映射生成，并同步把原版 CSS
// 文本里的哈希名改写成同一套名字 —— 所以本文件产出的 className 与宿主拿到的
// 样式表天然对得上。
//   * global.__dshCssModules[module] = { local: className }（local 名与原 .module.css 一致）
//   * global.__dshCssSheets[module]  = 原版该 module 的 CSS 文本（类名已重写）
//
// 模块协议（与 loader.js / react shim 一致）：
//   Node 直测：module.exports = api
//   QuickJS：global.__dshRegister('@deepseek-ai/dsh-client-ui-primitives/controls', ...)
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  // ---------------------------------------------------------------- 宿主依赖

  /// 自动 JSX 运行时（js-react-shim 提供）；取不到时退回本文件内的等价实现。
  function resolveJsx() {
    if (global.__dshJsxRuntime) return global.__dshJsxRuntime;
    if (typeof global.__dshRequire === 'function') {
      try { return global.__dshRequire('react/jsx-runtime'); } catch (error) { /* 还没注册 */ }
    }
    if (typeof require === 'function') {
      try { return require('./jsx-runtime.js'); } catch (error) { /* 非 Node 装载 */ }
    }
    return null;
  }

  function resolveReact() {
    if (global.__dshReact) return global.__dshReact;
    if (typeof global.__dshRequire === 'function') {
      try { return global.__dshRequire('react'); } catch (error) { /* 还没注册 */ }
    }
    if (typeof require === 'function') {
      try { return require('./react.js'); } catch (error) { /* 非 Node 装载 */ }
    }
    return null;
  }

  var ELEMENT = typeof Symbol === 'function' ? Symbol.for('react.element') : '@@react.element';

  /// 最小元素构造（React 19 自动运行时形状）。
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

  var ReactRef = null;
  function react() {
    if (ReactRef === null) ReactRef = resolveReact();
    return ReactRef;
  }

  /// clsx：由 clsx.js 注册，可能晚于本文件；失败不缓存。
  var cachedClsx = null;
  function clsx() {
    if (typeof cachedClsx !== 'function') {
      if (typeof global.__dshRequire === 'function') {
        try { cachedClsx = global.__dshRequire('clsx'); } catch (error) { cachedClsx = null; }
      } else if (typeof require === 'function') {
        try { cachedClsx = require('./clsx.js'); } catch (error) { cachedClsx = null; }
      }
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

  // ---------------------------------------------------------------- hooks 门面
  // 宿主没装 react 时给出「单次渲染」等价物，保证本文件可独立加载并渲染。

  /// 当前是否在某次渲染里（有 fiber 才能调 hook）。
  function rendering() {
    var internal = global.__dshInternal;
    return internal !== undefined && internal !== null && internal.currentFiber !== null && internal.currentFiber !== undefined;
  }

  function useState(initial) {
    var R = react();
    if (R) return R.useState(initial);
    return [typeof initial === 'function' ? initial() : initial, function () {}];
  }
  function useEffect(create, deps) {
    var R = react();
    if (R) return R.useEffect(create, deps);
    return undefined;
  }
  function useLayoutEffect(create, deps) {
    var R = react();
    if (R) return R.useLayoutEffect(create, deps);
    return undefined;
  }
  function useMemo(factory, deps) {
    var R = react();
    if (R) return R.useMemo(factory, deps);
    return factory();
  }
  function useCallback(fn, deps) {
    var R = react();
    if (R) return R.useCallback(fn, deps);
    return fn;
  }
  function useRef(initial) {
    var R = react();
    if (R) return R.useRef(initial);
    return { current: initial };
  }
  var idSequence = 0;
  function useId() {
    var R = react();
    if (R && typeof R.useId === 'function') return R.useId();
    return 'dsh-ctl-' + (++idSequence);
  }
  function useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot) {
    var R = react();
    if (R && typeof R.useSyncExternalStore === 'function') {
      return R.useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot);
    }
    return getSnapshot();
  }
  function createContext(defaultValue) {
    var R = react();
    if (R && typeof R.createContext === 'function') return R.createContext(defaultValue);
    return { _currentValue: defaultValue, defaultValue: defaultValue, Provider: null };
  }
  function useContext(context) {
    var R = react();
    if (R && typeof R.useContext === 'function') return R.useContext(context);
    return context && context._currentValue !== undefined ? context._currentValue : context ? context.defaultValue : undefined;
  }
  function cloneElement(element, props) {
    var R = react();
    if (R && typeof R.cloneElement === 'function') return R.cloneElement(element, props);
    if (element === null || element === undefined || typeof element !== 'object') return element;
    var merged = {};
    var name;
    for (name in element.props) if (hasOwn.call(element.props, name)) merged[name] = element.props[name];
    for (name in props) if (hasOwn.call(props, name)) merged[name] = props[name];
    return bareElement(element.type, merged, element.key);
  }
  function createElement() {
    var R = react();
    if (R && typeof R.createElement === 'function') return R.createElement.apply(null, arguments);
    var type = arguments[0];
    var props = {};
    var name;
    if (arguments[1]) for (name in arguments[1]) if (hasOwn.call(arguments[1], name)) props[name] = arguments[1][name];
    var kids = [];
    for (var i = 2; i < arguments.length; i++) kids.push(arguments[i]);
    if (kids.length === 1) props.children = kids[0];
    else if (kids.length > 1) props.children = kids;
    return bareElement(type, props, props.key);
  }

  // ---------------------------------------------------------------- CSS modules

  /// 已登记的 module -> { local: 作用域类名 }；宿主据此把原 .module.css 投影成样式表。
  var cssModules = global.__dshCssModules || (global.__dshCssModules = {});
  /// module -> 原版 CSS 文本（类名已从构建哈希改写成 <Module>_<local>）。
  var cssSheets = global.__dshCssSheets || (global.__dshCssSheets = {});

  var DATA = null;
  /// 生成的数据表（类名映射 / CSS 文本 / 图标元数据 / 导出名清单）。
  /// 只有真的拿到才缓存：data.js 可能晚于本文件求值（内嵌顺序），失败要能重试。
  function data() {
    if (DATA !== null) return DATA;
    var loaded = null;
    if (typeof global.__dshRequire === 'function') {
      try { loaded = global.__dshRequire('ui-primitives/data'); } catch (error) { loaded = null; }
    }
    if (loaded === null && typeof require === 'function') {
      try { loaded = require('./data.js'); } catch (error) { loaded = null; }
    }
    if (loaded === null || loaded === undefined) {
      return { cssModules: {}, cssSheets: {}, glyphs: {}, icons: {}, iconSvg: {}, exportNames: [], brand: {}, fish: {} };
    }
    DATA = loaded;
    return DATA;
  }

  /// 生成一个 module 的类名表（local 名原样保留，加 <Module>_ 前缀），并把该
  /// module 的原版 CSS 文本挂到 __dshCssSheets 上。
  function localCss(moduleName, locals) {
    var table = {};
    for (var i = 0; i < locals.length; i++) table[locals[i]] = moduleName + '_' + locals[i];
    cssModules[moduleName] = table;
    if (cssSheets[moduleName] === undefined) {
      var sheets = data().cssSheets || {};
      if (typeof sheets[moduleName] === 'string') cssSheets[moduleName] = sheets[moduleName];
    }
    return table;
  }

  var FRAGMENT = typeof Symbol === 'function' ? Symbol.for('react.fragment') : '@@react.fragment';

  /// 片段：宿主树里不产生节点（serialize 认 "#fragment"）。
  function fragment(children) { return jsx('#fragment', { children: children }); }

  /// 取 props.children。
  function kids(props) { return props === null || props === undefined ? undefined : props.children; }

  /// 合并若干 style 对象（后者覆盖前者；undefined/null 忽略）。
  function mergeStyle() {
    var out = {};
    var any = false;
    for (var i = 0; i < arguments.length; i++) {
      var source = arguments[i];
      if (source === null || source === undefined) continue;
      for (var key in source) if (hasOwn.call(source, key)) { out[key] = source[key]; any = true; }
    }
    return any ? out : undefined;
  }

  // ==========================================================================
  // 纯函数（照抄原版语义）
  // ==========================================================================

  /**
   * 字节数的紧凑用户文案（312B / 4.2KB / 1.5MB / 2.4GB）。
   * @param bytes 精确字节数。
   * @returns 单位取整、不足十显示一位小数的文本。
   */
  function fileSizeText(bytes) {
    if (bytes < 1024) return bytes + 'B';
    var kb = bytes / 1024;
    if (kb < 1024) return (kb < 10 ? kb.toFixed(1) : String(Math.round(kb))) + 'KB';
    var mb = kb / 1024;
    if (mb < 1024) return (mb < 10 ? mb.toFixed(1) : String(Math.round(mb))) + 'MB';
    var gb = mb / 1024;
    return (gb < 10 ? gb.toFixed(1) : String(Math.round(gb))) + 'GB';
  }

  var MINUTE = 60000;
  var HOUR = 3600000;
  var DAY = 86400000;

  /**
   * 结构化的相对时间桶；文案由调用方本地化。
   * @param at 目标时刻（epoch ms）。
   * @param now 当前时刻（epoch ms）。
   * @returns 形如 { unit: 'days', n: 3 }。
   */
  function relativeTime(at, now) {
    var diff = Math.max(0, now - at);
    if (diff < MINUTE) return { unit: 'now', n: 0 };
    if (diff < HOUR) return { unit: 'minutes', n: Math.floor(diff / MINUTE) };
    if (diff < DAY) return { unit: 'hours', n: Math.floor(diff / HOUR) };
    if (diff < 30 * DAY) return { unit: 'days', n: Math.floor(diff / DAY) };
    if (diff < 365 * DAY) return { unit: 'months', n: Math.floor(diff / (30 * DAY)) };
    return { unit: 'years', n: Math.floor(diff / (365 * DAY)) };
  }

  /// 把文本交给宿主注入的剪贴板；没注入就报失败。
  function writeClipboardToHost(text) {
    var board = global.__dshClipboard;
    if (board === null || board === undefined || typeof board.write !== 'function') return false;
    try {
      board.write(String(text));
      return true;
    } catch (error) {
      return false;
    }
  }

  /**
   * 写入宿主剪贴板。若环境同时提供 Clipboard API 则优先用它。
   * @param text 要写到剪贴板的文本。
   * @returns 宿主接受写入时为 true（Promise，与原版签名一致）。
   */
  function writeClipboard(text) {
    var nav = global.navigator;
    if (nav !== null && nav !== undefined && nav.clipboard !== undefined && nav.clipboard !== null &&
        typeof nav.clipboard.writeText === 'function') {
      try {
        return Promise.resolve(nav.clipboard.writeText(String(text))).then(
          function () { return true; },
          function () { return writeClipboardToHost(text); });
      } catch (error) {
        return Promise.resolve(writeClipboardToHost(text));
      }
    }
    return Promise.resolve(writeClipboardToHost(text));
  }

  /// 是否 macOS 桌面壳（原版读 <html data-platform="darwin">）。
  function isDarwinDesktop() {
    var doc = global.document;
    if (doc === null || doc === undefined || doc.documentElement === undefined) return false;
    var dataset = doc.documentElement.dataset;
    return dataset !== undefined && dataset !== null && dataset.platform === 'darwin';
  }

  var mobileDevice;
  /**
   * 是否移动设备（iOS/Android 手机与平板，含桌面模式的 iPad）；结果进程内缓存。
   * @returns 识别到移动设备时为 true。
   */
  function isMobileDevice() {
    if (mobileDevice !== undefined) return mobileDevice;
    var nav = global.navigator;
    if (nav === null || nav === undefined) {
      mobileDevice = false;
      return mobileDevice;
    }
    var agent = typeof nav.userAgent === 'string' ? nav.userAgent : '';
    var platform = typeof nav.platform === 'string' ? nav.platform : '';
    var points = typeof nav.maxTouchPoints === 'number' ? nav.maxTouchPoints : 0;
    mobileDevice = /Android|iPhone|iPad|iPod/i.test(agent) || (platform === 'MacIntel' && points > 1);
    return mobileDevice;
  }

  /**
   * 自动聚焦且不显示焦点环。宿主没有 DOM 焦点：只打 data-dsh-automatic-focus
   * 标记（主题按它抑制 outline），由宿主在键盘导航后清除。
   * @param element 接收自动聚焦的控件或容器。
   * @param options focus 选项（宿主忽略）。
   */
  function focusWithoutRing(element, options) {
    if (element === null || element === undefined || typeof element.setAttribute !== 'function') return;
    element.setAttribute('data-dsh-automatic-focus', '');
    if (typeof element.focus === 'function') {
      try { element.focus(options); } catch (error) { /* 宿主实现可以拒绝 */ }
    }
  }

  /// 输入模态：宿主可用 global.__dshInputModality = 'pointer' 发布。
  function pointerModality() {
    return global.__dshInputModality === 'pointer';
  }

  var INPUT_MODALITY = { pointer: 'pointer', keyboard: 'keyboard' };
  var INPUT_MODALITY_ATTRIBUTE = 'data-input-modality';

  /**
   * 观察输入法组合状态，给本地键盘处理器当守卫。没有 DOM 时守卫恒 false。
   * @param doc 事件所属文档（可缺省）。
   * @returns { guards(event), dispose() }。
   */
  function observeComposition(doc) {
    var target = doc === undefined || doc === null ? global.document : doc;
    if (target === null || target === undefined || typeof target.addEventListener !== 'function') {
      return {
        guards: function () { return false; },
        dispose: function () {},
      };
    }
    var composing = false;
    var ended = false;
    var start = function () { composing = true; };
    var end = function () { composing = false; ended = true; };
    var release = function () { ended = false; };
    var blur = function () { composing = false; ended = false; };
    target.addEventListener('compositionstart', start, true);
    target.addEventListener('compositionend', end, true);
    target.addEventListener('keyup', release, true);
    if (target.defaultView && typeof target.defaultView.addEventListener === 'function') {
      target.defaultView.addEventListener('blur', blur);
    }
    return {
      guards: function (event) {
        var guarded = composing || ended || (event && event.isComposing === true) || (event && event.keyCode === 229);
        ended = false;
        return guarded;
      },
      dispose: function () {
        target.removeEventListener('compositionstart', start, true);
        target.removeEventListener('compositionend', end, true);
        target.removeEventListener('keyup', release, true);
        if (target.defaultView && typeof target.defaultView.removeEventListener === 'function') {
          target.defaultView.removeEventListener('blur', blur);
        }
      },
    };
  }

  // ---------------------------------------------------------------- 模态栈
  // 原版按 document 维护模态栈；宿主没有 document，栈退化成进程内的一层。

  var modalSelector = '[role="dialog"][aria-modal="true"], [role="menu"]';
  var modalStack = [];

  /**
   * 关闭最上层已登记模态；没有登记时无操作。
   * @param doc 触发关闭的文档（忽略）。
   */
  function closeTopModal(doc) {
    var top = modalStack.length === 0 ? undefined : modalStack[modalStack.length - 1];
    if (top === undefined) return;
    top.close();
  }

  /**
   * 锚点是否被更上层的模态挡住（挡住的输入应交出去）。
   * @param anchor 本地控件（可空）。
   * @returns 有更上层模态时为 true。
   */
  function isBehindModal(anchor) {
    if (anchor === null || anchor === undefined) return false;
    return modalStack.length > 0;
  }

  /**
   * 让最上层模态独占 Escape/Tab 并恢复先前焦点。宿主没有 DOM 键盘事件，
   * 这里只维护栈，支撑 closeTopModal / isBehindModal。
   * @param dialog 对话框元素 ref。
   * @param open 该层是否活动。
   * @param onClose 关闭回调。
   */
  function useModalLayer(dialog, open, onClose) {
    useLayoutEffect(function () {
      if (!open) return undefined;
      var element = dialog !== null && dialog !== undefined ? dialog.current : null;
      var layer = {
        element: element === null || element === undefined ? {} : element,
        close: function () { onClose(); },
      };
      modalStack.push(layer);
      return function () {
        var at = modalStack.indexOf(layer);
        if (at >= 0) modalStack.splice(at, 1);
      };
    }, [dialog, open]);
  }

  // ---------------------------------------------------------------- 弹层工具

  /// 指针离开到弹层关闭之间的宽限期（毫秒）。
  var POINTER_GRACE_MS = 200;

  /**
   * 延迟关闭，给指针跨过锚点与弹层之间的缝隙留时间。
   * @param close 宽限期结束时执行的回调。
   * @returns { arm(), cancel() }。
   */
  function usePointerGrace(close) {
    var timer = useRef(null);
    var latest = useRef(close);
    latest.current = close;
    var cancel = useCallback(function () {
      if (timer.current === null) return;
      clearTimeout(timer.current);
      timer.current = null;
    }, []);
    var arm = useCallback(function () {
      cancel();
      timer.current = setTimeout(function () {
        timer.current = null;
        latest.current();
      }, POINTER_GRACE_MS);
    }, [cancel]);
    useEffect(function () { return cancel; }, [cancel]);
    return { arm: arm, cancel: cancel };
  }

  /**
   * 浮层在外部 pointerdown 时关闭。宿主没有指针事件，退化为无操作。
   * @param root 含触发器与浮层的根元素。
   * @param open 浮层是否展开。
   * @param setOpen 关闭回调。
   * @param portal 脱离 root 的浮层（可选）。
   */
  function useDismissOnOutsidePointer(root, open, setOpen, portal) {
    useEffect(function () { return undefined; }, [root, open, setOpen, portal]);
  }

  /**
   * 把底部锚定浮层的 max-height 收敛到视口内；无测量能力时原样返回设计上限。
   * @param ref 浮层元素 ref。
   * @param cap 设计上限（px）。
   * @param signal 重新测量信号。
   * @param margin 视口上边距下限（px）。
   * @returns 应用到内联样式的 max-height（px）。
   */
  function useAnchoredMaxHeight(ref, cap, signal, margin) {
    return cap;
  }

  /**
   * 剪贴板写入 + 一秒成功反馈；宿主没有定时器时反馈不进态（copied 恒 false）。
   * @param text 要复制的文本。
   * @returns { copied, onCopy }。
   */
  function useClipboardCopy(text) {
    var state = useState(false);
    var copied = state[0];
    var setCopied = state[1];
    var pending = useRef(false);
    var timer = useRef(null);
    useEffect(function () {
      return function () {
        pending.current = false;
        if (timer.current !== null) clearTimeout(timer.current);
      };
    }, []);
    var onCopy = useCallback(function () {
      if (copied || pending.current) return;
      pending.current = true;
      writeClipboard(text).then(function (ok) {
        pending.current = false;
        if (!ok) return;
        setCopied(true);
        timer.current = setTimeout(function () {
          timer.current = null;
          setCopied(false);
        }, 1000);
      });
    }, [copied, text]);
    return { copied: copied, onCopy: onCopy };
  }

  /**
   * 一行内容的原生拖拽预览。宿主没有元素快照：返回可调用的空实现。
   * @param className 预览背景类。
   * @param inheritedProperties 需要复制的自定义属性名。
   * @returns { start(event, row), clear() }。
   */
  function useRowDragPreview(className, inheritedProperties) {
    return useMemo(function () {
      return {
        start: function () {},
        clear: function () { return false; },
      };
    }, [className, inheritedProperties]);
  }

  /**
   * 单行文本的悬停跑马灯。宿主没有指针事件与尺寸测量：处理器存在但不动。
   * @param text 裁剪文本元素的 ref。
   * @param options { hold }。
   * @returns { onPointerEnter, onPointerLeave }。
   */
  function useHoverMarquee(text, options) {
    var hold = options === undefined || options === null ? false : options.hold === true;
    var handlers = function () {
      return {
        onPointerEnter: function () {},
        onPointerLeave: function () {},
      };
    };
    // 组件渲染期走真 hook（槽位稳定）；组件外调用（测试/工具函数）直接造对象。
    if (!rendering()) return handlers();
    return useMemo(handlers, [text, hold]);
  }

  /**
   * 观察滚动容器里的菜单分组吸顶。宿主没有 IntersectionObserver：返回空清理函数。
   * @param viewport 直接包含 MenuGroup 的滚动容器。
   * @returns 清理函数。
   */
  function observeStickyMenuGroups(viewport) {
    return function () {};
  }

  // ---------------------------------------------------------------- Markdown 投影

  /**
   * 把选中文本投影成普通 Markdown 引用（每行前缀 "> "）。
   * @param text 不含引用标记的选中文本。
   * @returns 规范化后的引用文本。
   */
  function formatQuoteText(text) {
    return String(text).replace(/\r\n?/gu, '\n').split('\n').map(function (line) { return '> ' + line; }).join('\n');
  }

  /**
   * Markdown 到纯文本的投影。不引 micromark：按块/行内规则剥掉渲染器会画的标记，
   * 原始 HTML 原样保留，链接留标签、图片留 alt、代码留源码。
   * @param markdown Markdown 源文本。
   * @param options { mode: 'all' | 'first-line' | 'first-paragraph' }。
   * @returns 纯文本。
   */
  function extractMarkdownPlainText(markdown, options) {
    var mode = options === undefined || options === null || options.mode === undefined ? 'all' : options.mode;
    var text = stripMarkdownBlocks(String(markdown === undefined || markdown === null ? '' : markdown));
    if (mode === 'first-line') {
      var firstLine = text.split('\n')[0];
      return firstLine === undefined ? '' : firstLine.trim();
    }
    if (mode === 'first-paragraph') {
      var paragraphs = text.split(/\n{2,}/);
      for (var i = 0; i < paragraphs.length; i++) {
        var paragraph = paragraphs[i].trim();
        if (paragraph !== '') return paragraph.replace(/\s+/g, ' ');
      }
      return '';
    }
    return text;
  }

  var FENCE = new RegExp('^\\s{0,3}(\\u0060{3,}|~{3,})\\s*([^\\s]*)');

  /// 块级投影：标题/引用/列表/表格/代码围栏；空行压缩成单空行。
  function stripMarkdownBlocks(source) {
    var lines = source.replace(/\r\n?/gu, '\n').split('\n');
    var out = [];
    var fence = null;
    var blank = true;
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      var fenceMatch = FENCE.exec(line);
      if (fenceMatch !== null) {
        if (fence === null) { fence = fenceMatch[1].charAt(0); continue; }
        if (fenceMatch[1].charAt(0) === fence) { fence = null; continue; }
      }
      if (fence !== null) { out.push(line); blank = false; continue; }
      if (/^\s*$/.test(line)) {
        if (!blank) { out.push(''); blank = true; }
        continue;
      }
      if (/^\s*\[[^\]]*\]:\s+\S+\s*$/.test(line)) continue;
      if (/^\s*\|?[\s:|-]+\|[\s:|-]*$/.test(line) && line.indexOf('-') >= 0) continue;
      var body = line
        .replace(/^\s{0,3}#{1,6}\s+/, '')
        .replace(/^\s{0,3}>\s?/, '')
        .replace(/^\s*([-*+]|\d+[.)])\s+/, '');
      if (body === '') continue;
      out.push(stripInlineMarkdown(body));
      blank = false;
    }
    return out.join('\n').replace(/\n{3,}/g, '\n\n').trim();
  }

  /// 行内投影：代码/强调/链接/图片/删除线/HTML 标签。
  function stripInlineMarkdown(text) {
    return String(text)
      .replace(new RegExp('\\u0060([^\\u0060]*)\\u0060', 'g'), '$1')
      .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/\[([^\]]*)\]\[[^\]]*\]/g, '$1')
      .replace(/(\*\*|__)(.+?)\1/g, '$2')
      .replace(/(\*|_)(.+?)\1/g, '$2')
      .replace(/~~(.+?)~~/g, '$1')
      .replace(/<[^>]+>/g, '')
      .replace(/^\s*\|\s*/, '')
      .replace(/\s*\|\s*$/, '')
      .split(/\s*\|\s*/)
      .join('\t')
      .trim();
  }

  /**
   * 由翻译串组装 DetailDocument 的标签；字符串不变时标签保持同一引用。
   * @param copy { title, loading, retry, copy, copied, codeBlock, wrap, unwrap, footnotes }。
   * @returns DetailDocumentLabels。
   */
  function useDetailDocumentLabels(copy) {
    return useMemo(function () {
      var markdown = {
        code: {
          copyLabel: copy.copy,
          copiedLabel: copy.copied,
          toolbarLabels: { codeLabel: copy.codeBlock, wrapLabel: copy.wrap, unwrapLabel: copy.unwrap },
        },
        footnotes: copy.footnotes,
      };
      return { title: copy.title, loading: copy.loading, retry: copy.retry, markdown: markdown };
    }, [copy.title, copy.loading, copy.retry, copy.copy, copy.copied, copy.codeBlock, copy.wrap, copy.unwrap, copy.footnotes]);
  }

  // ==========================================================================
  // CSS module 类名表（local 名与原版 .module.css 完全一致）
  // ==========================================================================

  var BUTTON_CSS = localCss('Button', ['button', 'icon', 'md', 'sm', 'primary', 'ghost', 'outline', 'toolbar']);
  var PILL_CSS = localCss('Pill', ['pill', 'interactive', 'active']);
  var TAG_CSS = localCss('Tag', ['tag']);
  var SWITCH_CSS = localCss('Switch', ['switch', 'thumb']);
  var CHECKBOX_CSS = localCss('Checkbox', ['checkbox', 'control', 'mark']);
  var INPUT_CSS = localCss('Input', ['wrap', 'icon', 'input']);
  var INLINE_EDITOR_CSS = localCss('InlineEditor', ['editor']);
  var SEGMENTED_CONTROL_CSS = localCss('SegmentedControl', ['control', 'indicator', 'tab']);
  var SEGMENTED_TABS_CSS = localCss('SegmentedTabs', ['tabs', 'indicator', 'tab']);
  var STATE_DOT_CSS = localCss('StateDot', ['dot', 'spinner', 'spinnerMotion', 'spinnerTrack', 'spinnerArc', 'step']);
  var DISCLOSURE_CSS = localCss('DisclosureRow', ['root', 'header', 'row', 'leading', 'iconIdle', 'chevronHover', 'title']);
  var SHIMMER_CSS = localCss('TextShimmer', ['root', 'content', 'text', 'decoration', 'sweep', 'highlight']);
  var MARQUEE_CSS = localCss('Marquee', ['text', 'travel']);
  var SHORTCUT_CSS = localCss('ShortcutKeys', ['keys', 'key', 'tooltip', 'separator', 'joined']);
  var TOOLTIP_CSS = localCss('Tooltip', ['bubble', 'label']);
  var MODAL_CSS = localCss('Modal', ['root', 'mask', 'dialog', 'content', 'header', 'title', 'warning', 'warningIcon', 'close', 'description', 'body', 'footer']);
  var RISK_CSS = localCss('RiskConfirmation', ['confirmation', 'confirmationContent', 'description', 'acknowledgement', 'modalAction', 'confirmAction']);
  var MENU_SURFACE_CSS = localCss('MenuSurface', ['surface', 'compact', 'material', 'backing']);
  var MENU_GROUP_CSS = localCss('MenuGroup', ['group', 'start', 'heading']);
  var MENU_CSS = localCss('Menu', ['root', 'list', 'submenu', 'submenuAnchor', 'portal', 'sideTop', 'alignEnd', 'scrollable', 'viewport', 'footer', 'itemWrap', 'item', 'itemIcon', 'itemLabel', 'shortcut', 'shortcutKeys', 'check', 'selected', 'selectedFill', 'danger', 'label', 'separator', 'denseList', 'compactList', 'parentPage']);
  var HOVER_CARD_CSS = localCss('HoverCard', ['root', 'inline', 'card', 'compact', 'preview', 'media', 'fitContent', 'copyable', 'feedback', 'copied', 'status', 'portal', 'bridge']);
  var PATH_LABEL_CSS = localCss('PathLabel', ['path', 'text', 'directory', 'name']);
  var TOAST_CSS = localCss('Toast', ['toast', 'icon', 'success', 'text', 'action']);
  var CONNECTION_CSS = localCss('ConnectionIndicator', ['indicator', 'leaving', 'warning', 'success', 'icon', 'label', 'dots', 'secondDot', 'thirdDot']);
  var USER_BUBBLE_CSS = localCss('UserMessageBubble', ['bubble']);
  var USER_TEXT_CSS = localCss('user-text', ['plainRun', 'refChip', 'slashChip', 'refIcon']);
  var ANIMATED_ROWS_CSS = localCss('AnimatedRows', ['exits']);
  var QUOTE_CSS = localCss('QuotePreview', ['quote', 'quoteMark', 'closeMark', 'marker', 'remove', 'source', 'summary', 'summaryTitle', 'summaryDetail', 'summaryBody', 'inlineBody', 'popoverText', 'visuallyHidden']);
  var LIGHTBOX_CSS = localCss('ImageLightbox', ['backdrop', 'stage', 'mask', 'image', 'close']);
  var PREVIEW_CSS = localCss('ImagePreview', ['frame', 'image', 'status']);
  var ZOOM_CSS = localCss('ZoomControls', ['panel', 'visible', 'controlAnchor', 'zoomButton', 'percent', 'zoomMenu']);

  /// 菜单元数据：原版 MenuSurface 的过渡时长（毫秒）。
  var MENU_TRANSITION_MS = Object.freeze({ enter: 40, dismiss: 80, replace: 10, prepare: 20 });

  /// 文档缩放的固定档位与步长。
  var DOCUMENT_ZOOM = { minimum: 0.25, maximum: 4, step: 0.25, presets: [0.25, 0.5, 1, 1.5, 2] };

  // ==========================================================================
  // 基础控件
  // ==========================================================================

  /**
   * 渲染一个按钮。
   * @param props.variant 视觉家族（默认 ghost）：primary / ghost / outline / toolbar。
   * @param props.size md（36px）或 sm（28px）。
   * @param props.icon 可选的前置 16px 图标节点。
   * @param props.children 按钮文案。
   * @param props.className 追加类名；其余原生属性透传。
   * @returns 宿主的 button 元素。
   */
  function Button(props) {
    var variant = props.variant === undefined ? 'ghost' : props.variant;
    var size = props.size === undefined ? 'md' : props.size;
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'variant' || name === 'size' || name === 'icon' || name === 'className' || name === 'children') continue;
      rest[name] = props[name];
    }
    // 原版把 {...rest} 摊在 type="button" 之后，调用方传的 type 会覆盖默认值。
    if (rest.type === undefined) rest.type = 'button';
    rest.className = clsx(BUTTON_CSS.button, BUTTON_CSS[variant], BUTTON_CSS[size], props.className);
    if (props.icon !== undefined && props.icon !== null) {
      rest.children = [
        jsx('span', { className: BUTTON_CSS.icon, children: props.icon }),
        props.children,
      ];
    } else {
      rest.children = props.children;
    }
    return jsx('button', rest);
  }

  /**
   * 渲染一个胶囊 chip。给了 onClick 就是 button，否则是静态 span。
   * @param props.active 选中/激活态。
   * @param props.className 追加类名。
   * @returns pill 元素。
   */
  function Pill(props) {
    var active = props.active === true;
    if (props.onClick === undefined || props.onClick === null) {
      return jsx('span', { className: clsx(PILL_CSS.pill, active && PILL_CSS.active, props.className), children: props.children });
    }
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'active' || name === 'className' || name === 'children') continue;
      rest[name] = props[name];
    }
    rest.type = 'button';
    rest.className = clsx(PILL_CSS.pill, PILL_CSS.interactive, active && PILL_CSS.active, props.className);
    rest.children = props.children;
    return jsx('button', rest);
  }

  /**
   * 渲染只读胶囊标签（无可点击、无 active）。
   * @param props.tone 调色板：outline（默认）/solid/neutral/quiet/success/info/warning/danger。
   * @param props.className 追加类名。
   * @returns tag 元素。
   */
  function Tag(props) {
    return jsx('span', {
      className: clsx(TAG_CSS.tag, props.className),
      'data-tone': props.tone === undefined ? 'outline' : props.tone,
      children: props.children,
    });
  }

  /**
   * 渲染双态开关（完全受控）。
   * @param props.checked 当前状态。
   * @param props.onChange 收到点击请求的目标状态。
   * @param props.label 本地化无障碍名。
   * @param props.disabled 是否拒绝输入。
   * @returns switch 元素。
   */
  function Switch(props) {
    return jsx('button', {
      type: 'button',
      role: 'switch',
      'aria-checked': props.checked === true,
      'aria-label': props.label,
      'aria-describedby': props.describedBy,
      title: props.title,
      disabled: props.disabled === true,
      autoFocus: props.autoFocus,
      className: clsx(SWITCH_CSS.switch, props.className),
      onClick: function () { props.onChange(props.checked !== true); },
      children: jsx('span', { className: SWITCH_CSS.thumb }),
    });
  }

  /**
   * 渲染带可见标签的原生 checkbox。
   * @param props.checked 当前勾选状态。
   * @param props.onChange 收到请求的勾选状态。
   * @param props.label 本地化可见标签（同时是无障碍名）。
   * @param props.disabled 是否拒绝修改。
   * @param props.modalAutofocus 交给所属 Modal 作初始焦点。
   * @returns 包住 checkbox 的 label。
   */
  function Checkbox(props) {
    return jsx('label', {
      className: clsx(CHECKBOX_CSS.checkbox, props.className),
      title: props.title,
      children: [
        jsx('span', {
          className: CHECKBOX_CSS.control,
          children: [
            jsx('input', {
              type: 'checkbox',
              checked: props.checked === true,
              disabled: props.disabled === true,
              'data-modal-autofocus': props.modalAutofocus === true ? true : undefined,
              onChange: function (event) {
                props.onChange(event && event.target ? event.target.checked === true : !props.checked);
              },
            }),
            jsx('span', {
              className: CHECKBOX_CSS.mark,
              'aria-hidden': 'true',
              children: IconCheckOutlineRegular({ size: 12 }),
            }),
          ],
        }),
        jsx('span', { children: props.label }),
      ],
    });
  }

  /**
   * 渲染单行文本输入（可选前置图标）。
   * @param props.icon 可选的 16px 前置图标节点。
   * @param props.className 追加类名；其余 input 属性透传。
   * @returns 包住 input 的 span。
   */
  function Input(props) {
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'icon' || name === 'className' || name === 'children' || name === 'ref') continue;
      rest[name] = props[name];
    }
    var children = [];
    if (props.icon !== undefined && props.icon !== null) {
      children.push(jsx('span', { className: INPUT_CSS.icon, children: props.icon }));
    }
    children.push(jsx('input', (function () {
      var out = { className: INPUT_CSS.input };
      var key;
      for (key in rest) if (hasOwn.call(rest, key)) out[key] = rest[key];
      return out;
    })()));
    return jsx('span', { className: clsx(INPUT_CSS.wrap, props.className), children: children });
  }

  /**
   * 渲染自适应高度的多行内联编辑器（Enter 保存、Shift+Enter 换行、Esc 取消）。
   * @param props.value 当前草稿文本。
   * @param props.label 本地化无障碍名。
   * @param props.onChange 收到编辑后的文本。
   * @param props.onSave 普通 Enter 触发。
   * @param props.onCancel Escape 触发。
   * @param props.className 追加类名。
   * @returns textarea 元素。
   */
  function InlineEditor(props) {
    return jsx('textarea', {
      autoFocus: true,
      rows: 1,
      className: clsx(INLINE_EDITOR_CSS.editor, props.className),
      'aria-label': props.label,
      value: props.value,
      onChange: function (event) {
        props.onChange(event && event.target ? String(event.target.value) : String(event));
      },
      onKeyDown: function (event) {
        if (!event) return;
        if (event.key === 'Escape') {
          props.onCancel();
          return;
        }
        var composing = event.nativeEvent && event.nativeEvent.isComposing === true;
        if (composing || event.keyCode === 229) return;
        if (event.key !== 'Enter' || event.shiftKey === true) return;
        if (typeof event.preventDefault === 'function') event.preventDefault();
        props.onSave();
      },
    });
  }

  // -- SegmentedControl / SegmentedTabs ---------------------------------------

  var WALK_KEYS = { ArrowLeft: true, ArrowRight: true, ArrowUp: true, ArrowDown: true, Home: true, End: true };

  /// 从当前项按方向键走到下一个可用项（首尾环绕）。
  function walkOption(options, from, key) {
    var enabled = [];
    for (var i = 0; i < options.length; i++) if (options[i].disabled !== true) enabled.push(options[i]);
    if (key === 'Home') return enabled[0];
    if (key === 'End') return enabled[enabled.length - 1];
    var step = key === 'ArrowRight' || key === 'ArrowDown' ? 1 : -1;
    for (var offset = 1; offset < options.length; offset++) {
      var at = ((from + step * offset) % options.length + options.length) % options.length;
      var candidate = options[at];
      if (candidate !== undefined && candidate.disabled !== true) return candidate;
    }
    return undefined;
  }

  /**
   * 渲染等宽分段控件（tablist + 滑动指示条）。
   * @param props.id 所有者基础 id：每个 tab 是 id-value，并声明面板 id-value-panel。
   * @param props.value 选中的值（完全受控）。
   * @param props.options 分段列表（至少两个）。
   * @param props.onChange 点击或方向键请求的值。
   * @param props.label 本地化 tablist 无障碍名。
   * @param props.disabled 锁住所有分段。
   * @returns tablist 元素。
   */
  function SegmentedControl(props) {
    var options = props.options === undefined ? [] : props.options;
    var selected = -1;
    for (var i = 0; i < options.length; i++) if (options[i].value === props.value) { selected = i; break; }
    var style = { '--dsh-segment-count': String(options.length), '--dsh-segment-index': String(selected) };
    var tabs = [];
    for (var t = 0; t < options.length; t++) {
      (function (option, index) {
        var active = option.value === props.value;
        tabs.push(jsx('button', {
          id: String(props.id) + '-' + option.value,
          type: 'button',
          role: 'tab',
          'aria-selected': active,
          'aria-controls': String(props.id) + '-' + option.value + '-panel',
          tabIndex: active ? 0 : -1,
          disabled: props.disabled === true || option.disabled === true,
          title: option.title,
          className: SEGMENTED_CONTROL_CSS.tab,
          onClick: function () { if (!active) props.onChange(option.value); },
          onKeyDown: function (event) {
            if (!event || WALK_KEYS[event.key] !== true) return;
            if (typeof event.preventDefault === 'function') event.preventDefault();
            var target = walkOption(options, index, event.key);
            if (target !== undefined && target.value !== props.value) props.onChange(target.value);
          },
          children: option.label,
        }));
      })(options[t], t);
    }
    var children = [jsx('span', { 'aria-hidden': 'true', className: SEGMENTED_CONTROL_CSS.indicator })];
    for (var k = 0; k < tabs.length; k++) children.push(tabs[k]);
    return jsx('div', {
      role: 'tablist',
      'aria-label': props.label,
      className: clsx(SEGMENTED_CONTROL_CSS.control, props.className),
      style: style,
      children: children,
    });
  }

  /**
   * 渲染等宽受控 tab（Pill 行 + 滑动指示条）。
   * @param props.items 非空的 tab 列表，每项 { value, label, id, panelId }。
   * @param props.value 选中的值（必须属于 items）。
   * @param props.onChange 选择请求（含 Left/Right/Home/End）。
   * @param props.label 本地化 tablist 无障碍名。
   * @param props.size sm（30px）或 md（34px）。
   * @returns tablist 元素（不含面板）。
   */
  function SegmentedTabs(props) {
    var items = props.items === undefined ? [] : props.items;
    var selectedIndex = -1;
    for (var i = 0; i < items.length; i++) if (items[i].value === props.value) { selectedIndex = i; break; }
    var size = props.size === undefined ? 'md' : props.size;
    var tabs = [];
    for (var t = 0; t < items.length; t++) {
      (function (item, index) {
        tabs.push(Pill({
          id: item.id,
          role: 'tab',
          className: SEGMENTED_TABS_CSS.tab,
          'aria-selected': props.value === item.value,
          'aria-controls': item.panelId,
          tabIndex: props.value === item.value ? 0 : -1,
          onClick: function () { props.onChange(item.value); },
          onKeyDown: function (event) {
            if (!event) return;
            var next;
            if (event.key === 'ArrowLeft') next = (index + items.length - 1) % items.length;
            else if (event.key === 'ArrowRight') next = (index + 1) % items.length;
            else if (event.key === 'Home') next = 0;
            else if (event.key === 'End') next = items.length - 1;
            else return;
            if (typeof event.preventDefault === 'function') event.preventDefault();
            if (typeof event.stopPropagation === 'function') event.stopPropagation();
            var nextItem = items[next];
            if (nextItem === undefined) return;
            props.onChange(nextItem.value);
          },
          children: item.label,
        }));
      })(items[t], t);
    }
    var children = [jsx('span', {
      className: SEGMENTED_TABS_CSS.indicator,
      'aria-hidden': 'true',
      style: {
        width: 'calc((100% - 2 * var(--segmented-tabs-inset)) / ' + items.length + ')',
        transform: 'translateX(' + (selectedIndex * 100) + '%)',
      },
    })];
    for (var k = 0; k < tabs.length; k++) children.push(tabs[k]);
    return jsx('div', {
      role: 'tablist',
      'data-size': size,
      'aria-label': props.label,
      className: clsx(SEGMENTED_TABS_CSS.tabs, props.className),
      // 原版：repeat(n, minmax(0, 1fr)) —— 之前每个轨道都拼了一次，列数翻倍。
      style: { gridTemplateColumns: 'repeat(' + items.length + ', minmax(0, 1fr))' },
      children: children,
    });
  }

  /**
   * 渲染状态点。
   * @param props.state done / warning / ongoing / error / idle。
   * @param props.size 外径（px）；ongoing 默认 14，其余 10。
   * @param props.appearance dot（默认）或 step。
   * @returns 状态点元素（aria-hidden，需与文本搭配）。
   */
  function StateDot(props) {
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
    var step = props.appearance === 'step';
    return jsx('span', {
      className: clsx(step ? STATE_DOT_CSS.step : STATE_DOT_CSS.dot, props.className),
      'data-state': props.state,
      style: { width: edge, height: edge },
      'aria-hidden': 'true',
      children: step && props.state === 'done' ? IconCheckOutlineRegular({ size: edge - 2 }) : undefined,
    });
  }

  // ==========================================================================
  // 折叠行 / 微光 / 跑马灯 / 键帽
  // ==========================================================================

  /// 文字微光的「装饰副本」通道：嵌套实例继承外层活动状态（与原版同构）。
  var DecorativeCopy = createContext(undefined);

  /// 一个文本片段；装饰副本里字符串走 data-shimmer-text 伪元素。
  function ShimmerText(props) {
    var decorative = useContext(DecorativeCopy);
    var generated = decorative === true && typeof props.children === 'string';
    return jsx('span', {
      className: clsx(SHIMMER_CSS.text, props.className),
      'data-shimmer-text': generated ? props.children : undefined,
      children: generated ? undefined : props.children,
    });
  }

  /**
   * 渲染带一处共享高光的文本（保留可选中、可读的内容）。
   * @param props.children 文本或包含嵌套 TextShimmer 的展示内容。
   * @param props.active 是否播放（嵌套实例继承外层）。
   * @param props.className 追加类名。
   * @param props.contentClassName 同时作用于基础内容与装饰内容的布局类。
   * @returns 文本容器。
   */
  function TextShimmer(props) {
    var decorative = useContext(DecorativeCopy);
    if (decorative !== undefined) return ShimmerText({ className: props.className, children: props.children });
    var content = typeof props.children === 'string'
      ? ShimmerText({ children: props.children })
      : props.children;
    var active = props.active === true;
    var children = [
      jsx(DecorativeCopy.Provider, {
        value: false,
        children: jsx('span', { className: clsx(SHIMMER_CSS.content, props.contentClassName), children: content }),
      }),
    ];
    if (active) {
      children.push(jsx('span', {
        className: SHIMMER_CSS.decoration,
        'aria-hidden': 'true',
        inert: '',
        children: jsx('span', {
          className: SHIMMER_CSS.sweep,
          children: jsx(DecorativeCopy.Provider, {
            value: true,
            children: jsx('span', {
              className: clsx(SHIMMER_CSS.content, SHIMMER_CSS.highlight, props.contentClassName),
              children: content,
            }),
          }),
        }),
      }));
    }
    return jsx('span', {
      className: clsx(SHIMMER_CSS.root, props.className),
      'data-shimmer': active ? true : undefined,
      children: children,
    });
  }

  /**
   * 渲染单行可裁剪文本：静止时省略号，跑马灯时内层 span 平移。
   * @param props.className 追加类名；其余属性透传。
   * @returns 外层 span（内层 span.travel 承载文本）。
   */
  function MarqueeText(props) {
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'className' || name === 'children' || name === 'ref') continue;
      rest[name] = props[name];
    }
    rest.className = clsx(MARQUEE_CSS.text, props.className);
    rest.children = jsx('span', { className: MARQUEE_CSS.travel, children: props.children });
    return jsx('span', rest);
  }

  /**
   * 渲染一条命令的键帽（不拥有绑定默认值，也不拥有本地化文案）。
   * @param props.keys 生效的按键标签。
   * @param props.variant plain（默认，不装盒）或 tooltip（键帽 + 组合合并）。
   * @param props.className 追加类名。
   * @returns 键帽容器。
   */
  function ShortcutKeys(props) {
    var keys = props.keys === undefined ? [] : props.keys;
    var variant = props.variant === undefined ? 'plain' : props.variant;
    var joined = variant === 'tooltip' && keys.indexOf('+') >= 0;
    var children = [];
    for (var i = 0; i < keys.length; i++) {
      children.push(jsx('kbd', {
        className: keys[i] === '+' ? SHORTCUT_CSS.separator : SHORTCUT_CSS.key,
        children: keys[i],
      }, 'k' + i));
    }
    return jsx('span', {
      className: clsx(SHORTCUT_CSS.keys, variant === 'tooltip' && SHORTCUT_CSS.tooltip, joined && SHORTCUT_CSS.joined, props.className),
      children: children,
    });
  }

  /**
   * 渲染一行折叠头与受控展开内容。
   * @param props.icon 前置图标（收起时可能在悬停时换成箭头）。
   * @param props.title 标题文本。
   * @param props.open 是否展开。
   * @param props.expandable 是否可展开。
   * @param props.onToggle 展开/收起回调。
   * @param props.running 整行随操作进行中播放微光。
   * @param props.expandOnRowClick 整行作为展开目标。
   * @param props.previewChevron 收起时悬停把图标换成箭头（默认同 expandable）。
   * @param props.keepContentWhenOpen 展开时仍保留 collapsedContent。
   * @param props.collapsedContent 收起时的附加内容。
   * @param props.headerAccessory 标题旁的独立动作（不在展开目标内）。
   * @returns 折叠行。
   */
  function DisclosureRow(props) {
    var expandable = props.expandable === true;
    var rowExpands = expandable && props.expandOnRowClick === true;
    var previewChevron = props.previewChevron === undefined ? expandable : props.previewChevron === true;
    var open = props.open === true;
    var leading;
    if (open) {
      leading = IconChevronUpOutlineRegular({ className: props.chevronClassName });
    } else if (previewChevron) {
      leading = fragment([
        jsx('span', { className: DISCLOSURE_CSS.iconIdle, children: props.icon }),
        IconChevronDownOutlineRegular({ className: clsx(props.chevronClassName, DISCLOSURE_CSS.chevronHover) }),
      ]);
    } else {
      leading = props.icon;
    }
    var leadingNode = expandable && !rowExpands
      ? jsx('button', {
        type: 'button',
        className: clsx(DISCLOSURE_CSS.leading, props.leadingClassName),
        'aria-label': props.title,
        'aria-expanded': open,
        onClick: function (event) {
          if (event && typeof event.stopPropagation === 'function') event.stopPropagation();
          props.onToggle();
        },
        children: leading,
      })
      : jsx('span', { className: clsx(DISCLOSURE_CSS.leading, props.leadingClassName), children: leading });
    var rowChildren = [
      leadingNode,
      TextShimmer({
        active: props.running === true,
        className: props.contentClassName,
        contentClassName: props.contentLayoutClassName,
        children: [
          TextShimmer({ className: clsx(DISCLOSURE_CSS.title, props.titleClassName), children: props.title }),
          (props.keepContentWhenOpen === true || !open) ? props.collapsedContent : undefined,
        ],
      }),
    ];
    var rowProps = {
      className: clsx(DISCLOSURE_CSS.row, props.rowClassName),
      'data-disclosure-row': true,
      'data-expandable': rowExpands ? true : undefined,
      children: rowChildren,
    };
    if (rowExpands) {
      rowProps.role = 'button';
      rowProps.tabIndex = 0;
      rowProps['aria-expanded'] = open;
      rowProps.onClick = function () { props.onToggle(); };
      rowProps.onKeyDown = function (event) {
        if (!event) return;
        if (event.key !== 'Enter' && event.key !== ' ') return;
        if (typeof event.preventDefault === 'function') event.preventDefault();
        props.onToggle();
      };
    }
    var headerChildren = [jsx('div', rowProps)];
    if (props.headerAccessory !== undefined) headerChildren.push(props.headerAccessory);
    return jsx('div', {
      className: clsx(DISCLOSURE_CSS.root, props.className),
      'data-open': open ? true : undefined,
      children: [
        jsx('div', {
          className: DISCLOSURE_CSS.header,
          'data-disclosure-header': true,
          'data-has-accessory': props.headerAccessory !== undefined && props.headerAccessory !== null ? true : undefined,
          children: headerChildren,
        }),
        open ? props.children : undefined,
      ],
    });
  }

  // ==========================================================================
  // Tooltip（退化：锚点带 data-tooltip，气泡只在显式 open 时输出）
  // ==========================================================================

  /// 嵌套 tooltip 的抑制通道（原版导出 TooltipSuppression，未在 index.ts 里公开）。
  var TooltipSuppression = createContext(null);

  /**
   * 给锚点元素挂一个悬停/聚焦提示。原版用 cloneElement 注入指针与焦点处理器并
   * 计算定位；QuickJS 宿主没有指针事件与 getBoundingClientRect，所以这里：
   *   * 把 label/side/shortcutKeys 写进锚点的 data-tooltip / data-tooltip-side；
   *   * 只有显式传 open 时才渲染气泡（结构、类名与原版一致）。
   * @param props.label 气泡文本（字符串或返回字符串的函数）。
   * @param props.shortcutKeys 键帽标签。
   * @param props.side 期望方位（默认 right）。
   * @param props.align bottom/top 气泡的水平对齐（默认 center）。
   * @param props.disabled 为 true 时不显示。
   * @param props.open 宿主可直接控制气泡是否显示（原版没有这个 prop）。
   * @param props.maxWidth 气泡最大宽度（px）。
   * @param props.children 单个锚点元素。
   * @returns 锚点（带 data-tooltip）与可选气泡。
   */
  function Tooltip(props) {
    var label = typeof props.label === 'function' ? props.label() : props.label;
    var side = props.side === undefined ? 'right' : props.side;
    var disabled = props.disabled === true;
    var visible = props.open === true && !disabled;
    var anchorProps = {
      'data-tooltip': disabled ? undefined : label,
      'data-tooltip-side': disabled ? undefined : side,
      'data-tooltip-align': props.align,
    };
    var anchor = cloneElement(props.children, anchorProps);
    if (!visible) return anchor;
    var bubbleChildren = [];
    if (label) bubbleChildren.push(jsx('span', { className: TOOLTIP_CSS.label, children: label }));
    if (props.shortcutKeys !== undefined && props.shortcutKeys.length > 0) {
      bubbleChildren.push(ShortcutKeys({ keys: props.shortcutKeys, variant: 'tooltip' }));
    }
    var bubble = jsx('span', {
      className: TOOLTIP_CSS.bubble,
      'data-side': side,
      'data-align': props.align === undefined ? 'center' : props.align,
      'data-portal': props.portal === true ? true : undefined,
      'data-pinned': props.pinned === true ? true : undefined,
      'data-has-shortcut': props.shortcutKeys !== undefined && props.shortcutKeys.length > 0 ? true : undefined,
      role: 'tooltip',
      'aria-label': props.shortcutKeys !== undefined && props.shortcutKeys.length > 0
        ? [label === undefined || label === null ? '' : label].concat(props.shortcutKeys).filter(Boolean).join(' ')
        : undefined,
      style: props.maxWidth === undefined ? undefined : { maxWidth: 'min(' + props.maxWidth + 'px, calc(100vw - 24px))' },
      children: bubbleChildren,
    });
    return fragment([anchor, bubble]);
  }

  // ==========================================================================
  // Modal / RiskConfirmation
  // ==========================================================================

  /**
   * 渲染居中模态对话框。宿主没有 portal：整棵树直接内联，用 data-modal 标记，
   * 由宿主决定是否提升到覆盖层（原版 createPortal 到 document.body）。
   * @param props.open 是否显示。
   * @param props.onClose 关闭命令（Escape、遮罩点击、关闭按钮）。
   * @param props.title 对话框标题（同时是 aria-label）。
   * @param props.tone warning 时标题带警告图标。
   * @param props.closeLabel 本地化关闭按钮名；headless 时不传。
   * @param props.description 标题下的补充说明。
   * @param props.children 主体内容。
   * @param props.footer 动作行。
   * @param props.headless 直接在卡片里渲染 children（无默认头/关闭/主体框）。
   * @returns 关闭时为 null，否则覆盖层树。
   */
  function Modal(props) {
    useModalLayer({ current: null }, props.open === true, props.onClose === undefined ? function () {} : props.onClose);
    if (props.open !== true) return null;
    var headless = props.headless === true;
    var dialogChildren;
    if (headless) {
      dialogChildren = props.children;
    } else {
      var titleChildren = [];
      if (props.tone === 'warning') {
        titleChildren.push(IconWarningOutlineRegular({ size: 18, className: MODAL_CSS.warningIcon }));
      }
      titleChildren.push(props.title);
      var contentChildren = [
        jsx('div', {
          className: MODAL_CSS.header,
          children: [
            jsx('h2', { className: MODAL_CSS.title, children: titleChildren }),
            jsx('button', {
              type: 'button',
              className: MODAL_CSS.close,
              'aria-label': props.closeLabel,
              onClick: props.onClose,
              children: IconCloseOutlineRegular({ size: 14 }),
            }),
          ],
        }),
      ];
      if (props.description !== undefined && props.description !== '') {
        contentChildren.push(jsx('p', { className: MODAL_CSS.description, children: props.description }));
      }
      if (props.children !== undefined) {
        contentChildren.push(jsx('div', { className: MODAL_CSS.body, children: props.children }));
      }
      dialogChildren = [jsx('div', {
        className: clsx(MODAL_CSS.content, props.contentClassName),
        children: contentChildren,
      })];
      if (props.footer !== undefined) {
        dialogChildren.push(jsx('div', { className: MODAL_CSS.footer, children: props.footer }));
      }
    }
    return jsx('div', {
      className: MODAL_CSS.root,
      role: 'presentation',
      'data-modal': true,
      onKeyDownCapture: props.onKeyDownCapture,
      children: [
        jsx('div', {
          className: MODAL_CSS.mask,
          'aria-hidden': 'true',
          style: props.backdropBlur === false ? { backdropFilter: 'none' } : undefined,
          onClick: props.onClose,
        }),
        jsx('div', {
          tabIndex: -1,
          'data-shortcut-modal': props.shortcutModal,
          'data-modal-dialog': true,
          className: clsx(MODAL_CSS.dialog, !headless && props.tone === 'warning' && MODAL_CSS.warning, props.className),
          role: 'dialog',
          'aria-modal': 'true',
          'aria-label': props.title,
          children: dialogChildren,
        }),
      ],
    });
  }

  /**
   * 渲染一个风险确认对话框：勾选致谢后才能确认。
   * @param props.open 是否显示。
   * @param props.title 标题。
   * @param props.description 说明。
   * @param props.acknowledgeLabel 勾选项文案。
   * @param props.cancelLabel 取消按钮文案。
   * @param props.closeLabel 关闭按钮无障碍名。
   * @param props.confirmLabel 确认按钮文案。
   * @param props.acknowledged 是否已勾选（受控）。
   * @param props.disabled 是否锁住所有控件。
   * @param props.onAcknowledgedChange 勾选变化。
   * @param props.onCancel 取消。
   * @param props.onConfirm 确认。
   * @returns 警告语气的 Modal。
   */
  function RiskConfirmation(props) {
    return Modal({
      open: props.open,
      onClose: props.onCancel,
      title: props.title,
      tone: 'warning',
      closeLabel: props.closeLabel,
      className: RISK_CSS.confirmation,
      contentClassName: RISK_CSS.confirmationContent,
      footer: fragment([
        Button({ variant: 'outline', className: RISK_CSS.modalAction, onClick: props.onCancel, children: props.cancelLabel }),
        Button({
          variant: 'primary',
          className: RISK_CSS.confirmAction,
          disabled: props.disabled === true || props.acknowledged !== true,
          onClick: props.onConfirm,
          children: props.confirmLabel,
        }),
      ]),
      children: [
        jsx('p', { className: RISK_CSS.description, children: props.description }),
        Checkbox({
          className: RISK_CSS.acknowledgement,
          checked: props.acknowledged === true,
          disabled: props.disabled === true,
          modalAutofocus: true,
          label: props.acknowledgeLabel,
          onChange: props.onAcknowledgedChange,
        }),
      ],
    });
  }

  // ==========================================================================
  // 菜单（MenuSurface / MenuGroup / Menu / MenuItemButton）
  // ==========================================================================

  /**
   * 渲染菜单材质容器（半透明表面 + 背景材质层）。
   * 原版在 macOS 上再挂一层 backing portal；宿主没有 portal，backing 直接内联，
   * 由 data-menu-backing 让宿主决定放哪一层。
   * @param props.compact 用紧凑几何（外圆角更小）。
   * @param props.phase 淡入淡出阶段：enter / dismiss / replace。
   * @param props.className 追加类名；其余 div 属性透传。
   * @returns 菜单表面元素。
   */
  function MenuSurface(props) {
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'compact' || name === 'phase' || name === 'className' || name === 'children' ||
          name === 'style' || name === 'ref') continue;
      rest[name] = props[name];
    }
    rest['data-menu-material'] = 'translucent';
    rest['data-menu-phase'] = props.phase;
    rest.className = clsx(MENU_SURFACE_CSS.surface, props.compact === true && MENU_SURFACE_CSS.compact, props.className);
    // 原版在 surface/backing 上挂同一组 CSS 自定义属性：一个实例级 anchor-name 与
    // 三段过渡时长。CSS 里的 position-anchor:var(--dsh-menu-anchor) 依赖它们，
    // 缺了就退化成静态定位（菜单会掉到视口左上角）。
    var anchorVars = {
      '--dsh-menu-anchor': '--dsh-menu-' + String(useId()).replace(/:/g, ''),
      '--dsh-menu-enter': MENU_TRANSITION_MS.enter + 'ms',
      '--dsh-menu-dismiss': MENU_TRANSITION_MS.dismiss + 'ms',
      '--dsh-menu-replace': MENU_TRANSITION_MS.replace + 'ms',
    };
    rest.style = mergeStyle(props.style, anchorVars);
    rest.children = [
      jsx('div', { 'aria-hidden': 'true', className: MENU_SURFACE_CSS.material }),
      props.children,
      jsx('div', {
        'aria-hidden': 'true',
        'data-menu-backing': true,
        'data-menu-phase': props.phase,
        className: clsx(MENU_SURFACE_CSS.backing, props.compact === true && MENU_SURFACE_CSS.compact),
        style: mergeStyle(undefined, anchorVars, props.style === undefined ? undefined : { visibility: props.style.visibility }),
      }),
    ];
    return jsx('div', rest);
  }

  /**
   * 渲染带标题的菜单分组。
   * @param props.label 本地化分组标题。
   * @param props.children 分组内容（菜单行）。
   * @returns section[role=group]。
   */
  function MenuGroup(props) {
    var headingId = useId();
    return jsx('section', {
      role: 'group',
      'aria-labelledby': headingId,
      'data-menu-group': true,
      className: MENU_GROUP_CSS.group,
      children: [
        jsx('span', { 'aria-hidden': 'true', 'data-menu-group-start': true, className: MENU_GROUP_CSS.start }),
        jsx('div', { id: headingId, 'data-menu-group-heading': true, className: MENU_GROUP_CSS.heading, children: props.label }),
        props.children,
      ],
    });
  }

  /**
   * 渲染一行菜单项（button[role=menuitem]）。
   * @param props.children 可见行标签。
   * @param props.shortcut 生效的键位 { keys, aria }。
   * @param props.icon 前置图标。
   * @param props.current 该行代表当前页面/视图。
   * @param props.disabled 是否不可激活。
   * @param props.disabledReason 不可激活的原因（tooltip + 描述）。
   * @param props.danger 破坏性行（错误色）。
   * @param props.separatorBefore 本行之前画分隔线。
   * @param props.onSelect 行激活回调（MenuItemButton 的形态）。
   * @param props.onClick 原生点击（数据行传入）。
   * @returns 一行菜单项。
   */
  function MenuRow(props) {
    var reasonId = useId();
    var explained = props.disabled === true && props.disabledReason !== undefined;
    var button = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'children' || name === 'icon' || name === 'shortcut' || name === 'current' ||
          name === 'disabled' || name === 'disabledReason' || name === 'danger' || name === 'separatorBefore' ||
          name === 'selected' || name === 'selection' || name === 'reserveIcon' || name === 'decorativeIcon' ||
          name === 'wrapperProps' || name === 'onSelect') continue;
      button[name] = props[name];
    }
    if (typeof props.onSelect === 'function' && typeof button.onClick !== 'function') button.onClick = props.onSelect;
    button.type = 'button';
    button.role = 'menuitem';
    button.className = clsx(
      MENU_CSS.item,
      props.selected === true && (props.selection === 'fill' ? MENU_CSS.selectedFill : MENU_CSS.selected),
      props.danger === true && MENU_CSS.danger,
    );
    button.disabled = props.disabled === true && !explained;
    button['aria-disabled'] = explained ? true : undefined;
    button['aria-describedby'] = explained ? reasonId : undefined;
    button['aria-keyshortcuts'] = props.shortcut === undefined ? undefined : props.shortcut.aria;
    button['aria-current'] = props.current === true ? 'page' : undefined;
    if (explained) button.onClick = undefined;
    var inner = [];
    if (props.icon !== undefined || props.reserveIcon === true) {
      inner.push(jsx('span', {
        'aria-hidden': props.decorativeIcon === false ? undefined : true,
        className: MENU_CSS.itemIcon,
        children: props.icon,
      }));
    }
    inner.push(jsx('span', { className: MENU_CSS.itemLabel, children: props.children }));
    if (props.shortcut !== undefined) {
      inner.push(jsx('span', {
        'aria-hidden': 'true',
        className: MENU_CSS.shortcut,
        children: ShortcutKeys({ keys: props.shortcut.keys, className: MENU_CSS.shortcutKeys }),
      }));
    }
    if (props.selected === true && (props.selection === undefined || props.selection === 'check')) {
      inner.push(IconCheckOutlineRegular({ className: MENU_CSS.check }));
    }
    if (button['aria-haspopup'] === 'menu') {
      inner.push(IconChevronRightOutlineRegular({ 'aria-hidden': 'true', className: MENU_CSS.check }));
    }
    button.children = inner;
    var wrapperChildren = [];
    if (props.separatorBefore === true) {
      wrapperChildren.push(jsx('div', { className: MENU_CSS.separator, role: 'separator' }));
    }
    // 原版：<Tooltip label={disabledReason ?? ''} disabled={!explained} side="bottom"> 包住行按钮，
    // 让被禁用但有原因的行仍能悬停看到解释。Tooltip 在这里只注入 data-tooltip* 标记。
    wrapperChildren.push(Tooltip({
      label: props.disabledReason === undefined ? '' : props.disabledReason,
      disabled: !explained,
      side: 'bottom',
      maxWidth: 300,
      portal: true,
      children: jsx('button', button),
    }));
    if (explained) {
      wrapperChildren.push(jsx('span', { id: reasonId, hidden: true, children: props.disabledReason }));
    }
    var wrapperProps = props.wrapperProps === undefined || props.wrapperProps === null ? {} : props.wrapperProps;
    var wrapper = {};
    for (name in wrapperProps) if (hasOwn.call(wrapperProps, name)) wrapper[name] = wrapperProps[name];
    wrapper.className = MENU_CSS.itemWrap;
    wrapper.children = wrapperChildren;
    return jsx('div', wrapper);
  }

  /**
   * 渲染一行由组件而不是数据描述的菜单项（Menu 的 children 用法）。
   * @param props.children 可见行标签。
   * @param props.shortcut 键位。
   * @param props.icon 前置图标。
   * @param props.current 是否当前页。
   * @param props.disabled 是否不可激活。
   * @param props.disabledReason 不可激活原因。
   * @param props.danger 是否破坏性行。
   * @param props.separatorBefore 是否先画分隔线。
   * @param props.onSelect 行激活回调。
   * @returns 一行菜单项。
   */
  function MenuItemButton(props) {
    var rest = {};
    for (var name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'onSelect') continue;
      rest[name] = props[name];
    }
    rest.decorativeIcon = false;
    rest.onSelect = props.onSelect;
    return MenuRow(rest);
  }

  /// 分隔线 / 分组标题这类不可交互条目。
  function renderMenuDecoration(entry, key) {
    if (entry.type === 'separator') return jsx('div', { className: MENU_CSS.separator, role: 'separator' }, key);
    return jsx('div', { className: MENU_CSS.label, role: 'presentation', children: entry.text }, key);
  }

  /**
   * 上下文菜单里给每一组带图标的行补齐图标列（原版 menuIconColumns）。
   * @param entries 一个菜单区域里的条目。
   * @param contextual 是否按上下文菜单对齐图标。
   * @returns 需要预留图标列的条目集合（用数组承载，避免 Set 的序列化问题）。
   */
  function menuIconColumns(entries, contextual) {
    var aligned = [];
    if (contextual !== true) return aligned;
    var group = [];
    var finish = function () {
      var hasIcon = false;
      for (var i = 0; i < group.length; i++) {
        if (group[i].type === undefined && group[i].icon !== undefined) { hasIcon = true; break; }
      }
      if (hasIcon) for (var j = 0; j < group.length; j++) aligned.push(group[j]);
      group = [];
    };
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].type === 'separator') finish();
      else group.push(entries[i]);
    }
    finish();
    return aligned;
  }

  /**
   * 渲染锚定下拉菜单。
   * 原版用 pointerdown/键盘监听、CSS anchor 定位与 portal；宿主没有 DOM 事件，
   * 所以这里只产出**结构**：root 包住 anchor，list 是 MenuSurface（role=menu），
   * 每个数据行是 MenuRow。侧边子菜单退化为 aria-haspopup 标记。
   * @param props.open 是否展开（受控）。
   * @param props.anchor 触发器节点（原地渲染）。
   * @param props.items 数据行与分隔/标题（默认空）。
   * @param props.children 组件行（在数据行之后）。
   * @param props.footer 固定在滚动区下方的行。
   * @param props.selectedId 显示为选中的行 id。
   * @param props.selectedIds 多组选项时显示为选中的行 id。
   * @param props.onSelect 数据行激活回调。
   * @param props.onClose 关闭命令。
   * @param props.align start（默认）/ end。
   * @param props.side bottom（默认）/ top / right。
   * @param props.dense 收紧行距。
   * @param props.compact 紧凑排版。
   * @param props.selection check（默认，尾部勾）/ fill（行底色）。
   * @param props.contextual 指针定位的上下文菜单。
   * @returns 锚点包装 + 条件渲染的菜单卡片。
   */
  function Menu(props) {
    var open = props.open === true;
    var items = props.items === undefined ? [] : props.items;
    var footer = props.footer === undefined ? [] : props.footer;
    var align = props.align === undefined ? 'start' : props.align;
    var side = props.side === undefined ? 'bottom' : props.side;
    var selection = props.selection === undefined ? 'check' : props.selection;
    var contextual = props.contextual === true;
    var columns = menuIconColumns(items, contextual);
    var footerColumns = menuIconColumns(footer, contextual);
    var makeEntry = function (entry, index, list) {
      if (entry.type !== undefined) return renderMenuDecoration(entry, 'e' + index);
      var hasSub = entry.submenu !== undefined && entry.submenu.length > 0;
      var reserved = false;
      for (var i = 0; i < list.length; i++) if (list[i] === entry) { reserved = true; break; }
      var selected = entry.id === props.selectedId ||
        (props.selectedIds !== undefined && props.selectedIds !== null && props.selectedIds.indexOf(entry.id) >= 0);
      return MenuRow({
        key: entry.id,
        children: entry.label,
        icon: entry.icon,
        reserveIcon: reserved,
        disabled: entry.disabled,
        disabledReason: entry.disabledReason,
        danger: entry.danger,
        shortcut: entry.shortcut,
        selected: selected,
        selection: selection,
        'aria-haspopup': hasSub ? 'menu' : undefined,
        // 原版由子菜单内部状态决定；宿主没有 SubmenuPanel，只在 owner 给出
        // submenuOpenId 时才声明，未给出时保持 undefined（而不是恒 false）。
        'aria-expanded': hasSub && props.submenuOpenId !== undefined ? entry.id === props.submenuOpenId : undefined,
        onClick: function () {
          if (hasSub) return;
          if (typeof props.onSelect === 'function') props.onSelect(entry.id);
        },
      });
    };
    var listChildren = [];
    for (var i = 0; i < items.length; i++) listChildren.push(makeEntry(items[i], i, columns));
    if (props.children !== undefined) listChildren.push(props.children);
    var listInner = [jsx('div', { className: MENU_CSS.viewport, role: 'presentation', children: listChildren })];
    if (footer.length > 0) {
      var footerChildren = [];
      for (var f = 0; f < footer.length; f++) footerChildren.push(makeEntry(footer[f], f, footerColumns));
      listInner.push(jsx('div', { className: MENU_CSS.footer, role: 'presentation', children: footerChildren }));
    }
    var list = open ? MenuSurface({
      compact: props.compact === true,
      className: clsx(MENU_CSS.list, MENU_CSS.scrollable, props.listClassName,
        props.dense === true && MENU_CSS.denseList,
        props.compact === true && MENU_CSS.compactList,
        props.portal === true && MENU_CSS.portal,
        side === 'top' && props.portal !== true && MENU_CSS.sideTop,
        align === 'end' && props.portal !== true && MENU_CSS.alignEnd),
      'data-anchor-side': props.portal === true ? side : undefined,
      'data-anchor-align': props.portal === true ? align : undefined,
      'data-match-anchor-width': props.portal === true && props.minWidthFromAnchor === true ? '' : undefined,
      role: props.exiting === undefined ? 'menu' : undefined,
      'aria-hidden': props.exiting === undefined ? undefined : true,
      'data-context-menu': contextual ? '' : undefined,
      // 原版：phase = contextual ? (exiting ?? 'enter') : undefined —— 上下文菜单
      // 首次打开也要走进场动画，否则 MenuSurface 的 enter 关键帧永远不跑。
      phase: contextual ? (props.exiting === undefined ? 'enter' : props.exiting) : undefined,
      children: listInner,
    }) : null;
    return jsx('span', {
      className: clsx(MENU_CSS.root, props.className),
      'data-menu-open': open ? true : undefined,
      children: [props.anchor, list],
    });
  }

  // ==========================================================================
  // HoverCard / HoverCardGroup（悬停要有宿主定时器，这里退化为受控/默认展开）
  // ==========================================================================

  /**
   * 渲染锚点 + 悬停预览卡片。原版用 openDelayMs 计时并做视口定位；宿主没有
   * 指针事件，所以卡片是否渲染由 props.open（新增）或 props.defaultOpen 决定，
   * 锚点始终带 data-hover-card 让宿主管悬停。
   * @param props.anchor 悬停目标（原地渲染）。
   * @param props.content 卡片内容。
   * @param props.variant compact（默认）或 preview。
   * @param props.inline 锚点在正文里，预览内联展示。
   * @param props.fitContent 内联卡片按内容宽度。
   * @param props.disabled 抑制打开。
   * @param props.copyText 可复制的主值。
   * @param props.copyLabel 复制动作的无障碍名前缀。
   * @param props.copiedLabel 复制成功的可见文案。
   * @param props.open 受控展开（宿主驱动；原版没有这个 prop）。
   * @param props.defaultOpen 初始展开。
   * @returns 锚点包装 + 条件渲染的卡片。
   */
  function HoverCard(props) {
    var variant = props.variant === undefined ? 'compact' : props.variant;
    var inline = props.inline === true;
    var compact = variant !== 'preview' && !inline;
    var open = props.open !== undefined ? props.open === true : props.defaultOpen === true;
    if (props.disabled === true) open = false;
    var copyable = props.copyText !== undefined;
    var cardClassName = clsx(
      HOVER_CARD_CSS.card,
      compact && HOVER_CARD_CSS.compact,
      variant === 'preview' && HOVER_CARD_CSS.preview,
      inline && HOVER_CARD_CSS.media,
      inline && props.fitContent === true && HOVER_CARD_CSS.fitContent,
      copyable && HOVER_CARD_CSS.copyable,
    );
    var card = open ? jsx('div', {
      className: cardClassName,
      'data-closing': props.closing === true ? true : undefined,
      role: copyable ? 'button' : undefined,
      tabIndex: copyable ? 0 : undefined,
      'aria-label': copyable ? (props.copyLabel === undefined ? '' : props.copyLabel + ': ') + props.copyText : undefined,
      style: { '--dsh-hover-preview-fade': '100ms' },
      onClick: copyable ? function () { writeClipboardToHost(props.copyText); } : undefined,
      children: props.content,
    }) : null;
    var children = [props.anchor];
    if (open && copyable) {
      children.push(jsx('span', { className: HOVER_CARD_CSS.status, role: 'status' }));
    }
    if (card !== null) {
      children.push(jsx('span', {
        className: HOVER_CARD_CSS.portal,
        'data-hover-card-portal': true,
        children: card,
      }));
    }
    return jsx('span', {
      className: clsx(HOVER_CARD_CSS.root, inline && HOVER_CARD_CSS.inline),
      'data-hover-card': open ? 'open' : (props.disabled === true ? 'disabled' : 'closed'),
      children: children,
    });
  }

  /**
   * 渲染一组共享首次停留时长的 HoverCard 容器。宿主没有指针事件：只保留容器
   * 与 data-hover-card-group 标记，协调状态由宿主维护。
   * @param props.children 列表内容（含 opt-in 的 HoverCard）。
   * @param props.className 列表容器类名。
   * @param props.as 容器标签（div 默认；span 保持内联排布）。
   * @returns 列表容器。
   */
  function HoverCardGroup(props) {
    var Container = props.as === 'span' ? 'span' : 'div';
    return jsx(Container, {
      className: props.className,
      'data-hover-card-group': true,
      onPointerOverCapture: undefined,
      onPointerOutCapture: undefined,
      children: props.children,
    });
  }

  // ==========================================================================
  // PathLabel / Toast / ConnectionIndicator / UserMessageBubble / user-text
  // ==========================================================================

  /**
   * 渲染单行文件路径：目录弱化、文件名主色，完整路径放 title。
   * 原版按溢出在左缘做渐隐；宿主没有测量，标记 data-path-clipped 交给宿主。
   * @param props.path 文件路径。
   * @param props.className 追加类名；其余 span 属性透传。
   * @returns 路径标签。
   */
  function PathLabel(props) {
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'path' || name === 'className' || name === 'children' || name === 'title') continue;
      rest[name] = props[name];
    }
    var value = String(props.path === undefined ? '' : props.path);
    var at = Math.max(value.lastIndexOf('/'), value.lastIndexOf('\\'));
    var directory = at < 0 ? '' : value.slice(0, at + 1);
    var fileName = at < 0 ? value : value.slice(at + 1);
    rest.className = clsx(PATH_LABEL_CSS.path, props.className);
    rest.title = value;
    rest['data-path-label'] = true;
    var textChildren = [];
    if (directory !== '') textChildren.push(jsx('span', { className: PATH_LABEL_CSS.directory, children: directory }));
    textChildren.push(jsx('span', { className: PATH_LABEL_CSS.name, children: fileName }));
    rest.children = jsx('span', { className: PATH_LABEL_CSS.text, children: textChildren });
    return jsx('span', rest);
  }

  /**
   * 渲染顶部居中的临时横幅。原版用定时器自行淡出并回报完成；宿主没有定时器，
   * 退场时机由宿主按 --dsh-toast-hold 决定（onDone 仍挂上，宿主可取）。
   * @param props.text 横幅文案（所有者给本地化文本）。
   * @param props.icon 可选前置图标（tone=success 时忽略）。
   * @param props.tone success 时用绿色对勾。
   * @param props.actions 行内动作 [{ label, prefix, onClick }]。
   * @param props.holdMs 全透明度保持时长（默认 3000）。
   * @param props.onDone 淡出完成回调（宿主调用）。
   * @returns 浮动横幅。
   */
  function Toast(props) {
    var holdMs = props.holdMs === undefined ? 3000 : props.holdMs;
    var children = [];
    if (props.tone === 'success') {
      children.push(jsx('span', { className: clsx(TOAST_CSS.icon, TOAST_CSS.success), 'aria-hidden': true, children: IconCheckCircleOutlineRegular() }));
    } else if (props.icon !== undefined) {
      children.push(jsx('span', { className: TOAST_CSS.icon, 'aria-hidden': true, children: props.icon }));
    }
    var textChildren = [props.text];
    if (props.actions !== undefined && props.actions !== null) {
      for (var i = 0; i < props.actions.length; i++) {
        (function (action) {
          if (action.prefix !== undefined) textChildren.push(action.prefix);
          textChildren.push(jsx('button', { type: 'button', className: TOAST_CSS.action, onClick: action.onClick, children: action.label }, 'a' + i));
        })(props.actions[i]);
      }
    }
    children.push(jsx('span', { className: TOAST_CSS.text, children: textChildren }));
    return jsx('div', {
      className: TOAST_CSS.toast,
      role: 'alert',
      'data-toast-done': typeof props.onDone === 'function' ? true : undefined,
      style: { '--dsh-toast-hold': String(holdMs) + 'ms' },
      children: children,
    });
  }

  /**
   * 渲染一行连接恢复提示。原版用 useState 保留淡出中的上一个状态；这里直接按
   * props.state 输出（宿主可在淡出期间继续传上一个状态）。
   * @param props.state disconnected / connecting / recovered（undefined 表示不显示）。
   * @param props.disconnectedLabel 断线文案（本身说明重连动作）。
   * @param props.connectingLabel 重试中文案（后接三个点）。
   * @param props.recoveredLabel 恢复确认文案。
   * @param props.reconnectActionLabel 断线动作的无障碍名。
   * @param props.restartActionLabel 替换进行中尝试的无障碍名。
   * @param props.onReconnect 请求立即重连。
   * @returns 指示器；无连接反馈时为 null。
   */
  function ConnectionIndicator(props) {
    if (props.state === undefined || props.state === null) return null;
    if (props.state === 'recovered') {
      return jsx('div', {
        className: clsx(CONNECTION_CSS.indicator, CONNECTION_CSS.success),
        role: 'status',
        'aria-label': props.recoveredLabel,
        children: [
          jsx('span', { className: CONNECTION_CSS.icon, 'aria-hidden': 'true', children: IconCheckOutlineRegular({ size: 14 }) }),
          jsx('span', { className: CONNECTION_CSS.label, children: props.recoveredLabel }),
        ],
      });
    }
    var connecting = props.state === 'connecting';
    var labelChildren = connecting
      ? [props.connectingLabel, jsx('span', {
        className: CONNECTION_CSS.dots,
        'aria-hidden': 'true',
        children: [
          jsx('span', { children: '.' }),
          jsx('span', { className: CONNECTION_CSS.secondDot, children: '.' }),
          jsx('span', { className: CONNECTION_CSS.thirdDot, children: '.' }),
        ],
      })]
      : props.disconnectedLabel;
    return jsx('button', {
      type: 'button',
      className: clsx(CONNECTION_CSS.indicator, CONNECTION_CSS.warning),
      'data-phase': props.state,
      'aria-label': connecting ? props.restartActionLabel : props.reconnectActionLabel,
      onClick: props.onReconnect,
      children: [
        jsx('span', {
          className: CONNECTION_CSS.icon,
          'aria-hidden': 'true',
          children: connecting ? StateDot({ state: 'ongoing' }) : IconRefreshOutlineRegular({ size: 14 }),
        }),
        jsx('span', { className: CONNECTION_CSS.label, children: labelChildren }),
      ],
    });
  }

  /**
   * 渲染用户消息内容表面（不含行定位与操作）。
   * @param props.className 追加类名；其余 div 属性透传。
   * @returns 主题感知的气泡容器。
   */
  function UserMessageBubble(props) {
    var rest = {};
    var name;
    for (name in props) {
      if (!hasOwn.call(props, name)) continue;
      if (name === 'className' || name === 'children') continue;
      rest[name] = props[name];
    }
    rest.className = clsx(USER_BUBBLE_CSS.bubble, props.className);
    rest.children = props.children;
    return jsx('div', rest);
  }

  /**
   * 渲染一段不做解释的行内文本。
   * @param props.text 逐字保留的文本。
   * @returns 行内 run。
   */
  function UserTextRun(props) {
    return jsx('span', { className: USER_TEXT_CSS.plainRun, children: props.text });
  }

  /**
   * 渲染一个引用标签（可选可激活）。
   * @param props.appearance 呈现类别（图标类别或 skill/command）。
   * @param props.label 可见标签。
   * @param props.title 悬停/无障碍描述。
   * @param props.onActivate 激活回调（缺省为纯展示）。
   * @param props.contextMenuProps 对象菜单手势绑定。
   * @returns 标签或被包装成按钮的标签。
   */
  function ReferenceChip(props) {
    var slash = props.appearance === 'skill' || props.appearance === 'command';
    var contents = [];
    if (!slash) contents.push(ReferenceIconRegular({ kind: props.appearance, size: 16, className: USER_TEXT_CSS.refIcon }));
    contents.push(props.label);
    var className = clsx(USER_TEXT_CSS.refChip, slash && USER_TEXT_CSS.slashChip);
    var rest = { className: className, 'data-ref-chip': props.appearance, title: props.title };
    if (props.contextMenuProps !== undefined && props.contextMenuProps !== null) {
      for (var name in props.contextMenuProps) if (hasOwn.call(props.contextMenuProps, name)) rest[name] = props.contextMenuProps[name];
    }
    rest.children = contents;
    if (props.onActivate === undefined) return jsx('span', rest);
    rest.type = 'button';
    rest.onClick = function (event) {
      if (event && (event.detail > 1)) return;
      props.onActivate();
    };
    return jsx('button', rest);
  }

  // ==========================================================================
  // 队列动画 / 引用预览 / 图片 / 缩放
  // ==========================================================================

  /**
   * 按 key 排列的行容器（原版是负责位移与淡入淡出的类组件）。
   * 宿主没有 getAnimations / DOMRect，本类只保留组件外壳、rowKeys 与容器结构；
   * 位移与进出场交给宿主按 data-row-key 自行补间。
   */
  function AnimatedRows(props) {
    // 原版是 fragment：列表 div（className 由 owner 给）+ 绝对定位的离场覆盖层
    // div.exits。宿主树里根节点必须可寻址（插件按 ref/根取列表），所以这里把离场
    // 覆盖层作为列表的最后一个子节点，并用 data-animated-exits 标出它 —— 结构与
    // 原版差一层，但类名（AnimatedRows_exits）与语义一致。
    return jsx('div', {
      className: props.className,
      role: props.role,
      'aria-label': props.label,
      'data-animated-rows': true,
      'data-animated-ready': props.ready === true ? true : undefined,
      'data-animated-reset-key': props.resetKey,
      'data-row-keys': props.rowKeys === undefined ? undefined : props.rowKeys.join(' '),
      children: [
        props.children,
        jsx('div', { className: ANIMATED_ROWS_CSS.exits, 'aria-hidden': 'true', 'data-animated-exits': true }),
      ],
    });
  }

  /**
   * 渲染一条宽度受限的引用预览。
   * 原版在文本被裁剪时用弹出卡显示全文；宿主没有尺寸测量，这里始终按未截断
   * 输出，summary 形态的结构保持与原版一致。
   * @param props.text 选中的原文。
   * @param props.summary 长结构化内容的可读替身。
   * @param props.removal 撰写态才有的移除动作。
   * @returns 引用预览。
   */
  function QuotePreview(props) {
    var summary = props.summary;
    var removal = props.removal;
    var sourceChildren;
    if (summary === undefined || summary === null) {
      sourceChildren = props.text;
    } else {
      sourceChildren = [
        jsx('span', { 'aria-hidden': 'true', children: summary.label }),
        jsx('span', {
          className: QUOTE_CSS.visuallyHidden,
          children: summary.detail === undefined ? summary.title : summary.title + ' ' + summary.detail,
        }),
        ' ',
        jsx('span', { className: QUOTE_CSS.inlineBody, children: summary.body }),
      ];
    }
    var source = jsx('span', {
      className: QUOTE_CSS.source,
      'data-quote-preview-text': '',
      children: sourceChildren,
    });
    // 引号槽：只读时是 aria-hidden 的 marker，撰写态是带移除动作的 button。
    var marker;
    if (removal === undefined || removal === null) {
      marker = jsx('span', {
        className: QUOTE_CSS.marker,
        'aria-hidden': 'true',
        children: QuoteMarkIcon({ className: QUOTE_CSS.quoteMark }),
      });
    } else {
      marker = jsx('button', {
        type: 'button',
        className: QUOTE_CSS.remove,
        'aria-label': removal.label,
        onClick: removal.onRemove,
        onPointerDown: function (event) { if (event && event.preventDefault) event.preventDefault(); },
        onKeyDown: function (event) { if (event && event.stopPropagation) event.stopPropagation(); },
        children: [
          QuoteMarkIcon({ className: QUOTE_CSS.quoteMark }),
          IconCloseOutlineRegular({ size: 12, className: QUOTE_CSS.closeMark }),
        ],
      });
    }
    var anchor = jsx('span', {
      className: QUOTE_CSS.quote,
      'data-quote-preview': '',
      'data-removable': removal === undefined || removal === null ? undefined : '',
      children: [marker, source],
    });
    // 原版把 anchor 包进 inline HoverCard，被裁剪时才弹卡；宿主没有尺寸测量，
    // 所以不挂 HoverCard（否则根节点就不是 quote 本身了），只保留 data-quote-preview。
    return anchor;
  }

  /// 引用预览的引号图标（原版内联 SVG）。
  function QuoteMarkIcon() {
    return jsx('svg', {
      width: 16, height: 16, viewBox: '0 0 16 16', fill: 'none', 'aria-hidden': 'true',
      children: jsx('g', {
        transform: 'translate(6.8 2.4)',
        children: [
          jsx('path', { d: 'M2.8125 0.583008L3.2002 1.16602C2.43912 1.6713 1.88491 2.41238 1.60547 3.25684H2.98926V6.70605H0V4.52148C1.96593e-05 2.70313 0.9109 1.00575 2.42578 0L2.8125 0.583008Z', fill: 'currentColor' }),
          jsx('path', { d: 'M7.50781 0.583008L7.89551 1.16602C7.13443 1.6713 6.58022 2.41238 6.30078 3.25684H7.68457V6.70605H4.69531V4.52148C4.69533 2.70313 5.60621 1.00575 7.12109 0L7.50781 0.583008Z', fill: 'currentColor' }),
        ],
      }),
    });
  }

  /**
   * 渲染图片灯箱（宿主没有 portal 与手势：结构 + 关闭按钮，缩放/拖拽交给宿主）。
   * @param props.open 是否显示。
   * @param props.src 图片地址。
   * @param props.alt 图片替换文本。
   * @param props.labels 本地化文案 { close, previous, next, zoomIn, zoomOut }。
   * @param props.onClose 关闭回调。
   * @returns 灯箱或 null。
   */
  function ImageLightbox(props) {
    if (props.open === false) return null;
    var labels = props.labels === undefined || props.labels === null ? {} : props.labels;
    // 原版结构：div.backdrop[role=dialog] > div.stage > (div.mask + img.image + button.close)
    return jsx('div', {
      className: LIGHTBOX_CSS.backdrop,
      role: 'dialog',
      'aria-modal': 'true',
      'aria-label': labels.dialog === undefined ? labels.title : labels.dialog,
      'data-image-lightbox': true,
      children: jsx('div', {
        className: LIGHTBOX_CSS.stage,
        children: [
          jsx('div', { className: LIGHTBOX_CSS.mask, 'aria-hidden': 'true', onClick: props.onClose }),
          jsx('img', {
            className: LIGHTBOX_CSS.image,
            src: props.src,
            alt: props.alt === undefined ? '' : props.alt,
            onContextMenu: props.contextMenuProps === undefined ? undefined : props.contextMenuProps.onContextMenu,
            onKeyDown: props.contextMenuProps === undefined ? undefined : props.contextMenuProps.onKeyDown,
            tabIndex: props.contextMenuProps === undefined ? undefined : props.contextMenuProps.tabIndex,
          }),
          jsx('button', {
            type: 'button',
            className: LIGHTBOX_CSS.close,
            'aria-label': labels.close,
            onClick: props.onClose,
            children: IconCloseOutlineRegular({ size: 16 }),
          }),
        ],
      }),
    });
  }

  /**
   * Markdown 图片的内联预览（原版 ImagePreview）：frame > img + 状态行。
   * 宿主没有 load/error 事件，按初始态（loading）输出结构。
   * @param props.src 图片地址。
   * @param props.alt 替换文本。
   * @param props.loadingLabel 载入中文案。
   * @param props.failedLabel 失败文案。
   * @returns 内联预览。
   */
  function ImagePreview(props) {
    return jsx('span', {
      className: PREVIEW_CSS.frame,
      children: [
        jsx('img', {
          className: PREVIEW_CSS.image,
          src: props.src,
          alt: props.alt === undefined ? '' : props.alt,
          loading: 'lazy',
          decoding: 'async',
          referrerPolicy: 'no-referrer',
          'data-ready': undefined,
        }),
        jsx('span', {
          className: PREVIEW_CSS.status,
          role: 'status',
          children: [
            IconLoadingOutlineRegular({ size: 16 }),
            jsx('span', { children: props.loadingLabel }),
          ],
        }),
      ],
    });
  }

  /**
   * 渲染可拖拽图片。原版接 HTML5 drag-and-drop；宿主只拿元素与 data-* 标记。
   * @param props.src 图片地址。
   * @param props.alt 替换文本。
   * @param props.className 追加类名。
   * @param props.dragActions 拖拽动作（宿主注入的回调集合）。
   * @returns 图片元素。
   */
  function DraggableImage(props) {
    return jsx('img', {
      className: clsx(PREVIEW_CSS.image, props.className),
      src: props.src,
      alt: props.alt === undefined ? '' : props.alt,
      draggable: props.dragActions !== undefined ? 'true' : undefined,
      'data-draggable-image': true,
      style: props.style,
    });
  }

  /**
   * 渲染文档缩放控件（−/百分数/＋ 与菜单入口）。
   * 原版把菜单挂在按钮上；这里按钮带 aria-haspopup，菜单展开由宿主置 props.open。
   * @param props.labels 本地化文案 { controls, menu, out, into, value(percent) }。
   * @param props.zoom 当前比例。
   * @param props.onZoom 请求的新比例。
   * @param props.open 菜单是否展开（宿主驱动）。
   * @returns 缩放控件。
   */
  function ZoomControls(props) {
    var labels = props.labels === undefined || props.labels === null ? {} : props.labels;
    var zoom = typeof props.zoom === 'number' ? props.zoom : 1;
    var visible = props.visible !== false;
    var value = typeof labels.value === 'function' ? labels.value(Math.round(zoom * 100)) : String(Math.round(zoom * 100)) + '%';
    var minus = IconPlusOutlineRegular({ size: 14 });
    // 原版减号是一颗 14px 的内联 svg（横杠），加号走 IconPlusOutlineRegular。
    var minusGlyph = jsx('svg', {
      width: 14, height: 14, viewBox: '0 0 16 16', 'aria-hidden': 'true',
      children: jsx('path', { d: 'M2 8h12', fill: 'none', stroke: 'currentColor', strokeWidth: 1.5 }),
    });
    return jsx('div', {
      className: clsx(ZOOM_CSS.panel, visible && ZOOM_CSS.visible, props.className),
      role: 'toolbar',
      'aria-label': labels.controls,
      'data-document-zoom-controls': true,
      'data-document-zoom-visible': visible ? true : undefined,
      children: [
        ShortcutAnchor({
          className: ZOOM_CSS.controlAnchor,
          label: labels.out,
          children: jsx('button', {
            type: 'button',
            className: ZOOM_CSS.zoomButton,
            'aria-label': labels.out,
            disabled: zoom <= DOCUMENT_ZOOM.minimum,
            onClick: function () { props.onZoom(Math.max(DOCUMENT_ZOOM.minimum, zoom - DOCUMENT_ZOOM.step)); },
            children: minusGlyph,
          }),
        }),
        jsx('button', {
          type: 'button',
          className: ZOOM_CSS.percent,
          'aria-label': labels.menu,
          'aria-haspopup': 'menu',
          'aria-expanded': props.open === true,
          onClick: props.onOpenMenu,
          children: [
            jsx('span', { children: value }),
            IconChevronDownOutlineRegular({ size: 12 }),
          ],
        }),
        ShortcutAnchor({
          className: ZOOM_CSS.controlAnchor,
          label: labels.into,
          children: jsx('button', {
            type: 'button',
            className: ZOOM_CSS.zoomButton,
            'aria-label': labels.into,
            disabled: zoom >= DOCUMENT_ZOOM.maximum,
            onClick: function () { props.onZoom(Math.min(DOCUMENT_ZOOM.maximum, zoom + DOCUMENT_ZOOM.step)); },
            children: minus,
          }),
        }),
      ],
    });
  }

  /**
   * 缩放按钮的提示锚点（原版把 Tooltip 包在 span.controlAnchor 上）。
   * @param props.className 锚点类名。
   * @param props.label 提示文案。
   * @param props.children 被包住的按钮。
   * @returns 带 data-tooltip 的 span。
   */
  function ShortcutAnchor(props) {
    return jsx('span', {
      className: props.className,
      'data-tooltip': props.label,
      'data-tooltip-side': 'top',
      'data-tooltip-align': undefined,
      children: props.children,
    });
  }

  // ==========================================================================
  // 图标（208 个 Icon*Regular / Icon*Medium）与品牌画稿
  // ==========================================================================
  //
  // 原版每个图标都是同一个工厂产出的函数组件：<svg width height data-icon>
  //   <use href="#dsw-icon-<glyph>-<weight>" /> </svg>
  // 几何来自 ui-theme 在 body 开头维护的 hidden sprite（可被第三方主题替换），
  // 所以这里同样只输出引用，不内联 path —— 主题替换才能照常生效。

  var ICON_REGULAR_STROKE = 1;
  var ICON_MEDIUM_STROKE = 1.3;
  var ICON_STROKES = { regular: ICON_REGULAR_STROKE, medium: ICON_MEDIUM_STROKE };

  /// 图标元数据：{ 组件名: { glyph, weight, compactGlyph? } }。
  function iconTable() { return data().icons || {}; }
  /// 每个 glyph 的默认高度与 viewBox 比例。
  function glyphTable() { return data().glyphs || {}; }

  /// dsw-icon-<glyph>-<weight>。
  function iconSymbolId(glyph, weight) { return 'dsw-icon-' + glyph + '-' + weight; }

  /// 一个图标组件：<svg data-icon> + <use href="#id">。
  function iconComponent(glyph, weight, props) {
    var meta = glyphTable()[glyph];
    var size = props !== undefined && props.size !== undefined ? props.size : (meta === undefined ? 16 : meta.size);
    var aspect = meta === undefined || meta.aspect === null || meta.aspect === undefined ? null : meta.aspect;
    var width = aspect === null ? size : size * aspect[0] / aspect[1];
    return jsx('svg', {
      width: width,
      height: size,
      className: props === undefined ? undefined : props.className,
      'data-icon': iconSymbolId(glyph, weight),
      'aria-hidden': 'true',
      children: jsx('use', { href: '#' + iconSymbolId(glyph, weight) }),
    });
  }

  /// 按组件名渲染一个图标（组件名 -> glyph/weight）。
  function iconByName(name, props) {
    var meta = iconTable()[name];
    if (meta === undefined) return jsx('svg', { width: 16, height: 16, 'aria-hidden': 'true', 'data-icon': name });
    var glyph = meta.compactGlyph !== undefined && props !== undefined && props.compact === true ? meta.compactGlyph : meta.glyph;
    return iconComponent(glyph, meta.weight === undefined ? 'regular' : meta.weight, props);
  }

  /// 渲染时惰性解析的图标（blocks.js 与 controls.js 里都有的那些，避免加载顺序问题）。
  function sharedIcon(name, props) {
    var local = API !== null && typeof API[name] === 'function' && API[name] !== undefined ? API[name] : null;
    if (local !== null) return local(props);
    if (typeof global.__dshRequire === 'function') {
      try {
        var blocks = global.__dshRequire('@deepseek-ai/dsh-client-ui-primitives/blocks');
        if (blocks !== null && blocks !== undefined && typeof blocks[name] === 'function') return blocks[name](props);
      } catch (error) { /* blocks 还没装：退回纯标记 */ }
    }
    return jsx('svg', { width: props !== undefined && props.size !== undefined ? props.size : 16, height: props !== undefined && props.size !== undefined ? props.size : 16, className: props === undefined ? undefined : props.className, 'aria-hidden': 'true', 'data-icon': name });
  }

  /// 本文件里直接按名字引用的图标（其余 200 个在 api 表里按名生成）。
  function IconCheckOutlineRegular(props) { return iconByName('IconCheckOutlineRegular', props); }
  function IconCheckCircleOutlineRegular(props) { return iconByName('IconCheckCircleOutlineRegular', props); }
  function IconChevronDownOutlineRegular(props) { return iconByName('IconChevronDownOutlineRegular', props); }
  function IconChevronUpOutlineRegular(props) { return iconByName('IconChevronUpOutlineRegular', props); }
  function IconChevronLeftOutlineRegular(props) { return iconByName('IconChevronLeftOutlineRegular', props); }
  function IconChevronRightOutlineRegular(props) { return iconByName('IconChevronRightOutlineRegular', props); }
  function IconCloseOutlineRegular(props) { return iconByName('IconCloseOutlineRegular', props); }
  function IconWarningOutlineRegular(props) { return iconByName('IconWarningOutlineRegular', props); }
  function IconRefreshOutlineRegular(props) { return iconByName('IconRefreshOutlineRegular', props); }
  function IconPlusOutlineRegular(props) { return iconByName('IconPlusOutlineRegular', props); }
  function IconLoadingOutlineRegular(props) { return iconByName('IconLoadingOutlineRegular', props); }
  function ReferenceIconRegular(props) { return sharedIcon('ReferenceIconRegular', props); }
  function ReferenceIconMedium(props) { return sharedIcon('ReferenceIconMedium', props); }
  function LinkIconRegular(props) { return sharedIcon('LinkIconRegular', props); }
  function LinkIconMedium(props) { return sharedIcon('LinkIconMedium', props); }
  function FileTypeIcon(props) { return sharedIcon('FileTypeIcon', props); }

  /// 每个图标的默认 SVG 文档（ui-theme 建 sprite 的输入）。
  var ICON_SYMBOLS = (function () {
    var svg = data().iconSvg || {};
    var out = {};
    for (var glyph in svg) {
      if (!hasOwn.call(svg, glyph)) continue;
      var entry = svg[glyph];
      if (entry.template !== undefined) {
        out[iconSymbolId(glyph, 'regular')] = entry.template.split('{W}').join(String(ICON_REGULAR_STROKE));
        out[iconSymbolId(glyph, 'medium')] = entry.template.split('{W}').join(String(ICON_MEDIUM_STROKE));
      } else {
        out[iconSymbolId(glyph, 'regular')] = entry.regular;
        out[iconSymbolId(glyph, 'medium')] = entry.medium;
      }
    }
    return Object.freeze(out);
  })();

  var SHIELD_OUTLINE_PATH = data().shieldPath || '';

  var FISH_LOGO_VIEWBOX = (function () {
    var box = data().fish === undefined ? null : data().fish.viewBox;
    return { width: box === null || box === undefined ? 23.16 : box.width, height: box === null || box === undefined ? 17.04 : box.height };
  })();

  var FISH_LOGO_PATH = data().fish === undefined ? '' : data().fish.path;

  /**
   * 渲染品牌鱼标志。
   * @param props.size 宽度（px，默认 24；高度按 23.16:17.04 比例）。
   * @param props.className 追加类名。
   * @returns 标志 svg（aria-hidden，需与字标搭配）。
   */
  function FishLogo(props) {
    var size = props.size === undefined ? 24 : props.size;
    return jsx('svg', {
      width: size,
      height: size * FISH_LOGO_VIEWBOX.height / FISH_LOGO_VIEWBOX.width,
      className: props.className,
      viewBox: '0 0 ' + FISH_LOGO_VIEWBOX.width + ' ' + FISH_LOGO_VIEWBOX.height,
      fill: 'none',
      'aria-hidden': 'true',
      children: jsx('path', { d: FISH_LOGO_PATH, fill: 'currentColor' }),
    });
  }

  /// 把生成时截获的 JSX 描述还原成真实元素。
  function reify(node, key) {
    if (node === null || node === undefined) return null;
    if (Array.isArray(node)) {
      var list = [];
      for (var i = 0; i < node.length; i++) {
        var child = reify(node[i], 'b' + i);
        if (child !== null) list.push(child);
      }
      return list;
    }
    if (typeof node !== 'object' || node.__stub !== true) return node;
    var props = {};
    var name;
    var source = node.props || {};
    for (name in source) if (hasOwn.call(source, name)) props[name] = source[name];
    if (props.children !== undefined) props.children = reify(props.children);
    return jsx(node.type, props, key);
  }

  /**
   * 渲染完整品牌字标。
   * @param props.size 高度（px，默认 24；宽度随画稿）。
   * @param props.className 追加类名。
   * @param props.includeMark 是否包含前置鲸鱼标志（默认 true）。
   * @returns 字标 svg（装饰性品牌画稿）。
   */
  function BrandWordmark(props) {
    var size = props.size === undefined ? 24 : props.size;
    var includeMark = props.includeMark === undefined ? true : props.includeMark === true;
    var brand = data().brand || {};
    return jsx('svg', {
      width: size * (includeMark ? brand.widthWithMark : brand.widthBare) / 24,
      height: size,
      className: props.className,
      viewBox: includeMark ? brand.viewBoxWithMark : brand.viewBoxBare,
      fill: 'none',
      'aria-hidden': 'true',
      children: reify(brand.children),
    });
  }

  // ==========================================================================
  // Markdown 委托（MarkdownText 的导航能力由 owner 提供）
  // ==========================================================================

  /// 最近的 Markdown owner 提供的导航能力（原版 MarkdownDelegateProvider）。
  var MarkdownDelegateContext = createContext(null);

  /**
   * 给子树提供 Markdown 导航能力（开链接、图片预览、对象菜单手势）。
   * @param props.delegate 能力集合；缺省时下游拿到 null。
   * @param props.children 子树。
   * @returns Provider 元素。
   */
  function MarkdownDelegateProvider(props) {
    return jsx(MarkdownDelegateContext.Provider, {
      value: props.delegate === undefined ? null : props.delegate,
      children: props.children,
    });
  }

  /**
   * 取最近的 Markdown 委托；没有 Provider 时返回 null。
   * @returns MarkdownDelegate | null。
   */
  function useMarkdownDelegate() {
    return useContext(MarkdownDelegateContext);
  }

  // ==========================================================================
  // 导出
  // ==========================================================================

  /// 未实现的兜底：明确渲染一个带名字的空 div，不让调用方拿到 undefined。
  /// 打上 __dshPlaceholder 标记，聚合入口据此让另一个 shim 的真实现优先。
  function NotImplemented(name) {
    var component = function NotImplementedComponent() {
      return jsx('div', { 'data-unimplemented': name });
    };
    component.__dshPlaceholder = name;
    return component;
  }

  var API = {
    // ---- 基础控件 ----
    Button: Button,
    Pill: Pill,
    Tag: Tag,
    Switch: Switch,
    Checkbox: Checkbox,
    Input: Input,
    InlineEditor: InlineEditor,
    SegmentedControl: SegmentedControl,
    SegmentedTabs: SegmentedTabs,
    StateDot: StateDot,
    DisclosureRow: DisclosureRow,
    TextShimmer: TextShimmer,
    MarqueeText: MarqueeText,
    useHoverMarquee: useHoverMarquee,
    MarkdownDelegateProvider: MarkdownDelegateProvider,
    useMarkdownDelegate: useMarkdownDelegate,
    ShortcutKeys: ShortcutKeys,
    Tooltip: Tooltip,
    TooltipSuppression: TooltipSuppression,
    Modal: Modal,
    RiskConfirmation: RiskConfirmation,
    MenuSurface: MenuSurface,
    MenuGroup: MenuGroup,
    Menu: Menu,
    MenuItemButton: MenuItemButton,
    MenuRow: MenuRow,
    menuIconColumns: menuIconColumns,
    renderMenuDecoration: renderMenuDecoration,
    observeStickyMenuGroups: observeStickyMenuGroups,
    MENU_TRANSITION_MS: MENU_TRANSITION_MS,
    HoverCard: HoverCard,
    HoverCardGroup: HoverCardGroup,
    PathLabel: PathLabel,
    Toast: Toast,
    ConnectionIndicator: ConnectionIndicator,
    // ---- 品牌与图标 ----
    FishLogo: FishLogo,
    FISH_LOGO_PATH: FISH_LOGO_PATH,
    FISH_LOGO_VIEWBOX: FISH_LOGO_VIEWBOX,
    BrandWordmark: BrandWordmark,
    ICON_SYMBOLS: ICON_SYMBOLS,
    ICON_REGULAR_STROKE: ICON_REGULAR_STROKE,
    ICON_MEDIUM_STROKE: ICON_MEDIUM_STROKE,
    SHIELD_OUTLINE_PATH: SHIELD_OUTLINE_PATH,
    iconSymbolId: iconSymbolId,
    // ---- 内容 ----
    UserMessageBubble: UserMessageBubble,
    UserTextRun: UserTextRun,
    ReferenceChip: ReferenceChip,
    AnimatedRows: AnimatedRows,
    QuotePreview: QuotePreview,
    ImageLightbox: ImageLightbox,
    ImagePreview: ImagePreview,
    DraggableImage: DraggableImage,
    ZoomControls: ZoomControls,
    DOCUMENT_ZOOM: DOCUMENT_ZOOM,
    // ---- 纯函数 ----
    fileSizeText: fileSizeText,
    relativeTime: relativeTime,
    writeClipboard: writeClipboard,
    isDarwinDesktop: isDarwinDesktop,
    isMobileDevice: isMobileDevice,
    focusWithoutRing: focusWithoutRing,
    pointerModality: pointerModality,
    INPUT_MODALITY: INPUT_MODALITY,
    INPUT_MODALITY_ATTRIBUTE: INPUT_MODALITY_ATTRIBUTE,
    observeComposition: observeComposition,
    formatQuoteText: formatQuoteText,
    extractMarkdownPlainText: extractMarkdownPlainText,
    useDetailDocumentLabels: useDetailDocumentLabels,
    closeTopModal: closeTopModal,
    isBehindModal: isBehindModal,
    modalSelector: modalSelector,
    POINTER_GRACE_MS: POINTER_GRACE_MS,
    // ---- hooks ----
    useModalLayer: useModalLayer,
    usePointerGrace: usePointerGrace,
    useDismissOnOutsidePointer: useDismissOnOutsidePointer,
    useAnchoredMaxHeight: useAnchoredMaxHeight,
    useClipboardCopy: useClipboardCopy,
    useRowDragPreview: useRowDragPreview,
    // ---- 诊断（非原版导出）----
    cssModules: cssModules,
    cssSheets: cssSheets,
    data: data,
    NotImplemented: NotImplemented,
  };

  // ---- 208 个图标组件：按元数据表批量挂上 ----
  (function attachIcons() {
    var table = iconTable();
    for (var name in table) {
      if (!hasOwn.call(table, name)) continue;
      (function (iconName) {
        var component = function IconComponent(props) { return iconByName(iconName, props); };
        // 让宿主/调试能认出这是哪个图标（函数名参与 comp:<id> 之外的诊断）。
        API[iconName] = component;
      })(name);
    }
  })();

  // ---- 其余原版导出名的兜底：存在但指向明确标记的占位组件 ----
  // 这些名字在 index.ts 里存在（插件 import 不会拿到 undefined），但本批不做
  // 真实现（要么由 blocks.js 提供，要么属于 markdown/settings 等另一半）。
  var FALLBACK_NAMES = data().exportNames || [];
  for (var fallbackIndex = 0; fallbackIndex < FALLBACK_NAMES.length; fallbackIndex++) {
    (function (name) {
      if (API[name] !== undefined) return;
      API[name] = NotImplemented(name);
    })(FALLBACK_NAMES[fallbackIndex]);
  }

  // ---- 注册 ----
  // 主入口留给聚合入口 blocks-index.js（它要把 blocks.js 与本文件合并后再注册，
  // 注册表后写覆盖）。这里只注册自己这一半与几个子路径。
  var PACKAGE = '@deepseek-ai/dsh-client-ui-primitives';
  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister(PACKAGE + '/controls', function (module) { module.exports = API; });
    global.__dshRegister('ui-primitives/controls', function (module) { module.exports = API; });
    global.__dshRegister(PACKAGE + '/icons', function (module) {
      var icons = {};
      for (var name in API) {
        if (!hasOwn.call(API, name)) continue;
        if (name.indexOf('Icon') !== 0) continue;
        icons[name] = API[name];
      }
      icons.ICON_SYMBOLS = ICON_SYMBOLS;
      icons.ICON_REGULAR_STROKE = ICON_REGULAR_STROKE;
      icons.ICON_MEDIUM_STROKE = ICON_MEDIUM_STROKE;
      module.exports = icons;
    });
  }
  global.__dshUiPrimitivesControls = API;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = API;
})(typeof globalThis !== 'undefined' ? globalThis : this);
