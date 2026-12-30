/**
 * dsh-download-page / tests/s4-cli.mjs —— CLI 形态验证（真实子进程 + 真实端口）
 *
 * 证明 node src/cli.js <port> 与插件形态共用同一套渲染/接口：
 *   首页 200、/api/items JSON、三个现存 apk 的 HEAD 200 且 content-length 与磁盘一致。
 *
 * 用随机高位端口，避免占用仓库里正在跑的 8899。
 */

import { spawn } from 'node:child_process'
import { stat } from 'node:fs/promises'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

// 仓库根由**本文件路径**相对推导：tests/ -> plugins-download-page/ -> 仓库根。
// （旧版写死占位符，没有任何脚本替换它，所以 6 个套件全部 ERR_MODULE_NOT_FOUND。）
const HERE_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = join(HERE_DIR, '..')
const REPO_ROOT = join(PLUGIN_ROOT, '..')

const PLUGIN = PLUGIN_ROOT
const SHARE = join(REPO_ROOT, '_share')
const catalogModule = await import(pathToFileURL(join(PLUGIN, 'src/catalog.js')).href)


let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

const port = 40000 + Math.floor(Math.random() * 900)
const child = spawn(process.execPath, [join(PLUGIN, 'src', 'cli.js'), String(port)], {
  cwd: PLUGIN,
  stdio: ['ignore', 'pipe', 'pipe'],
})
let stdout = ''
let stderr = ''
child.stdout.on('data', chunk => { stdout += chunk })
child.stderr.on('data', chunk => { stderr += chunk })

const base = 'http://127.0.0.1:' + String(port)
let ready = false
for (let attempt = 0; attempt < 120 && !ready; attempt += 1) {
  await new Promise(resolve => setTimeout(resolve, 50))
  try {
    const probe = await fetch(base + '/api/items')
    ready = probe.status === 200
  } catch { /* 还没起来 */ }
}
check(ready, 'CLI 在端口 ' + String(port) + ' 上可达')
check(stdout.includes('下载页地址'), 'CLI 打印了下载页地址')

try {
  const page = await fetch(base + '/')
  check(page.status === 200, 'GET / 返回 200')
  const html = await page.text()
  check(html.includes('局域网下载'), '首页标题正确')
  const catalog = catalogModule.readCatalog(join(SHARE, 'downloads.json'))
  for (const item of catalog.items) {
    check(html.includes(item.name), '首页收录 ' + item.name)
  }

  const api = await fetch(base + '/api/items')
  check(api.status === 200, 'GET /api/items 返回 200')
  const json = await api.json()
  check(json.ok === true && json.count === catalog.items.length,
    'API 项数 = 登记表项数 ' + String(json.count))

  // 三个现存 apk：HEAD 200 + content-length 与磁盘一致 + GET 真实字节数。
  const legacy = ['DSH-1.9.2-arm64-v8a.apk', 'DSH-1.9.2-x86_64.apk', 'DSH-1.9.2.apk']
  for (const name of legacy) {
    const diskSize = (await stat(join(SHARE, name))).size
    const head = await fetch(base + '/' + name, { method: 'HEAD' })
    check(head.status === 200, 'HEAD /' + name + ' 返回 200')
    const length = Number(head.headers.get('content-length'))
    check(length === diskSize, name + ' HEAD content-length ' + String(length) + ' = 磁盘 ' + String(diskSize))
    check((head.headers.get('content-type') || '').includes('android.package-archive'),
      name + ' 的 content-type 是 APK 类型')
  }
  const one = await fetch(base + '/DSH-1.9.2.apk')
  check(one.status === 200, 'GET /DSH-1.9.2.apk 返回 200')
  check(Number(one.headers.get('content-length')) === 44257224, 'GET 的 content-length = 44257224')
  const bytes = await one.arrayBuffer()
  check(bytes.byteLength === 44257224, '实际下载字节数 = ' + String(bytes.byteLength))
} finally {
  child.kill('SIGTERM')
  await new Promise(resolve => child.once('exit', resolve))
}

console.log('    子进程退出码 ' + String(child.exitCode))
if (stderr.length > 0) console.log('    stderr: ' + stderr.trim().split('\n').slice(0, 3).join(' | '))

console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
process.exit(failures === 0 ? 0 : 1)
