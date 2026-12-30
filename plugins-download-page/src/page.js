/**
 * dsh-download-page / src/page.js —— 下载页 HTML 渲染 + 下载响应构造
 *
 * 从 tools/share_server.js 的 renderCard/renderPage 搬过来改造：
 *   * 文案来自登记表（item.title / item.tag / item.notes），不再硬编码 NOTES；
 *   * 不再假设 .apk：按扩展名给 content-type，未知扩展名一律 application/octet-stream；
 *   * sha256 可能是 null（手机内核没有 crypto.createHash），页面显示"未计算"而不是空白。
 *
 * 注意：这里不做任何 I/O —— 输入是登记表条目，输出是字符串/响应对象，
 * 所以 CLI 与插件路由可以共用同一份渲染。
 */

/** 页面标题。 */
export const TITLE = '局域网下载'

/** 扩展名 -> content-type。只写常见交付物，其余走 octet-stream。 */
const MIME_BY_EXTENSION = {
  '.apk': 'application/vnd.android.package-archive',
  '.zip': 'application/zip',
  '.tar': 'application/x-tar',
  '.gz': 'application/gzip',
  '.tgz': 'application/gzip',
  '.bz2': 'application/x-bzip2',
  '.xz': 'application/x-xz',
  '.7z': 'application/x-7z-compressed',
  '.rar': 'application/vnd.rar',
  '.bin': 'application/octet-stream',
  '.img': 'application/octet-stream',
  '.iso': 'application/octet-stream',
  '.pdf': 'application/pdf',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
  '.mp4': 'video/mp4',
  '.webm': 'video/webm',
  '.mp3': 'audio/mpeg',
  '.wav': 'audio/wav',
  '.csv': 'text/csv; charset=utf-8',
  '.whl': 'application/octet-stream',
  '.jar': 'application/java-archive',
}

/**
 * @param name - 文件名。
 * @returns 该文件名的 content-type。
 */
export function contentTypeOf(name) {
  const lower = String(name).toLowerCase()
  const at = lower.lastIndexOf('.')
  if (at < 0) return 'application/octet-stream'
  return MIME_BY_EXTENSION[lower.slice(at)] || 'application/octet-stream'
}

/** 人类可读大小（与旧页面一致的口径）。 */
export function humanBytes(n) {
  const bytes = Number(n)
  if (!Number.isFinite(bytes) || bytes < 0) return '未知'
  if (bytes < 1024) return bytes + ' B'
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + ' KB'
  return (bytes / 1024 / 1024).toFixed(2) + ' MB'
}

