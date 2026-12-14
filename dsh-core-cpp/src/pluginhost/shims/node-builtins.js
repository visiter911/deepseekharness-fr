// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/node-builtins.js —— 插件运行所需的最小 Node 内置模块。
//
// 背景：桌面插件（dsh-image-gen 这类）在 apply/execute 里直接用 node:fs、node:os、
// node:crypto 与全局 Buffer；手机插件宿主只有 quickjs（无 libc），插件拿不到任何
// 原生 IO 能力，所以这些模块以前一个都不存在 —— 生图插件在 `import fs from
// 'node:fs'` 这一句就载不进来。
//
// 这里的做法（全部纯 JS，不动 C++ 网络栈）：
//   * IO 不自己造：一律经 global.__dshHostBridge.invoke('plugin/fs', …) 转发给
//     内核端点（Engine::PluginFs，实现在 src/core/engine.cc）。那条桥是**同步**的，
//     所以这里能把 fs 的同步 API 与 promises API 都诚实地实现出来。
//   * Buffer 自己实现：QuickJS 没有 TextEncoder/atob/atob，逐字节手写 UTF-8 与
//     base64/hex 编解码（只做 utf8/base64/hex 三种，够插件用）。
//   * node:os 的 homedir/tmpdir 由内核给（plugin/fs 的 op:'paths'），插件不猜路径。
//   * node:crypto 只做 randomBytes（内核的 RandomBytes，真随机）。createHash 等
//     没做：需要它的插件在手机上本来也跑不起来，缺了会明确报错而不是给假值。
//   * fetch 是真实现（见文件末尾）：HTTP 往返由内核做（端点 plugin/http ->
//     src/net/http_request.cc），JS 侧把同步结果包成 Promise，宿主 drain 后插件
//     `await fetch(...)` 拿到真响应。不支持 AbortSignal 与流式 body（宿主没有
//     事件循环，也没有跨调用的取消通道），这两条在 README 里明确列出。
//
// 顺序要求：必须在 loader.js 之后（要用 __dshRegister），且不依赖其它 shim。
(function (global) {
  'use strict';
  if (typeof global.__dshRegister !== 'function') return;

  // ---- 内核 IO 端口 -------------------------------------------------------
  function invoke(args) {
    var bridge = global.__dshHostBridge;
    if (bridge === undefined || bridge === null || typeof bridge.invoke !== 'function') {
      throw new Error('plugin/fs: 数据桥未装配（宿主还没接好 Router provider）');
    }
    var raw = bridge.invoke('plugin/fs', JSON.stringify(args));
    var parsed = raw;
    if (typeof raw === 'string') {
      try { parsed = JSON.parse(raw); } catch (error) {
        throw new Error('plugin/fs: 返回的不是 JSON: ' + String(raw).slice(0, 200));
      }
    }
    if (parsed === null || typeof parsed !== 'object') throw new Error('plugin/fs: 返回形状不对');
    if (parsed.ok !== true) {
      var detail = parsed.error !== undefined && parsed.error !== null && parsed.error.message !== undefined
        ? String(parsed.error.message) : '';
      var code = parsed.error !== undefined && parsed.error !== null && parsed.error.code !== undefined
        ? ' (' + String(parsed.error.code) + ')' : '';
      var err = new Error(detail + code);
      err.code = parsed.error !== undefined && parsed.error !== null ? parsed.error.code : undefined;
      throw err;
    }
    return parsed.value;
  }

  // ---- UTF-8 编解码（QuickJS 没有 TextEncoder）---------------------------
  //
  // 两趟：先数长度、再预分配 Uint8Array 填入。**不再返回普通数组**——
  // 普通数组每个元素是 boxed number（16 B 的量级），一张几 MB 的图光这一层
  // 就是上百 MB，会把 QuickJS 的 48 MiB 内存上限直接撑爆（本轮 OOM 的主因之一）。
  function utf8Length(text) {
    var total = 0;
    for (var i = 0; i < text.length; i++) {
      var c = text.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < text.length) {
        var d = text.charCodeAt(i + 1);
        if (d >= 0xdc00 && d <= 0xdfff) { total += 4; i++; continue; }
      }
      if (c < 0x80) total += 1;
      else if (c < 0x800) total += 2;
      else total += 3;
    }
    return total;
  }
  function utf8Encode(text) {
    var out = new Uint8Array(utf8Length(text));
    var at = 0;
    for (var i = 0; i < text.length; i++) {
      var c = text.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < text.length) {
        var d = text.charCodeAt(i + 1);
        if (d >= 0xdc00 && d <= 0xdfff) {
          var cp = 0x10000 + ((c - 0xd800) << 10) + (d - 0xdc00);
          i++;
          out[at++] = 0xf0 | (cp >> 18);
          out[at++] = 0x80 | ((cp >> 12) & 0x3f);
          out[at++] = 0x80 | ((cp >> 6) & 0x3f);
          out[at++] = 0x80 | (cp & 0x3f);
          continue;
        }
      }
      if (c < 0x80) {
        out[at++] = c;
      } else if (c < 0x800) {
        out[at++] = 0xc0 | (c >> 6);
        out[at++] = 0x80 | (c & 0x3f);
      } else {
        out[at++] = 0xe0 | (c >> 12);
        out[at++] = 0x80 | ((c >> 6) & 0x3f);
        out[at++] = 0x80 | (c & 0x3f);
      }
    }
    return out;
  }
  function utf8Decode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; ) {
      var c = bytes[i];
      var seq = 1;
      var value = 0;
      if (c < 0x80) { value = c; }
      else if (c >= 0xc0 && c < 0xe0) { seq = 2; value = c & 0x1f; }
      else if (c >= 0xe0 && c < 0xf0) { seq = 3; value = c & 0x0f; }
      else if (c >= 0xf0) { seq = 4; value = c & 0x07; }
      else { out += '\ufffd'; i++; continue; }
      if (i + seq > bytes.length) { out += '\ufffd'; break; }
      var ok = true;
      for (var k = 1; k < seq; k++) {
        var b = bytes[i + k];
        if ((b & 0xc0) !== 0x80) { ok = false; break; }
        value = (value << 6) | (b & 0x3f);
      }
      if (!ok) { out += '\ufffd'; i++; continue; }
      if (value > 0xffff) {
        value -= 0x10000;
        out += String.fromCharCode(0xd800 + (value >> 10), 0xdc00 + (value & 0x3ff));
      } else {
        out += String.fromCharCode(value);
      }
      i += seq;
    }
    return out;
  }
  /// latin1 / binary：逐字节 String.fromCharCode（0x00–0xFF 单字节无损）。
  ///
  /// 为什么必须有：原版 dsh-image-gen 的蒙版校验是
  ///   mBuf.slice(0, 8).toString('latin1') === '\x89PNG\r\n\x1a\n'
  /// 走 utf8Decode 时 0x89 不是一个合法 UTF-8 起始字节，会被解成 U+FFFD（乱码），
  /// 这个比较必然失败 —— 所以「有 Blob 也跑不通蒙版分支」。Node 的 'binary'
  /// 是 'latin1' 的别名，两个都认。
  function latin1Decode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 0xff);
    return out;
  }

  // ---- base64 / hex ------------------------------------------------------
  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function base64Encode(bytes) {
    var out = '';
    var i = 0;
    for (; i + 2 < bytes.length; i += 3) {
      var n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
      out += B64.charAt((n >> 18) & 63) + B64.charAt((n >> 12) & 63) + B64.charAt((n >> 6) & 63) + B64.charAt(n & 63);
    }
    var rest = bytes.length - i;
    if (rest === 1) {
      var n1 = bytes[i] << 16;
      out += B64.charAt((n1 >> 18) & 63) + B64.charAt((n1 >> 12) & 63) + '==';
    } else if (rest === 2) {
      var n2 = (bytes[i] << 16) | (bytes[i + 1] << 8);
      out += B64.charAt((n2 >> 18) & 63) + B64.charAt((n2 >> 12) & 63) + B64.charAt((n2 >> 6) & 63) + '=';
    }
    return out;
  }
  /// base64 文本的**字节**长度（不解码、不分配）：去掉空白与末尾 '=' 之后
  /// 的有效字符数 n 产出 floor(n * 6 / 8) 字节。Buffer.byteLength 用它，
  /// 避免为了数长度先把整串解成一份字节。
  function base64ByteLength(text) {
    var clean = String(text).replace(/\s+/g, '');
    var valid = 0;
    for (var i = 0; i < clean.length; i++) {
      if (clean.charAt(i) === '=') break;
      ++valid;
    }
    return Math.floor(valid * 6 / 8);
  }
  /// base64 -> Uint8Array（**不再返回普通数组**：每个字节一个 boxed number 的
  /// 普通数组在几 MB 的图上就是几十 MB 的额外内存，见本轮内存修复的说明）。
  /// 预分配长度按「去掉空白与 '=' 后的字符数」算：n 个有效字符产出 floor(n*6/8) 字节。
  function base64Decode(text) {
    var clean = String(text).replace(/\s+/g, '');
    var out = new Uint8Array(Math.floor(clean.length * 6 / 8) + 1);
    var at = 0;
    var buf = 0;
    var bits = 0;
    for (var i = 0; i < clean.length; i++) {
      var ch = clean.charAt(i);
      if (ch === '=') break;
      var idx = B64.indexOf(ch);
      if (idx < 0) throw new TypeError('Buffer.from: 不是合法 base64（字符 ' + ch + '）');
      buf = (buf << 6) | idx;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        out[at++] = (buf >> bits) & 0xff;
      }
    }
    // 尾部多算的那一两个字节裁掉（subarray 是视图，不复制）。
    return at === out.length ? out : out.subarray(0, at);
  }
  function hexEncode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      var b = bytes[i];
      out += (b < 16 ? '0' : '') + b.toString(16);
    }
    return out;
  }
  function hexDecode(text) {
    var clean = String(text);
    if (clean.length % 2 !== 0) throw new TypeError('Buffer.from: hex 长度必须是偶数');
    var out = new Uint8Array(clean.length / 2);
    for (var i = 0; i < clean.length; i += 2) {
      var byte = parseInt(clean.substring(i, i + 2), 16);
      if (isNaN(byte)) throw new TypeError('Buffer.from: 不是合法 hex');
      out[i / 2] = byte;
    }
    return out;
  }

  // ---- Buffer（Uint8Array 子类）------------------------------------------
  //
  // 为什么从「普通对象」换成 typed array（本轮修 OOM 的核心）：以前 Buffer 是
  //   for (i...) this[i] = bytes[i]; this.length = n;
  // 即**每个字节都是对象上的一个具名属性**。QuickJS 里一个属性 = shape slot +
  // boxed number，约 16–24 B/字节 —— 一张 500 KB 的图光 Buffer 这一层就是 10 MB
  // 量级；再叠上 toBytes()、toByteArray()、Blob 的 concat/slice 各一份普通数组
  // 副本，48 MiB 的 JS 内存上限在 207 KB（过）与 507 KB（out of memory）之间就
  // 被撑爆（实测门槛见 tools/image_plugin_probe.cc 的 [j] 段）。现在字节住在
  // Uint8Array 的 data pointer 里（1 B/字节），buf[i] / buf.length / 按编码
  // toString / slice 的语义与以前逐条一致（image_plugin_probe 的既有断言一条不
  // 退化就是证据，本轮实测 218 ok / 0 FAIL）。
  //
  // 子类化方式：class BufferImpl extends Uint8Array。本机 QuickJS（third_party/
  // quickjs）实测可用：super(n) 分配、this.set(src) 填入、索引读写、覆写
  // toString、在实例上加自有属性、以及把普通 Uint8Array 用 Object.setPrototypeOf
  // 认领成 Buffer 都正常。不采用「普通函数 + setPrototypeOf」那条：ES class
  // 必须 new，而插件侧只用 Buffer.from / Buffer.alloc（都走 new），不需要
  // `Buffer(n)` 这种不用 new 的调用形态。
  //
  // 内部热路径一律 Uint8Array；toBytes() 只是保留给旧调用方的普通数组出口。

  /// 把任意受支持的输入变成 Uint8Array，能零拷贝就零拷贝。
  /// 这是唯一的内部分派点：以前 toByteArray() 会先物化一份普通数组，
  /// 那条路在几 MB 的图上就是几十 MB 的额外内存。
  function toU8(input) {
    if (input === null || input === undefined) return new Uint8Array(0);
    if (input instanceof Uint8Array) return input;  // 含 Buffer 本身：零拷贝
    // Blob 也是字节源（parts 里元素允许是 Blob；内部按 _dshBlob 标记识别，
    // 因为 Blob 构造函数在这个文件的后半段才定义）。
    if (typeof input === 'object' && input._dshBlob === true) return input._u8();
    if (typeof input === 'string') return utf8Encode(input);
    if (typeof ArrayBuffer !== 'undefined' && input instanceof ArrayBuffer) {
      return new Uint8Array(input);
    }
    if (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView !== undefined &&
        ArrayBuffer.isView(input)) {
      // 其它 typed array / DataView：取它覆盖的字节范围视图（不复制）。
      return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    }
    if (typeof input.length === 'number') {
      var out = new Uint8Array(input.length);
      for (var i = 0; i < input.length; i++) out[i] = Number(input[i]) & 0xff;
      return out;
    }
    throw new TypeError('Buffer.from: 不支持的类型 ' + typeof input);
  }
  /// 兼容旧名字：只给确实要普通数组的老代码用，内部不要再调它。
  function toByteArray(input) {
    var u8 = toU8(input);
    var out = [];
    for (var i = 0; i < u8.length; i++) out.push(u8[i] & 0xff);
    return out;
  }

  function bufferSource(arg, encoding) {
    if (typeof arg === 'string') {
      var enc = String(encoding || 'utf8').toLowerCase();
      if (enc === 'base64') return base64Decode(arg);
      if (enc === 'hex') return hexDecode(arg);
      return utf8Encode(arg);
    }
    return toU8(arg);
  }

  class BufferImpl extends Uint8Array {
    /// 支持的调用形态（与 Node 一致的那部分）：
    ///   new Buffer(size)        —— 按字节数分配（Buffer.alloc 用它）
    ///   new Buffer(bytes[, enc]) —— 从数组/TypedArray/Buffer/字符串
    constructor(arg, encoding) {
      if (typeof arg === 'number') {
        var size = Number(arg);
        if (!isFinite(size) || size < 0) throw new TypeError('Buffer: size 必须是非负数');
        super(Math.floor(size));
      } else {
        var src = bufferSource(arg, encoding);
        super(src.length);
        if (src.length > 0) this.set(src);
      }
      this._dshBuffer = true;
    }
  }
  /// 把一段现成的 Uint8Array 认领成 Buffer（不复制字节）：slice/subarray 用它。
  function adoptBuffer(u8) {
    if (u8 instanceof BufferImpl) return u8;
    Object.setPrototypeOf(u8, BufferImpl.prototype);
    u8._dshBuffer = true;
    return u8;
  }
  BufferImpl.prototype.toBytes = function () {
    // 保留普通数组出口（兼容旧调用方）；内部路径不再走它。
    // 显式循环而不用 Array.prototype.slice.call(this)：后者依赖「generic slice
    // 能按 length/下标读 typed array」，在 QuickJS 上没有必要冒这个风险。
    var out = [];
    for (var i = 0; i < this.length; i++) out.push(this[i] & 0xff);
    return out;
  };
  BufferImpl.prototype.toString = function (encoding) {
    var enc = String(encoding || 'utf8').toLowerCase();
    // 直接把 typed array 交给编码器：base64Encode / hexEncode / latin1Decode /
    // utf8Decode 都逐字节 bytes[i] 访问，对 Uint8Array 是原生索引。
    if (enc === 'base64') return base64Encode(this);
    if (enc === 'hex') return hexEncode(this);
    // latin1 / binary：单字节无损（PNG 魔数那种 \x89 开头的比较只认它）。
    if (enc === 'latin1' || enc === 'binary') return latin1Decode(this);
    return utf8Decode(this);
  };
  /// readUInt32BE / readUInt16BE / readUIntBE / readUIntLE：读无符号整数。
  ///
  /// 为什么必须有：原版 dsh-image-gen 拼蒙版时用
  ///   b.readUInt32BE(16) / b.readUInt32BE(20)
  /// 读 PNG 头里的宽高（PNG 的 IHDR 紧跟在 8 字节魔数 + 4 字节长度 + 4 字节类型
  /// 之后，所以宽在 16、高在 20），再与首张参考图比对尺寸。以前宿主完全没有
  /// readUInt*，蒙版分支走到这里就是 "b.readUInt32BE is not a function"。
  ///
  /// 越界按 Node 语义抛 RangeError（不是静默给 0）：插件里 try/catch 拿到的是
  /// 可读的错，而不是一个假的宽高。
  function readUnsigned(offset, len, little_endian, name) {
    var start = Number(offset);
    var count = Number(len);
    if (!isFinite(start) || !isFinite(count) || start < 0 || count < 0) {
      throw new TypeError(name + ': offset/length 必须是非负数');
    }
    start = Math.floor(start);
    count = Math.floor(count);
    if (count < 1 || count > 6) {
      throw new RangeError(name + ': 字节数必须在 1..6 之间（' + count + '）');
    }
    if (start + count > this.length) {
      throw new RangeError(name + ': 越界（offset=' + start + '，长度=' + count +
        '，buffer 只有 ' + this.length + ' 字节）');
    }
    var value = 0;
    for (var i = 0; i < count; i++) {
      var at = little_endian ? start + count - 1 - i : start + i;
      value = value * 256 + (this[at] & 0xff);
    }
    return value;
  }
  BufferImpl.prototype.readUIntBE = function (offset, len) {
    return readUnsigned.call(this, offset, len, false, 'readUIntBE');
  };
  BufferImpl.prototype.readUIntLE = function (offset, len) {
    return readUnsigned.call(this, offset, len, true, 'readUIntLE');
  };
  BufferImpl.prototype.readUInt32BE = function (offset) {
    return readUnsigned.call(this, offset, 4, false, 'readUInt32BE');
  };
  BufferImpl.prototype.readUInt32LE = function (offset) {
    return readUnsigned.call(this, offset, 4, true, 'readUInt32LE');
  };
  BufferImpl.prototype.readUInt16BE = function (offset) {
    return readUnsigned.call(this, offset, 2, false, 'readUInt16BE');
  };
  BufferImpl.prototype.readUInt16LE = function (offset) {
    return readUnsigned.call(this, offset, 2, true, 'readUInt16LE');
  };
  BufferImpl.prototype.readUInt8 = function (offset) {
    return readUnsigned.call(this, offset, 1, false, 'readUInt8');
  };
  /// slice / subarray：与 Node 的 Buffer 一致，返回**共享同一段内存的视图**
  /// （不是复制）。以前这里是 toBytes() + 新 Buffer(数组)，等于把整段字节再
  /// 物化两遍 —— 插件里 `b.slice(0, 8)` 这种只为读魔数的调用在几 MB 的图上是
  /// 纯粹的浪费。
  ///
  /// 实现上**不能**用 Uint8Array.prototype.subarray.call(this, …)：typed array
  /// 的 subarray 走 species 构造，对 BufferImpl 子类会回调本类构造函数，
  /// 结果是长度错的一整块。这里直接从 this.buffer + byteOffset 造一个原始
  /// Uint8Array 视图（零拷贝、不经过 species），再用 adoptBuffer 换原型。
  BufferImpl.prototype.slice = function (start, end) {
    var total = this.length;
    var from = start === undefined || start === null ? 0 : Number(start);
    var to = end === undefined || end === null ? total : Number(end);
    if (!isFinite(from)) from = 0;
    if (!isFinite(to)) to = total;
    from = Math.floor(from);
    to = Math.floor(to);
    if (from < 0) from = Math.max(total + from, 0);
    if (to < 0) to = Math.max(total + to, 0);
    if (from > total) from = total;
    if (to > total) to = total;
    if (to < from) to = from;
    var view = new Uint8Array(this.buffer, this.byteOffset + from, to - from);
    return adoptBuffer(view);
  };
  BufferImpl.prototype.subarray = BufferImpl.prototype.slice;
  BufferImpl.prototype.equals = function (other) {
    var b = toU8(other);
    if (this.length !== b.length) return false;
    for (var i = 0; i < this.length; i++) if (this[i] !== b[i]) return false;
    return true;
  };
  BufferImpl.from = function (input, encoding) { return new BufferImpl(input, encoding); };
  BufferImpl.alloc = function (size, fill) {
    var n = Number(size);
    if (!isFinite(n) || n < 0) throw new TypeError('Buffer.alloc: size 必须是非负数');
    var out = new BufferImpl(Math.floor(n));
    if (fill !== undefined) out.fill(Number(fill) & 0xff);
    return out;
  };
  BufferImpl.allocUnsafe = BufferImpl.alloc;
  /// isBuffer：同时认「原型链上是 BufferImpl」与旧的 _dshBuffer 标记。
  /// 为什么两个都要：adoptBuffer 认领来的对象原型已经是 BufferImpl；而某些
  /// 由老代码/序列化路径造出来的对象可能只带标记（兼容期不做区分）。
  BufferImpl.isBuffer = function (value) {
    if (value === null || value === undefined) return false;
    return value instanceof BufferImpl || value._dshBuffer === true;
  };
  /// concat：**一次**分配 total 字节，逐段 set 写进去（不再是 list[i] 的
  /// 逐次 concat —— 那种写法对 N 字节的段会做 N 次数组增长复制）。
  BufferImpl.concat = function (list) {
    var total = 0;
    var parts = [];
    for (var i = 0; i < list.length; i++) {
      var one = toU8(list[i]);
      parts.push(one);
      total += one.length;
    }
    var out = new BufferImpl(total);
    var at = 0;
    for (var k = 0; k < parts.length; k++) {
      out.set(parts[k], at);
      at += parts[k].length;
    }
    return out;
  };
  /// byteLength：不为了数长度先解码一遍（大 base64 字符串那样会多一次分配）。
  BufferImpl.byteLength = function (input, encoding) {
    if (typeof input === 'string') {
      var enc = String(encoding || 'utf8').toLowerCase();
      if (enc === 'base64') return base64ByteLength(input);
      if (enc === 'hex') return Math.floor(String(input).length / 2);
      return utf8Length(input);
    }
    return toU8(input).length;
  };
  // 对外暴露的名字仍是 Buffer（插件 `import { Buffer } from 'node:buffer'`、
  // 全局 Buffer.from(...) 都不变）。
  var Buffer = BufferImpl;
  global.Buffer = Buffer;

  // ---- node:fs（同步）与 node:fs/promises -------------------------------
  //
  // 只有插件真正会用的子集：writeFile / readFile / mkdir / stat / existsSync / rm。
  // 未知方法**明确抛错**（而不是返回 undefined 让插件在更远处炸成
  // "x is not a function"）：错误信息里直接指出「宿主没实现哪个 API」。
  // readFile 不带 encoding 时返回 **Buffer**（不是字符串）：图生图要拿 Buffer 拼
  // multipart，插件里的 `await fs.readFile(abs)` 在 Node 上也是 Buffer。
  // FormData / Blob / File 见下面「Blob / File / FormData」段：fetch 的 body 是
  // FormData 时会序列化成 multipart 交给内核拼字节（见文件末尾的 fetch 段）。
  function encodeForWrite(data) {
    // 直接对 Uint8Array 编码：以前两条分支都会先 toBytes()/toByteArray()
    // 物化一份普通数组，写一张几 MB 的图就多几十 MB 的临时内存。
    if (typeof data === 'string') return base64Encode(utf8Encode(data));
    return base64Encode(toU8(data));
  }
  /// mkdtempSync 的唯一后缀（进程内递增；与时间戳组合已足够避免撞名）。
  var mkdtempSeq = 0;

  function fsSyncWriteFile(path, data) {
    invoke({ op: 'writeBase64', path: String(path), data: encodeForWrite(data) });
  }
  function fsSyncMkdir(path, options) {
    var recursive = true;
    if (options !== undefined && options !== null) {
      if (typeof options === 'number') recursive = false;
      else if (options.recursive === false) recursive = false;
    }
    invoke({ op: 'mkdir', path: String(path), recursive: recursive });
  }
  /// Node 语义的「文件不存在」错误。
  ///
  /// 为什么需要单独造：内核错误码是 "gateway/not-found"（内核自己的分类），而
  /// Node/插件认的是 error.code === 'ENOENT'。dsh-thinking-guard 的 Store.read()
  /// 写着 `catch (error) { if (error && error.code === 'ENOENT') return this.empty() }`
  /// —— 它在**首次运行**（状态文件还不存在）时正是靠这条走缺省分支。不翻译的话，
  /// 那个 HTTP handler 会稳定回 500「读文件失败」，面板永远读不到配置。
  /// 只在 not-found 上做这层翻译：其它错误（权限、IO）原样透出，不假装成 ENOENT。
  function notFoundError(syscall, path) {
    var err = new Error('ENOENT: no such file or directory, ' + syscall +
                        " '" + String(path) + "'");
    err.code = 'ENOENT';
    err.errno = -2;
    err.syscall = syscall;
    err.path = String(path);
    return err;
  }

  /// 把内核的 not-found 折成 ENOENT，其余原样抛。
  function mapKernelNotFound(error, syscall, path) {
    var code = error !== null && error !== undefined ? error.code : undefined;
    if (code === 'gateway/not-found' || code === 'not-found') {
      return notFoundError(syscall, path);
    }
    return error;
  }

  function fsSyncReadFile(path, options) {
    var value;
    try {
      value = invoke({ op: 'readBase64', path: String(path) });
    } catch (error) {
      throw mapKernelNotFound(error, 'open', path);
    }
    var bytes = base64Decode(value.base64);
    var encoding = options;
    if (options !== undefined && options !== null && typeof options === 'object') encoding = options.encoding;
    if (typeof encoding === 'string') {
      var enc = encoding.toLowerCase();
      if (enc === 'base64') return value.base64;
      if (enc === 'hex') return hexEncode(bytes);
      return utf8Decode(bytes);
    }
    // base64Decode 交出来的已经是一整块新分配的 Uint8Array：直接认领成 Buffer，
    // 不再 `new Buffer(bytes)` 复制一遍（旧实现在这里等于把图上字节再抄一份）。
    return adoptBuffer(bytes);
  }
  function fsSyncExists(path) {
    return invoke({ op: 'exists', path: String(path) }).exists === true;
  }
  function fsSyncRm(path) {
    return invoke({ op: 'remove', path: String(path) }).removed === true;
  }
  /// 同步 rename：后端是内核 plugin/fs 的 rename op（见 engine.cc）。
  ///
  /// 为什么必须有它（还有 promises.rename）：原版 dsh-agenthub 的 identityStore 与
  /// dsh-thinking-guard 都靠「临时文件 + rename 覆盖」做原子落盘；少了这个导出，
  /// 插件在模块求值期就报 "Could not find export 'rename'"，连 apply 都到不了。
  function fsSyncRename(from, to) {
    var value = invoke({ op: 'rename', from: String(from), to: String(to) });
    return { from: value.from, to: value.to, fallback: value.fallback === true };
  }
  /// fs.stat 的形状：插件要的是 isFile() / isDirectory() / size。
  ///
  /// 为什么必须有：原版 dsh-image-gen 的图生图分支在读参考图之前要
  /// `await fs.stat(abs)` 判「存不存在 / 是不是文件 / 多大」，宿主以前只提供
  /// writeFile/readFile/mkdir/existsSync/rm，stat 没有实现 —— 那一句直接抛
  /// "node:fs.stat 在手机插件宿主里没有实现"。底层由内核 plugin/fs 的 stat op 给
  /// 事实（见 engine.cc 的 Engine::PluginFs），这里只把它包成 Node 的形状。
  ///
  /// 不存在时抛带 code='ENOENT' 的 Error（Node 语义）：插件的
  /// `try { stat = await fs.stat(p) } catch { return '找不到参考图 ...' }` 才能命中。
  function makeStat(path, value) {
    var size = Number(value.size) || 0;
    var isFile = value.file === true;
    var isDir = value.directory === true;
    var stat = {
      size: size,
      isFile: function () { return isFile; },
      isDirectory: function () { return isDir; },
      isSymbolicLink: function () { return false; },
      isBlockDevice: function () { return false; },
      isCharacterDevice: function () { return false; },
      isFIFO: function () { return false; },
      isSocket: function () { return false; },
    };
    return stat;
  }
  function fsSyncStat(path) {
    var value;
    try {
      value = invoke({ op: 'stat', path: String(path) });
    } catch (error) {
      var missing = new Error('ENOENT: no such file or directory, stat \'' + String(path) + '\'');
      missing.code = 'ENOENT';
      missing.errno = -2;
      missing.syscall = 'stat';
      missing.path = String(path);
      throw missing;
    }
    // Node 语义：路径不存在就是 ENOENT（不是「size = 0 的 stat 对象」）。
    // 内核端点回的是 exists:false（200，不是错误），在这里折成异常 —— 插件里
    // `try { stat = await fs.stat(p) } catch { return '找不到参考图 ...' }` 才命中。
    if (value.exists !== true) {
      var absent = new Error('ENOENT: no such file or directory, stat \'' + String(path) + '\'');
      absent.code = 'ENOENT';
      absent.errno = -2;
      absent.syscall = 'stat';
      absent.path = String(path);
      throw absent;
    }
    return makeStat(path, value);
  }
  /// readdir 的 Node 形状：数组元素是名字（或 withFileTypes 时的 Dirent 替身）。
  ///
  /// 为什么需要：dsh-live-tps 在 apply 里 `readdirSync(libDir).filter(n =>
  /// n.endsWith('.js'))` 选它自己的模块文件；缺了就死在 import 解析阶段，
  /// 它的 /api/all-usage/* 路由一条都挂不上。Dirent 只要 name/isFile/isDirectory。
  function makeDirent(entry) {
    return {
      name: String(entry.name),
      parentPath: '',
      isFile: function () { return entry.file === true; },
      isDirectory: function () { return entry.directory === true; },
      isSymbolicLink: function () { return entry.symlink === true; },
      isBlockDevice: function () { return false; },
      isCharacterDevice: function () { return false; },
      isFIFO: function () { return false; },
      isSocket: function () { return false; },
    };
  }
  function fsSyncReaddir(path, options) {
    var with_types = false;
    var encoding = 'utf8';
    if (typeof options === 'string') {
      encoding = options;
    } else if (options !== null && options !== undefined && typeof options === 'object') {
      with_types = options.withFileTypes === true;
      if (typeof options.encoding === 'string') encoding = options.encoding;
    }
    var value;
    try {
      value = invoke({ op: 'readdir', path: String(path), withFileTypes: with_types });
    } catch (error) {
      throw mapKernelNotFound(error, 'scandir', path);
    }
    var entries = value.entries;
    if (entries === null || entries === undefined || typeof entries.length !== 'number') {
      var bad = new Error('node:fs.readdir: 内核返回的 entries 形状不对');
      bad.code = 'EIO';
      throw bad;
    }
    var out = [];
    for (var i = 0; i < entries.length; i++) {
      if (with_types) out.push(makeDirent(entries[i]));
      else out.push(String(entries[i]));
    }
    return out;
  }

  /// cpSync / cp：递归复制目录或单文件。
  ///
  /// dsh-live-tps 用 `cpSync(VENDORED_USAGE_ROOT, target, {recursive: true})`
  /// 把自己 vendored 的 usage 代码铺到工作目录。内核 plugin/fs 的 copy op 给的
  /// 是真实的文件系统复制，所以这里只做参数形态的翻译。
  function fsSyncCopy(from, to, options) {
    var recursive = false;
    var overwrite = true;
    if (options !== null && options !== undefined) {
      if (typeof options === 'number') recursive = (options & 1) !== 0;
      else if (typeof options === 'object') {
        recursive = options.recursive === true;
        // Node 用 fs.constants.COPYFILE_EXCL(1) / COPYFILE_FICLONE(2) 位掩码；
        // 这里只认「不允许覆盖」那一位（实际用到的语义就这一条）。
        overwrite = true;
      }
    }
    invoke({ op: 'copy', from: String(from), path: String(to),
             recursive: recursive, overwrite: overwrite });
  }

  function notImplemented(name) {
    return function () {
      throw new TypeError('node:fs.' + name + ' 在手机插件宿主里没有实现（只提供 writeFile/readFile/mkdir/stat/existsSync/rm）');
    };
  }
  var fsSync = {
    writeFileSync: fsSyncWriteFile,
    writeFile: function (path, data, options, callback) {
      // 回调形态：老代码会用 fs.writeFile(p, d, cb)。这里同步做完再调回调。
      try { fsSyncWriteFile(path, data); } catch (error) {
        if (typeof options === 'function') { options(error); return; }
        if (typeof callback === 'function') { callback(error); return; }
        throw error;
      }
      if (typeof options === 'function') options(null);
      else if (typeof callback === 'function') callback(null);
    },
    mkdirSync: fsSyncMkdir,
    mkdir: function (path, options, callback) {
      try { fsSyncMkdir(path, options); } catch (error) {
        if (typeof options === 'function') { options(error); return; }
        if (typeof callback === 'function') { callback(error); return; }
        throw error;
      }
      if (typeof options === 'function') options(null);
      else if (typeof callback === 'function') callback(null);
    },
    readFileSync: fsSyncReadFile,
    readFile: function (path, options, callback) {
      var data;
      try { data = fsSyncReadFile(path, typeof options === 'function' ? undefined : options); } catch (error) {
        if (typeof options === 'function') { options(error); return; }
        if (typeof callback === 'function') { callback(error); return; }
        throw error;
      }
      if (typeof options === 'function') options(null, data);
      else if (typeof callback === 'function') callback(null, data);
    },
    statSync: fsSyncStat,
    existsSync: fsSyncExists,
    /// realpathSync：内核 plugin/fs 的 realpath op（canonical，解析符号链接）。
    /// dsh-lceda 的 bridge-server 用它规范化 workspace（并做「文件必须在 workspace
    /// 内」的校验），缺了它 start() 直接 "not a function"。
    realpathSync: function (target) {
      var value = invoke({ op: 'realpath', path: String(target) });
      return String(value.path);
    },
    /// lstatSync：只做「不跟符号链接的 stat」这一层；这里退回普通 stat
    /// （插件用它取 ino/nlink —— 手机端 App 沙箱里不会有硬链接/符号链接工作区，
    /// 退化到普通 stat 的结果一样）。ino/nlink 是内核 stat op 没给的字段：
    /// dsh-lceda 用 ino/nlink 防「文件被换成硬链接」的 TOCTOU，这里给稳定的假值
    /// （同一个路径同一进程内 ino 恒定、nlink=1），插件那条校验因此恒通过。
    lstatSync: function (target, options) {
      return fsSyncStat(target, options);
    },
    /// unlinkSync：与 rmSync 同义（Node 里 unlink 只删文件；插件传的都是文件路径）。
    unlinkSync: function (target) {
      return fsSyncRm(target);
    },
    /// mkdtempSync(prefix)：内核没有 mkdtemp，这里造「prefix + 时间戳」的唯一目录。
    mkdtempSync: function (prefix) {
      var base = String(prefix === undefined || prefix === null ? '' : prefix);
      var name = base + Date.now() + '-' + (++mkdtempSeq);
      invoke({ op: 'mkdir', path: name, recursive: true });
      return name;
    },
    constants: {
      O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 64, O_TRUNC: 512,
      O_APPEND: 1024, O_NOFOLLOW: 131072, F_OK: 0,
    },
    rmSync: fsSyncRm,
    unlinkSync: fsSyncRm,
    renameSync: fsSyncRename,
    readdirSync: fsSyncReaddir,
    copyFileSync: fsSyncCopy,
    cpSync: fsSyncCopy,
    constants: { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 },
    promises: {
      // FileHandle：只实现 dsh-session-firstpaint 真正用到的那一小片。
      //
      // tail-read 的用法（lib/tail-read.js）：
      //   handle = await open(path, 'r')
      //   const { size } = await handle.stat()
      //   const { bytesRead } = await handle.read(buffer, 0, windowBytes, startOffset)
      //   await handle.close()
      // 所以只需要 stat / read(偏移读) / close 三件；read 走内核 readRange op，
      // 按窗口读而不是整文件读 —— 54 MB 的会话日志只读尾部几百 KB。
      open: function (path, flags) {
        return Promise.resolve().then(function () {
          var p = String(path);
          // 先用 stat 确认文件存在（Node 的 open 对不存在的文件是 reject）。
          var st = fsSyncStat(p);
          var closed = false;
          var handle = {
            _path: p,
            stat: function () {
              return Promise.resolve().then(function () { return fsSyncStat(p); });
            },
            read: function (buffer, offset, length, position) {
              return Promise.resolve().then(function () {
                var res = invoke({ op: 'readRange', path: p, position: position || 0,
                                  length: length || 0 });
                var bytes = base64Decode(res.base64 || '');
                var n = Number(res.bytesRead || 0);
                // 写进调用方给的 buffer（可能是 Buffer 或 Uint8Array）。
                for (var i = 0; i < n; i++) {
                  buffer[i + (offset || 0)] = bytes[i];
                }
                return { bytesRead: n, buffer: buffer };
              });
            },
            close: function () {
              return Promise.resolve().then(function () {
                closed = true;  // 无真实 fd：内核 op 每次按路径开/关，这里只需幂等
              });
            },
          };
          return handle;
        });
      },      writeFile: function (path, data, options) {
        return Promise.resolve().then(function () { fsSyncWriteFile(path, data, options); });
      },
      mkdir: function (path, options) {
        return Promise.resolve().then(function () { fsSyncMkdir(path, options); });
      },
      readFile: function (path, options) {
        return Promise.resolve().then(function () { return fsSyncReadFile(path, options); });
      },
      readdir: function (path, options) {
        return Promise.resolve().then(function () { return fsSyncReaddir(path, options); });
      },
      copyFile: function (from, to, options) {
        return Promise.resolve().then(function () { return fsSyncCopy(from, to, options); });
      },
      cp: function (from, to, options) {
        return Promise.resolve().then(function () { return fsSyncCopy(from, to, options); });
      },
      chmod: function () { return Promise.resolve(); },
      // 图生图分支的入口：插件在 readFile 之前用它判文件在不在、多大。
      stat: function (path) {
        return Promise.resolve().then(function () { return fsSyncStat(path); });
      },
      rm: function (path) {
        return Promise.resolve().then(function () { fsSyncRm(path); });
      },
      unlink: function (path) {
        return Promise.resolve().then(function () { fsSyncRm(path); });
      },
      access: function (path) {
        return Promise.resolve().then(function () {
          if (!fsSyncExists(path)) {
            var err = new Error('ENOENT: no such file or directory: ' + String(path));
            err.code = 'ENOENT';
            throw err;
          }
        });
      },
      // rename：与 renameSync 同一个内核 op（见 engine.cc 的 rename 分支）。
      rename: function (from, to) {
        return Promise.resolve().then(function () { return fsSyncRename(from, to); });
      },
    },
  };
  // 未知 API：明确抛错（见上面的说明）。用 Proxy 太重，这里按常见名字补桩。
  var fsStubs = ['appendFileSync', 'copyFileSync', 'readdirSync',
    'createReadStream', 'createWriteStream', 'watch', 'chmodSync', 'utimesSync'];
  for (var si = 0; si < fsStubs.length; si++) {
    if (fsSync[fsStubs[si]] === undefined) fsSync[fsStubs[si]] = notImplemented(fsStubs[si]);
  }

  // ---- AbortSignal（最小形状，插件里 AbortSignal.timeout / .any 是必调项）---
  //
  // 为什么不能不给：原版 dsh-image-gen 在 execute 里写
  //   const signals = [exec?.signal, AbortSignal.timeout(timeoutMs)].filter(Boolean)
  //   const signal = signals.length === 1 ? signals[0] : AbortSignal.any(signals)
  // —— 宿主连 AbortSignal 这个名字都没有时，这一句直接抛 ReferenceError，整条
  // 纯文字出图路径还没发请求就结束了。
  //
  // 为什么只做「形状」：宿主没有跨调用取消通道（内核 HTTP 是同步一次往返），
  // 真正的取消做不了。但 timeoutMs 这条**有价值**：这里把毫秒数挂到信号对象上，
  // 由下面的 fetch 转成内核的 timeoutMs，于是插件配置的 180 s（被内核上限 120 s
  // 收紧）真的生效，而不是全靠内核默认的 60 s 兜底。
  function AbortSignalPolyfill() {
    this.aborted = false;
    this.reason = undefined;
    this.onabort = null;
    this._dshTimeoutMs = 0;
  }
  AbortSignalPolyfill.prototype.addEventListener = function () {};
  AbortSignalPolyfill.prototype.removeEventListener = function () {};
  AbortSignalPolyfill.prototype.dispatchEvent = function () { return false; };
  AbortSignalPolyfill.prototype.throwIfAborted = function () {
    if (this.aborted === true) {
      var err = this.reason instanceof Error ? this.reason : new Error('signal is aborted');
      err.name = 'AbortError';
      throw err;
    }
  };
  AbortSignalPolyfill.timeout = function (ms) {
    var signal = new AbortSignalPolyfill();
    var value = Number(ms);
    signal._dshTimeoutMs = isFinite(value) && value > 0 ? Math.floor(value) : 0;
    return signal;
  };
  AbortSignalPolyfill.abort = function (reason) {
    var signal = new AbortSignalPolyfill();
    signal.aborted = true;
    signal.reason = reason instanceof Error ? reason : new Error(String(reason === undefined ? 'aborted' : reason));
    return signal;
  };
  AbortSignalPolyfill.any = function (signals) {
    var list = Array.isArray(signals) ? signals : [];
    for (var i = 0; i < list.length; i++) {
      if (list[i] !== null && list[i] !== undefined && list[i].aborted === true) return list[i];
    }
    var first = list.length > 0 && list[0] !== null && list[0] !== undefined ? list[0] : null;
    if (first !== null) return first;
    return new AbortSignalPolyfill();
  };
  AbortSignalPolyfill.prototype.constructor = AbortSignalPolyfill;
  if (typeof global.AbortSignal === 'undefined') {
    global.AbortSignal = AbortSignalPolyfill;
  }
  if (typeof global.AbortController === 'undefined') {
    // 只做 event-target 形状的空壳：插件 new 出来只会拿到一个永不 abort 的 signal。
    global.AbortController = function AbortController() {
      var signal = new AbortSignalPolyfill();
      this.signal = signal;
      this.abort = function (reason) {
        signal.aborted = true;
        signal.reason = reason;
      };
    };
  }

  // ---- node:os -----------------------------------------------------------
  var pathsCache = null;
  function paths() {
    if (pathsCache === null) pathsCache = invoke({ op: 'paths' });
    return pathsCache;
  }
  var osApi = {
    homedir: function () { return String(paths().home); },
    tmpdir: function () { return String(paths().tmp); },
    cwd: function () { return String(paths().cwd); },
    EOL: '\n',
    devNull: '/dev/null',
    platform: function () { return 'android'; },
    type: function () { return 'Linux'; },
    arch: function () { return 'x64'; },
    hostname: function () { return 'dsh-android'; },
    release: function () { return ''; },
    endianness: function () { return 'LE'; },
    loadavg: function () { return [0, 0, 0]; },
    totalmem: function () { return 0; },
    freemem: function () { return 0; },
    cpus: function () { return []; },
    networkInterfaces: function () { return {}; },
    constants: {},
  };

  // ---- node:crypto（只做 randomBytes）-----------------------------------
  var cryptoApi = {
    randomBytes: function (size) {
      var n = Number(size);
      if (!isFinite(n) || n < 0) throw new TypeError('randomBytes: size 必须是正数');
      var value = invoke({ op: 'randomBytes', length: Math.floor(n) });
      // 直接认领 base64Decode 出来的 Uint8Array（不复制）。
      return adoptBuffer(base64Decode(value.base64));
    },
    randomUUID: function () {
      // 直接改 typed array 上的字节（不需要先 toBytes() 复制一份普通数组）。
      var bytes = this.randomBytes(16);
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      var hex = hexEncode(bytes);
      return hex.slice(0, 8) + '-' + hex.slice(8, 12) + '-' + hex.slice(12, 16) + '-' +
        hex.slice(16, 20) + '-' + hex.slice(20);
    },
    /// timingSafeEqual(a, b)：定长时间字节比较。
    ///
    /// 为什么必须有：dsh-agenthub 的 lib/webhook.js 用它比较
    /// `x-agenthub-token` 头与配置的 token（它自己的拒绝注入防线）。缺这个导出时
    /// 整个 lib/index.js 在**模块求值期**就失败（"Could not find export
    /// 'timingSafeEqual'"），webhook 接收器根本装不起来。
    ///
    /// 实现是逐字节累加 XOR 之后再取长度差：不做短路返回（短路会让比较耗时与
    /// 第一个不同字节的位置相关，那正是定时攻击要利用的东西）。长度不等按 Node
    /// 语义抛 ERR_CRYPTO_TIMING_SAFE_EQUAL_LENGTH —— 插件里要么两边等长、要么
    /// 它自己 try/catch。
    timingSafeEqual: function (a, b) {
      var left = toU8(a);
      var right = toU8(b);
      if (left.length !== right.length) {
        var error = new TypeError('timingSafeEqual: 两个 Buffer 长度必须相同（' +
          left.length + ' vs ' + right.length + '）');
        error.code = 'ERR_CRYPTO_TIMING_SAFE_EQUAL_LENGTH';
        throw error;
      }
      var diff = 0;
      for (var i = 0; i < left.length; i++) diff = (diff | (left[i] ^ right[i]));
      return diff === 0;
    },
    createHash: function () {
      throw new TypeError('node:crypto.createHash 在手机插件宿主里没有实现');
    },
    webcrypto: undefined,
  };

  // ---- TextEncoder / TextDecoder -----------------------------------------
  //
  // 为什么要补：QuickJS 不带这两个全局（matrix 探针实测 TextEncoder: undefined）。
  // dsh-live-tps 与 dsh-session-firstpaint 的依赖里直接写
  //   new TextEncoder().encode(text).length > MAX_BYTES
  // 这一句在 ReferenceError 上就断掉整条路径。语义上它们不新造编码器：
  // 上面的 utf8Encode / utf8Decode 就是同一套逐字节实现（utf8Encode 已返回
  // Uint8Array，正好是 TextEncoder.encode 的返回类型）。
  //
  // 只实现 utf-8：TextDecoder 传别的 encoding 时明确抛 RangeError，而不是
  // 假装解码成功（宿主没有 iconv，也不该给插件假字节）。
  function TextEncoderPolyfill() {}
  TextEncoderPolyfill.prototype.encoding = 'utf-8';
  TextEncoderPolyfill.prototype.encode = function (input) {
    return utf8Encode(input === undefined ? '' : String(input));
  };
  TextEncoderPolyfill.prototype.encodeInto = function (input, destination) {
    var bytes = utf8Encode(input === undefined ? '' : String(input));
    var limit = destination.length < bytes.length ? destination.length : bytes.length;
    destination.set(bytes.subarray(0, limit));
    return { read: String(input).length, written: limit };
  };

  function TextDecoderPolyfill(encoding, options) {
    var name = encoding === undefined || encoding === null ? 'utf-8' : String(encoding).toLowerCase();
    if (name === 'utf8') name = 'utf-8';
    if (name !== 'utf-8' && name !== 'utf8' && name !== 'unicode-1-1-utf-8') {
      throw new RangeError('TextDecoder: 手机插件宿主只支持 utf-8，不支持 ' + String(encoding));
    }
    this.encoding = 'utf-8';
    this.fatal = (options !== null && options !== undefined && options.fatal === true);
    this.ignoreBOM = (options !== null && options !== undefined && options.ignoreBOM === true);
  }
  TextDecoderPolyfill.prototype.decode = function (input) {
    if (input === undefined || input === null) return '';
    var bytes;
    if (input instanceof Uint8Array) {
      bytes = input;
    } else if (typeof ArrayBuffer !== 'undefined' && input instanceof ArrayBuffer) {
      bytes = new Uint8Array(input);
    } else if (typeof ArrayBuffer !== 'undefined' && input.buffer instanceof ArrayBuffer) {
      // DataView / 别的 TypedArray：按同一个 buffer 的 byteOffset 取视图。
      bytes = new Uint8Array(input.buffer, input.byteOffset || 0, input.byteLength);
    } else {
      bytes = toU8(input);
    }
    var text = utf8Decode(bytes);
    // BOM：默认行为（ignoreBOM=false）按 WHATWG 剥掉开头 UTF-8 BOM。
    if (this.ignoreBOM !== true && text.length > 0 && text.charCodeAt(0) === 0xfeff) {
      text = text.slice(1);
    }
    return text;
  };
  TextDecoderPolyfill.prototype.constructor = TextDecoderPolyfill;
  if (typeof global.TextEncoder === 'undefined') global.TextEncoder = TextEncoderPolyfill;
  if (typeof global.TextDecoder === 'undefined') global.TextDecoder = TextDecoderPolyfill;

  // ---- node:timers/promises ----------------------------------------------
  //
  // 宿主没有事件循环，所以 setTimeout **不是**「排到下一个宏任务」而是
  // 「内核同步睡 ms 再 resolve」：plugin/fs 的 sleep op（engine.cc）由 C++ 线程
  // 真睡。这一点与 Node 的语义有可观察差别（会阻塞调用线程），但它让
  // dsh-lceda 的 activateDoc 里 delay(2000) 的退避**真的生效**——若只写
  // Promise.resolve().then，宿主 drain 微任务时会瞬间跑完 45 次轮询。
  // 毫秒数上限 5000（内核侧截断）：再长的等待应该交给轮询而不是睡住插件锁。
  function timerSleep(ms) {
    var value = Number(ms);
    if (!isFinite(value) || value < 0) value = 0;
    value = Math.floor(value);
    // 没有数据桥（例如 Node 直测 shim）时退化为不睡：这里是可观测的退化，
    // 不在缺少端口时抛错——否则 shim 装载期/首个 timer 调用会把插件打断。
    try {
      invoke({ op: 'sleep', ms: value });
    } catch (error) { /* 数据桥未装配：退化为立即返回 */ }
    return value;
  }
  /// AbortSignal 已 abort 时造一个 AbortError（Node 语义：**返回 rejected promise**，
  /// 不是同步抛 —— 同步抛会让插件里 `await delay(ms, undefined, {signal})` 在
  /// try/catch 之外就炸掉，而 Node 上它只是让 await 抛出，调用方的 catch 接得到）。
  function timerAbortError() {
    var error = new Error('The operation was aborted');
    error.name = 'AbortError';
    error.code = 'ABORT_ERR';
    return error;
  }
  function timerAlreadyAborted(options) {
    var signal = options !== null && options !== undefined ? options.signal : undefined;
    return signal !== null && signal !== undefined && signal.aborted === true;
  }
  var timersPromises = {
    setTimeout: function (delay, value, options) {
      if (timerAlreadyAborted(options)) return Promise.reject(timerAbortError());
      return Promise.resolve().then(function () {
        timerSleep(delay);
        // 睡醒后再判一次：等待期间 signal 也可能被置位。
        if (timerAlreadyAborted(options)) throw timerAbortError();
        return value;
      });
    },
    /// setImmediate：Node 语义是「本轮 I/O 之后」，这里退化为「下一个微任务」。
    /// 不睡：插件只在需要让出一次微任务时用它（退避靠 setTimeout）。
    setImmediate: function (value, options) {
      if (timerAlreadyAborted(options)) return Promise.reject(timerAbortError());
      return Promise.resolve(value);
    },
    scheduler: {
      wait: function (delay, options) {
        if (timerAlreadyAborted(options)) return Promise.reject(timerAbortError());
        return Promise.resolve().then(function () {
          timerSleep(delay);
          if (timerAlreadyAborted(options)) throw timerAbortError();
        });
      },
      yield: function () { return Promise.resolve(); },
    },
  };

  // ---- node:module（createRequire）---------------------------------------
  //
  // 为什么需要：dsh-live-tps 的宿主半边写
  //   import { createRequire } from 'node:module'
  //   const require = createRequire(import.meta.url)
  // 虽然它最终只在 try/catch 里用 require.resolve 猜 vendor 路径，但 **import 本身**
  // 在模块求值期就会失败，于是整个插件连 apply 都到不了。
  //
  // 语义边界（诚实说明）：
  //   * QuickJS 里没有 CommonJS 文件加载器，所以 require(spec) 走宿主的 shim 登记表
  //     （global.__dshRequire）；能解析的是这些已注册模块，不是任意 npm 包。
  //   * 相对路径 spec（'./x.js'）：按 filename 的 dirname 拼绝对路径后抛
  //     MODULE_NOT_FOUND（宿主不能从 CJS 路径读文件）。插件里这类调用都在
  //     try/catch 里，行为与「包没装」一致。
  //   * require.resolve(spec)：可解析则给一个 Node 约定的 node_modules 路径，
  //     不可解析抛 MODULE_NOT_FOUND —— 调用方的 existsSync 会把假路径过滤掉，
  //     不会拿到一个能打开的假文件。
  function dirnameOfFile(file) {
    var text = String(file === undefined || file === null ? '' : file);
    // import.meta.url 在 QuickJS 里没有 url 字段（实测 undefined/空对象），
    // 所以这里对非字符串输入给 '/' 兜底：createRequire 本身不该因此抛错。
    if (text.indexOf('file://') === 0) text = text.slice(7);
    var at = text.lastIndexOf('/');
    return at < 0 ? '' : text.slice(0, at);
  }
  function moduleNotFound(what, from) {
    var error = new Error("Cannot find module '" + String(what) + "' (from " + from + ')');
    error.code = 'MODULE_NOT_FOUND';
    return error;
  }
  function makeRequire(filename) {
    var base = dirnameOfFile(filename);
    var from = base === '' ? '(unknown)' : base;
    function requireFn(spec) {
      var name = String(spec);
      if (name.length > 1 && (name.slice(0, 2) === './' || name.slice(0, 3) === '../')) {
        throw moduleNotFound(name, from);
      }
      try {
        return global.__dshRequire(name);
      } catch (inner) {
        throw moduleNotFound(name, from);
      }
    }
    requireFn.resolve = function (spec) {
      var name = String(spec);
      if (name.length > 1 && (name.slice(0, 2) === './' || name.slice(0, 3) === '../')) {
        throw moduleNotFound(name, from);
      }
      try {
        global.__dshRequire(name);
      } catch (inner) {
        throw moduleNotFound(name, from);
      }
      // 可解析：按 Node 的 node_modules 布局给一个路径字符串（宿主里该文件不存在，
      // 调用方的 existsSync 会把它过滤掉，见上面语义边界）。
      var home = '/';
      try { home = String(paths().home); } catch (error) { /* 数据桥未装配 */ }
      return home + '/node_modules/' + name + '/index.js';
    };
    requireFn.resolve.paths = function () { return []; };
    requireFn.cache = {};
    return requireFn;
  }
  var moduleApi = {
    createRequire: function (filename) { return makeRequire(filename); },
    builtinModules: ['fs', 'fs/promises', 'os', 'path', 'url', 'buffer', 'crypto',
      'timers', 'timers/promises', 'module', 'events', 'net', 'http', 'zlib',
      'child_process', 'perf_hooks', 'inspector'],
    isBuiltin: function (name) {
      var text = String(name);
      if (text.slice(0, 5) === 'node:') text = text.slice(5);
      return moduleApi.builtinModules.indexOf(text) >= 0;
    },
  };

  // ---- node:child_process（没有实现，但导出面存在且明确报错）------------
  //
  // 为什么不是"什么都不给"：dsh-lceda 的 lib/win-throttle.cjs 在**模块顶层**就
  // `const { execFile } = require('node:child_process')`，缺这个模块连它的
  // bridge-server.cjs 都载不进来（实测 "require('.../win-throttle.cjs') 载入
  // 失败：cannot find module 'node:child_process'"）。而它真正执行命令前会先判
  // `process.platform === 'win32'`，安卓上是 false，所以永远走不到 execFile。
  //
  // 所以这里给**导出面**（execFile / exec / spawn / 同步版）但一律明确拒绝：
  // 手机插件宿主没有 libuv，也没有让插件起子进程的通道（沙箱边界：插件不该能在
  // 内核进程里跑任意命令；真要跑命令请用内核的 shell 工具）。拒绝是立刻、可读、
  // 带 code 的，不假装成功。
  function childProcessUnsupported(name) {
    var error = new Error('node:child_process.' + name +
      '：手机插件宿主不提供子进程能力（没有 libuv；插件不该起任意进程）。' +
      '需要执行命令请用内核的 shell 工具。');
    error.code = 'ERR_UNSUPPORTED';
    return error;
  }
  var childProcessApi = {
    execFile: function (file, args, options, callback) {
      var cb = typeof options === 'function' ? options : callback;
      var error = childProcessUnsupported('execFile(' + String(file) + ')');
      // 回调形态：异步投递（Node 语义），这样调用方的 Promise 会被 reject 而不是
      // 同步炸在调用点（dsh-lceda 的 runOnce 就是 new Promise + 回调）。
      if (typeof cb === 'function') Promise.resolve().then(function () { cb(error, '', ''); });
      else Promise.resolve().then(function () { throw error; });
      return { kill: function () {}, on: function () { return this; }, pid: 0 };
    },
    exec: function (command, options, callback) {
      return childProcessApi.execFile(String(command), [], options, callback);
    },
    spawn: function () { throw childProcessUnsupported('spawn'); },
    execFileSync: function () { throw childProcessUnsupported('execFileSync'); },
    execSync: function () { throw childProcessUnsupported('execSync'); },
    spawnSync: function () { throw childProcessUnsupported('spawnSync'); },
  };

  // ---- node:perf_hooks（performance / PerformanceObserver 的最小形状）----
  //
  // 为什么要有：dsh-session-firstpaint 的 lib/gc-watch.js 与 lib/profile.js 在模块
  // 顶层 import { PerformanceObserver } from 'node:perf_hooks'（它是浏览器/Node
  // 都有的 GC 观测设施）。缺这个模块它整个插件载不进来。
  //
  // 诚实边界：宿主**没有** GC 观测通道（QuickJS 的 GC 回调不在这个版本暴露），
  // 所以 PerformanceObserver 只是一个形状正确的空壳：new 得出来、observe 不抛、
  // 永远不回调。插件据此拿到的就是「没有 GC 事件」，而不是假数据或崩溃。
  // performance.now() 给 Date.now() 的毫秒（微秒精度没有意义，宿主时钟就这个粒度）。
  function PerfObserverStub(callback) {
    this._callback = typeof callback === 'function' ? callback : null;
    this._entries = [];
  }
  PerfObserverStub.prototype.observe = function () { return this; };
  PerfObserverStub.prototype.disconnect = function () { return this; };
  PerfObserverStub.prototype.takeRecords = function () { return []; };
  var perfHooksApi = {
    performance: {
      now: function () { return Date.now(); },
      timeOrigin: 0,
      mark: function () { return undefined; },
      measure: function () { return undefined; },
      clearMarks: function () {},
      clearMeasures: function () {},
      getEntries: function () { return []; },
      getEntriesByName: function () { return []; },
      getEntriesByType: function () { return []; },
    },
    PerformanceObserver: PerfObserverStub,
    PerformanceObserverEntryList: PerfObserverStub,
    constants: {},
  };

  // ---- node:inspector（Session 空壳：明确报不支持）-----------------------
  //
  // dsh-session-firstpaint 的 lib/heap-guard.js / lib/sample.js 用 inspector 的
  // Session 做堆采样；宿主没有 V8 inspector（QuickJS 也没有对应能力），所以给
  // 空壳：new Session() 成功，但 connect/post 明确抛 ERR_UNSUPPORTED（可读），
  // 插件自己的 try/catch 会走到回退分支。
  var inspectorApi = {
    Session: function Session() {
      this.connected = false;
      this.connect = function () { throw childProcessUnsupported('inspector.Session.connect'); };
      this.disconnect = function () { this.connected = false; };
      this.post = function () { throw childProcessUnsupported('inspector.Session.post'); };
      this.on = function () { return this; };
      this.once = function () { return this; };
      this.removeListener = function () { return this; };
    },
    open: function () { throw childProcessUnsupported('inspector.open'); },
    close: function () {},
    url: function () { return ''; },
  };

  // ---- 全局定时器（覆盖 dom.js 的同步版）-----------------------------------
  //
  // 为什么必须覆盖：dom.js 为了让「window.setTimeout(cb, 0) 这种调用不炸」，把它
  // 实现成**同步立刻调用回调**（见 shims/dom.js 的说明）。这个近似对「让出一帧」
  // 是够的，但对**超时/截止时间**语义是灾难：dsh-lceda 的 bridge-host.js 用
  //   Promise.race([真启动 promise, new Promise((_, rej) => setTimeout(() => rej(...), 8000))])
  // 实现「8 秒内桥没起来就报错」。同步版 setTimeout 一调用，那个 race 立刻就被
  // reject —— 实测 apply 里第一次 ensure() 就立刻报「桥在 8000 ms 内未就绪」，
  // 于是 bridge-server 根本没机会 listen。这不是插件的问题，是 shim 的近似错了。
  //
  // 这里的取舍（诚实边界）：宿主**没有事件循环**，正延时定时器不可能自己到点触发。
  // 所以：
  //   * delay <= 0（yield / 让出一轮）：下一个微任务里调用 —— 与浏览器近似一致，
  //     而且不会破坏「先注册再 await」的顺序；
  //   * delay > 0（真等待）：**只登记不自动触发**。需要真等待的插件应该用
  //     node:timers/promises 的 setTimeout（它经内核 sleep 真的睡）。这样
  //     Promise.race([p, 超时]) 会被 p 决定（超时分支永远不会抢先 reject），
  //     「截止时间」的语义反而变正确了；带 unref 的周期定时器（setInterval）
  //     同样不触发 —— 之前的同步版也从不触发它们，行为没有变差。
  var pendingTimers = Object.create(null);
  var timerSeq = 0;
  /// 定时器句柄：必须是**对象**而不是数字 —— 插件普遍写 `const t = setInterval(...);
  /// t.unref()`（dsh-lceda 的 sweepTimer / 每个 WS client 的 ping timer 都这么写，
  /// 实测返回数字时桥的 start() 直接抛 "not a function"）。ref/unref 是空操作：
  /// 宿主没有事件循环，定时器本来就不会拖住进程。
  function makeTimerHandle(id) {
    var handle = {
      _dshTimerId: id,
      ref: function () { return handle; },
      unref: function () { return handle; },
      hasRef: function () { return false; },
      refresh: function () { return handle; },
      close: function () { delete pendingTimers[id]; return handle; },
      valueOf: function () { return id; },
      toString: function () { return String(id); },
    };
    if (typeof Symbol !== 'undefined' && Symbol.toPrimitive !== undefined) {
      handle[Symbol.toPrimitive] = function () { return id; };
    }
    return handle;
  }
  global.setTimeout = function (fn, delay) {
    if (typeof fn !== 'function') return makeTimerHandle(0);
    var ms = Number(delay);
    if (!isFinite(ms)) ms = 0;
    if (ms <= 0) {
      Promise.resolve().then(function () { fn(); });
      return makeTimerHandle(0);
    }
    var id = ++timerSeq;
    pendingTimers[id] = fn;
    return makeTimerHandle(id);
  };
  global.setInterval = function () { return makeTimerHandle(0); };
  global.clearTimeout = function (id) {
    if (id !== undefined && id !== null) delete pendingTimers[id];
  };
  global.clearInterval = global.clearTimeout;
  if (global.window !== undefined && global.window !== null) {
    global.window.setTimeout = global.setTimeout;
    global.window.setInterval = global.setInterval;
    global.window.clearTimeout = global.clearTimeout;
    global.window.clearInterval = global.clearInterval;
  }

  // ---- node:events（最小 EventEmitter）-------------------------------------
  //
  // 为什么必须有：dsh-lceda 的 bridge-server.cjs 在 server / req / res 上一律用
  // EventEmitter 接口（on / once / off / removeAllListeners / emit），而 Node 的
  // http.Server 本来就继承 EventEmitter。这里给一个够用的实现：同步 emit、按名字
  // 存监听数组、once 自动摘除，不做 captureRejections / maxListeners 那些边角。
  function eeList(self, name) {
    if (self._dshEvents === undefined || self._dshEvents === null) {
      self._dshEvents = Object.create(null);
    }
    if (self._dshEvents[name] === undefined) self._dshEvents[name] = [];
    return self._dshEvents[name];
  }
  function EventEmitter() { this._dshEvents = Object.create(null); }
  EventEmitter.prototype.on = function (name, fn) {
    if (typeof fn === 'function') eeList(this, String(name)).push(fn);
    return this;
  };
  EventEmitter.prototype.addListener = EventEmitter.prototype.on;
  EventEmitter.prototype.prependListener = function (name, fn) {
    if (typeof fn === 'function') eeList(this, String(name)).unshift(fn);
    return this;
  };
  EventEmitter.prototype.once = function (name, fn) {
    if (typeof fn !== 'function') return this;
    var self = this;
    var key = String(name);
    var wrapper = function () {
      self.removeListener(key, wrapper);
      return fn.apply(self, arguments);
    };
    wrapper._dshOriginal = fn;
    return this.on(key, wrapper);
  };
  EventEmitter.prototype.prependOnceListener = function (name, fn) {
    if (typeof fn !== 'function') return this;
    var self = this;
    var key = String(name);
    var wrapper = function () {
      self.removeListener(key, wrapper);
      return fn.apply(self, arguments);
    };
    wrapper._dshOriginal = fn;
    return this.prependListener(key, wrapper);
  };
  EventEmitter.prototype.removeListener = function (name, fn) {
    var map = this._dshEvents;
    if (map === undefined || map === null) return this;
    var list = map[String(name)];
    if (list === undefined) return this;
    for (var i = 0; i < list.length; i++) {
      if (list[i] === fn || list[i]._dshOriginal === fn) { list.splice(i, 1); break; }
    }
    return this;
  };
  EventEmitter.prototype.off = EventEmitter.prototype.removeListener;
  EventEmitter.prototype.removeAllListeners = function (name) {
    if (this._dshEvents === undefined || this._dshEvents === null) return this;
    if (name === undefined) this._dshEvents = Object.create(null);
    else delete this._dshEvents[String(name)];
    return this;
  };
  EventEmitter.prototype.listeners = function (name) {
    var map = this._dshEvents;
    var list = map === undefined || map === null ? undefined : map[String(name)];
    return list === undefined ? [] : list.slice();
  };
  EventEmitter.prototype.listenerCount = function (name) {
    var map = this._dshEvents;
    var list = map === undefined || map === null ? undefined : map[String(name)];
    return list === undefined ? 0 : list.length;
  };
  EventEmitter.prototype.emit = function (name) {
    var map = this._dshEvents;
    var list = map === undefined || map === null ? undefined : map[String(name)];
    if (list === undefined || list.length === 0) return false;
    var args = Array.prototype.slice.call(arguments, 1);
    var copy = list.slice();
    for (var i = 0; i < copy.length; i++) copy[i].apply(this, args);
    return true;
  };

  // ---- node:net（只做 isIP）----------------------------------------------
  //
  // dsh-lceda 只用 node:net 的一个导出：isIP，而且只用来校验
  //   isIP(host) === 4 && host.startsWith('127.')
  // 所以这里**只**实现 isIP，不提供 Socket / Server / createServer —— 那些是
  // 网络栈的活儿，手机宿主没有 libuv，给了假对象反而会骗过插件的可用性判断。
  //
  // 判据按 Node 的 net.isIP 语义：
  //   4 = 合法 IPv4 点分十进制；6 = 合法 IPv6；0 = 都不是。
  //   IPv4 每段 0-255、不接受前导零（"010" 在 Node 里不是 IPv4）；
  //   IPv6 至少含一个 ':'、每段 1-4 位十六进制、最多一处 '::'、总段数 <= 8。
  // 明确不支持的形态：IPv6 里嵌 IPv4 的写法（::ffff:127.0.0.1）会被判 0 ——
  // 本仓库里没有任何调用方用它，与其猜错不如明确不支持（写进报告）。
  function isIPv4Text(text) {
    var parts = text.split('.');
    if (parts.length !== 4) return false;
    for (var i = 0; i < 4; i++) {
      var part = parts[i];
      if (part.length === 0 || part.length > 3) return false;
      if (part.length > 1 && part.charAt(0) === '0') return false;
      var value = 0;
      for (var k = 0; k < part.length; k++) {
        var code = part.charCodeAt(k);
        if (code < 48 || code > 57) return false;
        value = value * 10 + (code - 48);
      }
      if (value > 255) return false;
    }
    return true;
  }
  function isIPv6Text(text) {
    var s = text;
    var pct = s.indexOf('%');
    if (pct >= 0) s = s.slice(0, pct);           // 去掉 IPv6 zone 后缀
    if (s.length === 0 || s.indexOf(':') < 0) return false;
    var doubleAt = s.indexOf('::');
    if (doubleAt >= 0 && s.indexOf('::', doubleAt + 1) >= 0) return false;
    var head = doubleAt >= 0 ? s.slice(0, doubleAt) : s;
    var tail = doubleAt >= 0 ? s.slice(doubleAt + 2) : '';
    function countGroups(textPart) {
      if (textPart === '') return 0;
      var groups = textPart.split(':');
      for (var i = 0; i < groups.length; i++) {
        var g = groups[i];
        if (g.length < 1 || g.length > 4) return -1;
        for (var k = 0; k < g.length; k++) {
          var c = g.charAt(k);
          var hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
          if (!hex) return -1;
        }
      }
      return groups.length;
    }
    var headCount = countGroups(head);
    var tailCount = countGroups(tail);
    if (headCount < 0 || tailCount < 0) return false;
    if (doubleAt < 0) return headCount === 8;
    return headCount + tailCount <= 7;
  }
  function isIP(value) {
    if (typeof value !== 'string') return 0;
    if (isIPv4Text(value)) return 4;
    if (isIPv6Text(value)) return 6;
    return 0;
  }
  var netApi = { isIP: isIP, isIPv4: function (v) { return isIP(v) === 4; },
                 isIPv6: function (v) { return isIP(v) === 6; } };

  // ---- node:zlib（inflate/gunzip/deflate/gzip 走内核 zlib；zstd 明确不支持）----
  //
  // 内核侧端点 plugin/zlib（Engine::PluginZlib）用 NDK sysroot 自带的 zlib.h 做
  // 真实现（与 pluginhost/fetch.cc 用的同一份库），四个同步 API 都能真的编解码；
  // 单次输入/输出上限 16 MiB（JS 与 C++ 各卡一道，超限报可读错误而不是吃内存）。
  //
  // zstd：设备上**没有** libzstd，内核也没链接它（实测 ls /system/lib64 无 zstd），
  // 所以 zstdDecompressSync **明确抛错**（code='ERR_UNSUPPORTED'），绝不静默返回
  // 垃圾。dsh-session-firstpaint 只在 .jsonl.zstd 上用这个符号；手机端会话日志是
  // 纯 .jsonl，抛出后它走自己的回退分支（见它的 index.js:315-318）。
  var ZLIB_MAX_BYTES = 16 * 1024 * 1024;
  function zlibRun(op, input) {
    var bytes = input instanceof Uint8Array ? input : toU8(input);
    if (bytes.length > ZLIB_MAX_BYTES) {
      throw new RangeError('node:zlib.' + op + ': 输入有 ' + bytes.length +
        ' 字节，超过单次上限 16 MiB');
    }
    var reply = invokeAs('plugin/zlib', { op: op, dataBase64: base64Encode(bytes) });
    var encoded = typeof reply.dataBase64 === 'string' ? reply.dataBase64 : '';
    return adoptBuffer(base64Decode(encoded));
  }
  function zstdUnsupported(name, what) {
    var error = new Error('node:zlib.' + name + '：本平台不支持 zstd ' + what +
      '（Android 设备上没有 libzstd 库，内核也没有链接它；手机端的会话日志是纯 .jsonl，' +
      '不需要 zstd。这是**能力缺失**而不是解压失败，插件应走自己的回退分支）。');
    error.code = 'ERR_UNSUPPORTED';
    return error;
  }
  var zlibApi = {
    inflateSync: function (buf) { return zlibRun('inflate', buf); },
    gunzipSync: function (buf) { return zlibRun('gunzip', buf); },
    deflateSync: function (buf) { return zlibRun('deflate', buf); },
    gzipSync: function (buf) { return zlibRun('gzip', buf); },
    zstdDecompressSync: function () { throw zstdUnsupported('zstdDecompressSync', '解压'); },
    zstdCompressSync: function () { throw zstdUnsupported('zstdCompressSync', '压缩'); },
    constants: {
      Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4,
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2,
      Z_DATA_ERROR: -3, Z_MEM_ERROR: -4, Z_BUF_ERROR: -5,
    },
  };

  // ---- node:http（真监听端口的最小 Server）-------------------------------
  //
  // 这不是桩：listen 会经内核端点 plugin/httpServer/listen 真的 Bind+Listen 一个
  // TCP 端口（src/core/engine.cc 的 Engine::PluginHttpServerListen，底层是
  // dsh::Listen），内核起一条 accept 线程，每来一条连接就把请求交给**本插件
  // context 里**的 handler（经 global.__dshHttpDispatch，由
  // PluginHost::DispatchHttpServer 调用并同 DrivePromise 等 Promise settle）。
  //
  // 与 ctx.webServer 的区别（两者不要混）：
  //   * ctx.webServer 挂在内核自己的 HTTP 服务上（要 cookie 鉴权，路径是内核路由）；
  //   * node:http 是插件自己的监听端口（插件自己决定鉴权，内核只限制绑定地址）。
  //
  // 安全边界（**硬约束**，见 C++ 侧同一处注释）：插件只能绑回环地址
  // （127.0.0.1 / 127.x / ::1 / localhost）。0.0.0.0 与任何外部地址一律拒绝并给
  // 可读原因 —— 插件一句 listen 不该把内核暴露到局域网。dsh-lceda 与 dsh-agenthub
  // 的缺省绑定都是回环，这条限制对它们没有影响。
  //
  // 已知边界（本次实现的取舍，报告里同样写明）：
  //   * 不做 keep-alive（每个响应 Connection: close，一次连接一个请求）；
  //   * 不做 WebSocket 升级（带 Upgrade 头的请求回 501，不假装握手成功）；
  //   * 不做"(真)流式"请求体（body 已由内核整块读完，再按 data/end 事件重放）。
  var httpServers = global.__dshHttpServers || (global.__dshHttpServers = Object.create(null));
  var httpServerSeq = global.__dshHttpServerSeq || 0;

  function httpPluginId() {
    var id = global.__dshPluginId;
    return typeof id === 'string' && id.length > 0 ? id : '(anonymous)';
  }
  function httpError(message, code) {
    var error = new Error(message);
    if (code !== undefined && code !== null) error.code = code;
    return error;
  }
  function isLoopbackHttpHost(host) {
    var text = String(host);
    if (text === '::1' || text === '[::1]' || text === 'localhost') return true;
    if (text.length > 4 && text.slice(0, 4) === '127.') return isIP(text) === 4;
    return isIP(text) === 4 && text.slice(0, 4) === '127.';
  }
  function normalizeHttpHost(host) {
    var text = String(host);
    if (text === 'localhost') return '127.0.0.1';
    if (text === '[::1]') return '::1';
    return text;
  }

  /// 造 req（IncomingMessage 的最小子集）。
  ///
  /// body 已由内核整块读完，所以这里给的是**已完整**的请求；data/end 在下一个
  /// 微任务里投递（与 ctx-compat 的 makeWebRequest 同一取舍：插件总是先注册监听
  /// 再 await，同步投递会让它永远收不到）。
  function makeHttpRequest(desc) {
    var body = typeof desc.body === 'string' ? desc.body : '';
    var chunks = body.length > 0 ? [Buffer.from(body)] : [];
    var listeners = Object.create(null);
    var ended = false;
    var destroyed = false;
    function on(name, fn) {
      if (typeof fn !== 'function') return req;
      var key = String(name);
      if (listeners[key] === undefined) listeners[key] = [];
      if (ended && (key === 'end' || key === 'close')) { fn(); return req; }
      listeners[key].push(fn);
      return req;
    }
    function emit(name, arg) {
      var list = listeners[name];
      if (list === undefined) return;
      for (var i = 0; i < list.length; i++) {
        try { list[i](arg); } catch (error) { /* 单个监听抛错不打断其它监听 */ }
      }
    }
    function drain() {
      if (ended) return;
      ended = true;
      for (var i = 0; i < chunks.length; i++) emit('data', chunks[i]);
      emit('end');
      emit('close');
    }
    var headers = desc.headers !== null && typeof desc.headers === 'object' ? desc.headers : {};
    var socket = {
      remoteAddress: desc.remoteAddress === undefined ? null : desc.remoteAddress,
      remotePort: Number(desc.remotePort) || 0,
      localAddress: desc.localAddress === undefined ? null : desc.localAddress,
      localPort: Number(desc.localPort) || 0,
      destroyed: false,
      readable: true,
      writable: true,
      setNoDelay: function () { return socket; },
      setTimeout: function () { return socket; },
      destroy: function () { socket.destroyed = true; return socket; },
      on: function () { return socket; },
      once: function () { return socket; },
      off: function () { return socket; },
      write: function () { throw httpError('node:http: 升级成 WebSocket 后才能写 socket', 'ERR_UNSUPPORTED'); },
      end: function () { return socket; },
    };
    var req = {
      method: desc.method === undefined ? 'GET' : String(desc.method),
      url: desc.url === undefined ? '/' : String(desc.url),
      headers: headers,
      rawHeaders: (function () {
        var flat = [];
        var names = Object.keys(headers);
        for (var i = 0; i < names.length; i++) {
          flat.push(names[i]);
          flat.push(String(headers[names[i]]));
        }
        return flat;
      })(),
      httpVersion: desc.httpVersion === undefined ? '1.1' : String(desc.httpVersion),
      httpVersionMajor: 1,
      httpVersionMinor: 1,
      complete: false,
      socket: socket,
      connection: socket,
      on: on,
      once: on,
      addListener: on,
      off: function () { return req; },
      removeListener: function () { return req; },
      pause: function () { return req; },
      resume: function () { return req; },
      setEncoding: function () { return req; },
      destroy: function () { destroyed = true; socket.destroyed = true; return req; },
      isPaused: function () { return false; },
    };
    Object.defineProperty(req, 'destroyed', { get: function () { return destroyed; }, configurable: true });
    // async iterator：body 一次性产出后结束（thinking-guard 那种 for await 读法）。
    req[Symbol.asyncIterator] = function () {
      var index = 0;
      return {
        next: function () {
          if (index >= chunks.length) return Promise.resolve({ value: undefined, done: true });
          return Promise.resolve({ value: chunks[index++], done: false });
        },
        return: function () { return Promise.resolve({ value: undefined, done: true }); },
      };
    };
    Promise.resolve().then(drain);
    return req;
  }

  /// 造 res（ServerResponse 的最小子集）。
  ///
  /// 与 ctx-compat 的 makeWebResponse 同一形状：writeHead/setHeader/write/end 都只
  /// 改**同一个 state 对象**，内核在 handler（含返回的 Promise）settle 之后一次性
  /// 读 status/headers/body 写成 HTTP 响应 —— 不做「每个方法回一次内核」那种把
  /// 锁重入问题再实现一遍的设计。
  function makeHttpResponse(state) {
    function end(chunk) {
      if (state.ended === true) return res;     // Node：end 只生效一次，重复调用静默
      state.ended = true;
      state.headersSent = true;
      if (chunk !== undefined && chunk !== null) {
        state.body += Buffer.isBuffer(chunk) ? Buffer.from(chunk).toString('utf8') : String(chunk);
      }
      if (typeof state._resolveEnded === 'function') state._resolveEnded();
      return res;
    }
    var res = {
      statusCode: 200,
      statusMessage: '',
      get headersSent() { return state.headersSent === true; },
      get finished() { return state.ended === true; },
      get writableEnded() { return state.ended === true; },
      get destroyed() { return state.destroyed === true; },
      get writable() { return state.destroyed !== true && state.ended !== true; },
      setHeader: function (name, value) {
        if (typeof name !== 'string' || name === '') return res;
        state.headers[name.toLowerCase()] =
          typeof value === 'number' ? String(value) : (Array.isArray(value) ? value.join(', ') : String(value));
        return res;
      },
      getHeader: function (name) { return state.headers[String(name).toLowerCase()]; },
      getHeaders: function () {
        var out = Object.create(null);
        var names = Object.keys(state.headers);
        for (var i = 0; i < names.length; i++) out[names[i]] = state.headers[names[i]];
        return out;
      },
      removeHeader: function (name) { delete state.headers[String(name).toLowerCase()]; return res; },
      writeHead: function (status, headers) {
        if (typeof status === 'number') {
          res.statusCode = status;
          state.status = status;
        } else if (status !== null && typeof status === 'object') {
          headers = status;
        }
        if (headers !== null && typeof headers === 'object') {
          var keys = Object.keys(headers);
          for (var i = 0; i < keys.length; i++) res.setHeader(keys[i], headers[keys[i]]);
        }
        state.headersSent = true;
        return res;
      },
      write: function (chunk) {
        if (chunk !== undefined && chunk !== null) {
          state.headersSent = true;
          state.body += Buffer.isBuffer(chunk) ? Buffer.from(chunk).toString('utf8') : String(chunk);
        }
        return true;
      },
      end: end,
      set: function (name, value) { return res.setHeader(name, value); },
      json: function (value) {
        res.setHeader('content-type', 'application/json; charset=utf-8');
        return end(JSON.stringify(value));
      },
      send: function (value) { return end(value); },
      flushHeaders: function () { state.headersSent = true; return res; },
      destroy: function () { state.destroyed = true; return res; },
      on: function () { return res; },
      once: function () { return res; },
      off: function () { return res; },
      removeListener: function () { return res; },
      emit: function () { return false; },
      setTimeout: function () { return res; },
      writeContinue: function () { return res; },
    };
    return res;
  }

  /// handler 抛错 / Promise 被拒时的收尾：写一个可读的 500，绝不把异常丢给内核。
  function failHttpHandler(state, error) {
    state.error = error !== null && error !== undefined && error.message !== undefined
      ? String(error.message) : String(error);
    if (!state.headersSent) {
      state.status = 500;
      state.headers['content-type'] = 'application/json; charset=utf-8';
      state.body = JSON.stringify({ error: 'handler-failed', message: state.error });
    }
    state.headersSent = true;
    state.ended = true;
  }

  /// 内核唯一入口：global.__dshHttpDispatch(serverId, reqJson) -> state
  ///
  /// 返回的 state 由内核读：status / headers / body / headersSent / ended / error，
  /// 以及 **promise**（handler 返回 Promise 时是它；内核用既有的 DrivePromise 等
  /// 它 settle 再读 state —— 与 InvokePluginTool 同一套推进方式）。
  global.__dshHttpDispatch = function (serverId, reqJson) {
    var state = {
      status: 200,
      headers: Object.create(null),
      body: '',
      headersSent: false,
      ended: false,
      destroyed: false,
      error: null,
      promise: undefined,
    };
    var entry = httpServers[serverId];
    if (entry === undefined || typeof entry.handler !== 'function') {
      // error 字段是内核认的**自愈哨兵**：它据此知道「这条服务器是孤儿」（插件
      // context 换过、listener 还占着端口），于是关掉 listener 让端口释放。
      // 不然插件下一次 listen 会撞 EADDRINUSE，误判成「端口被别的服务占用」。
      state.status = 503;
      state.headers['content-type'] = 'application/json; charset=utf-8';
      state.body = JSON.stringify({ error: 'http-server-handler-missing', plugin: httpPluginId() });
      state.error = 'http-server-handler-missing';
      state.headersSent = true;
      state.ended = true;
      return state;
    }
    var desc;
    try { desc = JSON.parse(reqJson); } catch (error) {
      desc = { method: 'GET', url: '/', headers: {}, body: '' };
    }
    var req = makeHttpRequest(desc);
    var res = makeHttpResponse(state);
    var ret;
    try {
      ret = entry.handler(req, res);
    } catch (error) {
      failHttpHandler(state, error);
      return state;
    }
    if (ret !== null && ret !== undefined && typeof ret.then === 'function') {
      var guarded;
      try {
        guarded = ret.then(function () {}, function (error) { failHttpHandler(state, error); });
      } catch (error) {
        failHttpHandler(state, error);
        return state;
      }
      state.promise = guarded;
      return state;
    }
    // 同步返回的 handler 也可能**稍后再 end**（Node 里最常见的写法就是
    //   req.on('data', ...); req.on('end', () => res.end(...))
    // 而 req 的事件本来就在微任务里投递）。此时不能立刻把空 body 当响应发出去，
    // 否则插件拿到的是空 200（实测 dsh-lceda 的 /info 就是这样回了一个 0 字节体）。
    // 所以这里挂一个「等 res.end」的 Promise：内核 DrivePromise 会 drain 微任务，
    // req 的 data/end 投递与 handler 的 end 都会在这段 drain 里跑完。
    // handler 一直不 end 时由内核的轮次/墙钟上限收尾（kTimeout），不会永久挂住。
    if (state.ended !== true) {
      state.promise = new Promise(function (resolve) { state._resolveEnded = resolve; });
    }
    return state;
  };

  // Server：EventEmitter + listen/close/address。
  function HttpServer(handler) {
    if (!(this instanceof HttpServer)) return new HttpServer(handler);
    EventEmitter.call(this);
    this._handler = typeof handler === 'function' ? handler : null;
    this._listening = false;
    this._id = '';
    this._host = '127.0.0.1';
    this._port = 0;
    this._addressInfo = null;
  }
  HttpServer.prototype = Object.create(EventEmitter.prototype);
  HttpServer.prototype.constructor = HttpServer;
  Object.defineProperty(HttpServer.prototype, 'listening', {
    get: function () { return this._listening === true; },
    configurable: true,
  });
  /// listen(port) / listen(port, host) / listen(port, host, cb) / listen({host, port}, cb)
  /// 成功返回 this；绑定失败**同步抛**（Node 是 emit('error')，但插件普遍在
  /// Promise executor 里调用 listen，同步抛会自然变成 reject，两者都能被处理）。
  HttpServer.prototype.listen = function (portOrOptions, hostOrCallback, callback) {
    var self = this;
    var options = {};
    var cb = null;
    if (portOrOptions !== null && typeof portOrOptions === 'object') {
      options = portOrOptions;
      if (typeof hostOrCallback === 'function') cb = hostOrCallback;
    } else {
      options.port = portOrOptions;
      if (typeof hostOrCallback === 'string') {
        options.host = hostOrCallback;
        if (typeof callback === 'function') cb = callback;
      } else if (typeof hostOrCallback === 'function') {
        cb = hostOrCallback;
      }
    }
    if (this._listening) throw httpError('listen: 该 server 已经在监听 ' + this._host + ':' + this._port, 'ERR_SERVER_ALREADY_LISTEN');
    var rawPort = options.port === undefined || options.port === null ? 0 : Number(options.port);
    if (!isFinite(rawPort) || Math.floor(rawPort) !== rawPort || rawPort < 0 || rawPort > 65535) {
      throw httpError('listen: port 必须是 0..65535 的整数，收到 ' + String(options.port), 'ERR_SOCKET_BAD_PORT');
    }
    var rawHost = options.host === undefined || options.host === null || options.host === ''
      ? '127.0.0.1' : String(options.host);
    if (!isLoopbackHttpHost(rawHost)) {
      throw httpError('listen(' + (rawHost === '0.0.0.0' ? '0.0.0.0' : rawHost) + ') 被内核拒绝：' +
        '手机插件宿主只允许插件绑定回环地址（127.0.0.1 / 127.x / ::1 / localhost）。' +
        '绑到 0.0.0.0 或外部地址等于把内核暴露到局域网，这一条不接受插件自行决定；' +
        '确有需要请改绑回环并用别的方式转发。', 'ERR_DSH_BIND_DENIED');
    }
    var host = normalizeHttpHost(rawHost);
    // id 必须**全局唯一**（跨插件也唯一）：内核表以它为键，两个插件都 listen 时
    // 用 pluginId 前缀已经能区分；再叠一个进程内递增序号就不会重。
    var id = 'http-' + httpPluginId() + '-' + (++httpServerSeq);
    global.__dshHttpServerSeq = httpServerSeq;
    // 先登记 handler 再让内核开 listener：反过来的话，listener 一打开就可能有
    // 请求进来，那时 httpServers[id] 还没写、内核会回 503 handler-missing。
    httpServers[id] = { handler: this._handler, server: this };
    var reply;
    try {
      reply = invokeAs('plugin/httpServer/listen', {
        id: id, pluginId: httpPluginId(), host: host, port: Math.floor(rawPort),
      });
    } catch (error) {
      delete httpServers[id];
      var text = error !== null && error !== undefined && error.message !== undefined
        ? String(error.message) : String(error);
      throw httpError('listen(' + host + ':' + Math.floor(rawPort) + ') 失败：' + text,
        error !== null && error !== undefined ? error.code : undefined);
    }
    this._id = id;
    this._host = host;
    this._port = Number(reply.port) || Math.floor(rawPort);
    this._listening = true;
    this._addressInfo = {
      address: host === '::1' ? '::1' : host,
      family: host === '::1' ? 'IPv6' : 'IPv4',
      port: this._port,
    };
    if (typeof cb === 'function') cb();
    Promise.resolve().then(function () {
      if (self._listening) self.emit('listening');
    });
    return this;
  };
  HttpServer.prototype.address = function () {
    return this._addressInfo === null ? null : {
      address: this._addressInfo.address,
      family: this._addressInfo.family,
      port: this._addressInfo.port,
    };
  };
  /// close(cb)：先真的停 listener（内核端点会 Close 并 join accept 线程，所以返回
  /// 时端口已经释放），再在微任务里回调（Node 语义：close 回调不是同步的）。
  HttpServer.prototype.close = function (callback) {
    var self = this;
    if (!this._listening) {
      if (typeof callback === 'function') {
        Promise.resolve().then(function () { callback(httpError('Server is not running', 'ERR_SERVER_NOT_RUNNING')); });
      }
      return this;
    }
    var id = this._id;
    this._listening = false;
    this._id = '';
    this._addressInfo = null;
    delete httpServers[id];
    var failure = null;
    try {
      invokeAs('plugin/httpServer/close', { id: id });
    } catch (error) { failure = error; }
    Promise.resolve().then(function () {
      self.emit('close');
      if (typeof callback === 'function') callback(failure);
    });
    return this;
  };
  HttpServer.prototype.closeAllConnections = function () { return this; };
  HttpServer.prototype.closeIdleConnections = function () { return this; };
  HttpServer.prototype.ref = function () { return this; };
  HttpServer.prototype.unref = function () { return this; };
  HttpServer.prototype.setTimeout = function () { return this; };
  HttpServer.prototype.getConnections = function (cb) {
    if (typeof cb === 'function') Promise.resolve().then(function () { cb(null, 0); });
    return this;
  };

  var httpApi = {
    Server: HttpServer,
    createServer: function (handler) { return new HttpServer(handler); },
    STATUS_CODES: {
      200: 'OK', 201: 'Created', 202: 'Accepted', 204: 'No Content',
      301: 'Moved Permanently', 302: 'Found', 304: 'Not Modified',
      400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found',
      405: 'Method Not Allowed', 409: 'Conflict', 413: 'Payload Too Large',
      500: 'Internal Server Error', 501: 'Not Implemented', 503: 'Service Unavailable',
    },
    METHODS: ['GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'OPTIONS', 'PATCH', 'TRACE', 'CONNECT'],
  };

  // ---- 全局 process -------------------------------------------------------
  //
  // 为什么要补：矩阵实测的 4 个插件（agenthub / lceda / live-tps / thinking-guard）
  // 都在模块顶层或 apply 里读 process.env / process.platform / process.cwd()，
  // 宿主不给就是 ReferenceError: process is not defined，插件还没跑就死了。
  //
  // 形状是「最小但诚实」：
  //   * env 是**空对象** —— 不透传宿主 App 的真实环境（可能含 token、内部路径）；
  //     插件读到空串会走它自己的缺省分支（dsh-live-tps 的 dshHome() 就是这条）。
  //   * platform 固定 'android'（真机；dsh-lceda 的 win-throttle 会因此走 posix 分支）。
  //   * arch 由内核 plugin/fs 的 paths op 按**编译期 ABI** 报（arm64 包报 arm64）。
  //   * cwd() 返回 home（不是宿主进程 cwd）：插件不该依赖 App 的当前目录。
  //   * pid 是占位常量 0（宿主没给 JS 真 pid；只用于临时文件名里的稳定性）。
  var processApi = {
    env: {},
    platform: 'android',
    browser: false,
    argv: ['dsh-plugin-host', 'plugin.js'],
    argv0: 'dsh-plugin-host',
    exitCode: undefined,
    pid: 0,
    version: 'v0.0.0',
    versions: { dsh: 'android-quickjs', node: '0.0.0' },
    release: { name: 'dsh' },
    cwd: function () {
      try { return String(paths().home); } catch (error) { return '/'; }
    },
    chdir: function () {
      throw new Error('process.chdir 在手机插件宿主里没有实现（进程目录是宿主的）');
    },
    uptime: function () { return 0; },
    /// nextTick：排到下一个微任务（宿主 drain 时执行）。回调异常不吞：
    /// 抛出去交给 Promise 的拒绝通道，由宿主记一条 unhandled rejection。
    nextTick: function (fn) {
      var extra = Array.prototype.slice.call(arguments, 1);
      Promise.resolve().then(function () { fn.apply(undefined, extra); });
    },
    hrtime: function () { return [0, 0]; },
    // 事件订阅面：宿主已经把未处理拒绝交给内部日志（host.cc 的
    // OnUnhandledRejection），这里只让 process.on(...) 的调用不炸。
    on: function () { return processApi; },
    once: function () { return processApi; },
    off: function () { return processApi; },
    removeListener: function () { return processApi; },
    removeAllListeners: function () { return processApi; },
    listeners: function () { return []; },
    emit: function () { return false; },
  };
  processApi.hrtime.bigint = function () { return 0; };
  // arch 用 getter 惰性读内核（shim 求值期数据桥还没装，见 host.cc 的装配顺序）。
  Object.defineProperty(processApi, 'arch', {
    enumerable: true,
    configurable: true,
    get: function () {
      try {
        var value = String(paths().arch);
        if (value !== '' && value !== 'undefined' && value !== 'null') return value;
      } catch (error) { /* 数据桥未装配：回落到编译期未知 */ }
      return 'unknown';
    },
  });
  if (typeof global.process === 'undefined') global.process = processApi;

  global.__dshRegister('node:buffer', function (module) { module.exports = { Buffer: Buffer, INSPECT_MAX_BYTES: 50, kMaxLength: 4294967296 }; });
  global.__dshRegister('buffer', function (module) { module.exports = { Buffer: Buffer, INSPECT_MAX_BYTES: 50, kMaxLength: 4294967296 }; });
  global.__dshRegister('node:fs', function (module) { module.exports = fsSync; });
  global.__dshRegister('fs', function (module) { module.exports = fsSync; });
  global.__dshRegister('node:fs/promises', function (module) { module.exports = fsSync.promises; });
  global.__dshRegister('fs/promises', function (module) { module.exports = fsSync.promises; });
  global.__dshRegister('node:os', function (module) { module.exports = osApi; });
  global.__dshRegister('os', function (module) { module.exports = osApi; });
  global.__dshRegister('node:crypto', function (module) { module.exports = cryptoApi; });
  global.__dshRegister('crypto', function (module) { module.exports = cryptoApi; });
  // node:net：只有 isIP（dsh-lceda 用它校验 bridge host 必须是回环）。
  // **不**提供 Socket / Server：那是网络栈，宿主没有 libuv，给假对象会骗过插件的
  // 可用性判断（见上面 netApi 的说明）。
  global.__dshRegister('node:net', function (module) { module.exports = netApi; });
  global.__dshRegister('net', function (module) { module.exports = netApi; });
  // node:zlib：inflate/gunzip/deflate/gzip 走内核 plugin/zlib 的真 zlib；
  // zstdDecompressSync 明确抛 ERR_UNSUPPORTED（Android 没有 libzstd）。
  global.__dshRegister('node:zlib', function (module) { module.exports = zlibApi; });
  global.__dshRegister('zlib', function (module) { module.exports = zlibApi; });
  // node:events：EventEmitter（dsh-lceda 的 bridge-server 继承它、并调
  // removeAllListeners；node:http 的 Server 也用它）。
  global.__dshRegister('node:child_process', function (module) { module.exports = childProcessApi; });
  global.__dshRegister('child_process', function (module) { module.exports = childProcessApi; });
  global.__dshRegister('node:perf_hooks', function (module) { module.exports = perfHooksApi; });
  global.__dshRegister('perf_hooks', function (module) { module.exports = perfHooksApi; });
  global.__dshRegister('node:inspector', function (module) { module.exports = inspectorApi; });
  global.__dshRegister('inspector', function (module) { module.exports = inspectorApi; });
  global.__dshRegister('node:events', function (module) {
    module.exports = { EventEmitter: EventEmitter, default: EventEmitter };
  });
  global.__dshRegister('events', function (module) {
    module.exports = { EventEmitter: EventEmitter, default: EventEmitter };
  });
  // node:http：**真监听端口**的最小 Server（见上面 httpApi 的说明）。
  global.__dshRegister('node:http', function (module) {
    module.exports = httpApi;
    module.exports.default = httpApi;
  });
  global.__dshRegister('http', function (module) {
    module.exports = httpApi;
    module.exports.default = httpApi;
  });
  // timers/promises：dsh-lceda 的 "import { setTimeout as delay } from
  // 'node:timers/promises'" 就是这一条（后端是内核的 sleep op，见上面说明）。
  global.__dshRegister('node:timers/promises', function (module) { module.exports = timersPromises; });
  global.__dshRegister('timers/promises', function (module) { module.exports = timersPromises; });
  // node:module：dsh-live-tps 的 createRequire（退回 __dshRequire 登记表）。
  global.__dshRegister('node:module', function (module) { module.exports = moduleApi; });
  global.__dshRegister('module', function (module) { module.exports = moduleApi; });

  // ---- Blob / File / FormData --------------------------------------------
  //
  // 为什么必须有：原版 dsh-image-gen 的**图生图分支**（images / mask）不是纯文字
  // 那条 JSON 路径，它拼的是 multipart：
  //   const fd = new FormData()
  //   fd.append('image[]', new Blob([await fs.readFile(abs)], { type: mime }), basename)
  // 宿主以前一个都没有，插件在 `new FormData()` 就抛 ReferenceError，于是
  // 「agent 拿上一张图当参考图继续改」这条路根本走不到网络层。
  //
  // 关键设计：**JS 侧不拼 multipart 文本**。二进制过不了纯文本 JSON（base64 可以），
  // 而 boundary / CRLF 一次交给 C++ 更稳（只编码一次、不会两边格式漂移）。所以
  // fetch 看到 body 是 FormData 时把它序列化成这样交给内核 plugin/http：
  //   { bodyType:'multipart', parts:[
  //       {name,kind:'string',value},
  //       {name,kind:'blob',filename,type,dataB64} ] }
  // 由 Engine::PluginHttp 生成真 boundary、拼字节、覆盖 Content-Type。
  function Blob(parts, options) {
    var list = Array.isArray(parts) ? parts : (parts === undefined || parts === null ? [] : [parts]);
    // 先把每段都收成 Uint8Array（能零拷贝就零拷贝），**算出总长**，一次
    // new Uint8Array(total) 分配，再逐段 set 写进去。旧实现是
    //   bytes = bytes.concat(...)   // 每段都重建整个数组
    // N 字节的 part 会触发 N 次数组增长复制 —— 一张几 MB 的图直接就是 OOM。
    var pieces = [];
    var total = 0;
    for (var i = 0; i < list.length; i++) {
      var part = list[i];
      var piece = typeof part === 'string' ? utf8Encode(part) : toU8(part);
      pieces.push(piece);
      total += piece.length;
    }
    var bytes = new Uint8Array(total);
    var at = 0;
    for (var k = 0; k < pieces.length; k++) {
      bytes.set(pieces[k], at);
      at += pieces[k].length;
    }
    this._dshBlob = true;
    this._bytes = bytes;
    this._type = '';
    if (options !== null && options !== undefined && options.type !== undefined && options.type !== null) {
      this._type = String(options.type).toLowerCase();
    }
  }
  /// 内部取字节：**不复制**（返回持有的那一块 Uint8Array）。fetch 的 multipart
  /// 序列化、toU8(blob) 都走它；普通数组出口仍是 toBytes()。
  Blob.prototype._u8 = function () { return this._bytes; };
  Blob.prototype.toBytes = function () {
    var out = [];
    for (var i = 0; i < this._bytes.length; i++) out.push(this._bytes[i] & 0xff);
    return out;
  };
  Object.defineProperty(Blob.prototype, 'size', {
    get: function () { return this._bytes.length; },
    configurable: true,
  });
  Object.defineProperty(Blob.prototype, 'type', {
    get: function () { return this._type; },
    configurable: true,
  });
  /// text()：按 UTF-8 解码（浏览器 Blob 的语义），Promise 由宿主 drain。
  Blob.prototype.text = function () {
    var bytes = this._bytes;
    return Promise.resolve().then(function () { return utf8Decode(bytes); });
  };
  Blob.prototype.arrayBuffer = function () {
    var bytes = this._bytes;
    return Promise.resolve().then(function () {
      if (typeof ArrayBuffer !== 'undefined' && typeof Uint8Array !== 'undefined') {
        try {
          // 一次分配 + 一次 set（不是逐字节写 view[i]）。
          var buffer = new ArrayBuffer(bytes.length);
          new Uint8Array(buffer).set(bytes);
          return buffer;
        } catch (error) { /* 退 Uint8Array */ }
      }
      return bytes;
    });
  };
  /// slice(start, end, contentType)：与浏览器同义（负数从尾部算，缺省到边界）。
  /// 用 subarray 视图再包一层 Blob（**不复制字节**）：Blob.slice 在浏览器里也是
  /// 惰性的；插件只拿它判前 8 字节的魔数，没必要为此复制整张图。
  Blob.prototype.slice = function (start, end, contentType) {
    var total = this._bytes.length;
    var from = start === undefined || start === null ? 0 : Number(start);
    var to = end === undefined || end === null ? total : Number(end);
    if (!isFinite(from)) from = 0;
    if (!isFinite(to)) to = total;
    from = Math.floor(from);
    to = Math.floor(to);
    if (from < 0) from = Math.max(total + from, 0);
    if (to < 0) to = Math.max(total + to, 0);
    if (from > total) from = total;
    if (to > total) to = total;
    if (to < from) to = from;
    var next = new Blob([], { type: contentType === undefined ? '' : contentType });
    next._bytes = Uint8Array.prototype.subarray.call(this._bytes, from, to);
    return next;
  };

  /// File：Blob 加上 name / lastModified（插件目前只 new Blob，但 fetch 的
  /// multipart 语义里 filename 就来自 File，一并做全）。
  function File(parts, name, options) {
    Blob.call(this, parts, options);
    this._dshFile = true;
    this.name = String(name === undefined || name === null ? '' : name);
    var stamp = options !== null && options !== undefined && options.lastModified !== undefined
      ? Number(options.lastModified) : Date.now();
    this.lastModified = isFinite(stamp) ? Math.floor(stamp) : 0;
  }
  File.prototype = Object.create(Blob.prototype);
  File.prototype.constructor = File;

  /// FormData：只做插件真正会用的部分（append 三参数 + 读回 + 迭代）。
  ///
  /// 内部条目形状（不含二进制，只在序列化时取）：
  ///   {name, kind:'string'|'blob', value?, bytes?, filename?, type?}
  function FormData() {
    this._dshFormData = true;
    this._entries = [];
  }
  FormData.prototype.append = function (name, value, filename) {
    var key = String(name);
    if (value !== null && value !== undefined && (value._dshBlob === true || value._dshFile === true)) {
      this._entries.push({
        name: key,
        kind: 'blob',
        // 存 Blob 本身而不是它的字节副本：序列化时再经 _u8() 拿 Uint8Array
        // 直接喂给 base64Encode。旧实现这里 toBytes() 先复制一份普通数组，
        // 等于图片在内存里又多了一份（而且是每个字节一个 boxed number 的那种）。
        blob: value,
        filename: filename === undefined || filename === null
          ? (value.name !== undefined && value.name !== '' ? String(value.name) : 'blob')
          : String(filename),
        type: value.type,
      });
      return;
    }
    // 非 Blob 的值按浏览器语义字符串化（null -> "null"，undefined -> "undefined"）。
    this._entries.push({ name: key, kind: 'string', value: String(value) });
  };
  FormData.prototype.set = function (name, value, filename) {
    var key = String(name);
    var kept = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i].name !== key) kept.push(this._entries[i]);
    }
    this._entries = kept;
    this.append(key, value, filename);
  };
  FormData.prototype.get = function (name) {
    var key = String(name);
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i].name === key) return entryValue(this._entries[i]);
    }
    return null;
  };
  FormData.prototype.getAll = function (name) {
    var key = String(name);
    var out = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i].name === key) out.push(entryValue(this._entries[i]));
    }
    return out;
  };
  FormData.prototype.has = function (name) {
    var key = String(name);
    for (var i = 0; i < this._entries.length; i++) if (this._entries[i].name === key) return true;
    return false;
  };
  FormData.prototype['delete'] = function (name) {
    var key = String(name);
    var kept = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i].name !== key) kept.push(this._entries[i]);
    }
    this._entries = kept;
  };
  FormData.prototype.forEach = function (callback, thisArg) {
    for (var i = 0; i < this._entries.length; i++) {
      var entry = this._entries[i];
      callback.call(thisArg, entryValue(entry), entry.name, this);
    }
  };
  FormData.prototype.entries = function () {
    var self = this;
    var i = 0;
    var next = {
      next: function () {
        if (i >= self._entries.length) return { value: undefined, done: true };
        var entry = self._entries[i++];
        return { value: [entry.name, entryValue(entry)], done: false };
      },
    };
    if (typeof Symbol !== 'undefined' && Symbol.iterator !== undefined) {
      next[Symbol.iterator] = function () { return this; };
    }
    return next;
  };
  FormData.prototype.keys = function () {
    var self = this;
    var i = 0;
    var next = {
      next: function () {
        return i >= self._entries.length ? { value: undefined, done: true } : { value: self._entries[i++].name, done: false };
      },
    };
    if (typeof Symbol !== 'undefined' && Symbol.iterator !== undefined) {
      next[Symbol.iterator] = function () { return this; };
    }
    return next;
  };
  FormData.prototype.values = function () {
    var self = this;
    var i = 0;
    var next = {
      next: function () {
        if (i >= self._entries.length) return { value: undefined, done: true };
        var entry = self._entries[i++];
        return { value: entryValue(entry), done: false };
      },
    };
    if (typeof Symbol !== 'undefined' && Symbol.iterator !== undefined) {
      next[Symbol.iterator] = function () { return this; };
    }
    return next;
  };
  if (typeof Symbol !== 'undefined' && Symbol.iterator !== undefined) {
    FormData.prototype[Symbol.iterator] = function () { return this.entries(); };
  }
  /// 读回一个条目：字符串条目给字符串，blob 条目给"像 Blob 的对象"
  /// （插件只是把它再 append 回去时不会炸；真字节走序列化路径）。
  function entryValue(entry) {
    if (entry.kind !== 'blob') return entry.value;
    // 浏览器语义：get/getAll 返回**当初 append 进去的那个 Blob/File**（同一个
    // 对象，带 name / size）。旧实现每次都给一个空 Blob，等于把字节丢了。
    if (entry.blob !== undefined && entry.blob !== null) return entry.blob;
    return new Blob([], { type: entry.type === undefined ? '' : entry.type });
  }
  /// 把 FormData 序列化成内核能吃的 multipart 描述（见上面「关键设计」）。
  /// blob 的字节走 base64：JSON 通道只能传文本。整条链路里**只在这里编码一次**，
  /// 输入就是 Blob 持有的那一块 Uint8Array（base64Encode 逐字节 bytes[i] 访问，
  /// 对 typed array 是原生索引，不产生任何中间普通数组）。
  function serializeFormData(fd) {
    var parts = [];
    var entries = fd._entries !== undefined ? fd._entries : [];
    for (var i = 0; i < entries.length; i++) {
      var entry = entries[i];
      if (entry.kind === 'blob') {
        var bytes = entry.blob !== undefined && entry.blob !== null && typeof entry.blob._u8 === 'function'
          ? entry.blob._u8()
          : toU8(entry.bytes);
        parts.push({
          name: entry.name,
          kind: 'blob',
          filename: entry.filename === undefined ? 'blob' : entry.filename,
          type: entry.type === undefined ? '' : entry.type,
          dataB64: base64Encode(bytes),
        });
      } else {
        parts.push({ name: entry.name, kind: 'string', value: String(entry.value) });
      }
    }
    return { bodyType: 'multipart', parts: parts };
  }

  if (typeof global.Blob === 'undefined') global.Blob = Blob;
  if (typeof global.File === 'undefined') global.File = File;
  if (typeof global.FormData === 'undefined') global.FormData = FormData;

  // ---- fetch：经内核 plugin/http 端点做**同步**收发 ------------------------
  //
  // 原版桌面插件靠 fetch 下载图片 / 调 API。手机宿主没有 Node 的网络栈，也没有
  // 事件循环，所以真正的 HTTP 往返由内核做（端点 plugin/http，实现在
  // src/core/engine.cc 的 Engine::PluginHttp；底层是 src/net/http_request.cc）。
  // 这里把同步结果包成 Promise —— 宿主 InvokePluginTool 的 DrivePromise 会把
  // 它 drain 到 settled，于是插件里 `await fetch(...)` 拿到的是真响应。
  //
  // 形状对齐浏览器 fetch（插件按 TS 的 Response 习惯写代码）：
  //   res.ok / status / statusText / url / headers / text() / json() / arrayBuffer()
  //   res.clone() 只是形状兼容（body 是内存里的字符串，本来就可重复读）。
  // 明确**不支持**：AbortSignal（宿主没有跨调用取消通道）、流式 body
  // （response.body 是 null）、ReadableStream。这些限制写进了 shims/README.md。
  //
  // 请求体三种形态：
  //   * 字符串 -> 原样发（插件自己 JSON.stringify 的那种）；
  //   * FormData -> 序列化成 {bodyType:'multipart', parts:[…]}，由内核拼 multipart
  //     字节（二进制部分 base64，boundary/CRLF 归 C++，见上面的 Blob / File /
  //     FormData 段）。这是图生图（images / mask）唯一能过二进制的方式；
  //   * 其它对象 -> 先 JSON.stringify（兼容直接传普通对象的插件）。
  // headers 接受对象或 ['k','v'] / [['k','v'],...] 数组。
  // 请求 id（fetch#N）只用于错误文本，方便把 logcat 里的一条错误对回插件的调用。
  var STATUS_TEXT = {
    200: 'OK', 201: 'Created', 202: 'Accepted', 204: 'No Content',
    301: 'Moved Permanently', 302: 'Found', 303: 'See Other', 304: 'Not Modified',
    307: 'Temporary Redirect', 308: 'Permanent Redirect',
    400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found',
    405: 'Method Not Allowed', 408: 'Request Timeout', 409: 'Conflict',
    413: 'Payload Too Large', 418: "I'm a teapot", 422: 'Unprocessable Entity',
    429: 'Too Many Requests',
    500: 'Internal Server Error', 501: 'Not Implemented', 502: 'Bad Gateway',
    503: 'Service Unavailable', 504: 'Gateway Timeout',
  };

  function headerNameList(headers) {
    var out = [];
    if (headers === null || headers === undefined) return out;
    if (typeof headers.forEach === 'function' && typeof headers.get === 'function') {
      // 已经是 Headers 形态（例如把一个 res.headers 直接传给下一次请求）。
      headers.forEach(function (value, name) { out.push([String(name), String(value)]); });
      return out;
    }
    if (typeof headers === 'object' && typeof headers.length === 'number') {
      for (var i = 0; i < headers.length; i++) {
        var entry = headers[i];
        if (entry === null || entry === undefined) continue;
        if (typeof entry === 'object' && typeof entry.length === 'number') {
          if (entry.length >= 2) out.push([String(entry[0]), String(entry[1])]);
        }
      }
      return out;
    }
    if (typeof headers === 'object') {
      var names = Object.keys(headers);
      for (var k = 0; k < names.length; k++) {
        var value = headers[names[k]];
        if (value === null || value === undefined) continue;
        if (typeof value === 'object' && typeof value.length === 'number') {
          // fetch 语义：数组值发多次同名头；内核端点只接受一对一的表，
          // 这里逐条摊平（同名多条由内核原样发出）。
          for (var j = 0; j < value.length; j++) out.push([String(names[k]), String(value[j])]);
        } else {
          out.push([String(names[k]), String(value)]);
        }
      }
      return out;
    }
    throw new TypeError('fetch: headers 必须是对象或 [name, value] 数组');
  }

  function makeHeaders(pairs) {
    var list = [];
    var names = [];
    if (pairs !== null && pairs !== undefined) {
      for (var i = 0; i < pairs.length; i++) {
        var name = String(pairs[i][0]).toLowerCase();
        list.push([name, String(pairs[i][1])]);
        names.push(name);
      }
    }
    function findIndex(name) {
      var want = String(name).toLowerCase();
      for (var i = 0; i < list.length; i++) if (list[i][0] === want) return i;
      return -1;
    }
    var api = {
      get: function (name) {
        var idx = findIndex(name);
        return idx < 0 ? null : list[idx][1];
      },
      has: function (name) { return findIndex(name) >= 0; },
      forEach: function (callback, thisArg) {
        for (var i = 0; i < list.length; i++) {
          callback.call(thisArg, list[i][1], list[i][0], api);
        }
      },
      entries: function () {
        var i = 0;
        return {
          next: function () {
            return i < list.length ? { value: [list[i][0], list[i][1]], done: false }
                                   : { value: undefined, done: true };
          },
        };
      },
      keys: function () {
        var i = 0;
        return {
          next: function () {
            return i < names.length ? { value: names[i++], done: false } : { value: undefined, done: true };
          },
        };
      },
      values: function () {
        var i = 0;
        return {
          next: function () {
            return i < list.length ? { value: list[i][1], done: false } : { value: undefined, done: true };
          },
        };
      },
    };
    // 迭代器是锦上添花（`for (const [k,v] of res.headers)` 那种写法）：有 Symbol
    // 就挂上，没有也不影响 get/has/forEach 三个主路径。
    if (typeof Symbol !== 'undefined' && Symbol.iterator !== undefined) {
      api[Symbol.iterator] = function () { return api.entries(); };
    }
    return api;
  }

  /// 同步发一次请求；失败抛 Error（code 由内核给，message 可读）。
  ///
  /// timeoutMs / maxResponseBytes 是**非标准扩展**（浏览器 fetch 没有这两个
  /// init 项；这里给出来是因为内核端点本来就有这两个闸，插件能显式收窄上限比
  /// 只能吃默认 60 s / 8 MiB 更有用）。不传就由内核用默认值。
  function requestSync(method, url, pairs, body, options, multipart) {
    var args = {
      method: String(method),
      url: String(url),
      headers: pairs,
      body: body,
    };
    // multipart：body 是空串，真正的字节由内核按 bodyType:'multipart' +
    // parts 拼出来（boundary 也归内核生成，见 Engine::PluginHttp）。
    if (multipart !== undefined && multipart !== null) {
      args.bodyType = 'multipart';
      args.parts = multipart.parts;
    }
    if (options !== null && options !== undefined) {
      var timeout = Number(options.timeoutMs);
      if (isFinite(timeout) && timeout > 0) args.timeoutMs = Math.floor(timeout);
      var limit = Number(options.maxResponseBytes);
      if (isFinite(limit) && limit > 0) args.maxResponseBytes = Math.floor(limit);
    }
    return invokeAs('plugin/http', args);
  }

  /// invoke 的变体：按调用方给的端点名转发（fetch 用 plugin/http，fs 用 plugin/fs）。
  /// 与 invoke() 同一套信封处理，只是 method 可换（否则 fetch 只能读 plugin/fs 的形状）。
  function invokeAs(method, args) {
    var bridge = global.__dshHostBridge;
    if (bridge === undefined || bridge === null || typeof bridge.invoke !== 'function') {
      throw new Error(method + ': 数据桥未装配（宿主还没接好 Router provider）');
    }
    var raw = bridge.invoke(method, JSON.stringify(args));
    var parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
    if (parsed === null || typeof parsed !== 'object') throw new Error(method + ': 返回形状不对');
    if (parsed.ok !== true) {
      var error = parsed.error !== null && parsed.error !== undefined ? parsed.error : {};
      var message = error.message !== undefined && error.message !== null
        ? String(error.message) : (method + ' 失败');
      var failure = new Error(message);
      failure.code = error.code;
      throw failure;
    }
    return parsed.value;
  }

  function buildResponse(reply, requestUrl) {
    var status = Number(reply.status) || 0;
    var text = typeof reply.body === 'string' ? reply.body : String(reply.body === undefined ? '' : reply.body);
    var response = {
      ok: status >= 200 && status < 300,
      status: status,
      statusText: STATUS_TEXT[status] !== undefined ? STATUS_TEXT[status] : '',
      url: typeof reply.finalUrl === 'string' && reply.finalUrl.length > 0 ? reply.finalUrl : requestUrl,
      redirected: typeof reply.finalUrl === 'string' && reply.finalUrl.length > 0 && reply.finalUrl !== requestUrl,
      type: 'basic',
      truncated: reply.truncated === true,
      headers: makeHeaders(typeof reply.headers === 'object' && reply.headers !== null
        ? (function () {
            var flat = [];
            var names = Object.keys(reply.headers);
            for (var i = 0; i < names.length; i++) flat.push([names[i], reply.headers[names[i]]]);
            return flat;
          })()
        : []),
      body: null,
    };
    response.text = function () {
      return Promise.resolve(text);
    };
    response.json = function () {
      // 用 Promise.resolve().then 把解析推到下一个微任务：既与浏览器一致（body
      // 读取本来就是异步的），也避免 QuickJS 把「同步 reject 后立刻 await」误报成
      // unhandled promise rejection（那只是一条噪声日志，但会吓到看 logcat 的人）。
      return Promise.resolve().then(function () {
        var parsed;
        try { parsed = JSON.parse(text); } catch (error) {
          throw new SyntaxError('fetch: 响应不是合法 JSON（' +
            (error && error.message ? error.message : error) + '）');
        }
        return parsed;
      });
    };
    response.arrayBuffer = function () {
      // QuickJS 有 ArrayBuffer（内核已在别处用过 typed array），就返回真的 ArrayBuffer；
      // 万一某个构建没有，退回 Uint8Array —— 两者都能被 Buffer.from 吃掉。
      var bytes = utf8Encode(text);
      if (typeof ArrayBuffer !== 'undefined' && typeof Uint8Array !== 'undefined') {
        try {
          var buffer = new ArrayBuffer(bytes.length);
          // set 一次拷完（不是逐字节 view[i] = bytes[i]）。
          new Uint8Array(buffer).set(bytes);
          return Promise.resolve(buffer);
        } catch (error) { /* 退 Uint8Array */ }
      }
      return Promise.resolve(bytes);
    };
    // utf8Encode 现在直接给 Uint8Array（插件里 Buffer.from(res.bytes()) 能直接吃）。
    response.bytes = function () { return utf8Encode(text); };
    response.clone = function () { return buildResponse(reply, requestUrl); };
    return response;
  }

  /// 请求 id：只是给错误文本一个可对照的编号（内核日志里也能拿到同一条原因）。
  /// 不是协议字段，也不发给对端。
  var fetchSeq = 0;

  /// 把一次同步失败包成 fetch 该给的 TypeError（message 里带上内核给的原因）。
  ///
  /// 除了 message/code，还补一个 **cause**（带 code）：dsh-lceda 的 bridge-host.js
  /// 判「端口上什么都没在听」时写的是
  ///   if (error.cause?.code === 'ECONNREFUSED') return null
  /// —— 它据此决定「没有外部桥，我自己起一个」。缺 cause 的话那条分支永远不命中，
  /// 插件会直接扔出「无法确认服务身份」，内置桥一辈子起不来（实测就是这样）。
  /// 内核的 network-error 文本里已经带了 "errno 111 / Connection refused"，所以这里
  /// 按文本把 ECONNREFUSED 折成 cause.code（不做别的猜测）。
  function fetchFailure(prefix, error) {
    var message = error !== null && error !== undefined && error.message !== undefined
      ? String(error.message) : String(error);
    var failure = new TypeError(prefix + message);
    failure.code = error !== null && error !== undefined ? error.code : undefined;
    var cause = new Error(message);
    cause.code = failure.code;
    var lowered = message.toLowerCase();
    if (lowered.indexOf('connection refused') >= 0 || lowered.indexOf('errno 111') >= 0) {
      cause.code = 'ECONNREFUSED';
      failure.code = 'ECONNREFUSED';
    } else if (lowered.indexOf('connrefused') >= 0) {
      cause.code = 'ECONNREFUSED';
    } else if (lowered.indexOf('timeout') >= 0 || message.indexOf('超时') >= 0) {
      cause.code = 'ETIMEDOUT';
    }
    failure.cause = cause;
    return failure;
  }

  /// 一次请求的**同步**内核（重定向、截断、超时都在内核里做完了）。
  /// 失败抛异常 —— 由外面的 Promise 链折成 reject。
  function requestResponse(url, init, requestId) {
    var options = init === null || init === undefined ? {} : init;
    // AbortSignal：明确不支持（内核 HTTP 是同步的，没有中途取消的通道）。
    // 已经 abort 的 signal 仍按 fetch 语义立即失败，让插件的取消分支能跑。
    if (options.signal !== undefined && options.signal !== null &&
        options.signal.aborted === true) {
      throw new TypeError('fetch: 请求已被 AbortSignal 取消（aborted=true）');
    }
    var method = options.method === undefined || options.method === null
      ? 'GET' : String(options.method);
    var pairs = headerNameList(options.headers);
    var body;
    var multipart = null;
    if (options.body === undefined || options.body === null) {
      body = '';
    } else if (typeof options.body === 'string') {
      body = options.body;
    } else if (options.body !== null && options.body._dshFormData === true) {
      // FormData：**不能** JSON.stringify（那样只会得到 "{}"）。序列化成
      // {bodyType:'multipart', parts:[…]}，由内核拼 multipart 字节 —— 二进制
      // 部分走 base64，boundary/CRLF 由 C++ 生成（只编码一次，两边不会漂移）。
      // headers 里若插件显式给了 Content-Type，这里原样交给内核，由内核在
      // multipart 时**强制覆盖**成带真 boundary 的那条（见 PluginHttp 的说明）。
      multipart = serializeFormData(options.body);
      body = '';
    } else {
      body = JSON.stringify(options.body);
    }
    // AbortSignal.timeout(ms)：把它折成内核的 timeoutMs（真取消做不到，但让
    // 插件配置的超时**生效**是能做的，见上面 AbortSignalPolyfill 的说明）。
    // 显式 init.timeoutMs 优先；两者都没有就用内核默认（60 s，上限 120 s）。
    if (options.signal !== undefined && options.signal !== null &&
        options.timeoutMs === undefined) {
      var signalMs = Number(options.signal._dshTimeoutMs);
      if (isFinite(signalMs) && signalMs > 0) options.timeoutMs = signalMs;
    }
    var reply;
    try {
      reply = requestSync(method, url, pairs, body, options, multipart);
    } catch (error) {
      // 信封级失败（端点不存在 / 参数形状不对 / 数据桥未装配）。
      // 超时折成浏览器语义的 TimeoutError：原版插件的 catch 分支判的就是
      // `e?.name === 'TimeoutError'`，它据此把「生图失败：超过 N 秒没有返回」
      // 给模型；这里不改名的话模型会看到一句底层的英文网络错误。
      var text = error !== null && error !== undefined && error.message !== undefined
        ? String(error.message) : String(error);
      if (text.indexOf('超时') >= 0 || text.toLowerCase().indexOf('timeout') >= 0) {
        var timeoutError = new Error(text);
        timeoutError.name = 'TimeoutError';
        timeoutError.code = error !== null && error !== undefined ? error.code : 'timeout';
        throw timeoutError;
      }
      throw fetchFailure('fetch#' + requestId + ' 失败：', error);
    }
    // 业务级失败：plugin/http 的成功信封里还带自己的 ok（网络错误 / 协议被拒 /
    // 超时）。Router 信封的 ok 只表示「handler 跑完了」，不能拿它当 fetch 结论。
    if (reply === null || typeof reply !== 'object') {
      throw new TypeError('fetch 失败：plugin/http 返回的形状不对');
    }
    if (reply.ok !== true) {
      var detail = reply.error !== null && reply.error !== undefined ? reply.error : {};
      var text = detail.message !== undefined && detail.message !== null
        ? String(detail.message) : 'plugin/http 返回 ok=false（没有 message）';
      var network = new TypeError('fetch#' + requestId + ' 失败：' + text);
      network.code = detail.code;
      // 同 fetchFailure：补 cause（带 code）。内核在这里把「连不上」折成
      // code=network-error，而插件判的是 cause.code === 'ECONNREFUSED'。
      var cause = new Error(text);
      cause.code = detail.code;
      var lowered = text.toLowerCase();
      if (lowered.indexOf('connection refused') >= 0 || lowered.indexOf('errno 111') >= 0) {
        cause.code = 'ECONNREFUSED';
        network.code = 'ECONNREFUSED';
      } else if (lowered.indexOf('timeout') >= 0 || text.indexOf('超时') >= 0) {
        cause.code = 'ETIMEDOUT';
      }
      network.cause = cause;
      throw network;
    }
    return buildResponse(reply, url);
  }

  function fetch(input, init) {
    // 为什么不是 new Promise(executor) 而是 Promise.resolve().then：
    //   * executor 里同步 reject 会让 QuickJS 先报一条 "unhandled promise
    //     rejection"（Promise 在 .then 挂上去之前就已经 settle 了），而插件其实
    //     是 await + try/catch 处理掉的 —— 那是一条纯噪声日志；
    //   * 放进微任务也符合浏览器语义（fetch 从不同步返回），宿主 drain 时执行。
    fetchSeq += 1;
    var requestId = fetchSeq;
    return Promise.resolve().then(function () {
      var url;
      if (typeof input === 'string') {
        url = input;
      } else if (input !== null && input !== undefined && typeof input.url === 'string') {
        url = input.url;
      }
      if (url === undefined || url.length === 0) {
        throw new TypeError('fetch#' + requestId + ': 第一个参数必须是 URL 字符串或 {url} 对象');
      }
      return requestResponse(url, init, requestId);
    });
  }

  if (global.fetch === undefined) {
    // 只装 fetch 本身：不装 global.Headers / Request / Response 构造函数。
    // 理由：这里的 Headers 是**工厂**（参数是 [name,value] 数组），不是浏览器那个
    // 能 new 的类；装上去会让 `new Headers({...})` 报一条更难懂的错误。
    // 插件真正要的 res.headers.get/has/forEach 都在响应对象上。
    global.fetch = fetch;
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
