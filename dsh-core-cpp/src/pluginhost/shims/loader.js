// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/loader.js —— QuickJS 侧的模块注册表与 window.__ModuleLoader__ 门面。
//
// 原版 69 个客户端插件的 lib/client.js 全是
//   window.__ModuleLoader__.load({ id, factory: require => { ... } })
// 形态；QuickJS 里没有 require、没有 window、也没有 CommonJS 运行时，所以这里补出
// 一个最小模块系统，否则插件 bundle 连第一行都跑不过。
//
// 语义：
//   * __dshRegister(name, factory)：shim 内部注册（react / react-dom / ...）；
//   * require(name)：惰性实例化并缓存；'<id>/client' 回退到裸 id（与原版
//     web/src/platform.ts 的解析规则一致）；循环依赖返回半成品（Node CJS 同）；
//   * __ModuleLoader__.load(entry)：只登记 factory，不执行（原版也是"加载即注册"）；
//   * __dshLoadPlugin(id)：物化条目并缓存到 __dshPlugins[id]（与 serialize.cc 的
//     DefaultResolve 约定一致）；
//   * __dshComponent(pluginId, path)：按点/斜杠路径取插件导出（宿主渲染入口）。
//
// 刻意不做：ESM 静态链接（bundle 是 CJS 形态）、require.asset（资源要宿主给，
// 这里明确抛错而不是给假路径）。
(function (global) {
  'use strict';

  var registry = Object.create(null);
  var entries = Object.create(null);
  var plugins = Object.create(null);
  /// 被兜底成空对象的 @deepseek-ai/* 包名（诊断用：__dshShimReport().stubbed）。
  var stubbedModules = [];
  /// 每个兜底名字的命中详情：命中次数 + 最近一次请求栈首帧（方便定位谁要的）。
  var stubHits = Object.create(null);
  /// 严格模式：打开后缺模块直接抛错，不再兜底成空对象（排查用）。
  var strictMode = false;
  /// 渲染期失败记录：组件在执行（协调器调用）时抛错就记一条。
  ///
  /// 为什么记在这里而不是只让异常往外冒：plugin/render 一次只渲染一个组件，
  /// 而真正的整树渲染由 JS 侧协调器在宿主里跑；一个 slot 条目崩溃时，设备侧
  /// 只能看到"某次渲染没结果"，看不出是哪个插件、哪一行。诊断端点读
  /// __dshShimReport().renderFailures 就能直接看到插件 id + 错误首行。
  ///
  /// 只记「组件执行抛错」，不记 apply/加载错误（那些有各自的错误通道）。
  var renderFailures = [];
  var renderFailureHits = Object.create(null);

  function normalizeName(name) {
    if (typeof name !== 'string' || name.length === 0) {
      throw new Error('react shim: module name must be a non-empty string');
    }
    return name.length > 3 && name.slice(-3) === '.js' ? name.slice(0, -3) : name;
  }

  function register(name, factory) {
    registry[normalizeName(name)] = {
      factory: factory, module: null, exports: null, loaded: false, loading: false,
    };
  }

  /// 解析失败的 @deepseek-ai/* 包：返回一个空的惰性对象，而不是抛错。
  ///
  /// 为什么需要这条兜底：原版客户端插件的 peerDependencies 里列着一整排
  /// @deepseek-ai/dsh-* 包（api-gateway/client、script-realm/client、
  /// ui-dockkit、dsh-client-runtime/client…）。它们在浏览器里由真实的包提供，
  /// 在本宿主里只有少数几个装了 shim。缺一个就让整个 bundle 在 require 阶段
  /// 抛 "cannot find module"，连 apply 都到不了 —— 而大多数插件只是把拿到的
  /// 对象转手用一下，空对象足以让它们跑起来（退化，但不是崩溃）。
  ///
  /// 明确不兜底的范围：非 @deepseek-ai/* 的名字（react、zod、@tanstack/* 等）
  /// 继续抛错 —— 那些是真正的第三方依赖，静默变空对象只会把错误推到更深、
  /// 更难定位的地方。
  function missingModuleError(n) {
    return new Error("react shim: cannot find module '" + n +
      "' (only React shims are registered in the QuickJS plugin host)");
  }

  /// 子路径别名：原版包按 npm 子路径 require（'<pkg>/data'、'<pkg>/markdown'…），
  /// 而本目录的 ui-primitives 分片文件按 'ui-primitives/<file>' 注册。
  /// 不补这条别名，插件拿到的就是合法的空对象（loader 兜底），排查时极难定位。
  var SUBPATH_ALIASES = {
    '@deepseek-ai/dsh-client-ui-primitives': 'ui-primitives',
  };

  function aliasFor(n) {
    for (var prefix in SUBPATH_ALIASES) {
      if (!Object.prototype.hasOwnProperty.call(SUBPATH_ALIASES, prefix)) continue;
      if (n.length > prefix.length + 1 && n.slice(0, prefix.length + 1) === prefix + '/') {
        return SUBPATH_ALIASES[prefix] + n.slice(prefix.length);
      }
    }
    return null;
  }

  function requireShim(name) {
    var n = normalizeName(name);
    var rec = registry[n];
    if (rec === undefined) {
      var aliased = aliasFor(n);
      if (aliased !== null) rec = registry[aliased];
    }
    if (rec === undefined && n.length > 7 && n.slice(-7) === '/client') {
      rec = registry[n.slice(0, -7)];
    }
    if (rec === undefined && n.length > 13 && n.slice(0, 13) === '@deepseek-ai/') {
      // 缺 shim 的 @deepseek-ai/* 包。两条路：
      //   * strict 模式（排查用）：直接抛「缺模块」，让失败停在 require 现场；
      //   * 默认模式：惰性注册一个空对象，并把这次命中记进 stubbed 清单。
      // 记的不是「注册过」，而是「真的有人要」——否则报告里会混进没被引用的名字。
      var hit = stubHits[n];
      if (hit === undefined) {
        hit = stubHits[n] = { name: n, hits: 0, firstAt: null };
        stubbedModules.push(n);
        // 只取栈首帧：完整栈在 QuickJS 里既贵又难读，首帧足够指出是哪个 bundle。
        var stack = '';
        try { stack = String(new Error().stack || ''); } catch (error) { stack = ''; }
        var frame = stack.split('\n')[1];
        hit.firstAt = frame === undefined ? null : frame.trim();
      }
      if (strictMode === true) {
        throw new Error("react shim: cannot find module '" + n +
          "' (require.strict is ON; " + (hit.hits + 1) + ' hit(s) so far, first from ' +
          (hit.firstAt || 'unknown') + ')');
      }
      register(n, function (module) { module.exports = {}; });
      rec = registry[n];
    }
    if (rec === undefined) {
      throw missingModuleError(n);
    }
    // 已兜底过的名字：再被 require 一次就记一次命中（else 分支会跳过上面的登记）。
    if (stubHits[n] !== undefined) stubHits[n].hits += 1;
    if (rec.loaded === true) return rec.exports;
    if (rec.loading === true) return rec.exports || {};
    rec.loading = true;
    rec.module = { exports: {} };
    rec.exports = rec.module.exports;
    try {
      rec.factory(rec.module, rec.module.exports, requireShim);
    } finally {
      rec.loading = false;
    }
    rec.loaded = true;
    rec.exports = rec.module.exports;
    return rec.exports;
  }

  requireShim.resolve = function (name) { return normalizeName(name); };
  /// require.strict: 读写开关。传 true 打开「缺模块直接抛错」，传 false 关掉。
  ///
  /// 打开时会把**已经兜底过**的名字从注册表里摘掉，让下一次 require 重新走
  /// 缺失分支并抛错——否则先装插件、后开 strict 的排查顺序会看到「明明开了
  /// strict 却不报错」。
  Object.defineProperty(requireShim, 'strict', {
    enumerable: true,
    get: function () { return strictMode; },
    set: function (on) {
      strictMode = on === true;
      if (strictMode) {
        for (var i = 0; i < stubbedModules.length; i++) delete registry[stubbedModules[i]];
      }
    },
  });
  /// require.stubInfo()：兜底命中的明细（名字 / 次数 / 首次栈首帧）。
  requireShim.stubInfo = function () {
    var out = [];
    for (var i = 0; i < stubbedModules.length; i++) {
      var hit = stubHits[stubbedModules[i]];
      out.push({
        name: stubbedModules[i],
        hits: hit === undefined ? 0 : hit.hits,
        firstAt: hit === undefined ? null : hit.firstAt,
      });
    }
    return out;
  };
  /// require.clearStubs()：清空兜底记录（测试/长跑进程复位用），不动注册表。
  requireShim.clearStubs = function () {
    stubbedModules.length = 0;
    for (var key in stubHits) { if (Object.prototype.hasOwnProperty.call(stubHits, key)) delete stubHits[key]; }
  };
  requireShim.asset = function (name) {
    throw new Error("react shim: require.asset('" + String(name) +
      "') is not supported by the QuickJS plugin host");
  };

  var ModuleLoader = {
    load: function (entry) {
      if (!entry || typeof entry.id !== 'string' || entry.id.length === 0) {
        throw new Error('__ModuleLoader__.load: entry.id must be a non-empty string');
      }
      if (typeof entry.factory !== 'function') {
        throw new Error('__ModuleLoader__.load: entry.factory must be a function');
      }
      entries[entry.id] = entry;
      return entry.id;
    },
    has: function (id) { return entries[id] !== undefined; },
    ids: function () { return Object.keys(entries); },
    require: requireShim,
  };

  function loadPlugin(id) {
    if (plugins[id] !== undefined) return plugins[id];
    // 目录 id（'/' 变 '_'）与 bundle 登记的包名两种写法都认，见 resolveEntryId。
    var resolved = resolveEntryId(id);
    if (resolved !== id && plugins[resolved] !== undefined) return plugins[resolved];
    var entry = entries[resolved];
    if (entry === undefined) entry = entries[id];
    if (entry === undefined) {
      throw new Error("react shim: plugin '" + id +
        "' was not registered through __ModuleLoader__.load");
    }
    var out = entry.factory(requireShim);
    plugins[id] = out == null ? {} : out;
    return plugins[id];
  }

  /// 取一条已登记条目的 meta()（原版 bundle 用它发布 stylesheets / 图标等）。
  /// 原版 web 侧由 __ModuleLoader__ 的模块表消费；本宿主只给探针/宿主读样式用。
  function entryMeta(id) {
    var entry = entries[id];
    if (entry === undefined) return null;
    if (typeof entry.meta !== 'function') return null;
    try { return entry.meta(); } catch (error) { return null; }
  }

  /// 收集一个插件自己发布的样式表原文。两条来源，按可靠性排序：
  ///
  ///   1) meta().stylesheets —— 新 bundle（0.2.x 起）把每个 CSS Module 交给
  ///      meta 发布，形状是 { "<相对路径>": { text(context) => css } }。
  ///   2) document.head 里的 <style> —— 老 bundle（0.0.1-rc.1 这类）根本没有
  ///      meta()，它在 factory 执行时直接 createElement('style') 塞进 head，
  ///      tag.textContent 就是 CSS 原文，dataset.pluginCss 记着来源标识。
  ///
  /// 为什么两条都要：宿主拿到的插件版本不固定，而 CSS Module 的类名哈希
  /// （wAZXaW_bar / nLMEza_bar）是**构建期固定**的。宿主只能从 bundle 自己
  /// 取，任何在宿主侧硬编码或预先落盘的副本在换版本后必然对不上。
  ///
  /// @returns [{ path, text }]；插件没有样式时是空数组。
  function collectStylesheets(id) {
    var out = [];
    var meta = entryMeta(resolveEntryId(id));
    var sheets = meta !== null && meta !== undefined ? meta.stylesheets : undefined;
    if (sheets !== undefined && sheets !== null && typeof sheets === 'object') {
      for (var key in sheets) {
        if (!Object.prototype.hasOwnProperty.call(sheets, key)) continue;
        var descriptor = sheets[key];
        var text = descriptor;
        if (descriptor !== null && typeof descriptor === 'object') {
          text = typeof descriptor.text === 'function' ? descriptor.text({}) : descriptor.text;
        }
        if (typeof text !== 'string' || text.length === 0) continue;
        out.push({ path: String(key), text: text });
      }
    }
    if (out.length > 0) return out;
    var doc = global.document;
    var head = doc === null || doc === undefined ? null : doc.head;
    var nodes = head === null || head === undefined ? null : head.childNodes;
    if (!nodes) return out;
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (node === null || node === undefined) continue;
      if (String(node.tagName) !== 'STYLE') continue;
      var css = node.textContent;
      if (typeof css !== 'string' || css.length === 0) continue;
      var name = node.dataset !== undefined && node.dataset !== null &&
        node.dataset.pluginCss !== undefined
        ? String(node.dataset.pluginCss) : ('document.head/style#' + i);
      out.push({ path: name, text: css });
    }
    return out;
  }

  /// __dshStylesheetsJson(id)：上面的 JSON 文本形态，给宿主的 C++ RPC 取用。
  function stylesheetsJson(id) {
    try { return JSON.stringify(collectStylesheets(id)); } catch (error) { return '[]'; }
  }

  /// 判断一个值是不是「可以用来当插件」的导出。
  ///
  /// 原版 bundle 的导出形态有三种，宿主必须都接住：
  ///   1) { apply(ctx), ... }          —— 函数插件（ui-goal 等大多数）；
  ///   2) class XxxService { ... }     —— cordis Service 插件，module.exports 就是类本身
  ///      （ui-shortcuts 就是这种：直接 `module.exports = ShortcutsService`）。
  ///      注意类上一定有继承来的 Function.prototype.apply，**不能**把它当插件 apply；
  ///   3) { default: ... }             —— 少数打包器残留的默认导出壳。
  /// 这就是 isUsableApply 必须排除 Function.prototype.apply 的原因：否则宿主会
  /// 去「调用」一个类构造函数，报 "Class constructor cannot be invoked without 'new'"。
  function isUsableApply(value) {
    return typeof value === 'function' && value !== Function.prototype.apply;
  }

  function applyValue(id, value, ctx, config) {
    if (value === null || value === undefined) {
      throw new Error("plugin '" + id + "' exports nothing to apply");
    }
    if (typeof value === 'function') {
      // Service 类：new(ctx) 后若自己还有 apply 就再调一次。
      var instance;
      try {
        instance = new value(ctx);
      } catch (error) {
        if (!(error instanceof TypeError)) throw error;
        instance = undefined;
      }
      if (instance !== undefined && instance !== null && isUsableApply(instance.apply)) {
        // 第二个参数：原版 cordis 契约的插件配置（宿主从设置层组装，见函数头）。
        return instance.apply(ctx, config);
      }
      return instance;
    }
    if (isUsableApply(value.apply)) return value.apply(ctx, config);
    if (value.default !== undefined && value.default !== value) {
      return applyValue(id, value.default, ctx, config);
    }
    throw new Error("plugin '" + id +
      "' exports neither apply(ctx) nor a plugin class (keys: " +
      Object.keys(value).join(',') + ')');
  }

  /// __dshApplyPlugin(id, moduleValue, ctx, config)：宿主调用插件的统一入口。
  ///
  /// moduleValue 是 ESM 模块命名空间；对 window.__ModuleLoader__.load 形态的
  /// bundle，命名空间是空的，这时回退到模块登记表物化出真正的导出。
  ///
  /// config 是插件 apply 的**第二个参数**（原版 cordis 契约里的插件配置）。
  /// 为什么要有它：原版 dsh-image-gen 的 apply(ctx, config) 里写
  /// `const cfg = { ...DEFAULTS, ...(config || {}) }`，读的是 baseURL / model /
  /// apiKey / size / outDir / timeoutMs 这些键。宿主以前只传三个参数，插件永远
  /// 拿默认端点（127.0.0.1:18950），用户在 设置 → 图像生成 里改 base_url 完全不
  /// 生效 —— 表现就是「设置页显示新地址，出图却打到老地址」。
  /// 现在由 host.cc 从 settings.image 组装好这份对象传进来（键名大小写与插件
  /// 一致，空值已被过滤掉，不会把插件的 `cfg.baseURL || DEFAULTS.baseURL` 兜底
  /// 逻辑弄坏）。 */
  function applyPlugin(id, moduleValue, ctx, config) {
    var value = moduleValue;
    var usable = false;
    if (value !== null && value !== undefined) {
      if (typeof value === 'function') usable = true;
      else if (isUsableApply(value.apply)) usable = true;
      else if (value.default !== undefined && value.default !== value) usable = true;
    }
    if (!usable) {
      // CJS bundle：从登记表里找。
      //
      // 三级匹配（顺序即优先级）：
      //   1) 精确 id（ES module 形态的插件、探针自己起的 id）；
      //   2) 规范化后相等：插件目录 id 是 package 名把 '/' 换成 '_' 的结果
      //      （fetch.cc:IdFromPackageName），而 bundle 在 __ModuleLoader__ 里登记
      //      的是原始包名 —— 不补这一步，装上的原版插件永远 "registered no
      //      __ModuleLoader__ entry"；
      //   3) 只有一个条目时直接用（自建探针的常见形态）。
      var target = id;
      if (entries[target] === undefined) {
        var ids = Object.keys(entries);
        var normalized = String(id).replace(/\//g, '_');
        for (var i = 0; i < ids.length; i++) {
          if (ids[i] === id) { target = ids[i]; break; }
          if (ids[i].replace(/\//g, '_') === normalized) { target = ids[i]; break; }
        }
        if (entries[target] === undefined && ids.length === 1) target = ids[0];
      }
      if (entries[target] === undefined) {
        throw new Error("plugin '" + id +
          "' exports neither apply(ctx) nor a plugin class, and registered no __ModuleLoader__ entry");
      }
      value = loadPlugin(target);
    }
    return applyValue(id, value, ctx, config);
  }

  /// 插件 id 归一：目录 id 用 '_' 代替包名里的 '/'（fetch.cc:IdFromPackageName），
  /// 而 bundle 登记的是原始包名。渲染/取导出两条路径都必须认这两种写法，
  /// 否则 plugin/render 永远 "找不到组件"，而 apply 明明成功了。
  function resolveEntryId(id) {
    if (entries[id] !== undefined) return id;
    var ids = Object.keys(entries);
    var normalized = String(id).replace(/\//g, '_');
    for (var i = 0; i < ids.length; i++) {
      if (ids[i].replace(/\//g, '_') === normalized) return ids[i];
    }
    return ids.length === 1 ? ids[0] : id;
  }

  /// 按组件身份反查它属于哪个插件。
  ///
  /// 为什么需要反查：协调器只拿到一个函数/对象（memo、forwardRef 的产物），
  /// 而宿主没把 pluginId 传进 JS 渲染栈。两条线索按可靠性排序：
  ///   1) slots 注册表（ctx-compat 的 __dshCtxRegistry）：注册项上就是原始组件，
  ///      身份比较最准，也正是「哪个插件往哪个槽位注册了什么」；
  ///   2) 插件导出表（__dshPlugins）：导出对象顶层成员逐层（深度有限）比对。
  /// 只在出错时跑一次，代价可接受。
  function identifyComponent(component) {
    if (component === null || component === undefined) return null;
    var registry = global.__dshCtxRegistry;
    if (registry !== undefined && registry !== null) {
      for (var pluginId in registry) {
        if (!Object.prototype.hasOwnProperty.call(registry, pluginId)) continue;
        var rec = registry[pluginId];
        var slots = rec !== undefined && rec !== null ? rec.slots : undefined;
        if (!slots) continue;
        for (var i = 0; i < slots.length; i++) {
          if (slots[i] !== null && slots[i] !== undefined && slots[i].component === component) return pluginId;
        }
      }
    }
    var own = Object.keys(plugins);
    for (var p = 0; p < own.length; p++) {
      if (findInExports(plugins[own[p]], component, 0)) return own[p];
    }
    return null;
  }

  /// 在导出对象里按值找（深度 3 层，够覆盖 exports.X 与 exports.default.X）。
  function findInExports(node, wanted, depth) {
    if (node === null || node === undefined || depth > 3) return false;
    if (node === wanted) return true;
    if (typeof node !== 'object') return false;
    var keys = Object.keys(node);
    for (var i = 0; i < keys.length; i++) {
      var value;
      try { value = node[keys[i]]; } catch (error) { continue; }
      if (value === wanted) return true;
      if (value !== null && typeof value === 'object') {
        if (value.type === wanted) return true;
        if (findInExports(value, wanted, depth + 1)) return true;
      }
    }
    return false;
  }

  /// __dshRecordRenderFailure(error, component?)：协调器在组件执行抛错时调用。
  ///
  /// 返回事件对象，便于调用方在诊断里带上同一条记录（次数、插件、首行）。
  /// 去重只按「插件 + 首行」累加计数：同一个组件反复重渲染失败不该把清单撑爆。
  function recordRenderFailure(error, component) {
    var message = '';
    try {
      message = error !== null && error !== undefined && error.message !== undefined
        ? String(error.message) : String(error);
    } catch (ignored) {
      message = '(unprintable error)';
    }
    var firstLine = message.split('\n')[0];
    var owner = identifyComponent(component);
    var id = owner !== null ? owner : '(unknown)';
    var key = id + '\u0000' + firstLine;
    var hit = renderFailureHits[key];
    if (hit === undefined) {
      hit = renderFailureHits[key] = { pluginId: id, message: firstLine, count: 0 };
      renderFailures.push(hit);
    }
    hit.count += 1;
    return hit;
  }

  function component(pluginId, path) {
    var exports = loadPlugin(resolveEntryId(pluginId));
    if (path == null || path === '') return exports;
    var segments = String(path).split(/[./]/);
    var current = exports;
    for (var i = 0; i < segments.length; i++) {
      if (segments[i].length === 0) continue;
      if (current == null) return undefined;
      current = current[segments[i]];
    }
    return current;
  }

  function report() {
    return {
      modules: Object.keys(registry).sort(),
      entries: Object.keys(entries).sort(),
      plugins: Object.keys(plugins).sort(),
      // 被兜底成空对象的 @deepseek-ai/* 包：宿主没实现它们，但插件不再因为
      // "cannot find module" 直接崩掉。看到这里非空就是「还缺 shim」的清单。
      // 只收「真的被 require 过」的名字（命中时才登记），不是注册表全量。
      stubbed: stubbedModules.slice().sort(),
      // 明细：每个名字被要了几次、第一次是谁要的（栈首帧）。
      stubbedDetail: requireShim.stubInfo(),
      // 当前是否处于 strict（缺模块抛错）模式。
      strict: strictMode,
      // 渲染期失败：组件在执行时抛错的记录（按插件 id + 错误首行去重计数）。
      // 诊断端点据此看出"某个插件 apply 过了但渲染不出来"。
      renderFailures: renderFailures.slice(),
      renderFailureCount: renderFailures.length,
    };
  }

  /// __dshHasModule(name)：注册表里是否已经有这个名字。
  ///
  /// 为什么 C++ 侧需要它：ModuleLoader 的 CommonJS 兄弟文件分支要先判断某个 .cjs
  /// 是否已经登记过。重复登记会把 registry 里的 loaded 缓存冲掉——同一个 .cjs 被
  /// import/require 第二次就会**再求值一次**（CJS 语义要求只求值一次）。
  global.__dshHasModule = function (name) {
    return registry[normalizeName(name)] !== undefined;
  };

  /// __dshCjsMakeRequire(cjsKey, baseRequire)：给 CommonJS 兄弟文件造 require。
  ///
  /// 为什么 registry 里的 factory 拿到的是这个而不是全局 require：
  ///   * 全局 requireShim 只按**名字**查表，而 CommonJS 的 `require('./x.cjs')`
  ///     是**相对路径**，必须先按发起方（cjsKey）的目录折叠成
  ///     "plugin:<id>/<rel>" 才能命中；
  ///   * 落点还得是 C++ 的 __dshRequireCjs：宿主不在 ModuleLoader 里时，只有它
  ///     能读文件、登记、再取 exports（见 host.cc 的 CjsRequireBridge）。
  ///
  /// 关键：**相对路径按模块名折叠**（不是按真实文件名）。base 就是 cjsKey
  /// （"plugin:<id>/<rel>"），它的目录段来自 rel，与 ModuleNormalize 同一套规则。
  /// 非相对名（node:fs / react / is-number）原样交给 requireShim。
  function makeCjsRequire(cjsKey, baseRequire) {
    var base = String(cjsKey);
    var pluginPrefix = null;
    var dirSegs = null;
    if (base.length > 7 && base.slice(0, 7) === 'plugin:') {
      var slash = base.indexOf('/', 7);
      if (slash > 7) {
        pluginPrefix = base.slice(0, slash + 1);
        dirSegs = base.slice(slash + 1).split('/');
        dirSegs.pop();
      }
    }
    function isRelative(spec) {
      return spec === '.' || spec === '..' ||
        (spec.length > 1 && spec.slice(0, 2) === './') ||
        (spec.length > 2 && spec.slice(0, 3) === '../');
    }
    function foldToKey(spec) {
      var segs = dirSegs.slice();
      var parts = String(spec).split('/');
      for (var i = 0; i < parts.length; i++) {
        var part = parts[i];
        if (part === '' || part === '.') continue;
        if (part === '..') {
          if (segs.length === 0) {
            throw new Error("react shim: require('" + spec + "') 越出插件目录");
          }
          segs.pop();
          continue;
        }
        segs.push(part);
      }
      return pluginPrefix + segs.join('/');
    }
    var requireCjs = function (spec) {
      if (typeof spec !== 'string' || spec.length === 0) {
        throw new Error('react shim: require() 需要一个非空字符串模块名');
      }
      if (pluginPrefix !== null && isRelative(spec)) {
        var key = foldToKey(spec);
        if (typeof global.__dshRequireCjs !== 'function') {
          throw new Error("react shim: require('" + spec +
            "') 失败：宿主没有 __dshRequireCjs（CommonJS 兄弟文件不支持相对路径 require）");
        }
        return global.__dshRequireCjs(key);
      }
      return baseRequire(spec);
    };
    requireCjs.resolve = function (spec) {
      return (pluginPrefix !== null && isRelative(spec)) ? foldToKey(spec) : spec;
    };
    return requireCjs;
  }
  global.__dshCjsMakeRequire = makeCjsRequire;
  global.__dshRegister = register;
  global.__dshRequire = requireShim;
  global.__dshLoadPlugin = loadPlugin;
  global.__dshPlugins = plugins;
  global.__dshComponent = component;
  global.__dshApplyPlugin = applyPlugin;
  global.__dshEntryMeta = entryMeta;
  global.__dshStylesheets = collectStylesheets;
  global.__dshStylesheetsJson = stylesheetsJson;
  global.__dshShimReport = report;
  global.__dshRecordRenderFailure = recordRenderFailure;
  global.__ModuleLoader__ = ModuleLoader;
  if (global.window === undefined) global.window = global;
  global.window.__ModuleLoader__ = ModuleLoader;
  // QuickJS 没有 console：给一个吞掉输出的桩，免得插件里的 console.log 直接炸。
  if (global.console === undefined) {
    global.console = { log: function () {}, warn: function () {}, error: function () {} };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);