/**
 * dsh-download-page / src/http.js —— 页面路由的处理器（CLI 与插件共用）
 *
 * 为什么单独一层：CLI 用 node:http、插件用 ctx.webServer，两者对请求/响应的
 * 形状一致（IncomingMessage / ServerResponse），所以只写一份处理器，
 * 差别只在"谁来监听端口"。
 *
 * 路径契约：
 *   GET/HEAD /             下载页
 *   GET/HEAD /api/items    登记表 JSON
 *   GET/HEAD /<文件名>     下载（按登记表精确匹配，绝不拼接路径）
 *
 * 手机降级形态把整套挂到 /download-page 前缀下（见 index.js 的 mount 说明），
 * 这时用 prefixBase 参数告诉处理器"去掉这段前缀再匹配"。
 */

import fs from 'node:fs'
import path from 'node:path'

import { listDownloads, readCatalog } from './catalog.js'
import { downloadHeaders, renderPage } from './page.js'

/**
 * 构造一个处理器。
 * @param options - { shareDir, catalogPath, prefixBase?, baseUrl?, lanUrls?, note? }。
 * @returns 请求处理函数。
 */
export function createHandler(options) {
  const shareDir = path.resolve(options.shareDir)
  const catalogPath = options.catalogPath
  const prefixBase = typeof options.prefixBase === 'string' ? options.prefixBase.replace(/\/+$/, '') : ''

  return async function handle(req, res) {
    let target
    try {
      target = new URL(req.url || '/', 'http://localhost')
    } catch {
      sendText(res, 400, 'bad request')
      return
    }
    if (req.method !== 'GET' && req.method !== 'HEAD') {
      res.writeHead(405, { 'content-type': 'text/plain; charset=utf-8', allow: 'GET, HEAD' })
      res.end(req.method === 'HEAD' ? undefined : 'method not allowed')
      return
    }

    let pathname = target.pathname
    if (prefixBase.length > 0) {
      // "/download-page" 本身当作首页，/download-page/... 去掉前缀再匹配。
      if (pathname === prefixBase) pathname = '/'
      else if (pathname.startsWith(prefixBase + '/')) pathname = pathname.slice(prefixBase.length)
      else {
        sendText(res, 404, 'not found')
        return
      }
    }

    if (pathname === '/' || pathname === '/index.html') {
      await servePage(req, res, options, shareDir, catalogPath)
      return
    }
    if (pathname === '/api/items') {
      await serveItems(req, res, options, shareDir, catalogPath)
      return
    }
    const name = decodeName(pathname)
    if (name === undefined) {
      sendText(res, 400, 'bad path')
      return
    }
    await serveFile(req, res, shareDir, catalogPath, name)
  }
}

