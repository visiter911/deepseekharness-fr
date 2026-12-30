/**
 * dsh-download-page / tests/s1-catalog.mjs —— 登记表的单元级验证
 *
 * 覆盖：新增、漂移（源文件与副本逐字节）、同名覆盖、危险扩展名、并发 add、
 * 原子写（半截 JSON 不会留下）、删除、播种。
 *
 * 每个用例在独立的临时目录里跑，不碰仓库的 _share。
 */

import { createHash } from 'node:crypto'
import { mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

// 仓库根由**本文件路径**相对推导：tests/ -> plugins-download-page/ -> 仓库根。
// （旧版写死占位符，没有任何脚本替换它，所以 6 个套件全部 ERR_MODULE_NOT_FOUND。）
const HERE_DIR = dirname(fileURLToPath(import.meta.url))
const PLUGIN_ROOT = join(HERE_DIR, '..')
const REPO_ROOT = join(PLUGIN_ROOT, '..')

const HERE = PLUGIN_ROOT
const mod = await import(pathToFileURL(join(HERE, 'src/catalog.js')).href)


let failures = 0
function check(condition, what) {
  if (condition) console.log('  ok  ' + what)
  else { failures += 1; console.log('  FAIL ' + what) }
}

const home = await mkdtemp(join(tmpdir(), 'download-page-s1-'))
const shareDir = join(home, 'share')
const catalogPath = join(shareDir, 'downloads.json')
const srcdir = join(home, 'src')
await import('node:fs/promises').then(m => m.mkdir(srcdir, { recursive: true }))

function options() { return { shareDir, catalogPath } }

// ---- 1. 空表 ----
const empty = mod.readCatalog(catalogPath)
check(empty.items.length === 0, '登记表不存在时读成空表')

// ---- 2. add 一个文件 ----
const payload = 'download-page fixture ' + 'x'.repeat(1000)
const source = join(srcdir, 'demo.bin')
await writeFile(source, payload, 'utf8')
const shaOfPayload = createHash('sha256').update(payload).digest('hex')
const added = await mod.addDownload({ path: source, title: '演示包', tag: '测试', notes: ['第一行', '第二行'] }, options())
check(added.ok === true, 'add 成功')
check(added.item.name === 'demo.bin', '发布名 = 源文件 basename')
check(added.item.size === payload.length, 'size = 源文件字节数 ' + String(payload.length))
check(added.item.sha256 === shaOfPayload, 'sha256 与源文件一致 ' + shaOfPayload.slice(0, 12))
const copyStat = await stat(join(shareDir, 'demo.bin'))
check(copyStat.size === payload.length, '副本已落到发布目录且大小一致')
const catalogAfterAdd = mod.readCatalog(catalogPath)
check(catalogAfterAdd.items.length === 1, '登记表里有 1 项')
check(catalogAfterAdd.items[0].title === '演示包', '标题写入登记表')
check(catalogAfterAdd.items[0].notes.length === 2, '说明行写入登记表')

// ---- 3. 删除源文件后副本仍可下载（拷贝而非移动）----
await rm(source)
check((await stat(join(shareDir, 'demo.bin'))).size === payload.length, '删掉源文件后副本仍在')

// ---- 4. 同名重复 add：覆盖，不出现两条 ----
const source2 = join(srcdir, 'demo.bin')
await writeFile(source2, 'second content', 'utf8')
const again = await mod.addDownload({ path: source2, title: '第二版' }, options())
check(again.ok === true && again.replaced === true, '同名 add 走覆盖路径（replaced=true）')
const afterAgain = mod.readCatalog(catalogPath)
check(afterAgain.items.length === 1, '覆盖后仍只有 1 条同名记录')
check(afterAgain.items[0].title === '第二版', '登记项已替换')
const copyContent = await readFile(join(shareDir, 'demo.bin'), 'utf8')
check(copyContent === 'second content', '副本内容已替换')

// ---- 5. 危险扩展名被拒 ----
for (const bad of ['setup.exe', 'run.bat', 'hook.ps1', 'x.vbs', 'x.js', 'x.lnk', 'x.reg', 'a.jar']) {
  const badPath = join(srcdir, bad)
  await writeFile(badPath, 'binary-ish', 'utf8')
  const denied = await mod.addDownload({ path: badPath }, options())
  check(denied.ok === false && denied.error.code === 'dangerous-extension',
    '拒绝危险扩展名 ' + bad + ' [' + (denied.error ? denied.error.code : '?') + ']')
}
for (const good of ['app.apk', 'bundle.zip', 'image.img', 'doc.pdf', 'firmware.tar.gz', 'raw.bin']) {
  const goodPath = join(srcdir, good)
  await writeFile(goodPath, 'ok', 'utf8')
  const accepted = await mod.addDownload({ path: goodPath }, options())
  check(accepted.ok === true, '允许交付物扩展名 ' + good)
}

// ---- 6. 并发 add：两笔同时进来，两条都在登记表且文件都在 ----
const c1 = join(srcdir, 'parallel-a.dat')
const c2 = join(srcdir, 'parallel-b.dat')
await writeFile(c1, 'A'.repeat(200), 'utf8')
await writeFile(c2, 'B'.repeat(300), 'utf8')
const both = await Promise.all([
  mod.addDownload({ path: c1, title: 'A' }, options()),
  mod.addDownload({ path: c2, title: 'B' }, options()),
])
check(both[0].ok === true && both[1].ok === true, '并发 add 两笔都成功')
const afterParallel = mod.readCatalog(catalogPath)
const names = afterParallel.items.map(i => i.name)
check(names.includes('parallel-a.dat') && names.includes('parallel-b.dat'), '并发后两条登记项都在')
check((await stat(join(shareDir, 'parallel-a.dat'))).size === 200, '并发 A 的副本大小正确')
check((await stat(join(shareDir, 'parallel-b.dat'))).size === 300, '并发 B 的副本大小正确')
check(names.filter(n => n === 'parallel-a.dat').length === 1, '并发后没有重复登记项')

// ---- 7. 拒绝路径穿越名与保留名 ----
check(mod.checkName('../evil.apk').ok === false, '拒绝含 .. 的发布名')
check(mod.checkName('a/b.apk').ok === false, '拒绝含路径分隔符的发布名')
check(mod.checkName('downloads.json').ok === false, '拒绝保留名 downloads.json')
check(mod.checkName('DSH-1.9.2.apk.idsig').ok === false, '拒绝 .idsig 签名附属文件')

// ---- 7b. Windows 落盘规则（报告 #16）：保留设备名 / 尾部空格点 / 非法字符 ----
// 保留设备名按**去扩展名的 basename** 比，大小写不敏感：con.txt 也是设备名。
for (const device of ['CON', 'con', 'con.txt', 'Con.zip', 'PRN', 'aux', 'nul', 'NUL.log', 'com1', 'COM9.bin', 'lpt1', 'Lpt9.tar.gz']) {
  const verdict = mod.checkName(device)
  check(verdict.ok === false && verdict.code === 'reserved-name', '拒绝 Windows 保留设备名 ' + device)
}
// 非保留：com0 / com10 / console / lpt0 都不是设备名（只拦 1-9）。
for (const fine of ['com0.bin', 'com10.bin', 'console.txt', 'lpt0.bin', 'auxiliary.txt']) {
  check(mod.checkName(fine).ok === true, '合法名仍然通过 ' + fine)
}
for (const trailing of ['report.txt ', 'report. ', 'a.']) {
  const verdict = mod.checkName(trailing)
  check(verdict.ok === false && verdict.code === 'invalid-filename', '拒绝尾部空格/句点 ' + JSON.stringify(trailing))
}
for (const illegal of ['a:b.txt', 'a*b.txt', 'a?b.txt', 'a"b.txt', 'a<b.txt', 'a>b.txt', 'a|b.txt']) {
  const verdict = mod.checkName(illegal)
  check(verdict.ok === false && verdict.code === 'invalid-filename', '拒绝 Windows 非法字符 ' + illegal)
}
// 合法名不受影响（回归底线）。
for (const fine of ['DSH-1.9.23.apk', 'dsh-1.9.23-x86_64.apk', '插件说明 v2.txt', 'a.b.c.bin']) {
  check(mod.checkName(fine).ok === true, '合法名通过 ' + fine)
}

// ---- 8. 删除 ----
const removed = await mod.removeDownload('demo.bin', options())
check(removed.ok === true && removed.fileDeleted === true, 'remove 删掉登记项与副本')
check(mod.readCatalog(catalogPath).items.some(i => i.name === 'demo.bin') === false, '登记表里已无该项')

// ---- 9. 损坏的登记表报错而不是静默重置 ----
await writeFile(catalogPath, '{ broken', 'utf8')
let threw = false
try { mod.readCatalog(catalogPath) } catch { threw = true }
check(threw === true, '损坏的登记表抛错（不静默清空）')

// ---- 10. 播种：登记表不存在时扫 .apk（只收 .apk）----
await rm(catalogPath, { force: true })
await writeFile(join(shareDir, 'seed.apk'), 'apk-bytes', 'utf8')
await writeFile(join(shareDir, 'notes.txt'), 'not-an-apk', 'utf8')
const seeded = mod.seedCatalogIfAbsent(shareDir, catalogPath, {})
const seededCatalog = mod.readCatalog(catalogPath)
const seedNames = seededCatalog.items.map(i => i.name)
check(seeded.seeded === true, '登记表不存在时会播种')
check(seedNames.every(n => n.toLowerCase().endsWith('.apk')),
  '播种只登记 .apk（实际 ' + String(seeded.count) + ' 项：' + seedNames.join(', ') + '）')
check(seedNames.includes('seed.apk'), '新出现的 apk 被登记')
check(seedNames.includes('notes.txt') === false, '非 .apk 文件不被自动登记')
const reseeded = mod.seedCatalogIfAbsent(shareDir, catalogPath, {})
check(reseeded.seeded === false, '登记表已存在时不再播种')

await rm(home, { recursive: true, force: true })
console.log(failures === 0 ? 'PASS' : 'FAIL ' + String(failures))
if (failures !== 0) process.exitCode = 1
