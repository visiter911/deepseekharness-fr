/**
 * dsh-download-page / tests/s6-concurrency.mjs —— 双进程并发写登记表
 *
 * 进程内串行只覆盖同进程。这里起两个**独立 node 进程**同时 add，验证磁盘上的
 * 登记表最终包含两条（读回校验 + 重试的路径）。
 */

import { spawn } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

// 仓库根由**本文件路径**相对推导：tests/ -> plugins-download-page/ -> 仓库根。
// （旧版写死占位符，没有任何脚本替换它，所以 6 个套件全部 ERR_MODULE_NOT_FOUND。）
const HERE_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = join(HERE_DIR, '..')
const REPO_ROOT = join(PLUGIN_ROOT, '..')

const PLUGIN = PLUGIN_ROOT
const catalogModule = await import(pathToFileURL(join(PLUGIN, 'src/catalog.js')).href)


let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

const home = await mkdtemp(join(tmpdir(), 'download-page-s6-'))
const shareDir = join(home, 'share')
const srcdir = join(home, 'src')
await mkdir(srcdir, { recursive: true })
const catalogPath = join(shareDir, 'downloads.json')

const a = join(srcdir, 'proc-a.dat')
const b = join(srcdir, 'proc-b.dat')
await writeFile(a, 'A'.repeat(1000))
await writeFile(b, 'B'.repeat(2000))

/** 写一个最小的 add 子进程脚本（只调 catalog.js，不加载插件）。 */
const script = join(home, 'add.mjs')
await writeFile(script, [
  'import { pathToFileURL } from "node:url"',
  'const mod = await import(pathToFileURL(' + JSON.stringify(join(PLUGIN, 'src', 'catalog.js')) + ').href)',
  'const result = await mod.addDownload({ path: process.argv[2], title: process.argv[3] }, {',
  '  shareDir: ' + JSON.stringify(shareDir) + ',',
  '  catalogPath: ' + JSON.stringify(catalogPath) + ',',
  '})',
  'console.log(JSON.stringify(result))',
].join('\n'), 'utf8')

function run(childScript, args) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [childScript, ...args], { stdio: ['ignore', 'pipe', 'pipe'] })
    let out = ''
    let err = ''
    child.stdout.on('data', chunk => { out += chunk })
    child.stderr.on('data', chunk => { err += chunk })
    child.on('error', reject)
    child.on('exit', code => {
      if (code !== 0) reject(new Error('child exit ' + String(code) + ': ' + err))
      else resolve(out)
    })
  })
}

const [ta, tb] = await Promise.all([
  run(script, [a, '进程 A']),
  run(script, [b, '进程 B']),
])
check(ta.includes('"ok":true'), '进程 A 的 add 成功')
check(tb.includes('"ok":true'), '进程 B 的 add 成功')

const catalog = catalogModule.readCatalog(catalogPath)
const names = catalog.items.map(row => row.name)
check(names.includes('proc-a.dat') && names.includes('proc-b.dat'),
  '两个独立进程的登记项都在：' + names.join(', '))
check((await stat(join(shareDir, 'proc-a.dat'))).size === 1000, 'A 的副本大小正确')
check((await stat(join(shareDir, 'proc-b.dat'))).size === 2000, 'B 的副本大小正确')
check((await readFile(catalogPath, 'utf8')).trim().endsWith('}'), '登记表是完整 JSON（没有半截）')

await rm(home, { recursive: true, force: true })
console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
process.exit(failures === 0 ? 0 : 1)
