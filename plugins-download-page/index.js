/**
 * dsh-download-page —— 局域网下载页 + agent 提交接口（Host 插件）
 *
 * 两种运行形态，同一个 apply：
 *
 *   1. 桌面（完整形态）：ctx.isolate('webServer') 再起第二个 listener，绑在
 *      config.host:config.port（默认 8899 —— 已有防火墙规则 DSH APK share 8899）。
 *      这个 listener 只属于本插件：exact / 与 /api/items，其余路径由 fallback
 *      交给同一个处理器（下载按登记表精确匹配，绝不拼接路径）。
 *
 *   2. 手机内核（降级形态）：内核没有 ctx.isolate（见 src/pluginhost/shims/
 *      ctx-compat.js，它只补 effect/slots/locale 等，没有隔离面），路由也不认
 *      auth 字段，且插件路由沿用内核 cookie 鉴权。这时把同一套页面挂到 GUI
 *      listener 的 /download-page 前缀下：能看、能下，但只有持有内核 cookie 的
 *      客户端能访问，局域网其它设备打不开。README 写明了这条限制。
 *
 * apply 必须同步返回：手机内核明确拒绝 async apply（"async plugins are not
 * supported"），所以这里不 await 任何东西 —— 播种、工具注册、路由注册全是同步
 * API；独立 listener 的 bind 交给 Cordis 自己的 effect 生命周期。
 *
 * 不静态 import '@deepseek-ai/dsh-host-webserver'：手机模块表里没有这个包，
 * 具名 import 会在链接期失败。桌面分支从 ctx.webServer.constructor 拿到同一个
 * Service 类，一份文件两端都能载入。
 */

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { defineTool } from './src/tool-def.js'
import {
  CATALOG_NAME, addDownload, listDownloads, messageOf, removeDownload,
  seedCatalogIfAbsent,
} from './src/catalog.js'
import { createHandler } from './src/http.js'
import { SEED_NOTES } from './src/seed.js'
import { humanBytes } from './src/page.js'

export const name = 'download-page'
export const inject = ['webServer', 'tools']

/** 插件级状态：发布目录/登记表在 apply 时定下来；listenBase 在独立 listener 绑定后回填。 */
export const state = {
  root: '',
  shareDir: '',
  catalogPath: '',
  listenBase: '',
  logger: null,
}

/**
 * 装载插件。
 * @param ctx - 插件上下文；注入 webServer 不是硬依赖（手机端拿不到也降级）。
 * @param config - { host?, port?, shareDir?, catalogPath?, root? }。
 */
export function apply(ctx, config = {}) {
  const cfg = config || {}
  const root = resolveRoot(cfg)
  state.root = root
  state.shareDir = resolveShareDir(cfg, root)
  state.catalogPath = resolveCatalogPath(cfg, state.shareDir)
  state.listenBase = ''
  state.logger = typeof ctx.logger === 'object' && ctx.logger !== null ? ctx.logger : null

  const info = message => log(state, 'info', message)
  const warn = message => log(state, 'warn', message)

  // ---- 1. 登记表播种（同步；桌面与手机都做）----
  try {
    const seeded = seedCatalogIfAbsent(state.shareDir, state.catalogPath, SEED_NOTES)
    info('发布目录 ' + state.shareDir + '，登记表 ' + state.catalogPath +
      (seeded.seeded ? '（首次启动，播种 ' + seeded.count + ' 项）' : '（已有 ' + seeded.count + ' 项）'))
  } catch (error) {
    warn('播种登记表失败：' + messageOf(error))
  }

  // ---- 2. agent 工具（同步注册；execute 可以是 async，两端宿主都会等待）----
  // 工具注册用 ctx.inject 延后到 tools 服务出现：桌面组合里 tools 不一定在本插件
  // apply 时已就绪（Cordis 会等到依赖齐了再跑回调）；手机内核的 ctx.inject 是
  // 「立即用同一个 ctx 调 fn」，两条路径都能拿到同一个 tools 面。
  ctx.inject(['tools'], scoped => {
    const tools = getTools(scoped)
    if (tools === undefined) {
      warn('ctx.tools 不可用；工具未注册（页面仍会挂载）')
      return
    }
    try {
      registerTools(tools)
      info('工具已注册：download_add / download_list / download_remove')
    } catch (error) {
      warn('工具注册失败：' + messageOf(error))
    }
  })

  // ---- 3. 页面路由 ----
  const host = resolveHost(cfg)
  const port = Number(cfg.port ?? 8899)

  // 3a. GUI 端口上的 /download-page 前缀：手机唯一能走的路，桌面也是兜底。
  const guiMounted = mountGuiRoutes(ctx, { prefix: '/download-page', info, warn })
  if (!guiMounted) warn('GUI 端口路由未挂载：局域网下载页在本宿主不可用')

  // 3b. 桌面独享：8899 独立 listener。
  const isolated = mountStandaloneListener(ctx, { host, port, info, warn })
  if (!isolated) {
    warn('未取得独立 listener（手机内核或 WebServer 不可用）；只保留 GUI 端口的 /download-page，' +
      '其它设备无法直接打开')
  }
}

