import { build } from 'esbuild'
import { writeFileSync, rmSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

const here = dirname(fileURLToPath(import.meta.url))
const etsRoot = join(here, '..', 'entry', 'src', 'main', 'ets')
const bundlePath = join(here, '.workspace-download-bundle.mjs')

interface Module {
  chooseDownloadChunkBytes(caps: string[], direct: boolean, large: boolean): number
  streamDownloadSupported(caps: string[], direct: boolean, large: boolean): boolean
  fetchWorkspaceFile(rpc: any, sessionId: string, path: string, caps: string[], large: boolean,
    direct: boolean, maxBytes: number, onProgress?: (done: number, total: number) => void): Promise<Uint8Array>
  decodeRemoteMessage(data: Uint8Array): { type: string; payload: Record<string, unknown> }
}

let mod!: Module

beforeAll(async () => {
  const entry = `
export { chooseDownloadChunkBytes, fetchWorkspaceFile, streamDownloadSupported } from ${JSON.stringify(join(etsRoot, 'net', 'WorkspaceDownload.ets'))}
export { decodeRemoteMessage } from ${JSON.stringify(join(etsRoot, 'protocol', 'Protocol.ets'))}
`
  const kitStub = `export const cryptoFramework = { createRandom: () => ({ generateRandomSync: (n: number) => ({ data: new Uint8Array(n) }) }) };`
  const r = await build({
    stdin: { contents: entry, resolveDir: here, loader: 'ts' },
    bundle: true, format: 'esm', write: false, platform: 'neutral',
    loader: { '.ets': 'ts' },
    resolveExtensions: ['.ets', '.ts', '.js'],
    plugins: [{
      name: 'stub-deps',
      setup(b: any) {
        b.onResolve({ filter: /^@kit\./ }, () => ({ path: 'kit', namespace: 'kit-stub' }))
        b.onLoad({ filter: /.*/, namespace: 'kit-stub' }, () => ({ contents: kitStub, loader: 'ts' }))
        b.onResolve({ filter: /RemoteClientCore$/ }, () => ({ path: 'core', namespace: 'core-stub' }))
        b.onLoad({ filter: /.*/, namespace: 'core-stub' }, () => ({ contents: 'export class RemoteClientCore {}', loader: 'ts' }))
      }
    }]
  })
  writeFileSync(bundlePath, r.outputFiles[0].text, 'utf8')
  mod = (await import(`file://${bundlePath}`)) as Module
})

afterAll(() => { rmSync(bundlePath, { force: true }) })

const CAP1 = 'workspace.download.chunk.1m.v1'
const CAP2 = 'workspace.download.chunk.2m.v1'
const CAP4 = 'workspace.download.chunk.4m.v1'
const CAPW = 'workspace.download.window.4.v1'

describe('download chunk negotiation', () => {
  it('picks 1 MiB for relay, 2 MiB direct, 4 MiB only with 16 MiB secure negotiation', () => {
    expect(mod.chooseDownloadChunkBytes([CAP1], false, false)).toBe(1048576)
    expect(mod.chooseDownloadChunkBytes([CAP1, CAP2], true, false)).toBe(2097152)
    expect(mod.chooseDownloadChunkBytes([CAP1, CAP2, CAP4], true, false)).toBe(2097152)
    expect(mod.chooseDownloadChunkBytes([CAP1, CAP2, CAP4], true, true)).toBe(4194304)
    expect(mod.chooseDownloadChunkBytes([CAP1, CAP2, CAP4], false, true)).toBe(1048576)
    expect(mod.chooseDownloadChunkBytes([], true, true)).toBe(0)
  })
})

describe('binary workspace chunk decode', () => {
  it('restores result.data from the trailing raw bytes', () => {
    const result = { kind: 'workspace.binary.chunk', transferId: 't1', index: 0 }
    const msg = { v: 1, id: 'm1', type: 'rpc.response', timestamp: 1, payload: { requestId: 'r1', result } }
    const header = new TextEncoder().encode(JSON.stringify(msg))
    const data = Uint8Array.of(1, 2, 3, 4, 5)
    const frame = new Uint8Array(12 + header.length + data.length)
    frame.set([0x44, 0x53, 0x48, 0x52, 0x44, 1, 0, 0], 0)
    new DataView(frame.buffer).setUint32(8, header.length)
    frame.set(header, 12)
    frame.set(data, 12 + header.length)
    const parsed = mod.decodeRemoteMessage(frame)
    expect(parsed.type).toBe('rpc.response')
    const r = (parsed.payload as any).result
    expect(r.kind).toBe('workspace.binary.chunk')
    expect(Array.from(r.data as Uint8Array)).toEqual([1, 2, 3, 4, 5])
  })
})

describe('fetchWorkspaceFile', () => {
  it('requests window + chunkBytes, validates chunks and closes the transfer', async () => {
    const payload = Uint8Array.from({ length: 10 }, (_, i) => i + 1)
    const calls: string[] = []
    let step = 4
    const rpc = {
      rpc: vi.fn(async (method: string, params: Record<string, unknown>) => {
        calls.push(method)
        if (method === 'workspace.download.open') {
          step = typeof params.chunkBytes === 'number' ? params.chunkBytes as number : 512 * 1024
          return { transferId: 'tr', totalBytes: payload.length, chunkBytes: params.chunkBytes, window: params.window }
        }
        if (method === 'workspace.download.chunk') {
          const index = params.index as number
          const start = index * step
          return {
            kind: 'workspace.binary.chunk', transferId: 'tr', index,
            data: payload.slice(start, Math.min(payload.length, start + step))
          }
        }
        return {}
      })
    }
    const caps = ['workspace.download.binary.v1', 'workspace.download.chunk.4m.v1', CAPW]
    const out = await mod.fetchWorkspaceFile(rpc as any, 's1', '/x', caps, true, true, 1024)
    expect(Array.from(out)).toEqual(Array.from(payload))
    const open = rpc.rpc.mock.calls.find((c: unknown[]) => c[0] === 'workspace.download.open') as unknown[]
    expect((open[1] as Record<string, unknown>).chunkBytes).toBe(4194304)
    expect((open[1] as Record<string, unknown>).window).toBe(4)
    expect(calls[calls.length - 1]).toBe('workspace.download.close')
  })

  it('rejects a chunk with a mismatched transfer or length', async () => {
    const rpc = {
      rpc: vi.fn(async (method: string) => {
        if (method === 'workspace.download.open') return { transferId: 'tr', totalBytes: 4 }
        if (method === 'workspace.download.chunk') {
          return { kind: 'workspace.binary.chunk', transferId: 'other', index: 0, data: new Uint8Array(4) }
        }
        return {}
      })
    }
    await expect(mod.fetchWorkspaceFile(rpc as any, 's1', '/x',
      ['workspace.download.binary.v1'], false, false, 1024)).rejects.toThrow()
  })

  it('rejects files above the local size cap', async () => {
    const rpc = {
      rpc: vi.fn(async (method: string) => {
        if (method === 'workspace.download.open') return { transferId: 'tr', totalBytes: 5000, chunkBytes: 524288 }
        return {}
      })
    }
    await expect(mod.fetchWorkspaceFile(rpc as any, 's1', '/x',
      ['workspace.download.binary.v1'], false, false, 1024)).rejects.toThrow(/超过本机下载上限/)
  })
})

describe('streamDownloadSupported gating', () => {
  it('only uses the workspace.download stream when a host can beat the 2 MiB readBytes path', () => {
    expect(mod.streamDownloadSupported([CAP1], true, false)).toBe(false)
    expect(mod.streamDownloadSupported([CAP1], false, true)).toBe(false)
    expect(mod.streamDownloadSupported([CAP1, CAP2], true, false)).toBe(true)
    expect(mod.streamDownloadSupported([CAP1, CAP4], true, false)).toBe(false)
    expect(mod.streamDownloadSupported([CAP1, CAP4], true, true)).toBe(true)
    expect(mod.streamDownloadSupported([CAP1, CAPW], true, false)).toBe(true)
    expect(mod.streamDownloadSupported([CAP1, CAPW], false, false)).toBe(false)
  })
})

describe('host-chosen defaults (review fix)', () => {
  it('accepts a host default chunkBytes when none was requested (window capability only)', async () => {
    const payload = Uint8Array.from({ length: 600 }, (_, i) => i % 251)
    const rpc = {
      rpc: vi.fn(async (method: string, params: Record<string, unknown>) => {
        if (method === 'workspace.download.open') {
          return { transferId: 'tr', totalBytes: payload.length, chunkBytes: 524288, window: params.window }
        }
        if (method === 'workspace.download.chunk') {
          return { kind: 'workspace.binary.chunk', transferId: 'tr', index: 0, data: payload }
        }
        return {}
      })
    }
    const caps = ['workspace.download.binary.v1', 'workspace.download.window.4.v1']
    const out = await mod.fetchWorkspaceFile(rpc as any, 's1', '/x', caps, false, true, 4096)
    expect(out.length).toBe(payload.length)
    const open = rpc.rpc.mock.calls.find((c: unknown[]) => c[0] === 'workspace.download.open') as unknown[]
    expect((open[1] as Record<string, unknown>).chunkBytes).toBeUndefined()
    expect((open[1] as Record<string, unknown>).window).toBe(4)
  })

  it('accepts a clamped chunkBytes confirmed by the host', async () => {
    const rpc = {
      rpc: vi.fn(async (method: string, params: Record<string, unknown>) => {
        if (method === 'workspace.download.open') return { transferId: 'tr', totalBytes: 4, chunkBytes: 1024 }
        if (method === 'workspace.download.chunk') {
          return { kind: 'workspace.binary.chunk', transferId: 'tr', index: 0, data: new Uint8Array(4) }
        }
        return {}
      })
    }
    const caps = ['workspace.download.binary.v1', 'workspace.download.chunk.1m.v1']
    const out = await mod.fetchWorkspaceFile(rpc as any, 's1', '/x', caps, false, true, 4096)
    expect(out.length).toBe(4)
  })
})
