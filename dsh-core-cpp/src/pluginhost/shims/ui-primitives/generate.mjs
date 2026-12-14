// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims/ui-primitives/generate.mjs —— 从原版 ui-primitives 的
// **构建产物**生成 data.js（类名映射、CSS 文本、图标/品牌画稿、导出名清单）。
//
// 为什么从构建产物取而不是从 src 重新算：
//   * className 是 CSS Modules 的哈希名（_6jpReq_button），只有构建产物里才有
//     原版真实的 local -> hash 映射；
//   * 同一份 CSS 文本也只在构建产物里（Vite 已把 *.module.css 编译成带哈希的 CSS）。
//   两者必须来自同一次构建，否则类名与样式对不上。
//
// 产出的 CSS 文本会把哈希名换回 <Module>_<local>（与 shims/ui-primitives/blocks.js
// 的 localCss 约定一致），所以 shim 的 className 与宿主拿到的样式表天然一致。
//
// 用法：
//   node src/pluginhost/shims/ui-primitives/generate.mjs [<ui-primitives 包目录>]
import fs from 'node:fs'
import path from 'node:path'

const DEFAULT_PKG = '<DSH_SRC>/packages/client/ui-primitives'
const pkg = process.argv[2] ?? DEFAULT_PKG
const built = fs.readFileSync(path.join(pkg, 'lib', 'index.js'), 'utf8')
const artworkSrc = fs.readFileSync(path.join(pkg, 'src', 'icons', 'artwork.ts'), 'utf8')
const iconsSrc = fs.readFileSync(path.join(pkg, 'src', 'icons', 'index.tsx'), 'utf8')

// -------------------------------------------------------------- 1) 类名映射
// 产物里每个 module.css 有一段 region：
//   //#region \0dsh-css:<绝对路径>.module.css.mjs
//   var Button_module_css_default = { "button": "_6jpReq_button", ... };
//   //#endregion
const cssModules = {}
const regionRe = /\/\/#region \\0dsh-css:([^\n]+?)\.module\.css\.mjs\n([\s\S]*?)\n\/\/#endregion/g
let m
while ((m = regionRe.exec(built))) {
  const moduleName = path.basename(m[1])
  const locals = {}
  const entryRe = /"([^"]+)":\s*"([^"]+)"/g
  let e
  while ((e = entryRe.exec(m[2]))) locals[e[1]] = e[2]
  if (Object.keys(locals).length > 0) cssModules[moduleName] = locals
}

// -------------------------------------------------------------- 2) CSS 文本
// meta() 里的样式表：{ "src/X.module.css": { text: (context) => "<压缩后的 CSS>" } }
const manifest = built.slice(built.indexOf('meta: () => ({ stylesheets: {'))
const cssText = {}
const cssRe = /"([^"]+\.module\.css)":\s*\{\s*text:\s*\(([^)]*)\)\s*=>\s*("(?:[^"\\]|\\.)*")/g
let c
while ((c = cssRe.exec(manifest))) cssText[path.basename(c[1], '.module.css')] = JSON.parse(c[3])

// -------------------------------------------------------------- 3) 类名重写
// 哈希名 -> <Module>_<local>。选择器里的 .hash 与 animation-name 都换。
const rewrite = new Map()
for (const [moduleName, locals] of Object.entries(cssModules)) {
  for (const [local, hash] of Object.entries(locals)) rewrite.set(hash, moduleName + '_' + local)
}
const cssSheets = {}
for (const [moduleName, source] of Object.entries(cssText)) {
  cssSheets[moduleName] = source
    .replace(/\.([A-Za-z_][A-Za-z0-9_-]*)/g, (whole, name) => {
      const next = rewrite.get(name)
      return next === undefined ? whole : '.' + next
    })
    .replace(/((?:animation|animation-name):\s*)([A-Za-z_][A-Za-z0-9_-]*)/g, (whole, prefix, name) => {
      const next = rewrite.get(name)
      return next === undefined ? whole : prefix + next
    })
}

// -------------------------------------------------------------- 4) 图标元数据
const glyphs = {}
const glyphRe = /'([a-z0-9-]+)': \{ size: (\d+)(?:, aspect: \[([\d.]+), ([\d.]+)\])?,/g
let g
while ((g = glyphRe.exec(artworkSrc))) {
  glyphs[g[1]] = { size: Number(g[2]), aspect: g[3] === undefined ? null : [Number(g[3]), Number(g[4])] }
}
const icons = {}
const iconRe = /export const (Icon\w+) = (?:productIcon\('([^']+)', '(\w+)'\)|appsAddIcon\('(\w+)'\))/g
let i
while ((i = iconRe.exec(iconsSrc))) {
  if (i[2] !== undefined) icons[i[1]] = { glyph: i[2], weight: i[3] }
  else icons[i[1]] = { glyph: i[4], weight: 'regular', compactGlyph: 'apps-add-compact-outline' }
}

// -------------------------------------------------------------- 5) 导出名清单
// 运行时命名空间的 getter 列表（含 export * 展开的图标）。类型导出不出现在这里。
const exportNames = [...built.slice(built.indexOf('__$dsh_client_module_manifest')).matchAll(/get: \(\) => (\w+)/g)].map(x => x[1])

// -------------------------------------------------------------- 6) 图标 SVG
// ICON_SYMBOLS 是 ui-theme 建 sprite 的输入：id -> 完整 SVG 文档。按 glyph 存一份
// 模板（笔画宽度用 {W} 占位）；两种字重几何不同时（microphone-outline）各存一份。
const artwork = (() => {
  const start = built.indexOf('const ICON_REGULAR_STROKE')
  const end = built.indexOf('const ICON_SYMBOLS')
  // eslint-disable-next-line no-new-func -- 构建产物是可信的本地文件
  return new Function(built.slice(start, end) + '\n;return { ICON_ARTWORK, ICON_REGULAR_STROKE, ICON_MEDIUM_STROKE };')()
})()
const iconSvg = {}
for (const [glyph, art] of Object.entries(artwork.ICON_ARTWORK)) {
  const regular = art.svg(artwork.ICON_REGULAR_STROKE)
  const medium = art.svg(artwork.ICON_MEDIUM_STROKE)
  const template = regular.split(String(artwork.ICON_REGULAR_STROKE)).join('{W}')
  const mediumTemplate = medium.split(String(artwork.ICON_MEDIUM_STROKE)).join('{W}')
  iconSvg[glyph] = template === mediumTemplate ? { template } : { regular, medium }
}

// -------------------------------------------------------------- 7) 品牌画稿
// 直接执行构建产物里的函数并截获 JSX 描述，避免手工搬运 16 KB path 数据。
const regionAt = (name) => {
  const start = built.indexOf('//#region lib/types/' + name + '.js')
  const end = built.indexOf('//#endregion', start)
  return built.slice(start, end)
}
const stub = () => {
  const make = (type, props) => ({ __stub: true, type, props: props ?? {} })
  return { jsx: make, jsxs: make }
}
const fishRegion = regionAt('FishLogo')
const brandRegion = regionAt('BrandWordmark')
const brand = (() => {
  const s = stub()
  // eslint-disable-next-line no-new-func -- 构建产物是可信的本地文件
  const fn = new Function('jsx', 'jsxs', brandRegion + '\n;return BrandWordmark({ size: 24, includeMark: true });')
  return fn(s.jsx, s.jsxs)
})()
const fishPathMatch = /const FISH_LOGO_PATH = "((?:[^"\\]|\\.)*)"/.exec(fishRegion)
const fishPath = fishPathMatch === null ? '' : JSON.parse('"' + fishPathMatch[1] + '"')
const fishViewBox = /const FISH_LOGO_VIEWBOX = \{\s*width: ([\d.]+),\s*height: ([\d.]+)\s*\}/.exec(fishRegion)
const shieldMatch = /const SHIELD_OUTLINE_PATH = '([^']*)'/.exec(iconsSrc)