/**
 * 注册三个工具。定义构造必须同步：手机内核在 apply 期间就登记它。
 * @param ctx - 插件上下文。
 */
function registerTools(tools) {
  tools.register(defineTool({
    name: 'download_add',
    description:
      '把一个本地文件登记到局域网下载页，返回手机/其它设备可直接打开的下载 URL。' +
      '文件会被**拷贝**到发布目录（源文件之后再删也不影响下载）；拷贝后计算 sha256。' +
      '同名（按文件 basename）重复登记是**覆盖**：登记项与副本替换成新内容，不会出现两条同名记录。' +
      '拒绝可执行/危险扩展名（.exe/.msi/.bat/.cmd/.ps1/.vbs/.js/.lnk/.reg/.jar 等）；' +
      'apk / zip / tar.gz / bin / img / pdf 等交付物允许。',
    parameters: {
      path: {
        type: 'string',
        required: true,
        description: '要登记的文件绝对路径。文件名（basename）就是下载页上的名字，不能另起。',
      },
      title: {
        type: 'string',
        description: '页面卡片标题。留空则用文件名。',
      },
      tag: {
        type: 'string',
        description: '卡片右上角的小标签，例如「推荐」「测试包」。留空则不显示。',
      },
      notes: {
        type: 'array',
        items: { type: 'string' },
        description: '卡片正文的说明行（字符串数组，最多 20 条、每条 500 字）。',
      },
    },
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, value) => [{ type: 'text', text: renderAddResult(value) }],
    },
    isConcurrencySafe: () => false,
    async execute(args) {
      const result = await addDownload(args || {}, {
        shareDir: state.shareDir,
        catalogPath: state.catalogPath,
        baseUrl: undefined,
      })
      if (result.ok !== true) return result
      return {
        ok: true,
        name: result.item.name,
        title: result.item.title,
        size: result.item.size,
        sha256: result.item.sha256,
        url: downloadUrl(result.item.name),
        page: standalonePageUrl(),
        replaced: result.replaced,
      }
    },
  }))

  tools.register(defineTool({
    name: 'download_list',
    description:
      '列出局域网下载页当前登记的所有文件（name / size / sha256 / title / tag / notes / url / addedAt），' +
      '并标明每项的发布副本是否还在盘上（exists）。给 agent 查「现在能下载什么」。',
    parameters: {},
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, value) => [{ type: 'text', text: renderListResult(value) }],
    },
    isConcurrencySafe: () => true,
    async execute() {
      const listing = listDownloads({
        shareDir: state.shareDir,
        catalogPath: state.catalogPath,
        baseUrl: undefined,
      })
      const items = listing.items.map(item => ({
        ...item,
        url: downloadUrl(item.name),
      }))
      return { ok: true, count: items.length, page: standalonePageUrl(), items }
    },
  }))

  tools.register(defineTool({
    name: 'download_remove',
    description:
      '从下载页移除一个登记项（按 name 精确匹配），并删除发布目录里的那份副本。' +
      '源文件不受影响（登记时是拷贝）。name 不存在时返回 not-found。',
    parameters: {
      name: {
        type: 'string',
        required: true,
        description: '登记项的文件名（download_list 里的 name）。',
      },
    },
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, value) => [{ type: 'text', text: renderRemoveResult(value) }],
    },
    isConcurrencySafe: () => false,
    async execute(args) {
      return removeDownload(String((args || {}).name || ''), {
        shareDir: state.shareDir,
        catalogPath: state.catalogPath,
        baseUrl: undefined,
      })
    },
  }))
}

