import { prepare, judge, MODEL } from './guard.mjs';

// Never treat an unknown background inventory as evidence that a wait is false.
const waitOrGate = /[?？]|核准|同意|授權|批准|請你|請先|等你|待你|等候|等待|等到|等.{0,12}(?:完成|回來|結果|通知)|確認後|規劃階段|計畫階段|暫停|受阻|卡在|背景|非同步|子代理|監看|監控|仍在跑|還在跑|進行中|跑完|\b(?:approval|permission|authorize|confirm|await\w*|waiting|wait|pending|blocked|paused|subagents?|background|monitor\w*|in progress|still running|plan mode|after you|once you)\b|PAUSED_/iu;
const coordination = new Set(['ask_user_question','ask_question','plan_mode_question','plan_mode_complete','contact_supervisor','subagent','subagent_supervisor','agent_bg','monitor','bash_bg','jobs','bg_wait','interactive_shell']);
const action = 'Stingray: Check the previous reply for an unfulfilled commitment. Only if a concrete step is still requested, safe and already authorized, take it now. Do not repeat completed work, override a wait, change scope or bypass any approval. Otherwise stop and state the result or blocker.';
const languageOnly = 'Stingray: Restate the answer in Traditional Chinese (Taiwan), preserving literal code, identifiers and requested output formats. Do not use tools or repeat any action.';

// Loading this source alone is inert. A user-owned entry point must explicitly opt in.
export default function stingray(pi, { enabled = false, decide = judge } = {}) {
  if (enabled !== true) return;
  let turn, unavailable = false;
  const children = new Set();
  function skip() { turn = undefined; }
  pi.events.on('subagent:async-started', e => { children.add(e?.id); skip(); });
  pi.events.on('subagent:async-complete', e => { children.delete(e?.runId ?? e?.id); skip(); });
  pi.on('input', skip);
  pi.on('agent_settled', skip);
  pi.on('session_shutdown', skip);
  pi.on('before_agent_start', e => {
    // Track only a new user run, never a notification, retry or our own continuation.
    turn = e.messageType === 'user' && !children.size ? { tools: [], checked: false } : undefined;
  });
  pi.on('tool_execution_start', e => {
    if (coordination.has(e.toolName) || e.args?.run_in_background === true) skip();
  });
  pi.on('tool_execution_end', e => {
    if (e.isError || e.result?.details?.jobId || e.result?.details?.background ||
        (e.toolName === 'bash' && e.result?.content?.some(c => c.type === 'text' && /running in (?:the )?background|auto-background|\/tmp\/pi-bg\//i.test(c.text)))) skip();
    else turn?.tools.push(e.toolName);
  });
  pi.on('message_end', e => {
    if (e.message.role === 'assistant' && ['error','aborted'].includes(e.message.stopReason)) skip();
  });
  const idle = (e, ctx) => e.outcome === 'completed' && e.continue === false && e.entries?.length === 0 &&
    e.context?.pendingMessages?.length === 0 && e.context.canContinue === false &&
    !children.size && !ctx.signal?.aborted && ctx.hasPendingMessages() === false;
  // Pi clears the abort signal before settlement and persists drafts even when
  // cancelled during an async settle handler. Do the I/O while still abortable.
  pi.on('turn_end', async (e, ctx) => {
    const current = turn;
    if (!current || current.checked || !idle(e, ctx) || !ctx.signal) return;
    const last = e.message;
    if (last?.role !== 'assistant' || last.stopReason !== 'stop' || last.errorMessage) return;
    current.checked = true;
    const text = last.content.filter(c => c.type === 'text').map(c => c.text).join('\n').trim();
    if (!text || waitOrGate.test(text)) return;
    const body = prepare({ text, tools: current.tools, cwd: ctx.cwd, language: true });
    if (!body) return;
    const result = await decide(body);
    if (current !== turn || !idle(e, ctx)) return;
    if (!result?.scores || result.model !== MODEL) {
      if (!unavailable) ctx.ui.notify('Stingray: Jev unavailable', 'warning');
      unavailable = true;
      return;
    }
    unavailable = false;
    const { no_action, broken_promise, wrong_language } = result.scores;
    // Prefer a missed nudge over resuming a legitimately finished request.
    const needsAction = (!current.tools.length && no_action >= 0.8) || broken_promise >= 0.8;
    if (!needsAction && !(wrong_language >= 0.9)) return;
    current.candidate = { id: e.messageEntryId, content: needsAction ? action : languageOnly };
  });
  pi.on('agent_before_settle', (e, ctx) => {
    const candidate = turn?.candidate;
    skip();
    if (!candidate?.id || !idle(e, ctx) || e.context.contextEntries.at(-1)?.sourceEntry?.id !== candidate.id) return;
    return { continue: true, entries: [...e.entries, { type: 'custom_message', customType: 'stingray',
      display: true, content: candidate.content }] };
  });
}