/** HTML 转义：标题/说明都来自 agent 提交的文本，必须转义。 */
export function esc(s) {
  return String(s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

/** @returns 本地时间文本；addedAt 为 0 时留空。 */
function timeText(addedAt) {
  if (!Number.isFinite(addedAt) || addedAt <= 0) return '未知'
  try {
    return new Date(addedAt).toLocaleString('zh-CN', { hour12: false })
  } catch {
    return String(addedAt)
  }
}

/** 按三位分组（不依赖 locale，QuickJS 上更稳）。 */
export function groupDigits(n) {
  if (!Number.isFinite(n) || n < 0) return '0'
  const text = String(Math.floor(n))
  return text.replace(/(\d)(?=(\d{3})($|\b))/g, '$1,')
}

/**
 * 渲染一张卡片。
 * @param item - 登记项。
 * @param basePath - 链接前缀：桌面独立端口为 ''；手机降级形态为 '/download-page'。
 */
export function renderCard(item, basePath = '') {
  const lines = []
  lines.push('<article class="card">')
  lines.push('  <div class="head">')
  lines.push('    <h2>' + esc(item.title) + '</h2>')
  if (item.tag) lines.push('    <span class="tag">' + esc(item.tag) + '</span>')
  lines.push('  </div>')
  lines.push('  <div class="meta">' + esc(item.name) + '</div>')
  if (Array.isArray(item.notes) && item.notes.length > 0) {
    lines.push('  <ul>' + item.notes.map(n => '<li>' + esc(n) + '</li>').join('') + '</ul>')
  }
  lines.push('  <dl>')
  lines.push('    <dt>大小</dt><dd>' + humanBytes(item.size) + '（' + Number(item.size).toLocaleString('en-US') + ' 字节）</dd>')
  lines.push('    <dt>登记时间</dt><dd>' + esc(timeText(item.addedAt)) + '</dd>')
  if (item.sha256) {
    lines.push('    <dt>SHA-256</dt><dd class="mono">' + esc(item.sha256) + '</dd>')
  } else {
    lines.push('    <dt>SHA-256</dt><dd class="mono">未计算（本宿主没有 crypto.createHash）</dd>')
  }
  lines.push('  </dl>')
  const href = (typeof basePath === 'string' ? basePath.replace(/\/+$/, '') : '') + '/' + encodeURIComponent(item.name)
  lines.push('  <a class="dl" href="' + href + '">下载 ' + humanBytes(item.size) + '</a>')
  lines.push('</article>')
  return lines.join('\n')
}

/**
 * 渲染整页。
 * @param items - 登记表条目数组（已按新到旧排序）。
 * @param meta - { lanUrls?: string[], note?: string }。
 */
export function renderPage(items, meta = {}) {
  const basePath = typeof meta.basePath === 'string' ? meta.basePath : ''
  const cards = items.map(item => renderCard(item, basePath)).join('\n')
  const sub = '共 ' + items.length + ' 个文件，点下面的按钮直接下载。'
  const footer = []
  footer.push('校验方法：下载后比对 SHA-256，与页面上的一致即为完整文件。')
  if (Array.isArray(meta.lanUrls) && meta.lanUrls.length > 0) {
    // 逐项转义：lanUrls 可由配置注入，未转义时能直接注入 HTML。
    footer.push('局域网地址：' + meta.lanUrls.map(one => esc(String(one))).join(' · '))
  }
  if (typeof meta.note === 'string' && meta.note.length > 0) footer.push(esc(meta.note))
  const body = [
    '<!doctype html>',
    '<html lang="zh-CN">',
    '<head>',
    '<meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width, initial-scale=1">',
    '<title>' + TITLE + '</title>',
    '<style>',
    '  :root { color-scheme: light dark; }',
    '  * { box-sizing: border-box; }',
    '  body { margin: 0; padding: 24px 16px 48px;',
    '    font: 15px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif;',
    '    background: #f6f7f9; color: #1a1c20; }',
    '  @media (prefers-color-scheme: dark) {',
    '    body { background: #15171a; color: #e8eaed; }',
    '    .card { background: #1e2126; border-color: #2e3238; }',
    '    .meta, dd { color: #9aa0a6; }',
    '    dt { color: #80868b; }',
    '    .dl { background: #2a5fd6; }',
    '    .tag { background: #1b2b4d; color: #8ab0ff; }',
    '  }',
    '  .wrap { max-width: 720px; margin: 0 auto; }',
    '  header { margin-bottom: 20px; }',
    '  h1 { font-size: 22px; margin: 0 0 6px; }',
    '  .sub { color: #6b7280; font-size: 13px; margin: 0; }',
    '  .card { background: #fff; border: 1px solid #e3e6ea; border-radius: 14px;',
    '    padding: 16px 18px; margin: 0 0 14px; }',
    '  .head { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }',
    '  .head h2 { font-size: 17px; margin: 0; }',
    '  .tag { font-size: 11px; padding: 2px 8px; border-radius: 999px;',
    '    background: #e8f0fe; color: #1a56db; }',
    '  .meta { font-size: 12px; color: #6b7280; margin: 2px 0 8px;',
    '    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; word-break: break-all; }',
    '  ul { margin: 6px 0 10px; padding-left: 18px; font-size: 13px; color: #4b5563; }',
    '  dl { display: grid; grid-template-columns: max-content 1fr; gap: 4px 12px;',
    '    margin: 0 0 14px; font-size: 12px; }',
    '  dt { color: #6b7280; }',
    '  dd { margin: 0; color: #4b5563; }',
    '  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;',
    '    word-break: break-all; }',
    '  .dl { display: inline-block; padding: 9px 18px; border-radius: 10px;',
    '    background: #1a56db; color: #fff; text-decoration: none; font-size: 14px; }',
    '  footer { margin-top: 22px; font-size: 12px; color: #9aa0a6; line-height: 1.7; }',
    '</style>',
    '</head>',
    '<body>',
    '<div class="wrap">',
    '  <header>',
    '    <h1>' + TITLE + '</h1>',
    '    <p class="sub">' + esc(sub) + '</p>',
    '  </header>',
    cards,
    '  <footer>',
    footer.map(line => '    <p>' + line + '</p>').join('\n'),
    '  </footer>',
    '</div>',
    '</body>',
    '</html>',
  ]
  return body.join('\n')
}

/** 空目录时的页面文案（不是错误：新装插件还没有任何登记项）。 */
export function renderEmptyPage(meta = {}) {
  return renderPage([], meta).replace(
    '<article class="card"></article>',
    ''
  )
}

/**
 * 下载响应头。name 已经是登记表里的精确文件名，不做任何路径拼接。
 * @returns 头对象（content-length 用登记表的大小，与磁盘实际一致时才可靠）。
 */
/**
 * `content-disposition` 安全文件名：
 *   * 去掉 CR/LF（登记表被手工改坏时能注入响应头）与其它控制字符；
 *   * `filename="..."` 只保留可打印 ASCII，引号/反斜杠剔除；
 *   * 另给 RFC 5987 的 `filename*=UTF-8''<percent-encoded>`，中文名在各浏览器都能完整落盘。
 */
function dispositionFileName(name) {
  const raw = String(name)
  // eslint-disable-next-line no-control-regex
  const cleaned = raw.replace(/[\u0000-\u001f\u007f]/g, '').replace(/["\\]/g, '')
  const asciiFallback = cleaned.replace(/[^\x20-\x7e]/g, '_') || 'download'
  const encoded = encodeURIComponent(cleaned).replace(/['()*]/g, ch => '%' + ch.charCodeAt(0).toString(16).toUpperCase())
  return 'filename="' + asciiFallback + '"; filename*=UTF-8\'\'' + encoded
}

export function downloadHeaders(item, sizeOnDisk) {
  const size = Number.isFinite(sizeOnDisk) ? sizeOnDisk : Number(item.size)
  return {
    'content-type': contentTypeOf(item.name),
    'content-length': String(size),
    'content-disposition': 'attachment; ' + dispositionFileName(item.name),
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
  }
}