/**
 * 在 GUI 的 webServer 上挂 /download-page 前缀路由（手机降级形态与桌面兜底）。
 * @returns 是否挂上。
 */
function mountGuiRoutes(ctx, options) {
  const server = getWebServer(ctx)
  if (server === undefined) {
    options.warn('ctx.webServer 不可用；GUI 前缀路由跳过')
    return false
  }
  try {
    const handler = createHandler({
      shareDir: state.shareDir,
      catalogPath: state.catalogPath,
      prefixBase: options.prefix,
      baseUrl: options.prefix,
    })
    const dispose = server.register({
      kind: 'prefix',
      path: options.prefix,
      auth: 'anonymous',
      handler: (req, res) => { void handler(req, res) },
    })
    if (typeof ctx.effect === 'function') {
      ctx.effect(() => dispose, 'download-page: GUI 前缀路由')
    }
    options.info('GUI 端口路由已挂载：' + options.prefix)
    return true
  } catch (error) {
    options.warn('GUI 前缀路由注册失败：' + messageOf(error))
    return false
  }
}

/**
 * 桌面独享：隔离出第二个 WebServer，绑 config.host:config.port。
 *
 * 关键坑（lan-bridge 提交 8b23178 修过）：isolate 之后立刻读 scope.webServer
 * 会回退到父实例，必须用 scoped.inject(['webServer'], …) 在该实例的 service
 * 已经存在之后才注册路由。
 *
 * @returns 是否发起了独立 listener（不代表 bind 成功，bind 由 Cordis 负责）。
 */
function mountStandaloneListener(ctx, options) {
  const parent = getWebServer(ctx)
  if (parent === undefined) return false
  if (typeof ctx.isolate !== 'function') return false
  const ServerClass = parent.constructor
  if (typeof ServerClass !== 'function') return false

  let scope
  try {
    scope = ctx.isolate('webServer')
  } catch (error) {
    options.warn('ctx.isolate 不可用：' + messageOf(error))
    return false
  }
  if (scope === undefined || scope === null || typeof scope.plugin !== 'function') return false

  // 独立 listener 上 URL 是根路径相对地址（'/<name>'），所以 baseUrl 用空串。
  const handler = createHandler({
    shareDir: state.shareDir,
    catalogPath: state.catalogPath,
    baseUrl: '',
    lanUrls: [],
    note: '手机与电脑需在同一局域网；端口 ' + String(options.port) + '。',
  })

  try {
    scope.plugin(ServerClass, { host: options.host, port: options.port })
  } catch (error) {
    options.warn('独立 listener 启动失败：' + messageOf(error))
    return false
  }
  scope.inject(['webServer'], scoped => {
    const server = scoped.webServer
    if (server === undefined || server === null) {
      options.warn('独立 listener 的 webServer service 不可用；8899 路由未挂载')
      return
    }
    // 绑定之后才知道端口（config.port 可能是 0）。工具返回的 URL 也用它。
    try {
      const boundPort = typeof server.port === 'number' ? server.port : options.port
      state.listenBase = 'http://' + urlHost(options.host) + ':' + String(boundPort)
    } catch (error) {
      state.listenBase = 'http://' + urlHost(options.host) + ':' + String(options.port)
      options.warn('读 listener 端口失败，按配置端口回填：' + messageOf(error))
    }
    const disposers = [
      server.register({
        kind: 'exact', path: '/', auth: 'anonymous',
        handler: (req, res) => { void handler(req, res) },
      }),
      server.register({
        kind: 'exact', path: '/index.html', auth: 'anonymous',
        handler: (req, res) => { void handler(req, res) },
      }),
      server.register({
        kind: 'exact', path: '/api/items', auth: 'anonymous',
        handler: (req, res) => { void handler(req, res) },
      }),
      // 下载路径是运行期才知道的文件名，只能由 fallback 覆盖这个独立实例
      // 的全部剩余请求；处理器内部按登记表精确匹配，不匹配即 404。
      //
      // ⚠ auth 必须显式写 'anonymous'。registerFallback 的 authPolicy 在缺省时回落到
      // 'required'，而本站点就是给**局域网里没有 DSH cookie 的手机**用的：不声明就会
      // 被 authorize 判成 503（正文 'authentication unavailable'，26 字节），表现为
      // 「GET / 和 /api/items 都是 200，只有下载 404/非原文」——两条 exact 路由显式写了
      // anonymous 所以没事，fallback 漏了（审计实测：s3 的 4 个下载断言全红）。
      server.registerFallback({
        handler: (req, res) => { void handler(req, res) },
        auth: 'anonymous',
      }),
    ]
    if (typeof scoped.effect === 'function') {
      scoped.effect(() => () => { for (const dispose of disposers) dispose() }, 'download-page: 8899 路由')
    }
    options.info('独立 listener 已挂载路由，端口 ' + String(state.listenBase))
  })
  return true
}