// -------------------------------------------------------------- 8) 写文件
const payload = {
  cssModules,
  cssSheets,
  glyphs,
  icons,
  exportNames,
  iconSvg,
  brand: {
    children: brand.props.children,
    viewBoxWithMark: brand.props.viewBox,
    viewBoxBare: '26 0 156 24',
    widthWithMark: 182,
    widthBare: 156,
  },
  fish: {
    path: fishPath,
    viewBox: fishViewBox === null ? { width: 23.16, height: 17.04 } : { width: Number(fishViewBox[1]), height: Number(fishViewBox[2]) },
  },
  shieldPath: shieldMatch === null ? '' : shieldMatch[1],
}
const out = '// SPDX-License-Identifier: Apache-2.0\n'
  + '// 生成文件，勿手改：由 generate.mjs 从原版 ui-primitives 构建产物提取。\n'
  + '// 来源：packages/client/ui-primitives/{lib/index.js,src/icons/*}。\n'
  + '// 重新生成：node src/pluginhost/shims/ui-primitives/generate.mjs\n'
  + '(function (global) {\n'
  + "  'use strict';\n\n"
  + '  var DATA = ' + JSON.stringify(payload) + ';\n\n'
  + "  if (typeof global.__dshRegister === 'function') {\n"
  + "    global.__dshRegister('ui-primitives/data', function (module) { module.exports = DATA; });\n"
  + '  }\n'
  + "  if (typeof module === 'object' && module !== null && module.exports) module.exports = DATA;\n"
  + "})(typeof globalThis !== 'undefined' ? globalThis : this);\n"
fs.writeFileSync(path.join(import.meta.dirname, 'data.js'), out, 'utf8')
console.log('modules', Object.keys(cssModules).length,
  'sheets', Object.keys(cssSheets).length,
  'glyphs', Object.keys(glyphs).length,
  'icons', Object.keys(icons).length,
  'exports', exportNames.length,
  'brandChildren', brand.props.children.length,
  'fishPath', fishPath.length,
  'bytes', out.length)
