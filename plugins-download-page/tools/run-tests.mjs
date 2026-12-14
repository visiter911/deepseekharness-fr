#!/usr/bin/env node
/**
 * dsh-download-page / tools/run-tests.mjs —— 按顺序跑全部验证用例
 *
 * 每个用例是独立脚本，自己打印 勾/叉 并以非零退出码表示失败；这里只汇总。
 * 插件形态（s3）与手机降级（s5）需要桌面 app 的 @deepseek-ai 包，
 * 由 tools/link-deps.mjs 用 junction 连进来。
 */

import { spawnSync } from 'node:child_process'
import { readdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const root = join(here, '..')
const suites = readdirSync(join(root, 'tests')).filter(name => name.endsWith('.mjs')).sort()

let failed = 0
for (const suite of suites) {
  const result = spawnSync(process.execPath, [join(root, 'tests', suite)], { encoding: 'utf8', timeout: 180000 })
  const ok = result.status === 0
  if (!ok) failed += 1
  console.log((ok ? 'PASS ' : 'FAIL ') + suite)
  if (!ok) {
    const detail = (result.stdout ?? '') + (result.stderr ?? '')
    for (const line of detail.split('\n')) {
      if (line.includes('FAIL') || line.includes('Error')) console.log('      ' + line.trim())
    }
  }
}

console.log(String(suites.length - failed) + '/' + String(suites.length) + ' suites passed')
if (failed !== 0) process.exitCode = 1
