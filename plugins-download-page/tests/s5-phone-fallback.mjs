/**
 * dsh-download-page / tests/s5-phone-fallback.mjs —— 手机内核降级形态验证
 *
 * 手机插件宿主的 ctx 形状（见 dsh-core-cpp/src/pluginhost/shims/ctx-compat.js）：
 *   * 没有 ctx.isolate / ctx.plugin（没有隔离 listener 的构造面）；
 *   * ctx.webServer 只有 register({kind,path,handler})，不认 auth 字段，
 *     也没有 registerFallback；
 *   * ctx.get / ctx.provide 落同一张服务表；
 *   * apply(ctx, config) 必须同步返回，返回 Promise 会被判定为不支持。
 *
 * 本用例用同一形状的假 ctx 驱动真实的 apply()，断言：
 *   1. apply 同步返回（不返回 Promise）；
 *   2. 不抛错，且只把 /download-page 前缀路由挂到 GUI 的 webServer 上；
 *   3. 工具注册到 ctx.tools；
 *   4. 拿不到独立 listener 时 state.listenBase 为空，工具的 url 退回相对路径，
 *      且在显著位置给出可读告警（不是静默失败）。
 */

import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

// 仓库根由**本文件路径**相对推导：tests/ -> plugins-download-page/ -> 仓库根。
// （旧版写死占位符，没有任何脚本替换它，所以 6 个套件全部 ERR_MODULE_NOT_FOUND。）
const HERE_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = join(HERE_DIR, '..')
const REPO_ROOT = join(PLUGIN_ROOT, '..')

const PLUGIN = PLUGIN_ROOT
const plugin = await import(pathToFileURL(join(PLUGIN, 'index.js')).href)


let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

/** 造一个手机形状的 ctx：没有 isolate/plugin，webServer 只认 register。 */
function makePhoneCtx() {
  const routes = []
  const tools = []
  const logs = []
  const services = {}
  const ctx = {
    // ctx-compat 提供的门面
    effect(fn) { const d = typeof fn === 'function' ? fn() : undefined; return typeof d === 'function' ? d : () => {} },
    get(name) { return services[name] },
    set(name, value) { services[name] = value; return value },
    provide(name, value) { if (value !== undefined) services[name] = value; return value },
    inject(deps, fn) { if (typeof deps === 'function') fn(deps); else if (typeof fn === 'function') fn(ctx) },
    logger: {
      info: (...args) => logs.push(['info', args.join(' ')]),
      warn: (...args) => logs.push(['warn', args.join(' ')])
    },
    webServer: {
      exact: new Map(),
      prefixes: new Map(),
      register(route) {
        routes.push(route)
        const table = route.kind === 'exact' ? ctx.webServer.exact : ctx.webServer.prefixes
        table.set(route.path, route)
        return () => { table.delete(route.path) }
      }
    },
    tools: {
      register(definition) { tools.push(definition); return () => {} },
      list() { return tools.map(t => ({ name: t.name, description: t.description, parameters: t.parameters })) },
      has(name) { return tools.some(t => t.name === name) },
      unregister() { return true }
    }
    // 刻意不给 isolate / plugin / registerFallback
  }
  services.tools = ctx.tools
  return { ctx, routes, tools, logs }
}

const home = await mkdtemp(join(tmpdir(), 'download-page-phone-'))
const shareDir = join(home, 'share')
const catalogPath = join(shareDir, 'downloads.json')
await mkdir(shareDir, { recursive: true })
const payload = 'phone fixture ' + 'p'.repeat(600)
const source = join(home, 'phone-demo.bin')
await writeFile(source, payload, 'utf8')

const { ctx, routes, tools, logs } = makePhoneCtx()
plugin.state.listenBase = ''
const returned = plugin.apply(ctx, { shareDir, catalogPath, port: 8899 })
check(returned === undefined, 'apply 同步返回 undefined（手机内核拒绝 async apply）')
check(plugin.state.listenBase === '', '手机形态没有独立 listener（listenBase 为空）')

const routePaths = routes.map(r => r.kind + ' ' + r.path)
check(routePaths.length === 1 && routePaths[0] === 'prefix /download-page', '只挂了一条 GUI 前缀路由：' + routePaths.join(', '))
check(routes.every(r => r.handler !== undefined), 'GUI 路由带 handler（手机内核不认 resource）')

const toolNames = tools.map(t => t.name)
for (const expected of ['download_add', 'download_list', 'download_remove']) {
  check(toolNames.includes(expected), '手机形态注册了工具 ' + expected)
}

const warnLines = logs.filter(row => row[0] === 'warn').map(row => row[1])
check(warnLines.some(line => line.includes('独立 listener')), '给出「没有独立 listener」的可读告警')

// 工具在无独立端口时的 URL 退回相对路径（宿主前端同源访问）。
const addTool = tools.find(t => t.name === 'download_add')
const added = await addTool.execute({ path: source, title: '手机演示' }, { toolName: 'download_add' })
check(added.ok === true, '手机形态 download_add 成功')
check(added.url === '/download-page/phone-demo.bin', '无独立端口时 url 退回 GUI 前缀相对路径：' + String(added.url))
check(added.page === null, '无独立端口时 page 为 null（诚实地表示没有局域网地址）')

const listTool = tools.find(t => t.name === 'download_list')
const listed = await listTool.execute({}, { toolName: 'download_list' })
check(listed.ok === true && listed.items.length >= 1, '手机形态 download_list 能读到登记项')

// 用真实 http server 挂上手机路由，验证页面在该前缀下可访问。
const httpModule = await import(pathToFileURL(join(PLUGIN, 'src/http.js')).href)
const { createServer } = await import('node:http')
const handler = httpModule.createHandler({ shareDir, catalogPath, prefixBase: '/download-page' })
const server = createServer((req, res) => { void handler(req, res) })
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
const port = server.address().port
const base = 'http://127.0.0.1:' + String(port)
try {
  const page = await fetch(base + '/download-page/')
  check(page.status === 200, '前缀首页 /download-page/ 返回 200')
  const html = await page.text()
  check(html.includes('手机演示'), '前缀页面渲染登记项')
  check(html.includes('href="/download-page/phone-demo.bin"'), '前缀页面链接带前缀')
  const dl = await fetch(base + '/download-page/phone-demo.bin')
  check(dl.status === 200, '前缀下载返回 200')
  const bytes = Buffer.from(await dl.arrayBuffer())
  check(bytes.length === Buffer.byteLength(payload), '下载字节数 = ' + String(bytes.length))
  const outside = await fetch(base + '/phone-demo.bin')
  check(outside.status === 404, '前缀之外的根路径不响应（只有 GUI 前缀可用）')
} finally {
  await new Promise(resolve => server.close(resolve))
}

await rm(home, { recursive: true, force: true })
console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
process.exit(failures === 0 ? 0 : 1)
