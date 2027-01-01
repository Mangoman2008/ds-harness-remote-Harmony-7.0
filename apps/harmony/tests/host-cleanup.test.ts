import { build } from 'esbuild'
import { writeFileSync, rmSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'

const here = dirname(fileURLToPath(import.meta.url))
const etsRoot = join(here, '..', 'entry', 'src', 'main', 'ets')
const bundlePath = join(here, '.host-cleanup-bundle.mjs')

interface CleanupModule {
  removedHostIds(previous: string[], next: string[]): string[]
}

let mod!: CleanupModule

beforeAll(async () => {
  const result = await build({
    entryPoints: [join(etsRoot, 'util', 'HostCleanup.ets')],
    bundle: true,
    format: 'esm',
    write: false,
    platform: 'neutral',
    loader: { '.ets': 'ts' },
    resolveExtensions: ['.ets', '.ts', '.js']
  })
  writeFileSync(bundlePath, result.outputFiles[0].text, 'utf8')
  mod = (await import(`file://${bundlePath}`)) as CleanupModule
})

afterAll(() => {
  rmSync(bundlePath, { force: true })
})

describe('removedHostIds (upstream #1171 cleanup)', () => {
  it('returns hosts present before but absent now', () => {
    expect(mod.removedHostIds(['a', 'b', 'c'], ['a', 'c'])).toEqual(['b'])
  })

  it('does not prune on the first load (empty previous list)', () => {
    expect(mod.removedHostIds([], ['a', 'b'])).toEqual([])
  })

  it('does not wipe everything when the new list is empty', () => {
    expect(mod.removedHostIds(['a', 'b'], [])).toEqual([])
  })

  it('ignores empty ids and unchanged lists', () => {
    expect(mod.removedHostIds(['', 'a'], ['a'])).toEqual([])
    expect(mod.removedHostIds(['a', 'b'], ['b', 'a'])).toEqual([])
  })
})
