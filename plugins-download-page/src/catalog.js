/**
 * dsh-download-page / src/catalog.js —— 下载项登记表（读写 JSON，替代硬编码 NOTES）
 *
 * 设计要点：
 *   1. 登记表是唯一事实来源：页面与 /api/items 都只读它，不再硬编码文案。
 *   2. 写入原子：先写 <file>.tmp-<rand>，再 rename 覆盖；半截 JSON 永不落地。
 *   3. 进程内串行 + 读回校验重试：两个 agent 同时 add 不会互相覆盖；即便另一个
 *      进程（CLI 与插件同时跑）在两次读写之间插入，也会重试而不是丢项。
 *   4. 发布用**拷贝**：源文件被删/被改动不会让下载 404；拷贝后再算 hash，
 *      hash 描述的是"实际被下载的那份字节"。
 *   5. 手机端降级：crypto.createHash 在手机内核里明确抛 TypeError，
 *      此时 hashFile() 返回 null，登记项 sha256 为 null（页面显示"未计算"），
 *      不假装算过。
 *
 * 本文件同时被插件（index.js）与 CLI（src/cli.js）复用。
 */

import fs from 'node:fs'
import path from 'node:path'
import crypto from 'node:crypto'

/** 登记表文件名（与发布目录同级）。 */
export const CATALOG_NAME = 'downloads.json'
/** 登记表版本号：字段结构变更时递增。 */
export const CATALOG_VERSION = 1

/**
 * 拒绝的扩展名：这些后缀在 Windows / macOS 上双击即执行或被系统当安装包。
 * 取舍理由见 README「文件类型策略」：本页是下载柜，威胁是"收下的设备打开就执行"，
 * 而不是"字节传输被篡改"。apk/zip/tar.gz/bin/img/pdf 等交付物一律放行。
 */
export const DENIED_EXTENSIONS = [
  // Windows 可执行 / 安装 / 驱动
  '.exe', '.msi', '.msp', '.com', '.scr', '.pif', '.cpl', '.sys', '.drv',
  // 脚本与脚本宿主（双击即跑）
  '.bat', '.cmd', '.ps1', '.psm1', '.psd1', '.vbs', '.vbe', '.js', '.jse',
  '.wsf', '.wsh', '.wsc', '.hta', '.lnk', '.url', '.reg', '.inf', '.scf',
  // 其它双击即装载的容器
  '.gadget', '.application', '.jar',
]

/** 保留文件名：与页面/接口/内部状态同名会让路由与登记表自相矛盾。 */
export const RESERVED_NAMES = ['downloads.json', 'index.html', 'api', 'health']

/** notes 上限：页面卡片与 JSON 都不该被一条说明撑爆。 */
export const MAX_NOTES = 20
export const MAX_NOTE_CHARS = 500
/** 文件名长度上限（Windows MAX_PATH 的安全余量）。 */
export const MAX_NAME_CHARS = 200

/** Windows 保留设备名（大小写不敏感，比较时去扩展名）。 */
export const WINDOWS_DEVICE_NAMES = [
  'con', 'prn', 'aux', 'nul',
  'com1', 'com2', 'com3', 'com4', 'com5', 'com6', 'com7', 'com8', 'com9',
  'lpt1', 'lpt2', 'lpt3', 'lpt4', 'lpt5', 'lpt6', 'lpt7', 'lpt8', 'lpt9',
]

/** 内部状态/签名附属文件的后缀，禁止登记。 */
const INTERNAL_SUFFIXES = ['.tmp', '.idsig']

/**
 * 校验一个"发布名"。发布名就是源文件的 basename，不接受调用方另起名字。
 * @param name - 候选文件名。
 * @returns {ok:true} 或 {ok:false, code, message}。
 */
