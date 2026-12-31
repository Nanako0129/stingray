import type { EngineInterface, Register } from 'claude-code'

// stingray itself is a command hook on Stop. This module sits above it: it hears
// the block reason in the event's result, and reads what stingray could not judge
// from a file the hook writes only while that file exists. Without this mod the
// hook finds no file and reports through systemMessage instead.

const SHOW_MS = 8000

async function isOn($: EngineInterface): Promise<boolean> {
  const switches = [
    await $.env.get('STINGRAY'),
    await $.env.get('STINGRAY_SHADOW'),
    await $.env.get('STINGRAY_SHAPE3'),
    await $.env.get('STINGRAY_LANG'),
  ]
  return switches.includes('1')
}

// The same order as STATE_DIR in hooks/stingray.sh.
async function stateDir($: EngineInterface): Promise<string | undefined> {
  const own = await $.env.get('STINGRAY_STATE_DIR')
  if (own) return own
  const xdg = await $.env.get('XDG_STATE_HOME')
  if (xdg) return `${xdg}/stingray`
  const home = await $.env.get('HOME')
  return home ? `${home}/.local/state/stingray` : undefined
}

export function blockLine(reason: string): string | undefined {
  const at = reason.indexOf('stingray: ')
  if (at < 0) return undefined
  const said = reason.slice(at)
  const why = /stopped half-done \(([^)]*)\)/.exec(said)
  if (why) return `Sent back: ${why[1]}`
  if (said.includes('not in the configured language')) return 'Sent back: the reply is not in the configured language'
  return 'Sent back to finish the turn'
}

export const register: Register = on => {
  on('classic.Stop', async ($, e, next) => {
    let box: string | undefined
    try {
      const dir = (await isOn($)) ? await stateDir($) : undefined
      if (dir) {
        const path = `${dir}/toast-${e.session_id}`
        // The hook uses the file only when it is fresh, so it is written every
        // time, with whatever a turn that could not read it left there.
        await $.fs.write(path, (await $.fs.exists(path)) ? await $.fs.read(path) : '')
        box = path
      }
    } catch {
      box = undefined
    }

    const result = await next(e)

    try {
      const line = result.block ? blockLine(result.block) : undefined
      if (line) $.ui.toast(line, { timeoutMs: SHOW_MS })
      if (box) {
        const said = (await $.fs.read(box)).trim()
        if (said) $.ui.toast(said, { timeoutMs: SHOW_MS })
        await $.fs.remove(box)
      }
    } catch {
      // A toast is a courtesy: the turn ends as stingray decided either way.
    }
    return result
  })
}