/**
 * 读 tools 服务。桌面 cordis 用 ctx.get（不要求 inject 声明），手机 shim 的
 * ctx.get 落同一张服务表；两条都拿不到时返回 undefined（工具不注册、页面照挂）。
 */
function getTools(ctx) {
  try {
    const viaGet = typeof ctx.get === 'function' ? ctx.get('tools') : undefined
    if (viaGet !== undefined && viaGet !== null && typeof viaGet.register === 'function') return viaGet
  } catch { /* cordis: 未 inject 的 property 读取会抛，按不可用处理 */ }
  try {
    const direct = ctx.tools
    if (direct !== undefined && direct !== null && typeof direct.register === 'function') return direct
  } catch { /* 同上 */ }
  return undefined
}

/** 读 webServer 服务：桌面走属性面/ctx.get 两条，手机只有属性面。 */
function getWebServer(ctx) {
  if (ctx !== null && ctx !== undefined && typeof ctx.webServer === 'object' && ctx.webServer !== null) {
    return ctx.webServer
  }
  const viaGet = typeof ctx.get === 'function' ? ctx.get('webServer') : undefined
  if (viaGet !== undefined && viaGet !== null && typeof viaGet === 'object') return viaGet
  return undefined
}

/** 独立 listener 的页面地址；未绑定时为 null。 */
function standalonePageUrl() {
  return state.listenBase.length > 0 ? state.listenBase + '/' : null
}

/** 某个文件的下载 URL：绑定了独立端口就给绝对地址，否则退回 GUI 前缀的相对路径。 */
function downloadUrl(fileName) {
  const encoded = encodeURIComponent(fileName)
  if (state.listenBase.length > 0) return state.listenBase + '/' + encoded
  return '/download-page/' + encoded
}

/** URL 里的主机写法：IPv6 字面量要加方括号。 */
function urlHost(host) {
  return String(host).includes(':') ? '[' + host + ']' : String(host)
}

/**
 * 绑定地址。WebServer 明确拒绝通配地址（0.0.0.0），所以默认取第一块非回环的
 * IPv4；没有 LAN 口时退回 127.0.0.1（只有本机能访问，但对桌面 GUI 够用）。
 */
function resolveHost(cfg) {
  if (typeof cfg.host === 'string' && cfg.host.length > 0) return cfg.host
  const candidates = []
  try {
    const nets = os.networkInterfaces()
    for (const name of Object.keys(nets)) {
      for (const net of nets[name] || []) {
        if (net.family !== 'IPv4' || net.internal) continue
        // 跳过 Hyper-V 的 198.18.x 段与链路本地 169.254.x：它们不对外。
        if (net.address.startsWith('198.18.')) continue
        if (net.address.startsWith('169.254.')) continue
        candidates.push(net.address)
      }
    }
  } catch { /* os.networkInterfaces 不可用时走回环 */ }
  return candidates.length > 0 ? candidates[0] : '127.0.0.1'
}

