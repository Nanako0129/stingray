import type { On } from 'claude-code'
import { expect, test } from 'claude-code/testing'

const HALF = `stingray: this turn looks like it stopped half-done (this turn did nothing at all).

If the user's earlier instruction already authorised it, finish it now`

// What stingray and the engine do beneath the mod. `box` is the file the hook
// writes into when it could not judge the turn.
function engine(on: On, env: Record<string, string>, stop: { block?: string }, writes = '') {
  const seen = { toasts: [] as string[], files: new Map<string, string>() }
  on('env.get', (_, e) => ({ value: env[e.name] }))
  on('fs.write', (_, e) => { seen.files.set(e.path, e.text); return { value: undefined } })
  on('fs.exists', (_, e) => ({ value: seen.files.has(e.path) }))
  on('fs.read', (_, e) => ({ value: seen.files.get(e.path) ?? '' }))
  on('fs.remove', (_, e) => { seen.files.delete(e.path); return { value: undefined } })
  on('ui.toast', (_, e) => { seen.toasts.push(String(e.text)); return { value: undefined } })
  on('classic.Stop', () => {
    for (const [path, had] of seen.files) seen.files.set(path, had + writes)
    return stop
  })
  return seen
}

const STOP = { stop_hook_active: false } as const

test('a block shows why, and stays a block', async ($, on) => {
  const seen = engine(on, { STINGRAY: '1', HOME: '/h' }, { block: HALF })
  const result = await $.classic.Stop(STOP)
  expect(result.block).toBe(HALF)
  expect(seen.toasts).toEqual(['Sent back: this turn did nothing at all'])
  expect(seen.files.size).toBe(0)
})

test('what the hook could not judge is shown', async ($, on) => {
  const seen = engine(on, { STINGRAY_LANG: '1', HOME: '/h' }, {}, 'Not judging turns: the API key was rejected\n')
  await $.classic.Stop(STOP)
  expect(seen.toasts).toEqual(['Not judging turns: the API key was rejected'])
})

test('a message left by a turn that could not read it is shown on the next', async ($, on) => {
  const seen = engine(on, { STINGRAY: '1', HOME: '/h' }, {})
  await $.classic.Stop({ ...STOP, session_id: 's1' })
  seen.files.set('/h/.local/state/stingray/toast-s1', 'left behind')
  await $.classic.Stop({ ...STOP, session_id: 's1' })
  expect(seen.toasts).toEqual(['left behind'])
  expect(seen.files.size).toBe(0)
})

test('a passing turn and another hook\'s block show nothing', async ($, on) => {
  const seen = engine(on, { STINGRAY: '1', HOME: '/h' }, { block: 'lint failed' })
  const result = await $.classic.Stop(STOP)
  expect(result.block).toBe('lint failed')
  expect(seen.toasts).toEqual([])
})

test('with every switch off no file is written', async ($, on) => {
  let writes = 0
  on('env.get', (_, e) => ({ value: e.name === 'HOME' ? '/h' : undefined }))
  on('fs.write', () => { writes++; return { value: undefined } })
  on('classic.Stop', () => ({}))
  await $.classic.Stop(STOP)
  expect(writes).toBe(0)
})
