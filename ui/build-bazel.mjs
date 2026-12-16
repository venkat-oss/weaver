// SPDX-License-Identifier: Apache-2.0
import { cpSync, mkdtempSync, rmSync, symlinkSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { build } from 'vite'

const inputs = fileURLToPath(new URL('.', import.meta.url))
const root = mkdtempSync(join(inputs, '.vite-inputs-'))
try {
  // Materialize sources: following Bazel's HTML sandbox symlink otherwise
  // makes Rolldown derive an output name outside the intended Vite root.
  for (const item of [
    // Match the historical Vite/Tailwind scan of the UI root. Keep this list
    // and the Bazel action's declared sources in sync.
    '.npmrc', 'README.md', 'e2e', 'eslint.config.js', 'index.html',
    'package.json', 'playwright.config.ts', 'public', 'src', 'tsconfig.app.json',
    'tsconfig.json', 'tsconfig.node.json', 'vite.config.ts',
  ]) {
    cpSync(join(inputs, item), join(root, item), { recursive: true, dereference: true })
  }
  symlinkSync(join(inputs, 'node_modules'), join(root, 'node_modules'), process.platform === 'win32' ? 'junction' : 'dir')
  await build({ root, configFile: join(root, 'vite.config.ts'), build: { outDir: join(inputs, 'dist') } })
} finally {
  rmSync(root, { recursive: true, force: true })
}
