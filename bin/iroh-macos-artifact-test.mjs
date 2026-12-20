// Bind the native audit's target evidence to the addon AppView actually loads.
import { execFileSync } from 'node:child_process'
import { readFileSync, realpathSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { hash, loadPolicy, nativeBindings, PATCHED_IROH, WORKSPACES } from './check-advisories.mjs'

const [flag, directory, format] = process.argv.slice(2)
if (flag !== '--candidate' || !directory || format !== '--json') {
  throw Error('Usage: node bin/iroh-macos-artifact-test.mjs --candidate <checkout> --json')
}
const candidate = resolve(directory)
const candidateCommit = execFileSync('git', ['-C', candidate, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()
const errors = []
try {
  const locks = Object.fromEntries(WORKSPACES.map(ws => [ws, JSON.parse(readFileSync(join(candidate, ws, 'package-lock.json')))]))
  const bindings = nativeBindings(locks)
  if (bindings.length !== 1 || bindings[0].package !== PATCHED_IROH) throw Error('expected one patched Iroh binding')
  const [{ entry, location }] = bindings
  const trusted = fileURLToPath(new URL('../', import.meta.url))
  const artifact = loadPolicy(trusted).nativeArtifacts.find(a =>
    a.package === PATCHED_IROH && a.version === entry.version && a.url === entry.resolved)
  if (!artifact || process.arch !== 'arm64' || process.platform !== 'darwin') throw Error('expected reviewed Apple Silicon addon')
  const addon = realpathSync(join(candidate, location, 'iroh.darwin-arm64.node'))
  if (addon !== join(realpathSync(candidate), location, 'iroh.darwin-arm64.node') || hash(readFileSync(addon)) !== artifact.addonDigest) {
    throw Error('installed Iroh addon differs from audited bytes')
  }
  const before = new Set(process.report.getReport().sharedObjects)
  createRequire(join(candidate, 'appview/package.json'))('@number0/iroh')
  const loaded = process.report.getReport().sharedObjects.filter(p => p.endsWith('.node') && !before.has(p))
  if (loaded.length !== 1 || realpathSync(loaded[0]) !== addon || hash(readFileSync(loaded[0])) !== artifact.addonDigest) {
    throw Error('AppView loaded a different Iroh addon')
  }
} catch (error) {
  errors.push(error.message)
}
const status = errors.length ? 'blocked' : 'passed'
console.log(JSON.stringify({ schemaVersion: 1, candidateCommit, status,
  checks: [{ id: 'patched-iroh-macos-artifact', status }], errors }))
process.exitCode = errors.length ? 1 : 0
