// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/virtual.js —— @tanstack/react-virtual / @tanstack/virtual-core 的退化替身。
//
// 原版 @tanstack/react-virtual 3.14.28 的导出面（dist/esm/index.js）：
//   useVirtualizer / useWindowVirtualizer，外加 export * from '@tanstack/virtual-core'；
// virtual-core 3.19.13 的运行期导出（dist/cjs/index.cjs 逐个 grep）：
//   Virtualizer / defaultKeyExtractor / defaultRangeExtractor / observeElementRect /
//   observeWindowRect / observeElementOffset / observeWindowOffset / measureElement /
//   windowScroll / elementScroll / approxEqual / debounce / memo / notUndefined /
//   _resetIOSDetectionForTests
//
// 实现状态：
// | 导出 | 状态 |
// |---|---|
// | useVirtualizer | 退化：返回全量条目（不做窗口裁剪），getTotalSize 按 estimateSize 累加 |
// | useWindowVirtualizer | 退化：同上 |
// | Virtualizer | 退化：同上的类形态（options/measurementsCache/getVirtualItems/...） |
// | getVirtualItems / measure / scrollToIndex / scrollToOffset / scrollBy / scrollToEnd | 存在且不抛（滚动是空操作） |
// | measureElement / observeElementRect / observeWindowRect / observeElementOffset / observeWindowOffset | 存在、返回 undefined/disposer（无 DOM 可量） |
// | defaultKeyExtractor / defaultRangeExtractor | 真实现（纯函数，逐行照抄） |
// | approxEqual / notUndefined / debounce / memo | 真实现（纯工具） |
// | windowScroll / elementScroll | 退化：直接返回传入的 offset（无滚动容器） |
// | _resetIOSDetectionForTests | 空实现（宿主没有 iOS 手势检测） |
//
// 为什么退化而不是真虚拟化：宿主没有 DOM、没有滚动容器、没有 ResizeObserver，
// 而列表全量渲染在本宿主里是**正确**的（宿主树最终交给 Dart 做差量）。
// 唯一需要保真的是**形状**：插件会读 virtualItems[i].index/key/size/start、
// getTotalSize()、measureElement(node)，这些都必须存在且自洽。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  function runtimeOf() {
    if (typeof global.__dshRequire === 'function') return global.__dshRequire;
    if (typeof require === 'function') return require;
    return null;
  }

  function requireShim(name) {
    var runtime = runtimeOf();
    if (runtime === null) throw new Error('virtual shim: no module system is available');
    return runtime(name);
  }

  // ------------------------------------------------------------- 纯工具

  /// 默认 key 取下标（原版同）。
  function defaultKeyExtractor(index) { return index; }

  /// 默认范围提取：闭区间展开（原版同）。
  function defaultRangeExtractor(range) {
    var out = [];
    for (var i = range.startIndex; i <= range.endIndex; i++) {
      if (i >= 0) out.push(i);
    }
    return out;
  }

  function approxEqual(a, b, tolerance) {
    var t = tolerance === undefined ? 0.1 : tolerance;
    return Math.abs(a - b) < t;
  }

  function notUndefined(value, msg) {
    if (value === undefined) throw new Error(msg === undefined ? 'value is undefined' : msg);
    return value;
  }

  /// debounce：原版签名 (fn, wait) -> { run, cancel, isPending }。
  function debounce(fn, wait) {
    var handle = null;
    var pending = false;
    return {
      run: function run() {
        pending = true;
        if (typeof setTimeout === 'function') {
          if (handle !== null) clearTimeout(handle);
          handle = setTimeout(function () { pending = false; handle = null; fn(); }, wait);
        } else {
          pending = false;
          fn();
        }
      },
      cancel: function cancel() {
        if (handle !== null && typeof clearTimeout === 'function') clearTimeout(handle);
        handle = null;
        pending = false;
      },
      isPending: function isPending() { return pending; },
    };
  }

  /// memo：单参数记忆化（原版签名 (fn, key) -> fn）。
  function memo(fn, key) {
    var lastKey;
    var lastValue;
    var primed = false;
    return function memoized(arg) {
      var useKey = key === undefined ? arg : key(arg);
      if (primed && Object.is(lastKey, useKey)) return lastValue;
      primed = true;
      lastKey = useKey;
      lastValue = fn(arg);
      return lastValue;
    };
  }
  // ---------------------------------------------- 退化测量/观察（无 DOM）

  function observeElementRect(instance, cb) {
    if (typeof cb === 'function') cb({ width: 0, height: 0 });
    return undefined;
  }
  function observeWindowRect(instance, cb) {
    if (typeof cb === 'function') cb({ width: 0, height: 0 });
    return undefined;
  }
  function observeElementOffset(instance, cb) {
    if (typeof cb === 'function') cb(0, false);
    return undefined;
  }
  function observeWindowOffset(instance, cb) {
    if (typeof cb === 'function') cb(0, false);
    return undefined;
  }
  function measureElement(element, entry, instance) {
    if (element === null || element === undefined) return 0;
    if (typeof element.getBoundingClientRect !== 'function') return 0;
    try {
      var rect = element.getBoundingClientRect();
      if (instance !== null && instance !== undefined && instance.options !== undefined &&
          instance.options.horizontal === true) {
        return rect.width;
      }
      return rect.height;
    } catch (error) {
      return 0;
    }
  }
  function elementScroll(offset) { return offset; }
  function windowScroll(offset) { return offset; }
  function resetIOSDetectionForTests() {}

  // ------------------------------------------------------- Virtualizer（退化）

  /// 全量 Virtualizer：所有条目都算「可见」，位置按 estimateSize 累加。
  ///
  /// 与真实现的接口对齐（插件会读这些成员）：
  ///   options / scrollElement / isScrolling / measurementsCache / elementsCache /
  ///   range / index / scrollOffset / scrollDirection / scrollRect
  ///   setOptions / getVirtualItems / getVirtualIndexes / getTotalSize / measure /
  ///   measureElement / indexFromElement / getVirtualItemForOffset /
  ///   scrollToIndex / scrollToOffset / scrollBy / scrollToEnd / getDistanceFromEnd /
  ///   getOffsetForIndex / getOffsetForAlignment / _didMount / _willUpdate
  function Virtualizer(options) {
    this.options = options || {};
    this.scrollElement = null;
    this.isScrolling = false;
    this.elementsCache = new Map();
    this.measurementsCache = [];
    this.scrollOffset = 0;
    this.scrollDirection = null;
    this.scrollRect = { width: 0, height: 0 };
    this.index = 0;
  }

  Virtualizer.prototype.setOptions = function setOptions(options) {
    this.options = options || {};
  };

  /// 单个条目的大小：measurementsCache 里有的优先，否则 estimateSize()。
  Virtualizer.prototype.sizeOf = function sizeOf(index) {
    var opts = this.options;
    var measurement = this.measurementsCache[index];
    if (measurement !== undefined && measurement.size !== undefined) return measurement.size;
    return typeof opts.estimateSize === 'function' ? opts.estimateSize(index) : 50;
  };

  /// 全量 items（退化：不做窗口裁剪）。
  Virtualizer.prototype.getVirtualItems = function getVirtualItems() {
    var opts = this.options;
    var count = typeof opts.count === 'number' ? opts.count : 0;
    var keyOf = typeof opts.getItemKey === 'function' ? opts.getItemKey : defaultKeyExtractor;
    var margin = opts.scrollMargin === undefined ? 0 : opts.scrollMargin;
    var offset = 0;
    var items = new Array(count);
    for (var i = 0; i < count; i++) {
      var size = this.sizeOf(i);
      items[i] = {
        index: i,
        key: keyOf(i),
        size: size,
        start: offset + margin,
        end: offset + margin + size,
        lane: 0,
      };
      this.measurementsCache[i] = items[i];
      offset += size;
    }
    if (this.measurementsCache.length > count) this.measurementsCache.length = count;
    return items;
  };

  Virtualizer.prototype.getVirtualIndexes = function getVirtualIndexes() {
    var items = this.getVirtualItems();
    var out = new Array(items.length);
    for (var i = 0; i < items.length; i++) out[i] = items[i].index;
    return out;
  };

  Virtualizer.prototype.getTotalSize = function getTotalSize() {
    var items = this.getVirtualItems();
    if (items.length === 0) return 0;
    return items[items.length - 1].end;
  };

  /// measure()：插件用它在数据变化后要求重算；退化版清空量测缓存。
  Virtualizer.prototype.measure = function measure() {
    this.measurementsCache = [];
  };

  /// measureElement(node)：原版会给节点挂 ResizeObserver；这里只记映射。
  Virtualizer.prototype.measureElement = function measureElementMethod(node) {
    if (node === null || node === undefined) return;
    var index = this.indexFromElement(node);
    if (index >= 0) this.elementsCache.set(index, node);
  };

  /// indexFromElement(node)：从 data-index 属性反查（无 DOM 时返回 -1）。
  Virtualizer.prototype.indexFromElement = function indexFromElement(node) {
    if (node === null || node === undefined) return -1;
    var attr = this.options.indexAttribute === undefined ? 'data-index' : this.options.indexAttribute;
    var raw;
    if (typeof node.getAttribute === 'function') raw = node.getAttribute(attr);
    else if (node.dataset !== undefined) raw = node.dataset.index;
    if (raw === undefined || raw === null) return -1;
    var index = Number(raw);
    return Number.isFinite(index) ? index : -1;
  };

  Virtualizer.prototype.getVirtualItemForOffset = function getVirtualItemForOffset(offset) {
    var items = this.getVirtualItems();
    for (var i = 0; i < items.length; i++) {
      if (items[i].start <= offset && offset < items[i].end) return items[i];
    }
    if (items.length === 0) return undefined;
    return items[items.length - 1];
  };

  Virtualizer.prototype.getDistanceFromEnd = function getDistanceFromEnd() {
    return 0;
  };

  Virtualizer.prototype.getOffsetForIndex = function getOffsetForIndex(index) {
    var items = this.getVirtualItems();
    var item = items[index === undefined ? 0 : index];
    if (item === undefined) return undefined;
    return [item.start, 'start'];
  };

  Virtualizer.prototype.getOffsetForAlignment = function getOffsetForAlignment(toOffset) {
    return toOffset;
  };

  Virtualizer.prototype.getScrollElement = function getScrollElement() { return null; };

  /// 滚动类：全部退化（宿主没有滚动容器，滚动由 Dart 侧负责）。
  Virtualizer.prototype.scrollToIndex = function scrollToIndex(index) {
    this.index = index === undefined ? 0 : index;
  };
  Virtualizer.prototype.scrollToOffset = function scrollToOffset(offset) {
    this.scrollOffset = offset === undefined ? 0 : offset;
  };
  Virtualizer.prototype.scrollBy = function scrollBy(delta) {
    this.scrollOffset = (this.scrollOffset === null ? 0 : this.scrollOffset) + (delta || 0);
  };
  Virtualizer.prototype.scrollToEnd = function scrollToEnd() {};
  Virtualizer.prototype.moveElement = function moveElement() {};

  Virtualizer.prototype._didMount = function _didMount() {
    var self = this;
    return function unmount() { self.scrollElement = null; };
  };
  Virtualizer.prototype._willUpdate = function _willUpdate() {};

  /// range：全量范围（startIndex 0，endIndex count-1）。
  Object.defineProperty(Virtualizer.prototype, 'range', {
    get: function () {
      var count = typeof this.options.count === 'number' ? this.options.count : 0;
      if (count === 0) return null;
      return { startIndex: 0, endIndex: count - 1, overscan: 0, count: count };
    },
  });
  // ----------------------------------------------------- React 绑定（退化）

  var React = null;
  if (global.__dshReact !== undefined) {
    React = global.__dshReact;
  } else {
    try {
      React = requireShim('react');
    } catch (error) {
      // 注册表里没有（Node 单独 require）：退回同目录文件。
      if (typeof require === 'function') {
        try { React = require('./react.js'); } catch (inner) { React = null; }
      }
    }
  }

  /// useVirtualizer：返回一个「全量」virtualizer 实例。
  ///
  /// 用 useRef 保证跨渲染同一对象（插件常把它放进 deps 或比较引用）；
  /// 数据变化由父组件重渲染驱动，不需要额外的订阅。
  function useVirtualizer(userOptions) {
    var options = userOptions || {};
    if (React === null) return new Virtualizer(options);
    var ref = React.useRef(null);
    if (ref.current === null) ref.current = new Virtualizer(options);
    var instance = ref.current;
    instance.setOptions(options);
    return instance;
  }

  /// useWindowVirtualizer：同 useVirtualizer（窗口即全部可见）。
  function useWindowVirtualizer(userOptions) {
    return useVirtualizer(userOptions);
  }

  var core = {
    Virtualizer: Virtualizer,
    defaultKeyExtractor: defaultKeyExtractor,
    defaultRangeExtractor: defaultRangeExtractor,
    approxEqual: approxEqual,
    notUndefined: notUndefined,
    debounce: debounce,
    memo: memo,
    observeElementRect: observeElementRect,
    observeWindowRect: observeWindowRect,
    observeElementOffset: observeElementOffset,
    observeWindowOffset: observeWindowOffset,
    measureElement: measureElement,
    elementScroll: elementScroll,
    windowScroll: windowScroll,
    _resetIOSDetectionForTests: resetIOSDetectionForTests,
  };

  // react-virtual = core 的全部导出 + 两个 hook（原版也是 export * 关系）。
  var api = {};
  var key;
  for (key in core) {
    if (hasOwn.call(core, key)) api[key] = core[key];
  }
  api.useVirtualizer = useVirtualizer;
  api.useWindowVirtualizer = useWindowVirtualizer;

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@tanstack/virtual-core', function (module) { module.exports = core; });
    global.__dshRegister('@tanstack/react-virtual', function (module) { module.exports = api; });
  }
  global.__dshVirtual = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
