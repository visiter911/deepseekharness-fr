#!/usr/bin/env node
/**
 * dsh-download-page / src/cli.js —— 命令行形态（保留旧用法）
 *
 *   node plugins-download-page/src/cli.js [端口]     默认 8899
 *
 * 与插件形态共用同一套 catalog.js / page.js / http.js：CLI 只负责"谁来监听"。
 * 端口 8899 是因为本机已有只针对该端口的入站防火墙规则
 * （_share/_fw.ps1 创建，DisplayName = "DSH APK share 8899"），换端口要再加规则。
 */

import http from 'node:http'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { CATALOG_NAME, seedCatalogIfAbsent } from './catalog.js'
import { createHandler } from './http.js'
import { humanBytes } from './page.js'
import { SEED_NOTES } from './seed.js'

const PORT = Number(process.argv[2] || 8899)
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const SHARE = path.resolve(ROOT, '..', '_share')
const CATALOG = path.join(SHARE, CATALOG_NAME)

const handler = createHandler({
  shareDir: SHARE,
  catalogPath: CATALOG,
  baseUrl: '',
  lanUrls: lanUrls(PORT),
  note: '手机与电脑需在同一局域网。端口 ' + String(PORT) + '。',
})

const server = http.createServer((req, res) => { void handler(req, res) })

server.listen(PORT, '0.0.0.0', () => {
  console.log('[download-page] 发布目录 ' + SHARE)
  console.log('[download-page] 登记表 ' + CATALOG)
  let seeded
  try {
    seeded = seedCatalogIfAbsent(SHARE, CATALOG, SEED_NOTES)
    console.log('[download-page] 登记表 ' + (seeded.seeded ? '首次播种 ' : '已有 ') + seeded.count + ' 项')
  } catch (error) {
    console.log('[download-page] 登记表读取失败：' + (error instanceof Error ? error.message : String(error)))
  }
  console.log('[download-page] 下载页地址:')
  for (const url of lanUrls(PORT)) console.log('  ' + url)
  console.log('  仅本机: http://127.0.0.1:' + String(PORT) + '/')
  console.log('[download-page] 提示：登记/删除请用插件的 download_add / download_remove 工具；')
  console.log('  或直接 node -e 调 src/catalog.js 的 addDownload()。')
})

server.on('error', error => {
  if (error && error.code === 'EADDRINUSE') {
    console.error('[download-page] 端口 ' + String(PORT) + ' 已被占用（EADDRINUSE）')
    process.exitCode = 1
    return
  }
  throw error
})

/** 列出本机所有可对外访问的 IPv4 地址对应的下载页 URL。 */
function lanUrls(port) {
  const out = []
  let nets = {}
  try {
    nets = os.networkInterfaces()
  } catch {
    return out
  }
  for (const name of Object.keys(nets)) {
    for (const net of nets[name] || []) {
      if (net.family !== 'IPv4' || net.internal) continue
      // 跳过 Hyper-V 的 198.18.x 段（它不对外）与链路本地 169.254.x。
      if (net.address.startsWith('198.18.')) continue
      if (net.address.startsWith('169.254.')) continue
      out.push('http://' + net.address + ':' + String(port) + '/')
    }
  }
  return out
}

/** @returns import.meta.url 的本地路径（不依赖内置实现细节）。 */
function fileURLToPath(url) {
  let text = String(url)
  if (text.startsWith('file://')) text = text.slice(7)
  try {
    text = decodeURIComponent(text)
  } catch { /* 编码坏了就用原文 */ }
  // Windows 的 import.meta.url 会带前导斜杠（/G:/...）：去掉它，否则 path.resolve
  // 会把它当成相对盘符拼出 G:\G:\...（已实测踩到）。
  if (text.length > 2 && text.charAt(0) === '/' && text.charAt(2) === ':') text = text.slice(1)
  return text
}

// 供外部 require/import 检查（也让 node --check 之外的静态检查能看出依赖）。
export { server, PORT, SHARE, CATALOG }
