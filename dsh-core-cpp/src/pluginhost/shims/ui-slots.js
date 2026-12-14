// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-slots.js —— @deepseek-ai/dsh-client-ui-slots 的替身。
//
// 原版包 0.0.1-rc.1 的 lib/index.js 只有四个运行期导出（其余全是 .d.ts 类型）：
//   SlotCore / resolveSlotLabel / SlotOwnershipError / StaleAuthorizationError
//
// 实现状态（逐条对照原版 lib/index.js）：
//   | 导出 | 状态 |
//   |---|---|
//   | SlotCore | 真实现（原版是纯 JS 注册表，不含 cordis，逐方法移植） |
//   | SlotCore.register / isLive / entries / spec / specDynamic | 真实现 |
//   | SlotCore.declarationEpoch / subscribe / subscribeDeclaration | 真实现 |
//   | SlotCore.getVersion / onMutate / releaseEntry | 真实现 |
//   | resolveSlotLabel | 真实现（thunk 读时求值） |
//   | SlotOwnershipError / StaleAuthorizationError | 真实现（同名 Error 子类，做 instanceof 判别） |
//   | 额外：slotName / defineSlotMap / isFactorySlot / assertNever | 本 shim 早先的兼容辅助，保留 |
//
// 与真实现的差异（退化）：
//   * 微任务批量通知依赖 queueMicrotask；QuickJS 里由宿主 drain（与 reconciler 同一约定）。
//   * 槽位**渲染**不在这里：渲染器是宿主（Dart 侧 plugin_host_view）按 registration 元数据驱动。
//   * 原版 SlotCore 的 store 句柄 scope 冲突检测保留，但不做持久化清理（client-store 负责内存 Map）。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;
  var NO_ENTRIES = Object.freeze([]);

  /// 保留的渲染期授权错误（原版同名）。web-react 用它判「绑定在 entry 卸载后仍被调用」。
  function SlotOwnershipError(message) {
    this.name = 'SlotOwnershipError';
    this.message = message === undefined ? '' : String(message);
    var stack = new Error(this.message).stack;
    if (stack !== undefined) this.stack = stack;
  }
  SlotOwnershipError.prototype = Object.create(Error.prototype);
  SlotOwnershipError.prototype.constructor = SlotOwnershipError;

  function StaleAuthorizationError(message) {
    this.name = 'StaleAuthorizationError';
    this.message = message === undefined ? '' : String(message);
    var stack = new Error(this.message).stack;
    if (stack !== undefined) this.stack = stack;
  }
  StaleAuthorizationError.prototype = Object.create(Error.prototype);
  StaleAuthorizationError.prototype.constructor = StaleAuthorizationError;

  /// 读时解析可能被 thunk 化的列表标签（原版语义：thunk 跟随当前语言）。
  function resolveSlotLabel(label) {
    return typeof label === 'function' ? label() : label;
  }

  function scheduleMicrotask(fn) {
    if (typeof queueMicrotask === 'function') { queueMicrotask(fn); return; }
    Promise.resolve().then(fn);
  }

  /// 纯槽位注册表（原版 SlotCore 的结构等价移植）。
  ///
  /// 'root' 是唯一先验声明（构造时就种下），它是渲染树的根洞。
  /// 变更契约：version 每次变更同步自增；onMutate 同步逐次触发；
  /// subscribe 按微任务批量通知（同一 tick 的 N 次变更合并成每键一次）。
  function SlotCore() {
    this.records = new Map();
    this.mutateListeners = new Set();
    this.handleScopes = new Map();
    this.dirty = new Set();
    this.flushScheduled = false;
    var root = this.record('root');
    root.spec = { kind: 'single', scope: 'root' };
    root.declaredBy = '(built-in)';
    root.declarationEpoch = 1;
  }

  /// record(key)：取/建一条键记录（spec/entries/version/两层监听）。
  SlotCore.prototype.record = function record(key) {
    var rec = this.records.get(key);
    if (!rec) {
      rec = {
        spec: undefined,
        declaredBy: undefined,
        declarationEpoch: 0,
        entries: NO_ENTRIES,
        version: 0,
        listeners: new Set(),
        declarationListeners: new Set(),
      };
      this.records.set(key, rec);
    }
    return rec;
  };

  /// markDirty：version++、同步 onMutate、排一次微任务批量通知。
  SlotCore.prototype.markDirty = function markDirty(key, rec) {
    rec.version += 1;
    var listeners = Array.from(this.mutateListeners);
    for (var i = 0; i < listeners.length; i++) listeners[i](key);
    this.dirty.add(rec);
    if (!this.flushScheduled) {
      this.flushScheduled = true;
      var self = this;
      scheduleMicrotask(function () { self.flush(); });
    }
  };

  SlotCore.prototype.notifyDeclaration = function notifyDeclaration(rec) {
    var listeners = Array.from(rec.declarationListeners);
    for (var i = 0; i < listeners.length; i++) listeners[i]();
  };

  SlotCore.prototype.flush = function flush() {
    this.flushScheduled = false;
    var dirty = Array.from(this.dirty);
    this.dirty.clear();
    for (var i = 0; i < dirty.length; i++) {
      var rec = dirty[i];
      var listeners = Array.from(rec.listeners);
      for (var j = 0; j < listeners.length; j++) listeners[j]();
    }
  };

  /// register(options, component) -> disposer
  ///
  /// 保留原版的加载期校验（single/keyed/list/chain 各自的身份约束、children
  /// 重复声明、store 句柄跨 scope 冲突），差异只在不做 cordis fiber 级联
  /// （卸载靠宿主调用 disposer，或 releaseEntry 递归塌陷）。
  SlotCore.prototype.register = function register(options, component) {
    var rec = this.records.get(options.name);
    if (!rec || !rec.spec) {
      throw new Error('slot "' + options.name + '" is not declared (a parent entry\'s children table must declare it)');
    }
    var spec = rec.spec;
    if (spec.kind === 'single') {
      if (rec.entries.length > 0) throw new Error('single slot "' + options.name + '" already has a registration');
    } else if (spec.kind === 'keyed') {
      if (options.key === undefined) throw new Error('keyed slot "' + options.name + '" requires options.key');
      for (var k = 0; k < rec.entries.length; k++) {
        if (rec.entries[k].options.key === options.key) {
          throw new Error('keyed slot "' + options.name + '" already has an entry for key "' + options.key + '"');
        }
      }
    } else if (spec.kind === 'list') {
      if (options.id === undefined) throw new Error('list slot "' + options.name + '" requires options.id');
      for (var l = 0; l < rec.entries.length; l++) {
        if (rec.entries[l].options.id === options.id) {
          throw new Error('list slot "' + options.name + '" already has an entry with id "' + options.id + '"');
        }
      }
    } else if (spec.kind === 'chain') {
      if (options.select === undefined) throw new Error('chain slot "' + options.name + '" requires options.select');
    }
    if (options.children) {
      for (var childKey in options.children) {
        if (!hasOwn.call(options.children, childKey)) continue;
        var childRec = this.records.get(childKey);
        if (childRec && childRec.spec) {
          throw new Error('slot "' + childKey + '" is already declared (by ' + (childRec.declaredBy || 'an unknown entry') + ')');
        }
      }
    }
    if (options.store !== undefined && typeof options.store !== 'function') {
      var pinned = this.handleScopes.get(options.store);
      if (pinned && pinned.scope !== spec.scope) {
        throw new Error('store handle mounted under "' + options.name + '" (scope "' + spec.scope +
          '") is already mounted under scope "' + pinned.scope + '" — one handle, one scope');
      }
      if (pinned) pinned.count += 1;
      else this.handleScopes.set(options.store, { scope: spec.scope, count: 1 });
    }
    var storedOptions = {};
    if (options.key !== undefined) storedOptions.key = options.key;
    if (options.id !== undefined) storedOptions.id = options.id;
    if (options.order !== undefined) storedOptions.order = options.order;
    if (options.label !== undefined) storedOptions.label = options.label;
    if (options.priority !== undefined) storedOptions.priority = options.priority;
    var entry = { component: component, options: storedOptions };
    if (options.select !== undefined) entry.select = options.select;
    if (options.inject !== undefined) entry.inject = options.inject;
    if (options.children !== undefined) entry.children = options.children;
    if (options.store !== undefined) entry.store = options.store;
    if (options.locale !== undefined) entry.locale = options.locale;
    if (options.registrant !== undefined) entry.registrant = options.registrant;

    var next = rec.entries.concat([entry]);
    if (spec.kind === 'list') {
      next.sort(function (a, b) {
        return (a.options.order === undefined ? 0 : a.options.order) -
          (b.options.order === undefined ? 0 : b.options.order);
      });
    }
    if (spec.kind === 'chain') {
      next.sort(function (a, b) {
        return (a.options.priority === undefined ? 0 : a.options.priority) -
          (b.options.priority === undefined ? 0 : b.options.priority);
      });
    }
    rec.entries = next;
    this.markDirty(options.name, rec);

    if (options.children) {
      var declarations = [];
      for (var key in options.children) {
        if (!hasOwn.call(options.children, key)) continue;
        var declared = this.record(key);
        declared.spec = options.children[key];
        declared.declaredBy = 'an entry in "' + options.name + '"' +
          (options.registrant ? ' (' + options.registrant + ')' : '');
        declared.declarationEpoch += 1;
        declarations.push([key, declared]);
      }
      for (var a = 0; a < declarations.length; a++) this.markDirty(declarations[a][0], declarations[a][1]);
      for (var b = 0; b < declarations.length; b++) this.notifyDeclaration(declarations[b][1]);
    }

    var self = this;
    return function dispose() {
      if (rec.entries.indexOf(entry) < 0) return;
      rec.entries = rec.entries.filter(function (e) { return e !== entry; });
      self.markDirty(options.name, rec);
      self.releaseEntry(entry);
    };
  };

  /// isLive(entry)：entry 是否仍在任一键的登记表里（渲染机用的失效探针）。
  SlotCore.prototype.isLive = function isLive(entry) {
    var iter = this.records.values();
    var step = iter.next();
    while (!step.done) {
      if (step.value.entries.indexOf(entry) >= 0) return true;
      step = iter.next();
    }
    return false;
  };

  /// entries(key)：登记项快照；未声明返回同一份冻结空数组（uSES 安全）。
  SlotCore.prototype.entries = function entries(key) {
    var rec = this.records.get(key);
    return rec === undefined ? NO_ENTRIES : rec.entries;
  };

  SlotCore.prototype.spec = function spec(key) {
    var rec = this.records.get(key);
    return rec === undefined ? undefined : rec.spec;
  };

  SlotCore.prototype.specDynamic = function specDynamic(key) {
    var rec = this.records.get(key);
    return rec === undefined ? undefined : rec.spec;
  };

  SlotCore.prototype.declarationEpoch = function declarationEpoch(key) {
    var rec = this.records.get(key);
    return rec === undefined ? 0 : rec.declarationEpoch;
  };

  SlotCore.prototype.subscribe = function subscribe(key, fn) {
    var rec = this.record(key);
    rec.listeners.add(fn);
    var self = this;
    return function unsubscribe() { rec.listeners.delete(fn); };
  };

  /// subscribeDeclaration：声明生命周期边界，同步通知（原版刻意不用批处理）。
  SlotCore.prototype.subscribeDeclaration = function subscribeDeclaration(key, fn) {
    var rec = this.record(key);
    rec.declarationListeners.add(fn);
    return function unsubscribe() { rec.declarationListeners.delete(fn); };
  };

  SlotCore.prototype.getVersion = function getVersion(key) {
    var rec = this.records.get(key);
    return rec === undefined ? 0 : rec.version;
  };

  SlotCore.prototype.onMutate = function onMutate(fn) {
    this.mutateListeners.add(fn);
    var self = this;
    return function unsubscribe() { self.mutateListeners.delete(fn); };
  };

  /// releaseEntry：卸载级联——释放 store 挂载，递归塌陷它声明的每个子槽。
  SlotCore.prototype.releaseEntry = function releaseEntry(entry) {
    if (entry.store !== undefined && typeof entry.store !== 'function') {
      var pinned = this.handleScopes.get(entry.store);
      if (pinned) {
        pinned.count -= 1;
        if (pinned.count === 0) this.handleScopes.delete(entry.store);
      }
    }
    if (!entry.children) return;
    for (var childKey in entry.children) {
      if (!hasOwn.call(entry.children, childKey)) continue;
      var childRec = this.records.get(childKey);
      if (!childRec) continue;
      var doomed = childRec.entries;
      childRec.spec = undefined;
      childRec.declaredBy = undefined;
      childRec.declarationEpoch += 1;
      childRec.entries = NO_ENTRIES;
      this.markDirty(childKey, childRec);
      this.notifyDeclaration(childRec);
      for (var i = 0; i < doomed.length; i++) this.releaseEntry(doomed[i]);
    }
  };

  // ---- 本 shim 早先的兼容辅助（原版没有，但已有宿主代码按这些名字读）----

  function slotName() {
    var parts = [];
    for (var i = 0; i < arguments.length; i++) {
      if (arguments[i] === undefined || arguments[i] === null || arguments[i] === '') continue;
      parts.push(String(arguments[i]));
    }
    return parts.join('.');
  }

  function defineSlotMap(map) { return map === undefined ? {} : map; }

  function isFactorySlot(slot) {
    return slot !== null && typeof slot === 'object' && slot.kind === 'factory';
  }

  function assertNever(value) {
    throw new Error('ui-slots: unexpected variant ' + String(value));
  }

  /// 标准 hook 的属性名：原版把 `hooks.<name>` 折成槽位注册项上的一个属性键
  /// （ui-session 用 `standardHookPropName('chat')` 声明「我要 standardHooks.chat」）。
  /// 原版拼法就是 `<name>Hook`，照抄以免与插件侧对不上。
  function standardHookPropName(hook) {
    return String(hook) + 'Hook';
  }

  var api = {
    SlotCore: SlotCore,
    SlotOwnershipError: SlotOwnershipError,
    StaleAuthorizationError: StaleAuthorizationError,
    resolveSlotLabel: resolveSlotLabel,
    slotName: slotName,
    defineSlotMap: defineSlotMap,
    isFactorySlot: isFactorySlot,
    assertNever: assertNever,
    standardHookPropName: standardHookPropName,
    __dshUiSlotsShim: true,
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/dsh-client-ui-slots', function (module) { module.exports = api; });
    global.__dshRegister('@deepseek-ai/dsh-client-ui-slots/client', function (module) { module.exports = api; });
  }
  global.__dshUiSlots = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
