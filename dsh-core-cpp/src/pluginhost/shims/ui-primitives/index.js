// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-primitives/index.js —— ui-primitives 在 QuickJS 插件
// 宿主里的主入口。
//
// 为什么需要聚合入口：
//   原版 69 个插件里 54 个 require '@deepseek-ai/dsh-client-ui-primitives'
//   （或它的 '/client'），拿的是**同一个命名空间**。而这个 shim 由两半组成：
//     * controls.js —— 基础控件、菜单/弹层、图标、品牌画稿、纯函数（本批）
//     * blocks.js   —— 内容块（Terminal/Read/Diff/Search/Web/Code/Json）、
//                      设置表单、文件与链接分类、部分图标画稿（另一批）
//   两边都会往同一个注册表里写主入口名（后写覆盖），所以必须有一个聚合点把
//   两边的导出合并后**再注册一次**，否则加载顺序不同就会丢导出。
//
// 合并规则：
//   * blocks 先铺底，controls 覆盖同名导出（真控件优先：blocks 里的
//     Pill/Tag/StateDot/Tooltip/MarkdownText 只是替身）；
//   * 合并后再调 blocks.bindControls(controls)，让 blocks 内部渲染也走真控件
//     （TerminalBlock 的 Pill/StateDot、代码卡片的 Tooltip 都走这条线）；
//   * 原版导出名清单（data.js 里由 generate.mjs 从构建产物提的 327 个名字）
//     里任何一个在两边都不存在的，补一个 NotImplemented 占位 —— 保证插件
//     import { X } 永远不会拿到 undefined。
//
// 模块协议与其余 shim 一致：
//   Node 直测：module.exports = api
//   QuickJS：global.__dshRegister('@deepseek-ai/dsh-client-ui-primitives', ...)
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;
  var PACKAGE = '@deepseek-ai/dsh-client-ui-primitives';

  function requireShim(name) {
    if (typeof global.__dshRequire === 'function') return global.__dshRequire(name);
    if (typeof require === 'function') return require(name);
    throw new Error('ui-primitives index: no module system is available');
  }

  /// 兄弟 shim 在 QuickJS 里按注册名取；Node 直测没有注册表，按同目录文件取。
  var SIBLING_FILES = {
    controls: './controls.js',
    blocks: './blocks.js',
    data: './data.js',
  };

  function resolveSibling(shortName) {
    var parts = shortName.split('/');
    var bare = parts[parts.length - 1];
    var file = SIBLING_FILES[bare];
    if (file === undefined) return null;
    if (typeof require !== 'function') return null;
    try {
      return require(file);
    } catch (error) {
      return null;
    }
  }

  /// 尽量安全地拿一个兄弟 shim：还没装出来时返回空对象而不是抛错。
  function tryRequire(name) {
    try {
      var loaded = requireShim(name);
      if (loaded !== null && loaded !== undefined && Object.keys(loaded).length > 0) return loaded;
    } catch (error) {
      // 注册表里没有：Node 直测时按同目录文件兜底。
    }
    var fallback = resolveSibling(name);
    return fallback === null || fallback === undefined ? {} : fallback;
  }

  var controls = tryRequire(PACKAGE + '/controls');
  var blocks = tryRequire(PACKAGE + '/blocks');

  // ---- 合成 namespace ----
  // 优先级按「实现质量」而不是「谁先到」：
  //   1) 某一边是占位（controls.js 的 NotImplemented）时让另一边覆盖它 ——
  //      blocks.js 会给 Pill/Tag/StateDot/Tooltip 等提供结构等价替身，
  //      而 controls.js 对本批没做的内容块给的是占位；
  //   2) 其余同名导出以 controls 为准（真控件）。
  var api = {};
  var key;
  function isPlaceholder(value) {
    return typeof value === 'function' && value.__dshPlaceholder !== undefined;
  }
  for (key in blocks) if (hasOwn.call(blocks, key)) api[key] = blocks[key];
  for (key in controls) {
    if (!hasOwn.call(controls, key)) continue;
    var mine = controls[key];
    var theirs = api[key];
    if (isPlaceholder(mine) && theirs !== undefined && !isPlaceholder(theirs)) continue;
    api[key] = mine;
  }

  // ---- 把真控件回灌给 blocks（改写的 blocks 内部替身位）----
  if (typeof blocks.bindControls === 'function') {
    try {
      blocks.bindControls(controls);
    } catch (error) {
      // blocks 的替身表是只读实现：回灌失败不影响本入口的导出。
    }
    for (key in controls) {
      if (!hasOwn.call(controls, key)) continue;
      if (isPlaceholder(controls[key]) && api[key] !== undefined && !isPlaceholder(api[key])) continue;
      api[key] = controls[key];
    }
  }

  // ---- 导出完整性兜底 ----
  /// 数据表可能注册在三个名字下（generate.mjs 注册 ui-primitives/data；
  /// 部分装载顺序会用包名前缀）。逐个试，最后退回同目录文件。
  function loadData() {
    var candidates = [PACKAGE + '/data', 'ui-primitives/data'];
    for (var i = 0; i < candidates.length; i++) {
      var loaded = tryRequire(candidates[i]);
      if (loaded !== null && loaded !== undefined && loaded.exportNames !== undefined) return loaded;
    }
    return null;
  }

  var DATA = loadData();
  var exportNames = DATA !== null && DATA.exportNames !== undefined ? DATA.exportNames : [];
  var placeholderCount = 0;
  for (var i = 0; i < exportNames.length; i++) {
    (function (name) {
      if (api[name] !== undefined) return;
      api[name] = function NotImplemented() {
        var runtime = typeof global.__dshRequire === 'function' ? global.__dshRequire : require;
        var jsxRuntime;
        try {
          jsxRuntime = runtime('react/jsx-runtime');
        } catch (error) {
          return null;
        }
        return jsxRuntime.jsx('div', { 'data-unimplemented': name });
      };
      placeholderCount += 1;
    })(exportNames[i]);
  }

  // ---- 图标别名：IconXxx16 / IconXxx14 → IconXxxRegular ----
  // 原版导出的图标名带**像素尺寸后缀**（IconGoalOutline16、IconCloseFill14…），
  // 而本 shim 的图标表按**字重**命名（IconGoalOutlineRegular / …Medium）。
  // 插件 require 的是前一种写法，缺一个就是一个 undefined 组件，渲染时才炸。
  // 这里按「去掉尾部尺寸数字 + Regular」做一次别名：几何一样，尺寸由组件 props
  // 的 size 决定，所以别名在语义上成立（不是占位替身）。
  /// 原版图标导出名带的像素尺寸后缀（见 packages/client/ui-primitives/src/icons）。
  var ICON_SIZE_SUFFIXES = ['16', '14', '12', '20', '8x10'];
  var aliasCount = 0;
  var iconKeys = [];
  for (key in api) {
    if (hasOwn.call(api, key) && key.slice(0, 4) === 'Icon') iconKeys.push(key);
  }
  for (var ik = 0; ik < iconKeys.length; ik++) {
    (function (name) {
      // 只从 Regular 派别名：Medium 与 Regular 的几何不同（笔画粗细），
      // 拿 Medium 当 16px 的替身会在视觉上偏粗。缺 Regular 就不派。
      if (name.slice(-7) !== 'Regular') return;
      var base = name.slice(0, -7);
      for (var s = 0; s < ICON_SIZE_SUFFIXES.length; s++) {
        var alias = base + ICON_SIZE_SUFFIXES[s];
        if (api[alias] !== undefined) continue;
        api[alias] = api[name];
        aliasCount += 1;
      }
    })(iconKeys[ik]);
  }

  // ---- 少数不在 data.js exportNames 里的导出 ----
  // 这些名字出现在原版 packages/client/ui-primitives/src 里但没进生成表（生成表
  // 只收 index.ts 的公开导出）。与其让插件拿到 undefined，不如给结构等价的替身：
  //   MessageText / ReferenceIcon：组件，输出带 data-unimplemented 的空容器；
  //   projectUserText：纯函数，原样返回入参（宿主不解析用户文本引用）；
  //   useAnchoredPosition：hook，返回零位移（无 DOM，也无需定位）。
  // 注意：这些是**额外**兜底（原版导出清单里没有的名字），与 exportNames 驱动的
  // NotImplemented 占位分开计数，避免污染 __placeholderCount（那个数代表
  // 「原版清单里有、但我们没实现」的缺口，必须保持可见）。
  var extraFallbackCount = 0;
  var EXTRA_FALLBACKS = {
    MessageText: 'component',
    ReferenceIcon: 'component',
    useAnchoredPosition: 'function',
  };
  for (key in EXTRA_FALLBACKS) {
    if (!hasOwn.call(EXTRA_FALLBACKS, key) || api[key] !== undefined) continue;
    (function (name, kind) {
      if (kind === 'component') {
        api[name] = function NotImplementedComponent(props) {
          var runtime = typeof global.__dshRequire === 'function' ? global.__dshRequire : require;
          var jsxRuntime;
          try {
            jsxRuntime = runtime('react/jsx-runtime');
          } catch (error) {
            return null;
          }
          return jsxRuntime.jsx('div', { 'data-unimplemented': name });
        };
      } else {
        api[name] = function NotImplementedFunction() { return { left: 0, top: 0 }; };
      }
      extraFallbackCount += 1;
    })(key, EXTRA_FALLBACKS[key]);
  }
  if (api.projectUserText === undefined) {
    api.projectUserText = function projectUserText(text) { return text; };
    extraFallbackCount += 1;
  }

  // ---- 样式表兜底：把原版所有 module.css 都挂到宿主可读的注册表 ----
  // controls.js 只登记自己用到的 module；blocks.js 自己那批用的是它的命名约定。
  // 这里把 data.js 里**全部** 47 个 module 的类名表与 CSS 文本补齐，宿主据此
  // 一次性投影出完整的样式表，不必猜哪个控件用哪个类。
  var cssModules = global.__dshCssModules || (global.__dshCssModules = {});
  var cssSheets = global.__dshCssSheets || (global.__dshCssSheets = {});
  if (DATA !== null && DATA !== undefined) {
    var modules = DATA.cssModules || {};
    for (key in modules) {
      if (!hasOwn.call(modules, key)) continue;
      if (cssModules[key] === undefined) {
        var table = {};
        for (var local in modules[key]) if (hasOwn.call(modules[key], local)) table[local] = key + '_' + local;
        cssModules[key] = table;
      }
    }
    var sheets = DATA.cssSheets || {};
    for (key in sheets) {
      if (!hasOwn.call(sheets, key)) continue;
      if (cssSheets[key] === undefined) cssSheets[key] = sheets[key];
    }
  }

  // ---- 元信息 ----
  api.__controlsLoaded = Object.keys(controls).length > 0;
  api.__blocksLoaded = Object.keys(blocks).length > 0;
  api.__placeholderCount = placeholderCount;
  api.__extraFallbackCount = extraFallbackCount;
  api.__iconAliasCount = aliasCount;
  api.__exportNames = exportNames;
  api.cssModules = cssModules;
  api.cssSheets = cssSheets;
  api.bindControls = blocks.bindControls;

  // ---- 注册：主入口 + 常用子路径（loader 还会把 '<id>/client' 回退到裸 id）----
  // 与 blocks-index.js 的子路径一致（它先加载，这里后写覆盖，语义是同一个命名空间）。
  var SUBPATHS = ['', '/client', '/index', '/markdown', '/icons', '/settings-form'];
  if (typeof global.__dshRegister === 'function') {
    for (var s = 0; s < SUBPATHS.length; s++) {
      global.__dshRegister(PACKAGE + SUBPATHS[s], function (module) { module.exports = api; });
    }
  }
  global.__dshUiPrimitives = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
