// SPDX-License-Identifier: Apache-2.0
import ts from 'typescript'
const [config] = process.argv.slice(2)
const raw = ts.readConfigFile(config, ts.sys.readFile)
let diagnostics = raw.error ? [raw.error] : []
if (!diagnostics.length) {
  const parsed = ts.parseJsonConfigFileContent(raw.config, ts.sys, process.cwd(), { noEmit: true }, config)
  const program = ts.createProgram(parsed.fileNames, parsed.options)
  diagnostics = [...parsed.errors, ...ts.getPreEmitDiagnostics(program)]
}
if (diagnostics.length) {
  process.stderr.write(ts.formatDiagnostics(diagnostics, {
    getCanonicalFileName: (filename) => filename,
    getCurrentDirectory: process.cwd,
    getNewLine: () => '\n',
  }))
  process.exitCode = 1
}
