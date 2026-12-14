// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/dom.js —— 一个「无头 DOM」替身，给原版客户端插件用。
//
// 为什么需要：原版 bundle 运行在浏览器里，几乎所有插件都会碰 document/window：
//   * ui-layout 造 <meta name="theme-color"> 再挂到 head；
//   * ui-theme / ui-chat 往 documentElement 上写 CSS 变量与 data-* 属性；
//   * ui-shortcuts 注册 keydown/pointerdown 监听、读 localStorage；
//   * 大量插件用 document.createElement 生成 svg/iframe 载体。
// QuickJS 里没有这些全局，缺一个就是 "document is not defined"，apply 直接失败。
//
// 边界（明确的退化，不是假装实现）：
//   * 元素只是数据节点：记录 tagName/属性/子节点/样式，不参与布局也不渲染；
//   * 查询类接口（querySelector/All、getBoundingClientRect）返回空结果；
//   * 事件监听只登记不派发（宿主没有浏览器事件循环）；
//   * localStorage 退化成内存 Map；
//   * URL.createObjectURL 返回一个稳定的伪地址（不发请求）。
// 真正的界面由宿主按组件树渲染，DOM 只是插件代码的「可调用落点」。
(function (global) {
  'use strict';

  if (global.document !== undefined && global.document !== null) return;

  var nextId = 1;

  function makeClassList(node) {
    return {
      add: function () {
        for (var i = 0; i < arguments.length; i++) node.__classes[String(arguments[i])] = true;
      },
      remove: function () {
        for (var i = 0; i < arguments.length; i++) delete node.__classes[String(arguments[i])];
      },
      contains: function (name) { return node.__classes[String(name)] === true; },
      toggle: function (name, force) {
        var key = String(name);
        var want = force === undefined ? node.__classes[key] !== true : !!force;
        if (want) node.__classes[key] = true;
        else delete node.__classes[key];
        return want;
      },
    };
  }

  function createElement(tagName) {
    var node = {
      __id: nextId++,
      __classes: Object.create(null),
      __attrs: Object.create(null),
      __listeners: Object.create(null),
      childNodes: [],
      parentNode: null,
      style: {},
      dataset: {},
      tagName: String(tagName === undefined ? 'div' : tagName).toUpperCase(),
      nodeType: 1,
      textContent: '',
      innerHTML: '',
      className: '',
      id: '',
      hidden: false,
    };
    node.classList = makeClassList(node);
    node.setAttribute = function (name, value) {
      node.__attrs[String(name)] = String(value);
      if (String(name).slice(0, 5) === 'data-') {
        var key = String(name).slice(5).replace(/-([a-z])/g, function (_m, c) { return c.toUpperCase(); });
        node.dataset[key] = String(value);
      }
    };
    node.getAttribute = function (name) {
      var key = String(name);
      return key in node.__attrs ? node.__attrs[key] : null;
    };
    node.removeAttribute = function (name) { delete node.__attrs[String(name)]; };
    node.hasAttribute = function (name) { return String(name) in node.__attrs; };
    node.append = function () {
      for (var i = 0; i < arguments.length; i++) {
        var child = arguments[i];
        if (child !== null && child !== undefined) node.appendChild(child);
      }
    };
    node.prepend = function () {
      for (var i = arguments.length - 1; i >= 0; i--) {
        var child = arguments[i];
        if (child !== null && child !== undefined) node.insertBefore(child, node.childNodes[0]);
      }
    };
    node.before = function () {};
    node.after = function () {};
    node.replaceChildren = function () { node.childNodes.length = 0; };
    node.appendChild = function (child) {
      if (child === null || child === undefined) return child;
      child.parentNode = node;
      node.childNodes.push(child);
      return child;
    };
    node.insertBefore = function (child, before) {
      var at = node.childNodes.indexOf(before);
      if (at < 0) return node.appendChild(child);
      child.parentNode = node;
      node.childNodes.splice(at, 0, child);
      return child;
    };
    node.removeChild = function (child) {
      var at = node.childNodes.indexOf(child);
      if (at >= 0) node.childNodes.splice(at, 1);
      if (child) child.parentNode = null;
      return child;
    };
    node.remove = function () {
      if (node.parentNode !== null) node.parentNode.removeChild(node);
    };
    node.addEventListener = function (type, handler) {
      var key = String(type);
      if (node.__listeners[key] === undefined) node.__listeners[key] = [];
      node.__listeners[key].push(handler);
    };
    node.removeEventListener = function (type, handler) {
      var list = node.__listeners[String(type)];
      if (list === undefined) return;
      var at = list.indexOf(handler);
      if (at >= 0) list.splice(at, 1);
    };
    node.dispatchEvent = function () { return false; };
    node.contains = function () { return false; };
    node.focus = function () {};
    node.blur = function () {};
    node.click = function () {};
    node.getBoundingClientRect = function () {
      return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 };
    };
    node.querySelector = function () { return null; };
    node.querySelectorAll = function () { return []; };
    node.getElementsByTagName = function () { return []; };
    node.closest = function () { return null; };
    node.animate = function () { return { finished: Promise.resolve(), cancel: function () {}, finish: function () {} }; };
    return node;
  }

  var head = createElement('head');
  var body = createElement('body');
  var documentElement = createElement('html');
  documentElement.appendChild(head);
  documentElement.appendChild(body);

  var document = {
    documentElement: documentElement,
    head: head,
    body: body,
    readyState: 'complete',
    createElement: createElement,
    createTextNode: function (text) { return { nodeType: 3, textContent: String(text) }; },
    createDocumentFragment: function () { return createElement('fragment'); },
    createEvent: function () { return { initEvent: function () {} }; },
    querySelector: function () { return null; },
    querySelectorAll: function () { return []; },
    getElementById: function () { return null; },
    getElementsByClassName: function () { return []; },
    getElementsByTagName: function () { return []; },
    addEventListener: function () {},
    removeEventListener: function () {},
    dispatchEvent: function () { return false; },
    activeElement: body,
    baseURI: 'http://localhost/',
    title: '',
    cookie: '',
    visibilityState: 'visible',
    hasFocus: function () { return true; },
  };
  global.document = document;
  if (global.window !== undefined && global.window !== null) global.window.document = document;

  // ---- window 上的浏览器 API ----
  if (global.window !== undefined && global.window !== null) {
    if (global.window.matchMedia === undefined) {
      global.window.matchMedia = function () {
        return {
          matches: false,
          media: '',
          addEventListener: function () {},
          removeEventListener: function () {},
          addListener: function () {},
          removeListener: function () {},
        };
      };
    }
    if (global.window.getComputedStyle === undefined) {
      global.window.getComputedStyle = function () { return { getPropertyValue: function () { return ''; } }; };
    }
    if (global.window.requestAnimationFrame === undefined) {
      // 宿主没有帧循环：同步执行回调（渲染侧已有自己的调度，这里只是让调用不炸）。
      global.window.requestAnimationFrame = function (fn) {
        if (typeof fn === 'function') fn(0);
        return 0;
      };
      global.window.cancelAnimationFrame = function () {};
    }
    if (global.window.setTimeout === undefined) {
      global.setTimeout = function (fn) {
        if (typeof fn === 'function') fn();
        return 0;
      };
      global.setInterval = function () { return 0; };
      global.clearTimeout = function () {};
      global.clearInterval = function () {};
      global.window.setTimeout = global.setTimeout;
      global.window.setInterval = global.setInterval;
      global.window.clearTimeout = global.clearTimeout;
      global.window.clearInterval = global.clearInterval;
    }
    if (global.window.localStorage === undefined) {
      var memory = Object.create(null);
      global.window.localStorage = {
        getItem: function (key) { return key in memory ? memory[key] : null; },
        setItem: function (key, value) { memory[String(key)] = String(value); },
        removeItem: function (key) { delete memory[String(key)]; },
        clear: function () { memory = Object.create(null); },
        key: function (index) { return Object.keys(memory)[index] || null; },
        get length() { return Object.keys(memory).length; },
      };
      global.window.sessionStorage = global.window.localStorage;
    }
    if (global.window.addEventListener === undefined) {
      global.window.addEventListener = function () {};
      global.window.removeEventListener = function () {};
      global.window.dispatchEvent = function () { return false; };
    }
    if (global.window.navigator === undefined && global.navigator === undefined) {
      var nav = { userAgent: 'dsh-quickjs', platform: 'android', language: 'zh-CN', languages: ['zh-CN'], onLine: true };
      global.navigator = nav;
      global.window.navigator = nav;
    }
  }

  // ---- Node 内置模块的兜底（仅插件 bundle 里残留的 `require("url")` 用）----
  // 例：ui-sidebar-documentpreview 打包进来的 pdfjs，它有一段 Node-only 分支
  // `require("url").pathToFileURL(__filename)`。浏览器里这段永远不执行，
  // 但 CommonJS 的 require 是**静态**解析的 —— 不给注册，整个 bundle 连注册
  // 都过不去。所以这里给最小实现（pathToFileURL 只是拼一个 file:// 字符串）。
  (function registerNodeBuiltins() {
    if (typeof global.__dshRegister !== 'function') return;
    function pathToFileURL(path) {
      var text = String(path);
      if (text.charAt(0) === '/') return { href: 'file://' + text };
      return { href: 'file:///' + text.replace(/\\/g, '/') };
    }
    function fileURLToPath(href) {
      var text = String(href);
      if (text.indexOf('file://') === 0) text = text.slice(7);
      return decodeURIComponent(text);
    }
    var urlApi = {
      pathToFileURL: pathToFileURL,
      fileURLToPath: fileURLToPath,
      format: function () { return ''; },
      // URL / URLSearchParams 用 getter：它们在本文件**后面**（URL 那一节）才装到
      // global 上，这里直接取值会永远拿到 undefined（插件 import { URL } from
      // 'node:url' 就得到 undefined，随后 new URL(...) 直接抛）。getter 让取值
      // 发生在插件真正 import 的那一刻，那时 global.URL 已就绪。
      get URL() { return global.URL; },
      get URLSearchParams() { return global.URLSearchParams; },
      get parse() { return typeof global.URL === 'function' && global.URL.parse ? global.URL.parse : function () { return null; }; },
    };
    global.__dshRegister('url', function (module) { module.exports = urlApi; });
    global.__dshRegister('node:url', function (module) { module.exports = urlApi; });
    var pathApi = {
      sep: '/',
      join: function () { return Array.prototype.slice.call(arguments).join('/'); },
      resolve: function () { return Array.prototype.slice.call(arguments).join('/'); },
      basename: function (p) { var s = String(p).split('/'); return s[s.length - 1]; },
      dirname: function (p) { var s = String(p).split('/'); s.pop(); return s.join('/'); },
      extname: function (p) { var base = String(p); var at = base.lastIndexOf('.'); return at < 0 ? '' : base.slice(at); },
    };
    global.__dshRegister('path', function (module) { module.exports = pathApi; });
    global.__dshRegister('node:path', function (module) { module.exports = pathApi; });
  })();

  // ---- URL.createObjectURL / revokeObjectURL -----
  //
  // QuickJS 没有 WHATWG URL，也没有 URLSearchParams。原版插件大量用 `new URL(...)`：
  //   * dsh-thinking-guard 的 HTTP handler：url.pathname.slice(API_PREFIX.length)
  //     再读 url.searchParams.get('sessionId')；
  //   * dsh-custom-sysprompt：new URL(req.url || '/', 'http://localhost')；
  //   * 一大票客户端插件用它解析 file:// 资源地址。
  // 只给一个空构造函数（原来的 URLShim）会让这些代码在**运行期**炸成
  // "cannot read property 'slice' of undefined"，而且报错点在插件自己的
  // handle() 里，看起来像插件 bug —— 所以这里给一个真解析、真带 pathname /
  // searchParams 的最小实现。
  //
  // 退化边界（写清楚，不假装）：只做 http/https/file 的通用解析，不做 IDNA、
  // 不做相对路径的完整 RFC 3986 归一化（只按 base 拼接），不改写大小写。
  // 插件要的这几个字段（pathname / search / hash / host / protocol /
  // searchParams.get）语义是对的。
  function decodePart(text) {
    try { return decodeURIComponent(text); } catch (error) { return text; }
  }

  /// 极简 URLSearchParams：只实现插件实际用到的读接口（get/getAll/has/keys/
  /// values/entries/forEach/toString/size）。写接口（append/set/delete）也做，
  /// 因为它只是维护同一个内部数组，没有额外成本。
  function makeSearchParams(init) {
    var entries = [];
    function push(pair) {
      var text = String(pair);
      if (text.charAt(0) === '?') text = text.slice(1);
      if (text === '') return;
      var parts = text.split('&');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i] === '') continue;
        var eq = parts[i].indexOf('=');
        var name = eq < 0 ? parts[i] : parts[i].slice(0, eq);
        var value = eq < 0 ? '' : parts[i].slice(eq + 1);
        entries.push([decodePart(name.replace(/\+/g, ' ')), decodePart(value.replace(/\+/g, ' '))]);
      }
    }
    if (typeof init === 'string') push(init);
    else if (init !== null && init !== undefined && typeof init.length === 'number') {
      for (var k = 0; k < init.length; k++) entries.push([String(init[k][0]), String(init[k][1])]);
    } else if (init !== null && init !== undefined && typeof init === 'object') {
      var keys = Object.keys(init);
      for (var j = 0; j < keys.length; j++) entries.push([keys[j], String(init[keys[j]])]);
    }
    var api = {
      get size() { return entries.length; },
      get: function (name) {
        var key = String(name);
        for (var i = 0; i < entries.length; i++) if (entries[i][0] === key) return entries[i][1];
        return null;
      },
      getAll: function (name) {
        var key = String(name);
        var out = [];
        for (var i = 0; i < entries.length; i++) if (entries[i][0] === key) out.push(entries[i][1]);
        return out;
      },
      has: function (name) { return api.get(name) !== null; },
      keys: function () { var out = []; for (var i = 0; i < entries.length; i++) out.push(entries[i][0]); return out; },
      values: function () { var out = []; for (var i = 0; i < entries.length; i++) out.push(entries[i][1]); return out; },
      entries: function () { var out = []; for (var i = 0; i < entries.length; i++) out.push([entries[i][0], entries[i][1]]); return out; },
      forEach: function (fn) { for (var i = 0; i < entries.length; i++) fn(entries[i][1], entries[i][0], api); },
      append: function (name, value) { entries.push([String(name), String(value)]); },
      set: function (name, value) {
        var key = String(name);
        var replaced = false;
        for (var i = 0; i < entries.length; i++) {
          if (entries[i][0] !== key) continue;
          if (!replaced) { entries[i][1] = String(value); replaced = true; }
          else entries.splice(i, 1), i--;
        }
        if (!replaced) entries.push([key, String(value)]);
      },
      delete: function (name) {
        var key = String(name);
        for (var i = 0; i < entries.length; i++) if (entries[i][0] === key) { entries.splice(i, 1); i--; }
      },
      toString: function () {
        var parts = [];
        for (var i = 0; i < entries.length; i++) {
          parts.push(encodeURIComponent(entries[i][0]) + '=' + encodeURIComponent(entries[i][1]));
        }
        return parts.join('&');
      },
    };
    return api;
  }

  /// 极简 URL：解析 + 常用属性 + searchParams（见上面的边界说明）。
  function makeURL(input, base) {
    var href = String(input === undefined || input === null ? '' : input);
    // 相对路径 + base：按 base 的 origin/path 拼接（不做完整 RFC 归一化）。
    if (base !== undefined && base !== null && !/^(?:[a-zA-Z][a-zA-Z0-9+.-]*:)/.test(href)) {
      var baseText = String(base);
      var baseMatch = /^(?:([a-zA-Z][a-zA-Z0-9+.-]*):)?(?:\/\/([^/?#]+))?(.*)$/.exec(baseText);
      if (baseMatch !== null) {
        if (href.charAt(0) === '/' || href.charAt(0) === '?' || href.charAt(0) === '#') {
          var origin = baseMatch[0] === '' ? '' : baseMatch[0];
          var schemePart = baseMatch[1] === undefined ? '' : baseMatch[1] + '://';
          var authority = baseMatch[2] === undefined ? '' : baseMatch[2];
          var basePath = baseMatch[3] || '/';
          if (href.charAt(0) === '/') {
            href = schemePart + authority + href;
          } else {
            var at = basePath.indexOf('?');
            if (at >= 0) basePath = basePath.slice(0, at);
            var lastSlash = basePath.lastIndexOf('/');
            if (lastSlash >= 0) basePath = basePath.slice(0, lastSlash + 1);
            href = schemePart + authority + basePath + href;
          }
        } else {
          href = baseText.replace(/[^/]*$/, '') + href;
        }
      }
    }
    var match = /^(?:([a-zA-Z][a-zA-Z0-9+.-]*):)?(?:\/\/([^/?#]*))?(.*)$/.exec(href) || ['', undefined, undefined, href];
    var protocol = (match[1] || '') + (match[1] === undefined ? '' : ':');
    var host = match[2] || '';
    var rest = match[3] || '';
    var hash = '';
    var at = rest.indexOf('#');
    if (at >= 0) { hash = rest.slice(at); rest = rest.slice(0, at); }
    var search = '';
    at = rest.indexOf('?');
    if (at >= 0) { search = rest.slice(at); rest = rest.slice(0, at); }
    var pathname = rest === '' ? '/' : rest;
    if (pathname.charAt(0) !== '/' && host !== '') pathname = '/' + pathname;
    var hostname = host;
    var port = '';
    at = host.lastIndexOf(':');
    if (at >= 0 && host.indexOf(']') < at) {
      hostname = host.slice(0, at);
      port = host.slice(at + 1);
    }
    return {
      href: href,
      protocol: protocol,
      host: host,
      hostname: hostname,
      port: port,
      pathname: pathname,
      search: search,
      hash: hash,
      searchParams: makeSearchParams(search),
      origin: protocol + '//' + host,
      toString: function () { return href; },
      toJSON: function () { return href; },
    };
  }

  if (global.URL === undefined || typeof global.URL !== 'function' ||
      global.URL.__dshURL === undefined) {
    function URL(input, base) {
      // 允许 `new URL(x)` 与 `URL(x)` 两种写法（原版里两种都有）。
      if (!(this instanceof URL)) return makeURL(input, base);
      var parsed = makeURL(input, base);
      this.href = parsed.href;
      this.protocol = parsed.protocol;
      this.host = parsed.host;
      this.hostname = parsed.hostname;
      this.port = parsed.port;
      this.pathname = parsed.pathname;
      this.search = parsed.search;
      this.hash = parsed.hash;
      this.searchParams = parsed.searchParams;
      this.origin = parsed.origin;
    }
    URL.prototype.toString = function () { return this.href; };
    URL.prototype.toJSON = function () { return this.href; };
    URL.createObjectURL = function () { return 'blob:dsh-quickjs/' + (nextId++); };
    URL.revokeObjectURL = function () {};
    URL.parse = function (text) { return makeURL(text); };
    URL.canParse = function (text) {
      try { makeURL(text); return true; } catch (error) { return false; }
    };
    URL.__dshURL = true;  // 幂等标记：重复执行 instaldom 不重造
    global.URL = URL;
    if (global.window !== undefined) global.window.URL = URL;
  }
  if (global.URLSearchParams === undefined) {
    global.URLSearchParams = function URLSearchParams(init) {
      return makeSearchParams(init);
    };
    if (global.window !== undefined) global.window.URLSearchParams = global.URLSearchParams;
  }
  return;
})(typeof globalThis !== 'undefined' ? globalThis : this);
