// SPDX-License-Identifier: Apache-2.0
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { createRequire } from 'node:module'
import { resolve } from 'node:path'

const [weaver, chromium] = process.argv.slice(2).map((path) => resolve(path))
const children = []
async function startServer(fixture) {
  const server = spawn(weaver, ['serve', '-r', resolve('e2e/fixtures', fixture), '--bind', '127.0.0.1:0'], {
    stdio: ['ignore', 'pipe', 'pipe'],
  })
  children.push(server)
  return new Promise((ok, reject) => {
    let logs = ''
    const timer = setTimeout(() => finish(new Error(`Timed out starting ${fixture}: ${logs}`)), 60_000)
    function finish(error, url) {
      clearTimeout(timer)
      if (error) reject(error)
      else ok(url)
    }
    function capture(chunk) {
      logs = (logs + chunk.toString()).slice(-8192)
      const match = /HTTP server listening on (127\.0\.0\.1:\d+)\r?\n/.exec(logs)
      if (match) finish(null, `http://${match[1]}`)
    }
    server.stdout.on('data', capture)
    server.stderr.on('data', capture)
    server.once('error', (error) => finish(error))
    server.once('exit', (code, signal) => finish(new Error(`Weaver exited (${code ?? signal}) starting ${fixture}: ${logs}`)))
  })
}

try {
  const base = await startServer('render-registry')
  const attributesOnly = await startServer('attributes-only-registry')
  const cli = createRequire(import.meta.url).resolve('@playwright/test/cli')
  const playwright = spawn(process.execPath, [cli, 'test', '--workers=1', '--reporter=list',
    '--output', process.env.TEST_UNDECLARED_OUTPUTS_DIR], {
    stdio: 'inherit',
    env: {
      ...process.env,
      WEAVER_EXTERNAL_SERVER: '1',
      WEAVER_BASE_URL: base,
      WEAVER_ATTRIBUTES_ONLY_URL: attributesOnly,
      WEAVER_TEST_CHROMIUM: chromium,
      PWTEST_CACHE_DIR: process.env.TEST_TMPDIR,
    },
  })
  children.push(playwright)
  const [code] = await once(playwright, 'exit')
  process.exitCode = code ?? 1
} finally {
  for (const child of children) {
    if (child.exitCode === null && child.signalCode === null) child.kill()
  }
}