/** 去掉前导斜杠并解码；空名、多段路径都返回 undefined。 */
function decodeName(pathname) {
  const raw = pathname.replace(/^\//, '')
  if (raw.length === 0) return undefined
  let name
  try {
    name = decodeURIComponent(raw)
  } catch {
    return undefined
  }
  // 单层文件名：任何分隔符都说明调用方在试路径拼接。
  if (name.includes('/') || name.includes('\\') || name === '.' || name === '..') return undefined
  return name
}

/** 渲染并发送首页。 */
async function servePage(req, res, options, shareDir, catalogPath) {
  let items
  try {
    items = listDownloads({ shareDir, catalogPath, baseUrl: undefined }).items
  } catch (error) {
    sendText(res, 500, '登记表读取失败：' + messageOf(error))
    return
  }
  const body = renderPage(items, { lanUrls: options.lanUrls, note: options.note, basePath: options.prefixBase })
  res.writeHead(200, {
    'content-type': 'text/html; charset=utf-8',
    'content-length': String(Buffer.byteLength(body)),
    'cache-control': 'no-store',
  })
  res.end(req.method === 'HEAD' ? undefined : body)
}

/** 发送登记表 JSON（每项带下载 URL）。 */
async function serveItems(req, res, options, shareDir, catalogPath) {
  let listing
  try {
    const baseParam = options.baseUrl !== undefined
      ? options.baseUrl
      : (typeof options.prefixBase === 'string' && options.prefixBase.length > 0 ? options.prefixBase : '')
    listing = listDownloads({ shareDir, catalogPath, baseUrl: baseParam })
  } catch (error) {
    sendJson(res, 500, { ok: false, error: { code: 'catalog-read-failed', message: messageOf(error) } })
    return
  }
  const body = JSON.stringify({
    ok: true,
    title: '局域网下载',
    count: listing.count,
    items: listing.items.map(item => ({
      name: item.name,
      title: item.title,
      tag: item.tag,
      notes: item.notes,
      size: item.size,
      sha256: item.sha256,
      addedAt: item.addedAt,
      url: item.url,
      exists: item.exists,
    })),
  }, null, 2)
  const buffer = Buffer.from(body, 'utf8')
  res.writeHead(200, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': String(buffer.length),
    'cache-control': 'no-store',
  })
  res.end(req.method === 'HEAD' ? undefined : buffer)
}

/** 下载文件：名字必须是登记表里的精确条目，且文件确实在发布目录里。 */
async function serveFile(req, res, shareDir, catalogPath, name) {
  let item
  try {
    const catalog = readCatalog(catalogPath)
    item = catalog.items.find(row => row.name === name)
  } catch (error) {
    sendText(res, 500, '登记表读取失败：' + messageOf(error))
    return
  }
  if (item === undefined) {
    sendText(res, 404, 'not found')
    return
  }
  // 只按登记名拼一次，且要求结果仍在发布目录内（双保险，防止登记表被手改）。
  const full = path.join(path.resolve(shareDir), name)
  if (path.dirname(full) !== path.resolve(shareDir)) {
    sendText(res, 404, 'not found')
    return
  }
  let stat
  try {
    stat = fs.statSync(full)
  } catch {
    sendText(res, 404, 'not found（登记项存在但发布副本丢失，请重新 download_add）')
    return
  }
  if (!stat.isFile()) {
    sendText(res, 404, 'not found')
    return
  }
  res.writeHead(200, downloadHeaders(item, stat.size))
  if (req.method === 'HEAD') {
    res.end()
    return
  }
  // 流式下载优先。注意手机内核把 createReadStream 补成了「明确抛 TypeError」的
  // 桩，所以不能只看 typeof —— 真要调用成功才判为可用。
  if (typeof fs.createReadStream === 'function') {
    try {
      const stream = fs.createReadStream(full)
      if (stream !== null && typeof stream.pipe === 'function') {
        stream.on('error', () => { try { res.destroy() } catch { /* ignore */ } })
        stream.pipe(res)
        return
      }
    } catch { /* 宿主没有流式 IO：回退到整包读 */ }
  }
  // 无流式 API（手机内核降级形态）：整包读出来再一次性写。
  // 只用于小文件；大文件走这条路会把整包放进 JS 内存。
  try {
    const buffer = await fs.promises.readFile(full)
    res.end(buffer)
  } catch {
    try { res.destroy() } catch { /* ignore */ }
  }
}

/** 纯文本响应。 */
export function sendText(res, status, text) {
  const buffer = Buffer.from(String(text), 'utf8')
  res.writeHead(status, {
    'content-type': 'text/plain; charset=utf-8',
    'content-length': String(buffer.length),
    'cache-control': 'no-store',
  })
  res.end(buffer)
}

/** JSON 响应。 */
export function sendJson(res, status, value) {
  const body = Buffer.from(JSON.stringify(value), 'utf8')
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': String(body.length),
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
  })
  res.end(body)
}

/** @returns 错误文本。 */
export function messageOf(error) {
  return error instanceof Error ? error.message : String(error)
}