/** 插件根目录：默认是 index.js 所在目录（可由 config.root 覆盖）。 */
function resolveRoot(cfg) {
  if (typeof cfg.root === 'string' && cfg.root.length > 0) return path.resolve(cfg.root)
  return path.dirname(fileURLPath(import.meta.url))
}

/** @returns import.meta.url 的本地路径（不假设 fileURLToPath 在 QuickJS 里完备）。 */
function fileURLPath(url) {
  let text = String(url)
  if (text.startsWith('file://')) text = text.slice(7)
  try {
    text = decodeURIComponent(text)
  } catch { /* 编码坏了就用原文 */ }
  // Windows 的 import.meta.url 带前导斜杠（/G:/...）：去掉它，否则 path.resolve
  // 会把它当相对盘符拼出 G:\G:\...（实测踩到）。
  if (text.length > 2 && text.charAt(0) === '/' && text.charAt(2) === ':') text = text.slice(1)
  return text
}

/**
 * 发布目录：
 *   1. config.shareDir 显式指定；
 *   2. <插件根>/../_share（仓库里已有的目录，桌面默认）；
 *   3. 仓库旁没有 _share 时（手机或独立安装），落到 <DSH home>/download-page。
 */
function resolveShareDir(cfg, root) {
  if (typeof cfg.shareDir === 'string' && cfg.shareDir.length > 0) return path.resolve(cfg.shareDir)
  const sibling = path.join(root, '..', '_share')
  try {
    if (fs.existsSync(sibling)) return path.resolve(sibling)
  } catch { /* existsSync 不可用：直接用 sibling */ }
  return path.join(os.homedir(), 'download-page')
}

/** 登记表路径：默认与发布目录同级。 */
function resolveCatalogPath(cfg, shareDir) {
  if (typeof cfg.catalogPath === 'string' && cfg.catalogPath.length > 0) return path.resolve(cfg.catalogPath)
  return path.join(shareDir, CATALOG_NAME)
}

/** 记一条日志（桌面/手机 ctx.logger 都是真 logger；缺失时静默）。 */
function log(target, level, message) {
  const logger = target.logger
  if (logger === null) return
  const method = level === 'warn' ? (logger.warn || logger.info) : (logger.info || logger.debug)
  if (typeof method === 'function') {
    try { method.call(logger, 'download-page: ' + message) } catch { /* 日志失败不影响功能 */ }
  }
}

/** download_add 的可读渲染。 */
function renderAddResult(value) {
  if (value === null || typeof value !== 'object') return String(value)
  if (value.ok !== true) {
    const err = value.error || {}
    return '登记失败 [' + String(err.code || 'unknown') + '] ' + String(err.message || '')
  }
  return [
    '已登记 ' + String(value.name) + (value.replaced ? '（同名覆盖了原登记项）' : ''),
    '大小 ' + humanBytes(value.size) + '（' + String(value.size) + ' 字节）',
    'SHA-256 ' + (value.sha256 || '未计算（本宿主没有 crypto.createHash）'),
    '下载 ' + String(value.url || '(独立端口未绑定)'),
    '页面 ' + String(value.page || '(独立端口未绑定)'),
  ].join('\n')
}

/** download_list 的可读渲染。 */
function renderListResult(value) {
  if (value === null || typeof value !== 'object' || value.ok !== true) return '读取登记表失败'
  if (value.items.length === 0) return '下载页当前没有登记任何文件'
  const lines = ['共 ' + String(value.count) + ' 项：']
  for (const item of value.items) {
    lines.push('  ' + item.name + '  ' + humanBytes(item.size) +
      (item.tag ? '  [' + item.tag + ']' : '') +
      (item.exists ? '' : '  [发布副本缺失]') +
      (item.url ? '  ' + item.url : ''))
  }
  return lines.join('\n')
}

/** download_remove 的可读渲染。 */
function renderRemoveResult(value) {
  if (value === null || typeof value !== 'object') return String(value)
  if (value.ok !== true) {
    const err = value.error || {}
    return '移除失败 [' + String(err.code || 'unknown') + '] ' + String(err.message || '')
  }
  return '已移除 ' + String(value.name) + '（发布副本' + (value.fileDeleted ? '已删除' : '未删除') + '）' +
    (value.warning ? '\n注意：' + value.warning : '')
}
