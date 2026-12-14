// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-primitives/index.js —— ui-primitives 两个 shim 的聚合入口。
//
// 这一层存在的理由：原版 69 个插件里几乎每个都 require
// '@deepseek-ai/dsh-client-ui-primitives'（或 '/client'），要拿到同一组导出。
// 两个 shim 由不同人维护：
//   * controls.js —— 基础控件（Button/Pill/Tag/Switch/Checkbox/Input/Menu/Modal/…）
//   * blocks.js   —— 内容块 / 图标 / 代码块 / 设置表单
// 谁先到就谁注册；聚合入口负责：
//   1) 把两边的导出合成一份 namespace（同名以 controls 为准，因为 blocks 里的
//      Pill/Tag/StateDot/Tooltip/MarkdownText 只是替身）；
//   2) 调 bindControls 把真控件交给 blocks 的替身位；
//   3) 以主入口名注册，并把 '/client' 等子路径一并指过来。
//
// 与 loader.js 的约定一致：模块名剥掉结尾 '.js' 与 '/client' 后相等即命中，
// 所以这里不用重复注册 '/client' —— 但显式注册也不冲突。
(function (global) {
  'use strict';

  function requireShim(name) {
    if (typeof global.__dshRequire === 'function') return global.__dshRequire(name);
    if (typeof require === 'function') return require(name);
    throw new Error('ui-primitives index: no module system is available');
  }

  var PACKAGE = '@deepseek-ai/dsh-client-ui-primitives';

  /// 尽量安全地拿一个兄弟 shim：还没装出来时返回空对象而不是抛错。
  function tryRequire(name) {
    try {
      return requireShim(name);
    } catch (error) {
      return {};
    }
  }

  var controls = tryRequire(PACKAGE + '/controls');
  if (controls === undefined || controls === null || Object.keys(controls).length === 0) {
    // 基础控件那一半可能还没落地：退回到 blocks 自带的替身。
    controls = {};
  }
  var blocks = tryRequire(PACKAGE + '/blocks');

  // 合成 namespace：blocks 先铺底，controls 覆盖同名导出（真控件优先）。
  var api = {};
  var key;
  for (key in blocks) if (Object.prototype.hasOwnProperty.call(blocks, key)) api[key] = blocks[key];
  for (key in controls) if (Object.prototype.hasOwnProperty.call(controls, key)) api[key] = controls[key];

  // 真控件回灌给 blocks：TerminalBlock 的 Pill/StateDot、代码卡片的 Tooltip、
  // WebBlock/DetailDocument 的 MarkdownText 都走这条线。
  if (typeof blocks.bindControls === 'function') {
    blocks.bindControls(controls);
    // 覆盖后重新导出，保证 api.Pill 与实际渲染用的是同一个函数。
    for (key in controls) if (Object.prototype.hasOwnProperty.call(controls, key)) api[key] = controls[key];
  }

  api.__controlsLoaded = Object.keys(controls).length > 0;
  api.__blocksLoaded = Object.keys(blocks).length > 0;
  api.bindControls = blocks.bindControls;

  // 主入口与它的子路径。blocks.js 里也注册了主入口作兜底，注册表后写覆盖，
  // 所以聚合入口加载后一定以合并后的 namespace 为准。
  var SUBPATHS = ['', '/client', '/index', '/markdown', '/icons', '/settings-form'];
  if (typeof global.__dshRegister === 'function') {
    for (var i = 0; i < SUBPATHS.length; i++) {
      global.__dshRegister(PACKAGE + SUBPATHS[i], function (module) { module.exports = api; });
    }
  }
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
