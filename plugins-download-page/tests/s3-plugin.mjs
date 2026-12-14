/**
 * dsh-download-page / tests/s3-plugin.mjs —— 插件形态验证（真实 Cordis + 真实 WebServer）
 *
 * 证明三件事：
 *   1. apply() 在真实 Cordis 下装载完成，工具真的注册进 ToolsService；
 *   2. GUI listener 上出现 /download-page 前缀路由（手机降级形态）；
 *   3. 隔离出来的 8899 listener 上 / 与 /api/items 与 /<文件名> 全部可用，
 *      且 GUI listener 上看不到这些根路由（隔离生效）。
 *
 * 用随机高位端口，避免与仓库里正在跑的 8899 / 截图脚本冲突。
 */

import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

// 桌面版 DSH 的安装目录：由环境变量 DSH_INSTALL_DIR 指定，缺省按 Windows 常见位置拼。
// （开源脱敏：原先硬编码了作者本机的 C:/Users/<name>/AppData/... 路径。）
const DSH_INSTALL = process.env.DSH_INSTALL_DIR
  ?? join(process.env.LOCALAPPDATA ?? join(process.env.USERPROFILE ?? '.', 'AppData', 'Local'), 'Programs', 'DeepSeek Harness', 'resources', 'app', 'dsh')
const DSH_MODULES = DSH_INSTALL + '/node_modules'
const PLUGIN = '<REPO_ROOT>/plugins-download-page'
const load = specifier => import(pathToFileURL(DSH_MODULES + specifier).href)
const loadPlugin = path => import(pathToFileURL(PLUGIN + path).href)

let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

const { Context } = await load('/@deepseek-ai/cordis/lib/index.js')
const WebServer = (await load('/@deepseek-ai/dsh-host-webserver/lib/index.js')).default
const SystemPrompt = (await load('/@deepseek-ai/dsh-system-prompt/lib/index.js')).SystemPrompt
const ToolsService = (await load('/@deepseek-ai/dsh-tools/lib/index.js')).ToolsService

const home = await mkdtemp(join(tmpdir(), 'download-page-plugin-'))
const shareDir = join(home, 'share')
const srcdir = join(home, 'src')
await mkdir(srcdir, { recursive: true })
const catalogPath = join(shareDir, 'downloads.json')
const payload = 'plugin fixture ' + 'z'.repeat(2048)
const source = join(srcdir, 'plugin-demo.bin')
await writeFile(source, payload, 'utf8')

const ctx = new Context()
// 1) 先起 GUI listener：这是 inject:['webServer'] 的前置条件。
await ctx.plugin(WebServer, { host: '127.0.0.1', port: 0 }).await()
const guiPort = ctx.webServer.port
check(guiPort > 0, 'GUI listener 已绑定端口 ' + String(guiPort))

// 2) 再挂 tools 服务（它 inject systemPrompt，所以先把 systemPrompt 装上）。
await ctx.plugin(SystemPrompt, {}).await()
await ctx.plugin(ToolsService, {}).await()
const tools = ctx.get('tools')
check(tools !== undefined, 'tools 服务可用')

const plugin = await loadPlugin('/index.js')
const port = 39000 + Math.floor(Math.random() * 600)
let fiber
try {
  fiber = ctx.plugin(plugin, { host: '127.0.0.1', port, shareDir, catalogPath })
  await fiber.await?.()
  check(true, '插件 apply() 在 Cordis 下装载完成')
} catch (error) {
  check(false, '插件 apply() 抛错：' + (error instanceof Error ? error.message : String(error)))
}

// 3) 等隔离 listener 绑上端口。
let base = ''
for (let attempt = 0; attempt < 100 && base.length === 0; attempt += 1) {
  await new Promise(resolve => setTimeout(resolve, 30))
  if (plugin.state.listenBase.length > 0) base = plugin.state.listenBase
}
check(base === 'http://127.0.0.1:' + String(port), '隔离 listener 回填了基址 ' + base)

