// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/cordis.js —— @deepseek-ai/cordis 的最小运行期替身。
//
// 原版插件 `import type { Context } from '@deepseek-ai/cordis'` 是纯类型，
// 但少数插件在运行期也用 Service 基类与 inject 声明。这里只补「能让插件的
// apply 跑起来」的那部分：
//   * Context：一个持有服务表的对象（effect/on/plugin/get/set/provide/inject）；
//   * Service：带 ctx 引用的基类（原版 Service 的构造签名是 (ctx, config)）；
//   * Schema：空实现（原版用于配置校验，宿主没有配置系统）；
//   * inject 辅助：把依赖声明原样挂到插件对象上（本宿主不排依赖顺序）。
// 明确不做：fiber/scope 拓扑重排、Loader 生命周期、热替换、服务替换通知。
(function (global) {
  'use strict';

  /// 最小 Context：服务表 + 注册/订阅/副作用三个入口。
  function Context(services) {
    this.__dshServices = services || {};
    this.__dshDisposers = [];
  }

  /// ctx.get(name)：按服务名取；缺失返回 undefined（原版的「可选服务」语义）。
  Context.prototype.get = function (name) { return this.__dshServices[name]; };
  /// ctx.set(name, value)：直接写服务表（不做 cordis 的 provide/dispose 拓扑）。
  Context.prototype.set = function (name, value) { this.__dshServices[name] = value; return value; };
  /// ctx.provide(name, value?)：只登记，不通知消费者。
  Context.prototype.provide = function (name, value) { if (value !== undefined) this.__dshServices[name] = value; };
  /// ctx.effect(fn)：立即执行，登记 disposer。
  Context.prototype.effect = function (fn) {
    var disposer = typeof fn === 'function' ? fn() : undefined;
    if (typeof disposer === 'function') this.__dshDisposers.push(disposer);
    return disposer;
  };
  /// ctx.on(event, fn)：事件订阅（宿主层按需接线；这里只登记）。
  Context.prototype.on = function (event, handler) {
    if (this.__dshEvents === undefined) this.__dshEvents = {};
    if (this.__dshEvents[event] === undefined) this.__dshEvents[event] = [];
    this.__dshEvents[event].push(handler);
    return function () {};
  };
  /// ctx.plugin(mod)：立即应用一个子插件（不做 fiber 隔离）。
  Context.prototype.plugin = function (mod) {
    var apply = mod !== null && mod !== undefined ? mod.apply : undefined;
    if (typeof apply === 'function') return apply(this);
    return undefined;
  };
  /// ctx.inject(deps, fn)：立即以本 ctx 调用 fn。
  Context.prototype.inject = function (deps, fn) {
    if (typeof deps === 'function') { fn = deps; deps = []; }
    if (typeof fn !== 'function') return undefined;
    return fn(this, deps);
  };

  /// 服务基类：原版 cordis 的 Service 构造签名是 Service(ctx, name, config)。
  ///
  /// 实测三种调用形态（本目录下载的原版 bundle 逐个 grep 得到）：
  ///   * super(ctx, "conversation")        —— ui-conversation 的 ConversationService；
  ///   * super(ctx, "slots")               —— runtime 的 SlotsService；
  ///   * super(ctx, config)                —— 少数插件直接传配置对象。
  /// 所以第二个参数是字符串就当作服务名，否则当作 config；同时都保留。
  function Service(ctx, name, config) {
    this.ctx = ctx;
    if (typeof name === 'string') {
      this.name = name;
      this.config = config === undefined ? {} : config;
    } else {
      this.name = undefined;
      this.config = name === undefined ? {} : name;
    }
  }
  /// dispose：原版由 cordis 的 fiber 驱动；这里只置位，供插件的 disposed 判断读。
  Service.prototype.dispose = function dispose() { this.disposed = true; };

  /// Schema：原版用 schemastery 定义配置；宿主无配置系统，保留链式 API 空实现。
  function Schema() {}
  Schema.prototype.required = function () { return this; };
  Schema.prototype.default = function () { return this; };
  Schema.prototype.description = function () { return this; };

  /// inject：把依赖声明挂到插件定义上（本宿主不排依赖顺序）。
  function inject(deps, fn) {
    if (typeof deps === 'function') { fn = deps; deps = []; }
    return { inject: deps, apply: fn };
  }

  var api = {
    Context: Context,
    Service: Service,
    Schema: Schema,
    inject: inject,
    version: '0.0.0-dsh-qjs',
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/cordis', function (module) { module.exports = api; });
  }
  global.__dshCordis = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