export function checkName(name) {
  if (typeof name !== 'string' || name.length === 0) {
    return { ok: false, code: 'invalid-filename', message: '文件名不能为空' }
  }
  if (name.length > MAX_NAME_CHARS) {
    return { ok: false, code: 'invalid-filename', message: '文件名超过 ' + MAX_NAME_CHARS + ' 个字符：' + name.slice(0, 40) + '…' }
  }
  if (name === '.' || name === '..') {
    return { ok: false, code: 'invalid-filename', message: '文件名不能是 "." 或 ".."' }
  }
  if (name.includes('/') || name.includes('\\')) {
    return { ok: false, code: 'invalid-filename', message: '发布名只能是单层文件名，不能含路径分隔符：' + name }
  }
  if (/[\u0000-\u001f]/.test(name)) {
    return { ok: false, code: 'invalid-filename', message: '文件名含控制字符：' + JSON.stringify(name) }
  }
  if (name.startsWith('.')) {
    return { ok: false, code: 'invalid-filename', message: '不接受隐藏文件名（以 "." 开头）：' + name }
  }
  // Windows 落盘规则（本页产出的文件常常经 Windows 客户端下载/解压，名字必须在那里也合法）：
  //   * 保留设备名 CON/PRN/AUX/NUL/COM1-9/LPT1-9 —— 按**去扩展名的 basename**比，
  //     大小写不敏感（`con.txt`、`Com1.zip` 同样是设备名）；
  //   * 尾部空格或点会让 Windows 在写盘时悄悄改名/截断，直接不接受；
  //   * `:*?"<>|` 在 Windows 上不能出现在文件名里（冒号还会被当成 NTFS 数据流分隔）。
  const baseName = name.split('.')[0].toLowerCase()
  if (WINDOWS_DEVICE_NAMES.includes(baseName)) {
    return { ok: false, code: 'reserved-name', message: 'Windows 保留设备名不能登记：' + name }
  }
  if (name.endsWith(' ') || name.endsWith('.')) {
    return { ok: false, code: 'invalid-filename', message: '文件名不能以空格或句点结尾：' + JSON.stringify(name) }
  }
  if (/[:*?"<>|]/.test(name)) {
    return { ok: false, code: 'invalid-filename', message: '文件名含 Windows 非法字符（: * ? " < > |）：' + name }
  }
  if (RESERVED_NAMES.includes(name.toLowerCase())) {
    return { ok: false, code: 'reserved-name', message: '保留名不能登记：' + name }
  }
  const lower = name.toLowerCase()
  for (const suffix of INTERNAL_SUFFIXES) {
    if (lower.endsWith(suffix)) {
      return { ok: false, code: 'reserved-name', message: '不接受内部状态/签名附属文件：' + name }
    }
  }
  const ext = extensionOf(lower)
  if (DENIED_EXTENSIONS.includes(ext)) {
    return {
      ok: false,
      code: 'dangerous-extension',
      message: '拒绝可执行/危险扩展名 ' + ext + '：' + name + '（本下载页不允许登记双击即执行的类型）',
    }
  }
  return { ok: true }
}

/** @returns 小写扩展名（".tar.gz" 归到 ".gz"；只看最后一个点）。 */
export function extensionOf(name) {
  const base = String(name)
  const at = base.lastIndexOf('.')
  if (at < 0) return ''
  return base.slice(at).toLowerCase()
}

/** @returns 源路径的 basename，用于登记名。 */
export function publishNameOf(sourcePath) {
  return path.basename(String(sourcePath))
}

/** @returns 登记表的空形态。 */
export function emptyCatalog() {
  return { version: CATALOG_VERSION, items: [] }
}

/**
 * 读登记表。文件不存在时返回空表（不是错误：首次启动就是这个状态）。
 * @throws 文件存在但不是合法登记表 —— 静默重置会丢光所有登记项。
 */
export function readCatalog(catalogPath) {
  let text
  try {
    text = fs.readFileSync(catalogPath, 'utf8')
  } catch (error) {
    if (error && error.code === 'ENOENT') return emptyCatalog()
    throw new Error('download-page: 读登记表失败 ' + catalogPath + '：' + messageOf(error))
  }
  let parsed
  try {
    parsed = JSON.parse(text)
  } catch (error) {
    throw new Error('download-page: 登记表不是合法 JSON ' + catalogPath + '：' + messageOf(error))
  }
  if (parsed === null || typeof parsed !== 'object' || !Array.isArray(parsed.items)) {
    throw new Error('download-page: 登记表缺少 items 数组 ' + catalogPath)
  }
  const items = []
  for (const row of parsed.items) {
    if (row === null || typeof row !== 'object' || typeof row.name !== 'string' || row.name.length === 0) {
      throw new Error('download-page: 登记表里有缺少 name 的条目 ' + catalogPath)
    }
    items.push(normalizeItem(row))
  }
  return { version: Number(parsed.version) || CATALOG_VERSION, items }
}

/** 把读出来的条目补齐成固定形状（缺字段不致命）。 */
export function normalizeItem(row) {
  return {
    name: String(row.name),
    title: typeof row.title === 'string' && row.title.length > 0 ? row.title : String(row.name),
    tag: typeof row.tag === 'string' ? row.tag : '',
    notes: Array.isArray(row.notes) ? row.notes.filter(n => typeof n === 'string') : [],
    size: Number(row.size) >= 0 ? Number(row.size) : 0,
    sha256: typeof row.sha256 === 'string' && /^[0-9a-f]{64}$/.test(row.sha256) ? row.sha256 : null,
    addedAt: Math.floor(Number(row.addedAt)) || 0,
  }
}

/**
 * 原子写登记表：tmp 写入 + rename。
 * 目录不存在时先建（首次 add 可能早于任何启动副作用）。
 */
export function writeCatalog(catalogPath, catalog) {
  const dir = path.dirname(catalogPath)
  try {
    fs.mkdirSync(dir, { recursive: true })
  } catch (error) {
    throw new Error('download-page: 建目录失败 ' + dir + '：' + messageOf(error))
  }
  const temporary = catalogPath + '.tmp-' + randomHex(6)
  try {
    fs.writeFileSync(temporary, JSON.stringify(catalog, null, 2) + '\n', 'utf8')
    fs.renameSync(temporary, catalogPath)
  } catch (error) {
    try { fs.rmSync(temporary, { force: true }) } catch { /* 清理失败不掩盖原始错误 */ }
    throw new Error('download-page: 写登记表失败 ' + catalogPath + '：' + messageOf(error))
  }
}

/**
 * 进程内串行队列：所有"读-改-写登记表"的动作都经过它。
 * 多个 agent 同时 download_add 时，第二笔读到的必然是第一笔写完的文件。
 * @param task - 返回 Promise 的动作。
 * @returns task 的结果。
 */
export function serialize(task) {
  const run = tail.then(() => task(), () => task())
  tail = run.then(() => undefined, () => undefined)
  return run
}
let tail = Promise.resolve()

/**
 * 首次启动播种：登记表不存在时扫一遍发布目录，把 .apk 登记进去。
 * 只收 .apk —— 这是旧 CLI 的全部行为，其它历史文件（日志、.idsig、脚本）
 * 不该因为一次自动扫描就出现在下载页上；要上架它们请显式 download_add。
 * @param seedNotes - 旧 NOTES 表：name -> {title, tag, notes}。
 * @returns {seeded, count}。
 */
export function seedCatalogIfAbsent(shareDir, catalogPath, seedNotes = {}) {
  if (fs.existsSync(catalogPath)) {
    const catalog = readCatalog(catalogPath)
    return { seeded: false, count: catalog.items.length }
  }
  let entries
  try {
    entries = fs.readdirSync(shareDir)
  } catch {
    entries = []
  }
  const items = []
  for (const name of entries) {
    if (!name.toLowerCase().endsWith('.apk')) continue
    const full = path.join(shareDir, name)
    let stat
    try { stat = fs.statSync(full) } catch { continue }
    if (!stat.isFile()) continue
    const note = seedNotes[name] || {}
    items.push({
      name,
      title: typeof note.title === 'string' && note.title.length > 0 ? note.title : name,
      tag: typeof note.tag === 'string' ? note.tag : '',
      notes: Array.isArray(note.notes) ? note.notes.filter(n => typeof n === 'string') : [],
      size: stat.size,
      sha256: hashFileSync(full),
      addedAt: Math.floor(Number(stat.mtimeMs)) || Date.now(),
    })
  }
  items.sort((a, b) => b.addedAt - a.addedAt)
  const catalog = { version: CATALOG_VERSION, items }
  writeCatalog(catalogPath, catalog)
  return { seeded: true, count: items.length }
}

/**
 * 同步 hash：只在真有 crypto.createHash 时读文件。
 * 手机端 createHash 抛 TypeError，直接返回 null（不把 55 MB 读进 QuickJS 内存）。
 */
export function hashFileSync(file) {
  let hash
  try {
    hash = crypto.createHash('sha256')
  } catch {
    return null
  }
  try {
    return hash.update(fs.readFileSync(file)).digest('hex')
  } catch {
    return null
  }
}

/**
 * 异步 hash：桌面优先流式（不整包进内存）；无 crypto 时返回 null。
 */
export async function hashFile(file) {
  let hash
  try {
    hash = crypto.createHash('sha256')
  } catch {
    return null
  }
  if (typeof fs.createReadStream === 'function') {
    try {
      return await new Promise((resolve, reject) => {
        const stream = fs.createReadStream(file)
        stream.on('error', reject)
        stream.on('data', chunk => hash.update(chunk))
        stream.on('end', () => resolve(hash.digest('hex')))
      })
    } catch {
      // 流不可用（例如某些容器文件系统）：退回整包读取，下面重建 hash。
      try {
        hash = crypto.createHash('sha256')
      } catch {
        return null
      }
    }
  }
  try {
    return hash.update(await fs.promises.readFile(file)).digest('hex')
  } catch {
    return null
  }
}

/**
 * download_add 的完整实现。
 * @param input - { path, title?, tag?, notes? }。
 * @param options - { shareDir, catalogPath, baseUrl? }。
 * @returns {ok:true, item, replaced} 或 {ok:false, error:{code,message}}。
 */
export async function addDownload(input, options) {
  const shareDir = options.shareDir
  const catalogPath = options.catalogPath
  const sourcePath = typeof input.path === 'string' ? input.path.trim() : ''
  if (sourcePath.length === 0) {
    return fail('invalid-path', 'path 必填：要登记的文件绝对路径')
  }
  let stat
  try {
    stat = await fs.promises.stat(sourcePath)
  } catch (error) {
    return fail('not-a-file', '找不到文件：' + sourcePath + '（' + messageOf(error) + '）')
  }
  if (!stat.isFile()) {
    return fail('not-a-file', '不是普通文件：' + sourcePath)
  }
  const name = publishNameOf(sourcePath)
  const check = checkName(name)
  if (!check.ok) return fail(check.code, check.message)

  const notes = normalizeNotes(input.notes)
  if (!notes.ok) return fail(notes.code, notes.message)

  const shareDirPath = path.resolve(shareDir)
  const target = path.join(shareDirPath, name)
  const sameFile = path.resolve(sourcePath) === path.resolve(target)
  // 发布目录可能还不存在（首次 add 早于任何启动副作用）：先建目录再拷贝。
  try {
    await fs.promises.mkdir(shareDirPath, { recursive: true })
  } catch (error) {
    return fail('share-dir-failed', '建发布目录失败 ' + shareDirPath + '：' + messageOf(error))
  }

  let size = Number(stat.size) || 0
  if (!sameFile) {
    try {
      await copyAtomic(sourcePath, target)
      const destStat = await fs.promises.stat(target)
      size = Number(destStat.size) || 0
      if (size !== Number(stat.size)) {
        return fail('copy-mismatch', '拷贝后大小不一致：源 ' + stat.size + ' 字节，目标 ' + size + ' 字节')
      }
    } catch (error) {
      return fail('copy-failed', '拷贝到发布目录失败：' + messageOf(error))
    }
  }

  const sha256 = await hashFile(target)
  const item = {
    name,
    title: titleOf(input, name),
    tag: typeof input.tag === 'string' ? input.tag.trim().slice(0, 40) : '',
    notes: notes.value,
    size,
    sha256,
    addedAt: Date.now(),
  }

  try {
    // 进程内串行已经排除了同进程并发；再补一层「写完读回校验 + 重试」，
    // 覆盖另一个进程（例如 CLI 与插件同时跑）在两次读写之间插入的情况。
    const replaced = await serialize(async () => {
      for (let attempt = 0; attempt < 4; attempt += 1) {
        const catalog = readCatalog(catalogPath)
        const at = catalog.items.findIndex(row => row.name === name)
        const previous = at >= 0 ? catalog.items[at] : null
        if (at >= 0) catalog.items[at] = item
        else catalog.items.push(item)
        writeCatalog(catalogPath, catalog)
        // 读回：自己的条目必须还在（被别的进程覆盖掉就重试）。
        const verify = readCatalog(catalogPath)
        if (verify.items.some(row => row.name === name && row.size === item.size)) return previous
      }
      throw new Error('登记表在并发写入下反复丢失本项：' + name)
    })
    return { ok: true, item: withUrl(item, options.baseUrl), replaced: replaced !== null }
  } catch (error) {
    return fail('catalog-write-failed', '写登记表失败：' + messageOf(error))
  }
}

/**
 * download_remove：删登记项与发布目录里的副本。
 * @returns {ok:true, name, item, fileDeleted, warning?} 或失败。
 */
export async function removeDownload(name, options) {
  if (typeof name !== 'string' || name.length === 0) {
    return fail('invalid-filename', 'name 必填：要删除的登记项文件名')
  }
  const shareDirPath = path.resolve(options.shareDir)
  let removed = null
  try {
    removed = await serialize(async () => {
      const catalog = readCatalog(options.catalogPath)
      const at = catalog.items.findIndex(row => row.name === name)
      if (at < 0) return null
      const item = catalog.items[at]
      catalog.items.splice(at, 1)
      writeCatalog(options.catalogPath, catalog)
      return item
    })
  } catch (error) {
    return fail('catalog-write-failed', '写登记表失败：' + messageOf(error))
  }
  if (removed === null) {
    return fail('not-found', '登记表里没有这一项：' + name)
  }
  let fileDeleted = false
  let warning
  // 只删发布目录里的那份副本；绝不对登记表之外的路径动手。
  const target = path.join(shareDirPath, name)
  if (path.dirname(path.resolve(target)) === shareDirPath) {
    try {
      const stat = await fs.promises.stat(target)
      if (stat.isFile()) {
        await fs.promises.rm(target)
        fileDeleted = true
      }
    } catch (error) {
      if (!(error && error.code === 'ENOENT')) warning = '登记项已删除，但副本删除失败：' + messageOf(error)
    }
  } else {
    warning = '副本路径不在发布目录内，未删除：' + target
  }
  return { ok: true, name, item: withUrl(removed, options.baseUrl), fileDeleted, ...(warning ? { warning } : {}) }
}

/** 列出当前登记项（按 addedAt 倒序，新的在前）。 */
export function listDownloads(options) {
  const catalog = readCatalog(options.catalogPath)
  const shareDirPath = path.resolve(options.shareDir)
  const items = catalog.items
    .slice()
    .sort((a, b) => b.addedAt - a.addedAt)
    .map(item => {
      const full = path.join(shareDirPath, item.name)
      let exists = false
      let onDiskSize = null
      try {
        const stat = fs.statSync(full)
        exists = stat.isFile()
        onDiskSize = stat.size
      } catch { exists = false }
      return { ...withUrl(item, options.baseUrl), exists, onDiskSize }
    })
  return { items, count: items.length }
}

/**
 * 页面/JSON 共用的 URL 拼接。
 * @param item - 登记项。
 * @param urlBase - undefined = 监听器还没绑定（url 为 null）；'' = 相对路径 "/<name>"；
 *                  其它 = "<base>/<name>"（用于带路径前缀的降级形态）。
 */
export function withUrl(item, urlBase) {
  if (typeof urlBase !== 'string') return { ...item, url: null }
  const base = urlBase.replace(/\/+$/, '')
  return { ...item, url: base + '/' + encodeURIComponent(item.name) }
}

/** @returns 标题：显式 title 优先，否则用发布名。 */
function titleOf(input, name) {
  const title = typeof input.title === 'string' ? input.title.trim() : ''
  return title.length > 0 ? title.slice(0, 120) : name
}

/** notes 归一：数组、每项字符串、去空、截断上限。 */
function normalizeNotes(value) {
  if (value === undefined || value === null) return { ok: true, value: [] }
  if (!Array.isArray(value)) {
    return { ok: false, code: 'invalid-notes', message: 'notes 必须是字符串数组' }
  }
  const out = []
  for (const row of value) {
    if (out.length >= MAX_NOTES) break
    if (typeof row !== 'string') {
      return { ok: false, code: 'invalid-notes', message: 'notes 里每一项都必须是字符串' }
    }
    const text = row.trim()
    if (text.length === 0) continue
    out.push(text.length > MAX_NOTE_CHARS ? text.slice(0, MAX_NOTE_CHARS) + '…' : text)
  }
  return { ok: true, value: out }
}

/**
 * 拷贝到发布目录：先写唯一 tmp 再 rename（并发同名 add 不会争同一个 tmp）。
 * 目标已存在时先删再 rename（跨平台的保守写法）。
 */
async function copyAtomic(source, target) {
  const temporary = target + '.tmp-' + randomHex(6)
  try {
    await fs.promises.copyFile(source, temporary)
  } catch (error) {
    try { await fs.promises.rm(temporary) } catch { /* ignore */ }
    throw error
  }
  try {
    await fs.promises.rename(temporary, target)
  } catch {
    try {
      await fs.promises.rm(target)
      await fs.promises.rename(temporary, target)
    } catch (second) {
      try { await fs.promises.rm(temporary) } catch { /* ignore */ }
      throw second
    }
  }
}

function randomHex(bytes) {
  try {
    return crypto.randomBytes(bytes).toString('hex')
  } catch {
    // 手机端 randomBytes 可用；真拿不到时用时间戳兜底（只求唯一，不求密码学）。
    return Date.now().toString(36) + Math.random().toString(36).slice(2, 8)
  }
}

function fail(code, message) {
  return { ok: false, error: { code, message } }
}

export function messageOf(error) {
  return error instanceof Error ? error.message : String(error)
}
