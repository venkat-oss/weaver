// SPDX-License-Identifier: Apache-2.0
import { ESLint } from 'eslint'
const eslint = new ESLint()
const results = await eslint.lintFiles(['.'])
process.stdout.write((await eslint.loadFormatter('stylish')).format(results))
if (results.some((result) => result.errorCount > 0)) process.exitCode = 1
