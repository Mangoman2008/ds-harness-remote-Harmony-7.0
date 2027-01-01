import { build } from 'esbuild'
import { writeFileSync, rmSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'

const here = dirname(fileURLToPath(import.meta.url))
const etsRoot = join(here, '..', 'entry', 'src', 'main', 'ets')
const bundlePath = join(here, '.text-reply-options-bundle.mjs')

interface Result { id: string; question: string; options: string[] }
interface Module { textReplyOptions(items: any[]): Result | undefined }

let mod!: Module

beforeAll(async () => {
  const r = await build({
    stdin: { contents: `export { textReplyOptions } from ${JSON.stringify(join(etsRoot, 'util', 'TextReplyOptions.ets'))}`, resolveDir: here, loader: 'ts' },
    bundle: true, format: 'esm', write: false, platform: 'neutral',
    loader: { '.ets': 'ts' }, resolveExtensions: ['.ets', '.ts', '.js'],
    plugins: [{
      name: 'stub-app-runtime',
      setup(b: any) {
        b.onResolve({ filter: /services\/AppRuntime(\.ets|\.ts|\.js)?$/ }, () => ({ path: 'rt', namespace: 'rt' }))
        b.onLoad({ filter: /.*/, namespace: 'rt' }, () => ({ contents: 'export class ChatItem {}; export class ChatQuestion {};', loader: 'ts' }))
      }
    }]
  })
  writeFileSync(bundlePath, r.outputFiles[0].text, 'utf8')
  mod = (await import(`file://${bundlePath}`)) as Module
})

afterAll(() => { rmSync(bundlePath, { force: true }) })

const assistant = (text: string, extra: Record<string, unknown> = {}) => ({
  id: 'a', kind: 'assistant', text, timestamp: 1, ...extra
})

describe('text reply options (upstream 0.7.0)', () => {
  it('keeps the latest choice list through reasoning and clears it on a user turn', () => {
    const reply = assistant('选择哪一项？\n\n- 第一项\n\n- 第二项\n\n- 第三项')
    const items = [reply, assistant('', { id: 'b', reasoning: '...', streaming: true })]
    expect(mod.textReplyOptions(items)).toEqual({
      id: 'a', question: '选择哪一项？', options: ['第一项', '第二项', '第三项']
    })
    expect(mod.textReplyOptions([...items, { ...reply, id: 'c', kind: 'user' }])).toBeUndefined()
  })

  it('rejects ordinary lists, fenced examples and superseded choices', () => {
    for (const text of ['Which?\n- /compact\n- Later', 'Summary\n- a\n- b', '~~~\nWhich?\n1. a\n2. b', 'Which?\n- a\n- b\nDone']) {
      expect(mod.textReplyOptions([assistant(text)])).toBeUndefined()
    }
  })

  it('gives pending native questions, approvals and running ask tools priority', () => {
    const reply = assistant('选择哪一项？\n- A\n- B')
    const question = { id: 'q', kind: 'question', questionOutcome: '', questions: [{ id: 'x', question: 'Q?' }] }
    const approval = { id: 'p', kind: 'approval', approvalOutcome: '', toolName: 'shell' }
    const tool = { id: 't', kind: 'tool', toolState: 'running', toolName: 'ask_user_question' }
    for (const request of [question, approval, tool]) {
      expect(mod.textReplyOptions([request, reply])).toBeUndefined()
      expect(mod.textReplyOptions([reply, request])).toBeUndefined()
    }
  })

  it('accepts numbered assistant choices and ignores tool output', () => {
    const message = assistant('Which?\n1. First\n2. Second')
    expect(mod.textReplyOptions([message])?.options).toEqual(['First', 'Second'])
    expect(mod.textReplyOptions([{ ...message, kind: 'tool', toolName: 'shell', toolState: 'finished' }])).toBeUndefined()
  })
})
