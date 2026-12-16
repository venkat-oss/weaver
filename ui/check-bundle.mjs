// SPDX-License-Identifier: Apache-2.0
import assert from 'node:assert/strict'
import { readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
const dist = 'dist'
const html = readFileSync(join(dist, 'index.html'), 'utf8')
assert.match(html, /<div id="root"><\/div>/)
assert.doesNotMatch(html, /\/src\//)
const scripts = Array.from(html.matchAll(/<script\b[^>]*\bsrc="\/([^"]+)"/g), (m) => m[1])
const styles = Array.from(html.matchAll(/<link\b[^>]*\brel="stylesheet"[^>]*\bhref="\/([^"]+)"/g), (m) => m[1])
assert(scripts.length && styles.length)
for (const [files, extension] of [[scripts, 'js'], [styles, 'css']]) {
  for (const file of files) {
    assert.match(file, new RegExp(`^assets/[A-Za-z0-9_.-]+\\.${extension}$`))
    const asset = statSync(join(dist, file))
    assert(asset.isFile() && asset.size > 0, `empty or missing asset: ${file}`)
  }
}
assert.match(readFileSync(join(dist, 'weaver-logo.svg'), 'utf8'), /<svg\b/)
