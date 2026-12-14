// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/schema-form.js —— @deepseek-ai/dsh-client-schema-form 的实现。
//
// 原版 0.0.1-rc.1 的 lib/index.js 只有 7 个运行期导出（全部是纯函数，无 React）：
//   rehydrateSchema / validateDraft / nodeAtPath / getPath / hasPath / setPath / deletePath
// 原版靠 new Schema(serialized) 把线上的 schemastery 信封还原成活的校验器，
// 节点关系（type / dict / inner / list / meta）供设置页读结构。
//
// 实现状态：
//   | 导出 | 状态 |
//   |---|---|
//   | rehydrateSchema | 实现：自带 schemastery 最小还原（见下），不引第三方 |
//   | validateDraft | 实现：走还原节点的校验；不支持的类型一律放行（不误报） |
//   | nodeAtPath | 实现（object 走 dict、dict/array 走 inner，与原版逐行一致） |
//   | getPath / hasPath | 真实现（数组下标、缺失分支） |
//   | setPath / deletePath | 真实现（不可变、按路径克隆骨架、中间容器补空） |
//   | （原版无）createSchemaForm / SchemaForm | 本 shim 追加：通用表单渲染器，输出宿主元素树 |
//
// 关于 rehydrateSchema 的退化边界：
//   * 还原出的节点是**普通对象**（不是函数），带 type/dict/inner/list/meta/default
//     这些设置页真正读的字段；同时挂一个 __validate 供 validateDraft 用。
//   * 支持的类型：any / never / const / string / number / natural / boolean /
//     bitset / function / is / array / tuple / dict / object / union / intersect /
//     lazy / transform。transform 的 callback 在信封里是字符串，还原时用
//     new Function 求值（原版 schemastery 也是这么做的）。
//   * 校验只覆盖「类型 + required + min/max + pattern」，其它自定义 resolver 不实现 ——
//     设置页用它判「草稿是否可用」，认不出的约束一律放行而不是拦。
(function (global) {
  'use strict';

  var hasOwn = Object.prototype.hasOwnProperty;

  function isPlainObject(value) {
    if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
    var proto = Object.getPrototypeOf(value);
    return proto === Object.prototype || proto === null;
  }

  function isNullable(value) {
    return value === undefined || value === null;
  }

  // ---------------------------------------------------------------- 还原

  /// 把 schemastery 的信封（{uid, refs} 或裸节点）还原成节点图。
  ///
  /// 信封形态（原版 Schema.prototype.toJSON）：
  ///   { uid: <根 uid>, refs: { <uid>: { type, dict?, inner?, list?, meta?, ... } } }
  /// 裸节点形态：直接是节点对象。两种都吃，因为宿主可能内联。
  function rehydrateSchema(serialized) {
    if (serialized === null || typeof serialized !== 'object') {
      return makeNode({ type: 'any' }, null, undefined, null);
    }
    var refs = isPlainObject(serialized.refs) ? serialized.refs : null;
    if (refs === null) return materialize(serialized, null);
    var byUid = Object.create(null);
    var uid;
    for (uid in refs) {
      if (!hasOwn.call(refs, uid)) continue;
      byUid[uid] = refs[uid];
    }
    var rootUid = serialized.uid;
    var rootRaw = rootUid !== undefined && byUid[rootUid] !== undefined
      ? byUid[rootUid]
      : firstValue(byUid);
    return materialize(rootRaw, byUid);
  }

  function firstValue(map) {
    for (var key in map) {
      if (hasOwn.call(map, key)) return map[key];
    }
    return null;
  }

  /// 把一个原始节点（可能只是 uid 引用）物化成带关系的节点对象。
  ///
  /// 循环引用在 schemastery 里只可能经由 lazy 出现，这里用 seen 表断环：
  /// 重复出现的 uid 复用已建好的节点对象（同一个引用），而不是无限递归。
  function materialize(raw, byUid) {
    var seen = Object.create(null);
    function build(value) {
      if (value === null || value === undefined) return undefined;
      if (typeof value === 'number' || typeof value === 'string') {
        var key = String(value);
        if (byUid === null || byUid[key] === undefined) return undefined;
        if (seen[key] !== undefined) return seen[key];
        return makeNode(byUid[key], byUid, seen, key);
      }
      if (typeof value !== 'object') return undefined;
      return makeNode(value, byUid, seen, null);
    }
    return build(raw);
  }

  /// 建一个节点：复制结构字段、递归子节点、挂 __validate。
  function makeNode(raw, byUid, seen, uidKey) {
    if (raw === null || typeof raw !== 'object') raw = { type: 'any' };
    var node = { type: raw.type === undefined ? 'any' : raw.type };
    if (uidKey !== null && seen !== undefined) seen[uidKey] = node;

    function child(value) {
      if (value === null || value === undefined) return undefined;
      if (typeof value === 'number' || typeof value === 'string') {
        var key = String(value);
        if (byUid === null || byUid[key] === undefined) return undefined;
        if (seen[key] !== undefined) return seen[key];
        return makeNode(byUid[key], byUid, seen, key);
      }
      if (typeof value !== 'object') return undefined;
      return makeNode(value, byUid, seen, null);
    }

    node.meta = {};
    if (isPlainObject(raw.meta)) {
      for (var metaKey in raw.meta) {
        if (hasOwn.call(raw.meta, metaKey)) node.meta[metaKey] = raw.meta[metaKey];
      }
    }
    if (isPlainObject(raw.dict)) {
      node.dict = {};
      for (var dictKey in raw.dict) {
        if (!hasOwn.call(raw.dict, dictKey)) continue;
        var dictChild = child(raw.dict[dictKey]);
        if (dictChild !== undefined) node.dict[dictKey] = dictChild;
      }
    }
    if (raw.inner !== undefined) {
      var innerChild = child(raw.inner);
      if (innerChild !== undefined) node.inner = innerChild;
    }
    if (Array.isArray(raw.list)) {
      node.list = [];
      for (var i = 0; i < raw.list.length; i++) {
        var listChild = child(raw.list[i]);
        if (listChild !== undefined) node.list.push(listChild);
      }
    }
    if (raw.sKey !== undefined) {
      var keyChild = child(raw.sKey);
      if (keyChild !== undefined) node.sKey = keyChild;
    }
    if (isPlainObject(raw.bits)) node.bits = raw.bits;
    if (raw.constructor !== undefined) {
      node.constructor = typeof raw.constructor === 'string'
        ? lookupConstructor(raw.constructor)
        : raw.constructor;
    }
    if (raw.callback !== undefined) {
      node.callback = typeof raw.callback === 'string'
        ? compileCallback(raw.callback)
        : raw.callback;
    }
    if (raw.value !== undefined) node.value = raw.value;
    // schemastery 的默认值在 meta.default；设置页直接读 node.meta.default。
    node.default = node.meta.default;
    node.__validate = function (value) { return validateNode(node, value, []); };
    node.__isDshSchemaNode = true;
    return node;
  }

  /// 信封里的 constructor 是名字字符串（"Date" / "RegExp"）；按全局名解析。
  function lookupConstructor(name) {
    if (name === 'Date') return Date;
    if (name === 'RegExp') return RegExp;
    if (name === 'Error') return Error;
    if (name === 'ArrayBuffer') return ArrayBuffer;
    return undefined;
  }

  /// 信封里的 callback 是函数源码字符串；求值失败就退化成恒等。
  function compileCallback(source) {
    try {
      var fn = new Function('return (' + source + ')')();
      return typeof fn === 'function' ? fn : function (value) { return value; };
    } catch (error) {
      return function (value) { return value; };
    }
  }

  // ---------------------------------------------------------------- 校验

  /// 校验一个值；返回失败信息（字符串）或 undefined（通过）。
  ///
  /// 与原版 validateDraft(schema, draft) 的契约完全一致：只报「第一个失败」，
  /// 消息形如 "providers.api: expected string but got 42"。
  function validateDraft(schema, draft) {
    try {
      var failure = validateNode(schema, draft, []);
      return failure === null ? undefined : failure;
    } catch (error) {
      return error instanceof Error ? error.message : String(error);
    }
  }

  function pathLabel(path) {
    if (path.length === 0) return '';
    var text = '';
    for (var i = 0; i < path.length; i++) {
      if (typeof path[i] === 'number') text += '[' + path[i] + ']';
      else text += (text.length === 0 ? '' : '.') + path[i];
    }
    return text;
  }

  function fail(path, message) {
    var label = pathLabel(path);
    return (label.length === 0 ? '' : label + ': ') + message;
  }

  /// 递归校验：返回失败字符串或 null（通过）。
  ///
  /// 明确的「放行」原则：认不出的 type、缺失的子节点、无法求值的 transform，
  /// 都按通过处理 —— 设置页是给人用的，误拦比漏拦更糟。
  function validateNode(node, value, path) {
    if (node === null || typeof node !== 'object') return null;
    var type = node.type;
    var meta = node.meta || {};
    if (isNullable(value)) {
      if (meta.required === true) return fail(path, 'missing required value');
      return null;
    }
    switch (type) {
      case 'any':
        return null;
      case 'never':
        return fail(path, 'expected nullable but got ' + JSON.stringify(value));
      case 'const':
        return value === node.value ? null : fail(path, 'expected ' + JSON.stringify(node.value) +
          ' but got ' + JSON.stringify(value));
      case 'string':
        if (typeof value !== 'string') return fail(path, 'expected string but got ' + JSON.stringify(value));
        if (meta.min !== undefined && value.length < meta.min) {
          return fail(path, 'expected string length >= ' + meta.min + ' but got ' + value.length);
        }
        if (meta.max !== undefined && value.length > meta.max) {
          return fail(path, 'expected string length <= ' + meta.max + ' but got ' + value.length);
        }
        if (meta.pattern && typeof meta.pattern.source === 'string') {
          var flags = meta.pattern.flags === undefined ? '' : meta.pattern.flags;
          var regexp;
          try { regexp = new RegExp(meta.pattern.source, flags); } catch (error) { return null; }
          if (!regexp.test(value)) return fail(path, 'expect string to match regexp ' + regexp);
        }
        return null;
      case 'number':
      case 'natural':
        if (typeof value !== 'number' || value !== value) {
          return fail(path, 'expected number but got ' + JSON.stringify(value));
        }
        if (meta.min !== undefined && value < meta.min) {
          return fail(path, 'expected number >= ' + meta.min + ' but got ' + value);
        }
        if (meta.max !== undefined && value > meta.max) {
          return fail(path, 'expected number <= ' + meta.max + ' but got ' + value);
        }
        return null;
      case 'boolean':
        return typeof value === 'boolean' ? null : fail(path, 'expected boolean but got ' + JSON.stringify(value));
      case 'function':
        return typeof value === 'function' ? null : fail(path, 'expected function but got ' + JSON.stringify(value));
      case 'is':
        if (typeof node.constructor === 'function') {
          if (value instanceof node.constructor) return null;
          return fail(path, 'expected ' + (node.constructor.name || 'instance'));
        }
        return null;
      case 'bitset': {
        if (typeof value === 'number') return null;
        if (Array.isArray(value)) {
          var table = node.bits || {};
          for (var i = 0; i < value.length; i++) {
            if (typeof value[i] !== 'string' || !hasOwn.call(table, value[i])) {
              return fail(path, 'expected bitset key but got ' + JSON.stringify(value[i]));
            }
          }
          return null;
        }
        return fail(path, 'expected number or array but got ' + JSON.stringify(value));
      }
      case 'array': {
        if (!Array.isArray(value)) return fail(path, 'expected array but got ' + JSON.stringify(value));
        if (meta.min !== undefined && value.length < meta.min) {
          return fail(path, 'expected array length >= ' + meta.min + ' but got ' + value.length);
        }
        if (meta.max !== undefined && value.length > meta.max) {
          return fail(path, 'expected array length <= ' + meta.max + ' but got ' + value.length);
        }
        if (node.inner === undefined) return null;
        for (var ai = 0; ai < value.length; ai++) {
          var itemFailure = validateNode(node.inner, value[ai], path.concat([ai]));
          if (itemFailure !== null) return itemFailure;
        }
        return null;
      }
      case 'tuple': {
        if (!Array.isArray(value)) return fail(path, 'expected array but got ' + JSON.stringify(value));
        var tupleList = node.list || [];
        for (var ti = 0; ti < tupleList.length; ti++) {
          var tupleFailure = validateNode(tupleList[ti], value[ti], path.concat([ti]));
          if (tupleFailure !== null) return tupleFailure;
        }
        return null;
      }
      case 'dict': {
        if (!isPlainObject(value)) return fail(path, 'expected object but got ' + JSON.stringify(value));
        if (node.inner === undefined) return null;
        for (var dictEntry in value) {
          if (!hasOwn.call(value, dictEntry)) continue;
          var dictFailure = validateNode(node.inner, value[dictEntry], path.concat([dictEntry]));
          if (dictFailure !== null) return dictFailure;
        }
        return null;
      }
      case 'object': {
        if (!isPlainObject(value)) return fail(path, 'expected object but got ' + JSON.stringify(value));
        var schemaDict = node.dict || {};
        for (var field in schemaDict) {
          if (!hasOwn.call(schemaDict, field)) continue;
          var fieldFailure = validateNode(schemaDict[field], value[field], path.concat([field]));
          if (fieldFailure !== null) return fieldFailure;
        }
        return null;
      }
      case 'union': {
        var unionList = node.list || [];
        if (unionList.length === 0) return null;
        for (var ui = 0; ui < unionList.length; ui++) {
          if (validateNode(unionList[ui], value, path) === null) return null;
        }
        return fail(path, 'expected union but got ' + JSON.stringify(value));
      }
      case 'intersect': {
        var intersectList = node.list || [];
        for (var ii = 0; ii < intersectList.length; ii++) {
          var intersectFailure = validateNode(intersectList[ii], value, path);
          if (intersectFailure !== null) return intersectFailure;
        }
        return null;
      }
      case 'lazy': {
        if (node.inner === undefined && typeof node.builder === 'function') {
          try { node.inner = rehydrateSchema(node.builder()); } catch (error) { return null; }
        }
        if (node.inner === undefined) return null;
        return validateNode(node.inner, value, path);
      }
      case 'transform':
        // 变换后的值域由 callback 决定，本层不追（原版靠 resolver 主动抛错）。
        return null;
      default:
        return null;
    }
  }

  // ---------------------------------------------------------------- 路径

  /// 解析路径上的节点：object 按 dict、dict/array 按 inner，其余段落不可解析。
  function nodeAtPath(root, path) {
    var node = root;
    if (path === undefined || path === null) return node;
    for (var i = 0; i < path.length; i++) {
      if (node === undefined || node === null) return undefined;
      var key = path[i];
      if (node.type === 'object') node = node.dict === undefined ? undefined : node.dict[key];
      else if (node.type === 'dict' || node.type === 'array') node = node.inner;
      else return undefined;
    }
    return node;
  }

  /// 按路径读值（数组下标按数字处理；缺失分支返回 undefined）。
  function getPath(value, path) {
    var current = value;
    if (path === undefined || path === null) return current;
    for (var i = 0; i < path.length; i++) {
      if (Array.isArray(current)) {
        current = current[Number(path[i])];
        continue;
      }
      if (typeof current !== 'object' || current === null) return undefined;
      current = current[path[i]];
    }
    return current;
  }

  /// 草稿是否显式带了这一段（「有覆盖」的判据，与值本身无关）。
  function hasPath(value, path) {
    if (path === undefined || path === null) return value !== undefined;
    if (path.length === 0) return value !== undefined;
    var parent = getPath(value, path.slice(0, path.length - 1));
    var key = path[path.length - 1];
    if (Array.isArray(parent)) return Number(key) < parent.length;
    if (typeof parent !== 'object' || parent === null) return false;
    return key in parent;
  }

  function cloneContainer(container, key) {
    if (Array.isArray(container)) return container.slice();
    if (typeof container === 'object' && container !== null) {
      var copy = {};
      for (var name in container) {
        if (hasOwn.call(container, name)) copy[name] = container[name];
      }
      return copy;
    }
    return /^[0-9]+$/.test(String(key)) ? [] : {};
  }

  /// 只克隆到叶子的父级（浅克隆骨架），其余分支保持引用不变。
  function cloneSpine(root, path) {
    var result = cloneContainer(root, path[0]);
    var target = result;
    for (var i = 0; i < path.length - 1; i++) {
      var key = path[i];
      var source = Array.isArray(target) ? target[Number(key)] : target[key];
      var child = cloneContainer(source, path[i + 1]);
      if (Array.isArray(target)) target[Number(key)] = child;
      else target[key] = child;
      target = child;
    }
    return { result: result, parent: target, leaf: path[path.length - 1] };
  }

  /// 不可变写：沿路径克隆骨架，缺失的中间容器补出来。
  function setPath(root, path, value) {
    if (path === undefined || path === null || path.length === 0) {
      throw new Error('schema-form: setPath needs a non-empty path');
    }
    var spine = cloneSpine(root, path);
    if (Array.isArray(spine.parent)) spine.parent[Number(spine.leaf)] = value;
    else spine.parent[spine.leaf] = value;
    return spine.result;
  }

  /// 不可变删：路径不存在时原样返回 root（「重置到继承层」的语义）。
  function deletePath(root, path) {
    if (path === undefined || path === null || path.length === 0) {
      throw new Error('schema-form: deletePath needs a non-empty path');
    }
    if (!hasPath(root, path)) return root;
    var spine = cloneSpine(root, path);
    if (Array.isArray(spine.parent)) spine.parent.splice(Number(spine.leaf), 1);
    else delete spine.parent[spine.leaf];
    return spine.result;
  }

  // ------------------------------------------------- 追加：SchemaForm 渲染器

  /// 按还原出的 schema 节点树产出一棵**宿主元素树**（jsx(...) 的产物）。
  ///
  /// 原版这个包不含组件（设置页手写布局）；这里给一个通用表单渲染器，方便
  /// 宿主在没有专门 UI 时把任意 schema 渲染成可提交的表单。字段类型到控件：
  ///   string -> input[type=text]（role=datetime 时 type=datetime-local）
  ///   number/natural -> input[type=number]（role=slider 时 type=range）
  ///   boolean -> input[type=checkbox]
  ///   union(const...) -> select（选项来自 const 分支）
  ///   bitset -> select[multiple]
  ///   object/dict/array -> fieldset 递归
  /// 明确不做的交互：校验态、脏标记、提交 —— 只产出结构与初值。
  function createSchemaForm(options) {
    var opts = options || {};
    var runtime = opts.require || (typeof global.__dshRequire === 'function' ? global.__dshRequire : null);
    var jsxRuntime = opts.jsx;
    if (jsxRuntime === undefined && runtime !== null) {
      try { jsxRuntime = runtime('react/jsx-runtime'); } catch (error) { jsxRuntime = undefined; }
    }
    function withChildren(props, children) {
      var out = {};
      if (props !== null && props !== undefined) {
        for (var name in props) {
          if (hasOwn.call(props, name)) out[name] = props[name];
        }
      }
      if (children !== undefined) out.children = children;
      return out;
    }
    function h(type, props, children) {
      if (jsxRuntime !== undefined) return jsxRuntime.jsx(type, withChildren(props, children));
      return { type: type, props: withChildren(props, children),
        children: children === undefined ? [] : [].concat(children) };
    }
    function field(label, control, hint) {
      return h('label', { className: 'dsh-schema-field' }, [
        h('span', { className: 'dsh-schema-label' }, label),
        control,
        hint === undefined ? null : h('span', { className: 'dsh-schema-hint' }, hint),
      ]);
    }
    function dictEntries(value) {
      if (value === null || typeof value !== 'object' || Array.isArray(value)) return [];
      var out = [];
      for (var name in value) {
        if (hasOwn.call(value, name)) out.push({ key: name, value: value[name] });
      }
      return out;
    }
    function asArray(value) { return Array.isArray(value) ? value : []; }
    function unionConstants(node) {
      var list = node.list || [];
      var out = [];
      for (var i = 0; i < list.length; i++) {
        if (list[i] !== null && list[i] !== undefined && list[i].type === 'const') out.push(list[i].value);
      }
      return out;
    }
    function renderObjectChildren(node, path, value) {
      var dict = node.dict || {};
      var rows = [];
      for (var name in dict) {
        if (!hasOwn.call(dict, name)) continue;
        var childNode = dict[name];
        var childValue = value !== null && typeof value === 'object' ? value[name] : undefined;
        rows.push(renderNode(childNode, path.concat([name]), childValue, name));
      }
      return rows;
    }
    /// 渲染一个节点：容器产出 fieldset，标量产出 <label> 包住的控件。
    /// label 由父级传入字段名（无则用 meta.description / 点分路径）。
    function renderNode(node, path, value, label) {
      if (node === null || typeof node !== 'object') return null;
      var meta = node.meta || {};
      var key = path.join('.');
      var title = label === undefined ? (meta.description || key) : label;
      var readOnly = opts.readOnly === true;
      switch (node.type) {
        case 'object':
          return h('fieldset', { className: 'dsh-schema-object', 'data-path': key }, [
            h('legend', null, title),
            renderObjectChildren(node, path, value),
          ]);
        case 'dict':
          return h('fieldset', { className: 'dsh-schema-dict', 'data-path': key }, [
            h('legend', null, title),
            h('div', { className: 'dsh-schema-dict-entries' },
              dictEntries(value).map(function (entry) {
                return renderNode(node.inner, path.concat([entry.key]), entry.value, entry.key);
              })),
          ]);
        case 'array':
          return h('fieldset', { className: 'dsh-schema-array', 'data-path': key }, [
            h('legend', null, title),
            h('div', { className: 'dsh-schema-array-items' },
              asArray(value).map(function (item, index) {
                return renderNode(node.inner, path.concat([index]), item, '#' + index);
              })),
          ]);
        case 'union': {
          var constants = unionConstants(node);
          if (constants.length > 0) {
            return field(title, h('select', {
              className: 'dsh-schema-select',
              name: key,
              disabled: readOnly || meta.disabled === true,
              defaultValue: value === undefined ? undefined : String(value),
            }, constants.map(function (choice) {
              return h('option', { value: String(choice) }, String(choice));
            })));
          }
          return h('fieldset', { className: 'dsh-schema-union', 'data-path': key }, [
            h('legend', null, title),
            h('span', { className: 'dsh-schema-union-branches' },
              'one of ' + (node.list || []).map(function (branch) { return branch.type; }).join(' | ')),
          ]);
        }
        case 'boolean':
          return field(title, h('input', {
            type: 'checkbox',
            name: key,
            disabled: readOnly || meta.disabled === true,
            defaultChecked: value === true,
          }));
        case 'number':
        case 'natural':
          return field(title, h('input', {
            type: meta.role === 'slider' ? 'range' : 'number',
            className: 'dsh-schema-input',
            name: key,
            disabled: readOnly || meta.disabled === true,
            min: meta.min,
            max: meta.max,
            step: meta.step,
            defaultValue: value === undefined ? meta.default : value,
          }));
        case 'bitset':
          return field(title, h('select', {
            className: 'dsh-schema-select',
            name: key,
            multiple: true,
            disabled: readOnly || meta.disabled === true,
            defaultValue: value === undefined ? [] : value,
          }, Object.keys(node.bits || {}).map(function (bitName) {
            return h('option', { value: bitName }, bitName);
          })));
        case 'const':
          return field(title, h('span', {
            className: 'dsh-schema-const',
            'data-value': String(node.value),
          }, String(node.value)));
        case 'string':
        default: {
          var inputType = meta.role === 'datetime' ? 'datetime-local' : 'text';
          return field(title, h('input', {
            type: inputType,
            className: 'dsh-schema-input',
            name: key,
            disabled: readOnly || meta.disabled === true,
            placeholder: meta.description,
            defaultValue: value === undefined ? meta.default : value,
          }));
        }
      }
    }

    /// 渲染：schema 可以是信封或已还原的节点。
    function render(schema, value) {
      var node = schema !== null && typeof schema === 'object' && schema.__isDshSchemaNode === true
        ? schema
        : rehydrateSchema(schema);
      return renderNode(node, [], value, opts.label);
    }

    return { render: render, rehydrateSchema: rehydrateSchema };
  }

  /// SchemaForm 组件：props = { schema, value, onChange, readOnly, label }。
  ///
  /// 组件形式与 createSchemaForm 共用同一条渲染路径；onChange 在这里不接线
  /// （宿主持有交互状态），保证**纯函数式**渲染、可重复调用。
  function SchemaForm(props) {
    var p = props || {};
    var form = createSchemaForm({
      readOnly: p.readOnly,
      label: p.label,
      require: p.require,
      jsx: p.jsx,
    });
    var tree = form.render(p.schema, p.value);
    if (p.onChange === undefined) return tree;
    var runtime = p.require || (typeof global.__dshRequire === 'function' ? global.__dshRequire : null);
    if (runtime === null) return tree;
    var jsxRuntime;
    try { jsxRuntime = runtime('react/jsx-runtime'); } catch (error) { return tree; }
    return jsxRuntime.jsx('div', { className: 'dsh-schema-form', 'data-schema-form': true, children: tree });
  }

  var api = {
    rehydrateSchema: rehydrateSchema,
    validateDraft: validateDraft,
    nodeAtPath: nodeAtPath,
    getPath: getPath,
    hasPath: hasPath,
    setPath: setPath,
    deletePath: deletePath,
    createSchemaForm: createSchemaForm,
    SchemaForm: SchemaForm,
  };

  if (typeof global.__dshRegister === 'function') {
    global.__dshRegister('@deepseek-ai/dsh-client-schema-form', function (module) { module.exports = api; });
    global.__dshRegister('@deepseek-ai/dsh-client-schema-form/client', function (module) { module.exports = api; });
  }
  global.__dshSchemaForm = api;
  if (typeof module === 'object' && module !== null && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
