/**
 * dsh-download-page / tests/s2-http.mjs —— 页面与下载接口的端到端验证
 *
 * 用一个真实 http server（与 cli.js 同一套 createHandler）验证：
 *   首页 200、/api/items JSON、下载 200 且逐字节一致、HEAD 的 content-length
 *   与磁盘一致、未登记名字 404、路径穿越 404/400、危险扩展名不出现。
 */

import { createHash } from 'node:crypto'
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

// 仓库根由**本文件路径**相对推导：tests/ -> plugins-download-page/ -> 仓库根。
// （旧版写死占位符，没有任何脚本替换它，所以 6 个套件全部 ERR_MODULE_NOT_FOUND。）
const HERE_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = join(HERE_DIR, '..')
const REPO_ROOT = join(PLUGIN_ROOT, '..')

const HERE = PLUGIN_ROOT
const catalogModule = await import(pathToFileURL(join(HERE, 'src/catalog.js')).href)
const httpModule = await import(pathToFileURL(join(HERE, 'src/http.js')).href)


let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

const home = await mkdtemp(join(tmpdir(), 'download-page-s2-'))
const shareDir = join(home, 'share')
const srcdir = join(home, 'src')
await mkdir(srcdir, { recursive: true })
const catalogPath = join(shareDir, 'downloads.json')

const textPayload = '下载页测试文件\n' + 'y'.repeat(4096)
const textSource = join(srcdir, 'demo.txt')
await writeFile(textSource, textPayload, 'utf8')
const textSha = createHash('sha256').update(textPayload).digest('hex')

// 一个足够大的二进制文件，验证下载内容逐字节一致（不是只看长度）。
const binary = Buffer.from(Array.from({ length: 65536 }, (_, i) => (i * 7) % 256))
const binarySource = join(srcdir, 'big.bin')
await writeFile(binarySource, binary)
const binarySha = createHash('sha256').update(binary).digest('hex')

const addedText = await catalogModule.addDownload({ path: textSource, title: '文本示例', tag: '测试', notes: ['第一行说明'] }, { shareDir, catalogPath })
const addedBinary = await catalogModule.addDownload({ path: binarySource, title: '二进制示例' }, { shareDir, catalogPath })
check(addedText.ok === true && addedBinary.ok === true, '两个测试文件登记成功')

const handler = httpModule.createHandler({ shareDir, catalogPath, baseUrl: '' })
const server = createServer((req, res) => { void handler(req, res) })
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
const port = server.address().port
const origin = 'http://127.0.0.1:' + String(port)
console.log('    监听 127.0.0.1:' + String(port))

try {
  // ---- 首页 ----
  const home = await fetch(origin + '/')
  check(home.status === 200, 'GET / 返回 200')
  check((home.headers.get('content-type') || '').includes('text/html'), '首页 content-type 是 text/html')
  const html = await home.text()
  check(html.includes('文本示例'), '首页渲染出登记项标题')
  check(html.includes('第一行说明'), '首页渲染出说明行')
  check(html.includes('demo.txt'), '首页出现文件名')

  // ---- /api/items ----
  const api = await fetch(origin + '/api/items')
  check(api.status === 200, 'GET /api/items 返回 200')
  const json = await api.json()
  check(json.ok === true && json.count >= 2, 'JSON 里有两项（count=' + String(json.count) + '）')
  const demo = json.items.find(item => item.name === 'demo.txt')
  check(demo !== undefined, 'JSON 里有 demo.txt')
  check(demo.sha256 === textSha, 'JSON 里的 sha256 与源一致 ' + String(demo.sha256).slice(0, 12))
  check(demo.url === '/demo.txt', 'JSON 的 url 是根相对路径')
  check(demo.exists === true, 'JSON 标明发布副本存在')

  // ---- 下载：逐字节一致 ----
  const dl = await fetch(origin + '/demo.txt')
  check(dl.status === 200, 'GET /demo.txt 返回 200')
  check((dl.headers.get('content-type') || '').includes('text/plain'), 'txt 的 content-type')
  check((dl.headers.get('content-disposition') || '').includes('demo.txt'), '带 attachment 文件名')
  const bytes = await dl.arrayBuffer()
  const gotSha = createHash('sha256').update(Buffer.from(bytes)).digest('hex')
  check(bytes.byteLength === Buffer.byteLength(textPayload), '下载字节数 = 源文件字节数 ' + String(bytes.byteLength))
  check(gotSha === textSha, '下载内容 sha256 与源一致 ' + gotSha.slice(0, 12))

  const big = await fetch(origin + '/big.bin')
  const bigBytes = await big.arrayBuffer()
  check(big.status === 200 && bigBytes.byteLength === binary.length, '大二进制下载完整 ' + String(bigBytes.byteLength) + ' 字节')
  check(createHash('sha256').update(Buffer.from(bigBytes)).digest('hex') === binarySha, '大二进制下载逐字节一致')

  // ---- HEAD：有长度、无体 ----
  const head = await fetch(origin + '/big.bin', { method: 'HEAD' })
  check(head.status === 200, 'HEAD /big.bin 返回 200')
  check(Number(head.headers.get('content-length')) === binary.length, 'HEAD 的 content-length = ' + String(head.headers.get('content-length')))
  const headBody = await head.text()
  check(headBody.length === 0, 'HEAD 没有响应体')

  // ---- 未登记 / 穿越 / 方法 ----
  const missing = await fetch(origin + '/nope.bin')
  check(missing.status === 404, '未登记文件名返回 404')
  const traversal = await fetch(origin + '/../_fw.ps1')
  check(traversal.status === 404 || traversal.status === 400, '路径穿越被拒（' + String(traversal.status) + '）')
  const encoded = await fetch(origin + '/%2e%2e%2fdemo.txt')
  check(encoded.status === 400 || encoded.status === 404, '编码后的穿越名被拒（' + String(encoded.status) + '）')
  const post = await fetch(origin + '/', { method: 'POST' })
  check(post.status === 405, 'POST / 返回 405')

  // ---- 危险扩展名不会出现在页面 ----
  const badPath = join(srcdir, 'setup.exe')
  await writeFile(badPath, 'MZ', 'utf8')
  const denied = await catalogModule.addDownload({ path: badPath }, { shareDir, catalogPath })
  check(denied.ok === false, '危险扩展名无法登记，因此不会出现在页面')
  const page2 = await (await fetch(origin + '/')).text()
  check(page2.includes('setup.exe') === false, '页面上没有 setup.exe')
} finally {
  await new Promise(resolve => server.close(resolve))
}

await rm(home, { recursive: true, force: true })
console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
if (failures !== 0) process.exitCode = 1
