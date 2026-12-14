#!/usr/bin/env node
/**
 * Junction the desktop app's @deepseek-ai packages into this package's
 * node_modules so the plugin-host verification suite can boot a real WebServer.
 * A symlink needs elevation on Windows, so this uses a directory junction,
 * which does not. The link is git-ignored: local test fixture, not a dependency.
 */

import { spawnSync } from 'node:child_process'
import { existsSync, mkdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const DSH_INSTALL = process.env.DSH_INSTALL_DIR
  ?? join(process.env.LOCALAPPDATA ?? join(process.env.USERPROFILE ?? '.', 'AppData', 'Local'), 'Programs', 'DeepSeek Harness', 'resources', 'app', 'dsh')
const SOURCE = DSH_INSTALL + '/node_modules'
const here = dirname(fileURLToPath(import.meta.url))
const root = join(here, '..')
const target = join(root, 'node_modules')

function junction(name) {
  const link = join(target, name)
  if (existsSync(link)) return
  const source = join(SOURCE, name)
  if (!existsSync(source)) {
    console.log('skip ' + name + ': not installed in the desktop app')
    return
  }
  const result = spawnSync('cmd', ['/c', 'mklink', '/J', link, source], { encoding: 'utf8' })
  if (result.status !== 0) throw new Error('link-deps: junction failed for ' + name + ': ' + (result.stderr ?? ''))
  console.log('linked ' + name)
}

mkdirSync(target, { recursive: true })
for (const name of ['@deepseek-ai', 'schemastery', 'ipaddr.js', 'negotiator']) junction(name)
console.log('done: run node tools/run-tests.mjs')