// 4) 工具真的在 ToolsService 里。
const names = tools.schemas().map(row => row.name)
for (const expected of ['download_add', 'download_list', 'download_remove']) {
  check(names.includes(expected), '工具已注册：' + expected)
}

// 5) 直接调 execute，验证工具行为（不经过模型）。
const addResult = await tools.get('download_add').execute({
  path: source, title: '插件演示', tag: '测试', notes: ['来自插件形态的说明'],
}, { toolName: 'download_add' })
check(addResult !== null && addResult.ok === true, 'download_add.execute 成功')
check(addResult.size === Buffer.byteLength(payload), '返回 size = ' + String(addResult.size))
check(typeof addResult.sha256 === 'string' && addResult.sha256.length === 64, '返回 64 位 sha256')
check(addResult.url === base + '/plugin-demo.bin', '返回绝对下载 URL ' + String(addResult.url))

const listResult = await tools.get('download_list').execute({}, { toolName: 'download_list' })
check(listResult.ok === true && listResult.count >= 1, 'download_list 看到 ' + String(listResult.count) + ' 项')
const listed = listResult.items.find(item => item.name === 'plugin-demo.bin')
check(listed !== undefined, 'download_list 里有刚登记的文件')
check(listed.exists === true, 'download_list 标明副本存在')

// 6) 隔离 listener 上的 HTTP 面。
const page = await fetch(base + '/')
check(page.status === 200, '8899 listener GET / 返回 200')
const html = await page.text()
check(html.includes('插件演示'), '页面渲染出工具登记的内容')

const api = await fetch(base + '/api/items')
check(api.status === 200, '8899 listener GET /api/items 返回 200')
const apiJson = await api.json()
check(apiJson.items.some(item => item.name === 'plugin-demo.bin'), 'API 里能看到刚登记的文件')
// 独立 listener 不知道设备侧可达的主机名，API 给出根相对路径（客户端按当前 origin 解析）。
check(apiJson.items.every(item => typeof item.url === 'string' && item.url.startsWith('/')), 'API 的 url 是根相对路径')

const dl = await fetch(base + '/plugin-demo.bin')
check(dl.status === 200, '8899 listener 下载返回 200')
const got = Buffer.from(await dl.arrayBuffer())
check(got.length === Buffer.byteLength(payload), '下载字节数 = ' + String(got.length))
check(got.toString('utf8') === payload, '下载内容逐字节一致')

const head = await fetch(base + '/plugin-demo.bin', { method: 'HEAD' })
check(Number(head.headers.get('content-length')) === Buffer.byteLength(payload), 'HEAD content-length 对得上')

// 7) GUI listener 上看不到根路径下载页 / 根下载（隔离生效），但能看到 /download-page。
const guiRoot = await fetch('http://127.0.0.1:' + String(guiPort) + '/plugin-demo.bin')
check(guiRoot.status === 404, 'GUI listener 的 /plugin-demo.bin 是 404（隔离生效）')
const guiPage = await fetch('http://127.0.0.1:' + String(guiPort) + '/download-page/')
check(guiPage.status === 200, 'GUI listener 的 /download-page/ 返回 200（降级路由）')
const guiHtml = await guiPage.text()
check(guiHtml.includes('插件演示'), '降级页面也能列出登记项')
const guiDl = await fetch('http://127.0.0.1:' + String(guiPort) + '/download-page/plugin-demo.bin')
check(guiDl.status === 200, '降级路由也能下载文件')
check(guiHtml.includes('href="/download-page/'), '降级页面的下载链接带前缀')

// 8) 卸载：路由与 listener 一起消失。
try {
  await fiber.dispose?.()
  check(true, '插件可干净卸载')
} catch (error) {
  check(false, '卸载抛错：' + (error instanceof Error ? error.message : String(error)))
}

await rm(home, { recursive: true, force: true })
console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
// 根 WebServer 还开着（GUI listener），不主动销毁的话 node 进程会挂住。
try { await ctx.fiber.dispose() } catch { /* ignore */ }
process.exit(failures === 0 ? 0 : 1)
