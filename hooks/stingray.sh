#!/bin/bash
# stingray — a Claude Code Stop hook that pushes the model back to work when a
# turn stops half-done.
#
# Three failure shapes:
#   1 no_action        stopped without doing anything          -> judged by Jev
#   2 broken_promise   declared an action, tools don't cover it -> judged by Jev
#   3 unwatched        promised to watch CI/review, nothing is polling
#                      -> the promise judged by Jev, the background counted here
#
# Stop hook contract, measured on Claude Code v2.1.278 (2026-09-21), not read
# off the docs — the docs are wrong on three counts:
#   · To block, exit 2 AND write the reason to *stderr*. A hookSpecificOutput
#     JSON object on stdout never reaches the model.
#   · stdin carries stop_hook_active (undocumented); it is true on re-entry,
#     so loop protection is built in.
#   · stdin carries no stop_reason / scratchpad_dir / effort (docs say it does).
#   · hooks.json without an explicit timeout defaults to 600s.
#
# Friction only ever goes up. Every failure path exits 0, leaving behaviour
# identical to not having this plugin installed; the only exit that blocks is
# block(), which nudge() and the language check both call. stingray must never
# make the model do less.
#
# The list of those paths lives in the README and is deliberately not repeated
# here: it was repeated once, went stale in this copy while the README stayed
# right, and a contract stated in two places is only as true as the copy nobody
# reread.
set -u

MODEL="${STINGRAY_JEV_MODEL:-jev-1.16.0}"
ENDPOINT="${STINGRAY_ENDPOINT:-https://api.typesafe.ai/v1/systemone}"
TIMEOUT="${STINGRAY_TIMEOUT:-6}"
SECONDS=0   # time spent so far; the request is given less when it starts late
TAU="${STINGRAY_TAU:-0.5}"
# awk compares a value it cannot read as a number by its text, so "0,5" blocked
# at a score of 0.1 and "50%" never blocked. Zero blocks every
# turn. Only a number above 0 and up to 1 is kept.
[[ "$TAU" =~ ^(0?\.[0-9]*[1-9][0-9]*|1(\.0*)?)$ ]] || TAU=0.5
MAX_BLOCKS="${STINGRAY_MAX_BLOCKS:-3}"
# User input. A non-integer would make the later -ge test error out, and since
# that test is an if condition the hook would continue with no ceiling at all.
case "$MAX_BLOCKS" in ''|*[!0-9]*) MAX_BLOCKS=3 ;; esac
[ "$MAX_BLOCKS" -ge 1 ] 2>/dev/null || MAX_BLOCKS=3
# How much of the transcript's end is searched for the start of this turn, in
# bytes: see the tool-list section below. Not a number, 0, or over 999 GB (which
# could overflow) takes the default.
TAIL_BYTES="${STINGRAY_TRANSCRIPT_TAIL_BYTES:-134217728}"
case "$TAIL_BYTES" in ''|0*|*[!0-9]*|?????????????*) TAIL_BYTES=134217728 ;; esac
STATE_DIR="${STINGRAY_STATE_DIR:-${XDG_STATE_HOME:-${HOME:-}/.local/state}/stingray}"
case "${BASH_SOURCE[0]}" in */*) HERE="${BASH_SOURCE[0]%/*}" ;; *) HERE=. ;; esac
QUESTIONS="${STINGRAY_QUESTIONS:-$HERE/../questions.json}"

# ── Whether a reply promises to watch something ──────────────────────────────
#
# Jev decides, through the watch_claim question in questions.json. The hook no
# longer reads the message itself: it counts what is running in the background,
# which it can do exactly, and asks whether the reply promised to watch
# something, which it cannot.
#
# This replaced a family of regular expressions — verbs, targets, possessives,
# aspect markers — rebuilt five times in one release and still wrong in both
# directions. It read topic, not commitment, so a reply quoting the phrase
# "keep an eye on" blocked its own turn, and it knew a handful of Chinese verbs
# and three English phrases, so "I'll keep monitoring the build" and any
# promise in Japanese or Korean passed unseen.
#
# Measured before adopting it, with the question worded as in questions.json,
# on 59 labelled lines: the 44 of tests/watch-fixture.tsv, already public, among
# them every sentence that once blocked a real turn by mistake, and 15 synthetic
# ones. The lines that promise a watch scored 0.48 and above; the lines that do
# not, 0.18 and below. At τ = 0.5 one line is missed — "keep an eye on the
# review", which has no subject and reads as well as an instruction to the user.
# A first wording asked only about promises and scored "CI 的監看還掛著" at 0.24;
# it now also covers a reply saying a watch it set up is running, which is the
# same claim to shape 3, and that line scores 0.91 while "那是同一輪 CI 的第二個
# 監看，結果與剛才回報的相同" stays at 0.12.
#
# 0.3.1 added to the false criterion a reply that asks the user to act or reply
# and then reads the result itself. A reply that started a debug build, asked
# the user to toggle something a few times and reply, and said it would then
# read the log blocked a real turn while it was waiting on the user, not on
# anything external; replayed under the old wording it scored 0.53–0.58.
# On the 50 lines of watch-fixture.tsv the old wording gets 3 wrong and scores a
# non-promise as high as 0.82. The new one scores the promises 0.68 and above,
# the rest 0.20 and below, with "keep an eye on the review" at the threshold.
#
# What Jev sees is the redacted message, and redaction drops a whole line that
# carries a path. A promise written on the same line as a file path is therefore
# gone before it is judged. The regex read the raw message and saw it; that is
# the one thing given up here, and it is in the README's known limits.

# ── Whether a reply is in the configured language ────────────────────────────
#
# Jev decides, through the wrong_language question in questions.json. What is
# done here is only whether to ask, and what to ask about.
#
# The configured language is the "language" key in Claude Code's settings, read
# in the order Claude Code applies them: the project's settings.local.json, its
# settings.json, then the user's settings.json under CLAUDE_CONFIG_DIR (so an
# account kept in a separate config directory is read from its own file).
#
# This replaced a local rule that counted Han characters against English words
# and blocked under 40%. That rule could only see English: Japanese scored as
# nearly all Han because kana counted on neither side, and Korean or Russian
# scored as nothing at all. Every fix to it moved the edge rather than removing
# it, so the judgement went to the model, as the rest of this hook's language
# judgements already had.
#
# Measured before adopting it, on synthetic replies only — no real transcript was
# sent — with the question worded as it is in questions.json:
#
#   zh-TW replies, 7, including one of identifiers and one quoting English   0.10–0.23
#   English, Japanese (kana-heavy and kanji-heavy), Korean, Russian, 6        0.97–0.98
#   English quoting three Chinese terms                                        0.77
#   Simplified Chinese against a zh-TW setting                                 0.29
#   target English, reply Chinese / target Japanese, reply English      0.95 / 0.98
#
# Two wording choices decided that result. Passing the setting as a bare "zh-TW"
# left a plain Chinese reply at 0.49, on the line; passing a name —
# "繁體中文（台灣，zh-TW）" — moved it to 0.16, so lang_name() turns common codes
# into names. And the question is asked as "the prose is NOT in the language":
# asked positively, the reply quoting Chinese terms scored 0.54 and passed.
# Simplified Chinese is not caught at either wording, and is a known limit.
#
# A reply is asked about only when it has prose to judge: at least 12 units once
# code fences, inline code, URLs, block quotes and path-like tokens are removed.
# Without that, a line of results such as "acceptance 49/0, network 10/0" was
# judged not to be Chinese — 0.94 — which is true and useless. A unit is one
# Han, kana or Hangul character, or one word of two or more letters in any other
# script, so a Korean or Russian reply clears the floor as an English one does.
# Kana, Hangul and non-Latin letters are near absent from the 2,967 zh-TW
# messages this floor was first measured on — in 1, 1 and 3 of them — so the
# floor behaves there as it did when it counted only Han and English words.
#
# The removals follow CommonMark, and each came from a reply it once misjudged:
# fences of three or more backticks or tildes, closed by the same character at
# least as long or by the end of the message, their opener carrying no backtick
# in its info string; inline code at any backtick length, across lines inside a
# paragraph but never across a blank line; URLs as printable ASCII, so Chinese
# written straight after a link is kept.
#
# The harness writes notices of its own into transcripts as assistant text —
# "You've hit your session limit …". The hooks reference says a turn ending on
# an API error fires StopFailure rather than Stop, which would keep them from
# this hook. That is documented, not measured. If one does arrive, it is judged
# once and the re-entry guard stops a second.
prose_units() {  # prose_units <text>; prints how much prose there is to judge
  printf '%s' "$1" | perl -CSD -0777 -ne '
    s/^[ \t]*(`{3,})[^`\n]*\n.*?(?:^[ \t]*\1`*[ \t]*$|\z)/ /gms;
    s/^[ \t]*(~{3,})[^\n]*\n.*?(?:^[ \t]*\1~*[ \t]*$|\z)/ /gms;
    s/(?<!`)(`+)(?!`)(?:(?!\n[ \t]*\n).)*?(?<!`)\1(?!`)/ /gs;
    s{https?://[\x21-\x7e]+|www\.[\x21-\x7e]+}{ }g;
    s/^\s*>.*$/ /mg; s{(?:~|/|\.\.?/)[\w./-]+|\b[\w-]+\.[A-Za-z]{1,5}\b}{ }g;
    my $c = () = /[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}]/g;
    my $w = () = /(?:(?![\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}])\p{L}){2,}/g;
    print $c + $w;'
}
lang_name() {  # lang_name <setting>; a name Jev reads more reliably than a code
  case "$1" in
    zh-TW|zh-Hant-TW) echo "繁體中文（台灣，$1）" ;;
    zh-HK|zh-Hant-HK) echo "繁體中文（香港，$1）" ;;
    zh-Hant)          echo "繁體中文（$1）" ;;
    zh-CN|zh-SG|zh-Hans|zh-Hans-*) echo "簡體中文（$1）" ;;
    zh)               echo "中文（$1）" ;;
    ja|ja-*)          echo "日文（$1）" ;;
    ko|ko-*)          echo "韓文（$1）" ;;
    en|en-*)          echo "英文（$1）" ;;
    *)                echo "$1" ;;   # a name already, or a code left to Jev
  esac
}



# ── Mode. Off by default: with no environment variable set, nothing happens. ──
#
# Separate switches, not one scale. STINGRAY_SHAPE3 and STINGRAY_LANG each turn
# on one check without the two shapes-1-and-2 judgements, which have their own
# calibration bar to clear; that is the "selective" mode. Every check is judged
# by Jev now, so every mode but "off" needs a key and sends the redacted final
# message — shape 3 was the last local one.
#
# STINGRAY_SHADOW wins over all of them: shadow means record, never block.
#
# The selective mode was named "shape3" through v0.1.2 and "local" in v0.1.3 and
# v0.2.0; decision records written by those versions carry those names.
MODE="off"
{ [ "${STINGRAY_SHAPE3:-}" = "1" ] || [ "${STINGRAY_LANG:-}" = "1" ]; } && MODE="selective"
[ "${STINGRAY:-}" = "1" ] && MODE="active"
[ "${STINGRAY_SHADOW:-}" = "1" ] && MODE="shadow"
[ "$MODE" = "off" ] && exit 0

# Shape 3 may block with its own switch, in selective or active mode, when a
# promise to watch has nothing running or scheduled behind it.
shape3_blocks=0
[ "${STINGRAY_SHAPE3:-}" = "1" ] && [ "$MODE" != "shadow" ] && shape3_blocks=1
# Shape 3 is evaluated — recorded, not necessarily blocking — with its own switch
# or in either Jev mode, which is where its calibration records come from. With
# only the language switch on it is not evaluated at all.
shape3_on=0
{ [ "${STINGRAY_SHAPE3:-}" = "1" ] || [ "$MODE" = "active" ] || [ "$MODE" = "shadow" ]; } && shape3_on=1
lang_blocks=0
[ "${STINGRAY_LANG:-}" = "1" ] && [ "$MODE" != "shadow" ] && lang_blocks=1

# The correspondence judgement is a separate switch, off even when shape 3 is
# blocking: when something IS running, whether it is the thing promised is a
# second judgement, with a borrowed threshold and no measurement behind it. It
# records from the first turn; it may block once the bar in the README is met.
watch_judge_blocks=0
[ "${STINGRAY_SHAPE3_JUDGE:-}" = "1" ] && [ "$shape3_blocks" = "1" ] && watch_judge_blocks=1
# The Jev judgements may block only in active mode.
jev_blocks=0
[ "$MODE" = "active" ] && jev_blocks=1

# Without any one of these nothing is judged; without awk a score over the
# threshold was even logged as a pass. There is no session id to go by yet, so
# the message is shown once a day. The marker is not in /tmp, where anyone could
# have put a link by that name. See tell() below for why it is on stdout.
for c in jq perl curl awk sed; do
  command -v "$c" >/dev/null 2>&1 && continue
  echo "(stingray: unavailable — $c not found)" >&2
  told="$STATE_DIR/stingray-no-$c-$(date +%F)"
  [ -e "$told" ] || printf '{"systemMessage":"stingray: %s is not installed, so no turn is being judged."}\n' "$c"
  { mkdir -p "$STATE_DIR" && : >"$told" \
      && printf '{"ts":"%s","shape":"unavailable","reason":"no-%s"}\n' "$(date -u +%FT%TZ)" "$c" >>"$STATE_DIR/decisions.jsonl"
  } 2>/dev/null
  exit 0
done

# Starting a process is the slow part of this hook where processes are dear: a
# Windows user measured 3-5 s per turn with no transcript at all (issue #27). So
# one jq reads the whole payload here, one perl redacts a text, and one jq and one
# awk read the answer. Think twice before adding a pipe.
#
# Every field is a shell variable from here on, quoted for eval by jq's @sh. A
# payload jq cannot read leaves all of them empty, and an absent field reads
# "null", as with jq -r; each use below decides what to do with either.
# running and bg_text stay empty unless background_tasks is an array.
session=""; reentry=""; last=""; hook_cwd=""; transcript=""; prompt_id=""; running=""; bg_text=""
# IN() would need jq 1.6, and on 1.5 the whole program would fail to compile.
fields=$(jq -r '
  def f($n; v): "\($n)=\(v | tostring | gsub("\u0000"; "") | until(endswith("\n") | not; rtrimstr("\n")) | @sh)";
  f("session"; .session_id), f("reentry"; .stop_hook_active),
  f("last"; .last_assistant_message), f("hook_cwd"; .cwd),
  f("transcript"; .transcript_path), f("prompt_id"; .prompt_id),
  if (.background_tasks | type) != "array" then empty else
    # A status is only called "current task status" in the hooks reference, with
    # no list of values, so what is not known to have ended counts as running.
    f("running"; try (([.background_tasks[] | select((.status | tostring | ascii_downcase) as $st
        | ["completed", "complete", "done", "finished", "succeeded", "success",
           "failed", "error", "errored", "killed", "stopped", "terminated",
           "cancelled", "canceled", "exited", "timeout", "timed_out"] | index($st) == null)] | length)
      + ((.session_crons // []) | length)) catch "unknown"),
    f("bg_text"; def own: tostring | gsub("[\u0001\u0002]"; " "); try (
      [ (.background_tasks[] | "\(.status):\n\u0001\(.description // "(no description)" | own)"),
        ((.session_crons // [])[]? | "scheduled:\n\u0001\(.prompt // "(no prompt)" | own)") ]
      | if length == 0 then "nothing running or scheduled" else join("\n\u0002| ") end) catch "") end' 2>/dev/null)
eval "$fields"

# ── Loop protection ───────────────────────────────────────────────────────────
# Second guard, independent of the first. Should stop_hook_active ever be reset
# — by compaction, a subagent boundary, or some path nobody has observed — one
# run of blocks still ends after MAX_BLOCKS. A single boolean is a single
# point of failure, and its failure direction is an infinite loop. Under Claude
# Code, where the flag is measured, a run never gets past one block.
# The count is of consecutive blocks, not of blocks in a session: it is read
# and removed below, before every later exit, and only block() writes it back.
# Every other exit lets this hook's run end; another Stop hook may still keep
# the turn going, but stingray then starts counting again from 0. A session-wide count
# that never reset left the hook doing nothing for the rest of a long session
# once spent — measured 2026-10-08 on a session that had reached 20 on 09-26
# and logged nothing after.
[ -z "$fields" ] || { [ -n "$session" ] && [ "$session" != "null" ]; } || exit 0

# Claude Code shows nobody the stderr of a hook that exits 0. Until 0.5.0 that
# was the only place a rejected key, a dead network or HTTP 400 on every request
# (issue #29) was reported, so each looked exactly like a turn judged and passed.
# tell <slug> <sentence> says it once per session: in the toast mod's file when
# that mod is waiting for one (plugin-toast), otherwise as a systemMessage.
#
# The sentences are kept until the hook exits and go out as one JSON object: two
# are not valid output, and under Codex the block itself is an object on stdout.
# A hook that exits 2 has no stdout to speak of, so there they stay untold and
# are said on a later turn.
to_tell=""; slugs=""
tell() {
  ( secs=; telling=1; log unavailable "" false "$1" ) 2>/dev/null
  [ -e "$STATE_DIR/stingray-told-$1-$session" ] && return
  to_tell="$to_tell${to_tell:+ }$2"; slugs="$slugs $1"
}
finish() {
  local rc=$? s
  [ -n "$to_tell" ] || return
  # The mod touches its file as each turn ends. An old one was left by a mod that
  # is gone, and nobody would read what is put there.
  if [ -n "$(find "$STATE_DIR/toast-$session" -mmin -1 2>/dev/null)" ] \
      && { printf '%s\n' "$to_tell" >>"$STATE_DIR/toast-$session"; } 2>/dev/null; then :
  elif [ "$rc" = 0 ]; then jq -cn --arg m "stingray: $to_tell" '{systemMessage: $m}'
  else return; fi
  for s in $slugs; do : 2>/dev/null >"$STATE_DIR/stingray-told-$s-$session"; done
}
trap finish EXIT
cannot_write() {
  [ -n "${telling:-}" ] && exit 0   # the record of this very failure
  unavailable state "unavailable — cannot write in $STATE_DIR" \
    "cannot write in its state directory ($STATE_DIR), so no turn is being judged."
}
unavailable() {  # unavailable <slug> <stderr marker> <sentence>; the turn ends unjudged
  echo "(stingray: $2)" >&2
  tell "$1" "$3"
  exit 0
}
count_file="$STATE_DIR/blocks-$session"
blocks=0
if [ -e "$count_file" ]; then
  read -r blocks 2>/dev/null <"$count_file"
  rm -f "$count_file" 2>/dev/null
fi
case "$blocks" in ''|*[!0-9]*) blocks=0 ;; esac

# First guard: built into the harness. True when re-entering after a block —
# by any Stop hook, not only this one. That re-entry is how a blocked turn
# normally ends, so the reset above ends the run too; without it, separate
# turns blocked once each would add up.
[ "$reentry" = "true" ] && exit 0

if [ "$blocks" -ge "$MAX_BLOCKS" ]; then
  echo "(stingray: block budget $MAX_BLOCKS reached; letting this turn end)" >&2
  exit 0
fi

[ -z "$fields" ] || { [ -n "$last" ] && [ "$last" != "null" ]; } || exit 0

# An unwritable directory would send the request and then drop its answer, since
# a block that cannot be counted is not made.
{ { [ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR"; } && [ -w "$STATE_DIR" ]; } 2>/dev/null \
  || cannot_write

log() {   # log <shape> <score> <would_block> [reason]
  printf '%s\n' "$(jq -cn \
    --arg s "$session" --arg m "$MODE" \
    --arg shape "$1" --arg score "$2" --arg wb "$3" --arg model "$MODEL" \
    --arg qh "${qset_hash:-}" --arg secs "${secs:-}" --arg pid "$prompt_id" --arg why "${4:-}" \
    '{ts:(now | floor | todate),session:$s,prompt_id:$pid,mode:$m,shape:$shape,score:$score,
      would_block:$wb,model:$model,qset_hash:$qh,secs:$secs}
     + (if $why == "" then {} else {reason:$why} end)')" 2>/dev/null >>"$STATE_DIR/decisions.jsonl" \
    || cannot_write
}
# A record that cannot be written is a failure path like any other, and every
# failure path exits 0. 2>/dev/null comes before the redirection on purpose:
# bash applies redirections left to right, so with it after, a failed >> prints
# "Is a directory" to stderr before the silencing takes effect, and that line
# reaches the user as hook output. Measured on bash 3.2.57 — the /bin/bash that
# hooks.json runs on macOS — and on 5.3. Without this, an unwritable decisions.jsonl beside a
# writable block counter still reached block(): the hook blocked while the one
# log that calibration depends on silently lost the decision.
# prompt_id is recorded so that blocks can be tied to the turn they stopped.

# There is no session id, so it is said each time.
[ -n "$fields" ] || { session=unreadable; rm -f "$STATE_DIR/stingray-told-payload-unreadable" 2>/dev/null
  unavailable payload "unavailable — jq could not read the hook's input" \
    "jq could not read what Claude Code passed to the hook, so no turn is being judged."; }

# The only exit that blocks. The reason goes to stderr because stdout does not
# reach the model (measured, see header).
block() {  # block <message>; the one exit that blocks
  # If the budget cannot be recorded, do not block. An unrecorded block is an
  # unbounded one: on a re-entry where stop_hook_active is unavailable nothing
  # would count the rounds. Failing to write is a failure path like any other.
  printf '%s\n' "$((blocks + 1))" 2>/dev/null >"$count_file" || cannot_write
  printf '%s\n' "$1" >&2
  exit 2
}
nudge() {  # nudge <shape description>
  block "stingray: this turn looks like it stopped half-done ($1).

If the user's earlier instruction already authorised it, finish it now before
ending the turn. If you are waiting on an external result (CI, a PR review),
launch the polling command in the background before ending the turn. If you
genuinely need a decision from the user, say which decision you are blocked on
rather than simply stopping."
}

# ── Language: whether to ask Jev, and about which language ───────────────────
# The judgement is made in the Jev section below. Nothing blocks here.
lang_setting() {  # lang_setting; prints the configured language, or nothing
  # Claude Code reads a project's settings from the directory the session started
  # in. cwd follows every cd: from a subdirectory the project's language was not
  # found, and the user-level one blocked correct replies. 314 of 2,421 real stops
  # had a cwd other than the session's first (2026-12-31). The Codex and Grok
  # adapters unset the variable, so there it is cwd.
  lcwd="${CLAUDE_PROJECT_DIR:-$hook_cwd}"
  for f in ${lcwd:+"$lcwd/.claude/settings.local.json" "$lcwd/.claude/settings.json"} \
           "${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/settings.json"; do
    [ -f "$f" ] || continue
    v=$(jq -r '.language // empty' "$f" 2>/dev/null)
    [ -n "$v" ] && { printf '%s' "$v"; return; }
  done
}
lang_ask=0; want=""; want_name=""
if [ "${STINGRAY_LANG:-}" = "1" ]; then
  want=$(lang_setting)
  if [ -n "$want" ]; then
    units=$(prose_units "$last") || unavailable perl "unavailable — perl failed" \
      "perl failed while measuring the reply, so no turn is being judged."
    case "$units" in ''|*[!0-9]*) ;; *) [ "$units" -ge 12 ] && lang_ask=1 ;; esac
  fi
fi
[ "$lang_ask" = "1" ] && want_name=$(lang_name "$want")

# ── Shape 3: count the background locally, ask Jev about the promise ─────────
# Require an actual array. Neither a missing key nor a null may be read as
# "nothing is running": has() is true for null, and [ .[]? ] over null counts
# zero, so either would turn shape 3 into "block whenever a promise is judged".
# A positive-case test still passes under that defect — it surfaces only as a
# wrong block on ordinary turns, which is why mutants.sh covers it.
#
# Scheduled work counts too. A cron polling the thing it promised to watch is a
# kept promise, and session_crons went unread until a probe showed shape 3
# blocking a turn whose cron was doing exactly the polling it asked for.
#
# A handoff to another Claude session counts as well: SendMessage to it, with no
# answer from it yet (hooks/handoffs.jq). "Handed to the Windows session,
# waiting for it to report" blocked a real turn that had done exactly that,
# because neither list shows a message waiting for a reply. perl filters the
# transcript first: on a 55 MB transcript it took 0.18–0.23s where grep -F took
# 1.9–3.7s and jq over the whole file 0.75–1.0s, all under the same load.
handoffs=""; ho_text=""
shape3_ask=0; watch_ask_match=0
if [ "$shape3_on" = "1" ] && [ -n "$running" ]; then
  case "$running" in *[!0-9]*) running=-1 ;; esac
  # Without a transcript file the scan is skipped and the count stays what the
  # payload says, as it was before handoffs were counted. A missing handoffs.jq
  # is a broken install: that is a failure, so the count becomes unknown.
  if [ "$running" -ge 0 ] && [ -f "$transcript" ] && [ ! -f "$HERE/handoffs.jq" ]; then
    running=-1; log watch_unjudged "" false
    tell install "handoffs.jq is missing, so promises to watch something are not being judged. Reinstall the plugin."
  elif [ "$running" -ge 0 ] && [ -f "$transcript" ]; then
    # A scan that fails leaves the count unknown, not zero: an unreadable file or
    # a record jq cannot parse must not turn a pending handoff into a block.
    # The whole file is scanned, not a tail: a handoff sent before the tail and
    # still waiting would be missed, the count would read zero, and shape 3 would
    # block a turn that had done what it said. What cost the time was not perl
    # but jq, slurping system-prompt and tool-list snapshots that only name
    # SendMessage; those two record types are skipped (issue #27). Measured
    # 2026-12-31 at load 3: 1.2 s on a 902 MB transcript, 4.1 s on 2.6 GB.
    # A scan still running after 3 seconds, or keeping more than 32 MiB for jq
    # (108 MB took jq 1.1 s), gives up and leaves the count unknown. The handler
    # exits instead of dying on the signal, which would make bash print
    # "Alarm clock" on stderr. -r is tested because perl -n exits 0 on a file it
    # cannot open, which would read as "no handoffs".
    if handoffs=$(set -o pipefail; [ -r "$transcript" ] || exit 1
        perl -ne 'BEGIN { $SIG{ALRM} = sub { exit 1 }; alarm 3 }
          if (/"SendMessage"|another Claude session|cross-session-message/
              && !/"type":"(?:prompt_snapshot|deferred_tools_delta)"/) {
            exit 1 if ($kept += length) > 33554432; print }' "$transcript" 2>/dev/null \
        | jq -rs -f "$HERE/handoffs.jq" 2>/dev/null); then
      # Not read from a here-string: bash writes that to a temporary file, and with
      # nowhere to put one the hook ended in an error instead of a message.
      sep=$'\002| '; mark=$'\001'   # as for the other items: a name can hold a path
      set -f; IFS=$'\n'
      for one in $handoffs; do
        running=$((running + 1))
        ho_text="$ho_text${ho_text:+
$sep}awaiting a reply from another Claude session:
$mark$one"
      done
      unset IFS; set +f
    else
      # Recorded, because nothing else shows that shape 3 was skipped, and a
      # transcript too long to scan stays too long for the rest of the session.
      handoffs=""; running=-1; log watch_unjudged "" false
      tell scan "this transcript could not be scanned for handoffs, so promises to watch something are not being judged. The other checks still run."
    fi
  fi
  if [ "$running" -ge 0 ]; then
    shape3_ask=1
    # With something running, a promise is kept only if that work is what was
    # promised — a build running while the turn promised to follow a PR review
    # satisfies a count and breaks the promise. Asked in the same request.
    [ "$running" -gt 0 ] && watch_ask_match=1
  fi
fi

# Codex, for one, passes no background list. Shape 3 then never runs, which
# someone who switched it on would otherwise not find out.
[ "${STINGRAY_SHAPE3:-}" = "1" ] && [ -z "$running" ] && tell no-background \
  "the list of background work is not available here, so promises to watch something are not being judged."

# ── Judged by Jev ─────────────────────────────────────────────────────────────
# Selective mode stops here when neither of its checks has a question to ask:
# the language, when the reply has too little prose, and shape 3, when the
# background list is missing or unreadable. Then no credential is read and no
# request is made. Without this exit a key sitting in ~/.config would send this
# turn's message with nothing to ask about it.
[ "$MODE" = "selective" ] && [ "$lang_ask" != "1" ] && [ "$shape3_ask" != "1" ] && exit 0
# Shapes 1 and 2 are asked only in active or shadow mode. In selective mode the
# request carries only the questions of the checks switched on.
jev_shapes=0
{ [ "$MODE" = "active" ] || [ "$MODE" = "shadow" ]; } && jev_shapes=1

KEY="${TYPESAFE_API_KEY:-${HOME:+$(cat "$HOME/.config/typesafe/api_key" 2>/dev/null)}}"
[ -n "$KEY" ] || unavailable no-key "unavailable — no key; Jev checks skipped" \
  "no TypeSafe API key was found, so no turn is being judged."
[ -s "$QUESTIONS" ] || unavailable questions "unavailable — questions.json not found" \
  "questions.json is missing, so no turn is being judged. Reinstall the plugin."

# Redaction: keep prose, drop everything else. Order matters — blocks first,
# then whole lines, then single tokens. Truncation happens AFTER redaction: the
# other way round, taking the last N bytes cuts a code fence in half, the pair
# no longer matches, and the whole block leaks.
#
# Project names to mask. Derived, not hardcoded: the directory you are in and
# the repository the remote points at. STINGRAY_REDACT_WORDS adds any others
# (comma separated) — sibling projects you happen to mention by name are not
# discoverable from here, so that list is the only way to cover them.
# Claude Code on Windows gives C:\Users\me\proj, so both separators count.
names="${hook_cwd//\\//}"; names="${names%/}"; names="${names##*/}"
# Both where the session is and where it started: after a cd out of the project,
# neither the project's folder nor its remote is found from cwd.
started="${CLAUDE_PROJECT_DIR:-}"; started="${started//\\//}"; started="${started%/}"; [ -n "$started" ] && names="$names,${started##*/}"
for d in "${hook_cwd:-}" "${CLAUDE_PROJECT_DIR:-}"; do
  [ -n "$d" ] && [ -d "$d" ] || continue
  origin=$(git -C "$d" remote get-url origin 2>/dev/null)
  origin="${origin%/}"; origin="${origin%.git}"; [ -n "$origin" ] && names="$names,${origin##*[/:]}"
  [ "${CLAUDE_PROJECT_DIR:-}" = "${hook_cwd:-}" ] && break
done

# Known ceiling, measured on 50 real messages through this exact pipeline rather
# than assumed: it does NOT reach "no private content". Line ranges into private
# files, internal component names, work-volume figures and third-party
# quotations survive. Project names other than the ones derived above survive.
# See README.
# One redaction pipeline, used for every field that leaves. Written once on
# purpose: a second copy of a redactor already drifted from this one here and
# dropped a rule the README still promised.
#
# redact_text message keeps the end of the text, 2,400 bytes: about 800 CJK
# characters. redact_text background puts the list on one line and shortens
# its items to 6,000 in all. Both cut after redacting, since a cut could split a fence or a path.
#
# secret() is the one definition of a secret. It is asked twice: here, before
# anything is cut, since a cut through a key leaves a piece no pattern knows, and
# again on the finished request, which also carries tool names.
#
# sk- counts wherever it stands, unless the letters before it make a word that ends
# in "sk": "task-..." held every turn that named such a branch. The word has to be
# whole. After a digit, a % or the start of an escape the letters may be the end of
# an encoded character (\uff1a, \x9a, %253A), and listing the encodings missed one
# each time, which sent the key. Nothing is cut out of the text, since a key may
# itself contain "desk-". The finished request (second argument) is JSON, and
# stingray-codex.sh writes every Chinese character in it as an escape, so there
# the escapes are undone.
SECRET_SUB='
  sub secret {
    my ($t, $json) = @_;
    return 1 if $t =~ /gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----/;
    if ($json) {
      $t =~ s/\\u001b/\x1b/gi;
      $t =~ s/\\u[0-9a-f]{4}|\\(.)/($1 \/\/ "") eq "\\" ? "\\" : " "/gie;
    }
    $t =~ s/(?:\\u001b|\x1b)\[[0-9;?]*(?!sk-)[A-Za-z]/ /gi;
    while ($t =~ /sk-[A-Za-z0-9_-]{16,}/g) {
      my $at = $-[0];
      my $before = $at > 64 ? "0" . substr($t, $at - 64, 64) : substr($t, 0, $at);
      return 1 unless $before =~ /(?:\A|[^A-Za-z0-9%\\\x1b#]|\\(?![xuUcN])|\\u00(?:[01][0-9a-f]|7f)|#(?!x)|\\[nrt]|\[[0-9;?]+[A-Za-z])(?:[A-Za-z]*(?:[Tt]a|[Dd]i|[Rr]i|[Dd]e|[Mm]a|[Ff]la|[Cc]a|[Bb]a|[Kk]io|[Ww]hi|[Bb]ri|[Ff]ri|[Dd]u|[Hh]u|[Tt]u|[Mm]u|[Rr]u|[Bb]asili|[Aa]steri|[Oo]beli|[Tt]amari)|(?<![\\\[^b])A|(?<![\\^])a)\z/;
      pos($t) = $at + 3;
    }
    return 0;
  }
'
redact_text() {
  # Credential shapes first: an Authorization header or a token-looking field
  # must not survive into the request, and the outgoing scan covers only sk-,
  # GitHub, AWS and PEM. A cron prompt is free text written by the model and can
  # carry a curl command with a header in it.
  perl -0777 -se "$SECRET_SUB"'
    $_ = <STDIN>; $_ = "" unless defined;
    # These two mark the items of the list, below. A space, not nothing, which
    # would join what stands around them: "a", \x01, "sk-..." read as "ask-...".
    tr/\x01\x02/  / if $kind eq "message";
    # Code blocks go first: the rules for headers and fields took an opening fence
    # for the value, and what the block held was sent. \x03 stands where one was, so
    # that those rules do not take the sentence after it either.
    tr/\x03\x04/  /;
    # Line by line first, item by item: a longer fence may hold a ``` one, and a
    # fence may open at the end of a line of text. Any other ``` on a line could be
    # either end of a block, and then the item is left to the pairs below, as is what
    # follows a fence that is never closed. ~~~ blocks are not read: compilers point
    # at errors with such lines, and the text between two of them was lost.
    $_ = join "", map {
      my ($t, $out, $rest, $len) = ($_, "", "", 0);
      for my $line (split /^/m, $t) {
        if ($len) {
          $rest .= $line;
          if ($line =~ /^ {0,3}(`+)\s*\z/ && length $1 >= $len) {
            $len = 0; $out .= " \x03 " . ($line =~ /\n/ ? "\n" : "");
          } elsif ($len == 3 && $line =~ /```/) { $out = undef; last }
        } elsif ($line =~ /^([^`]*)(`{3,})[^`\s]*\s*\z/) {
          my ($before, $f) = ($1, $2);
          $out .= $before if $before =~ /[^\x01 ]/;
          ($rest, $len) = (substr($line, length $before), length $f);
        } elsif ($line =~ /```/) { $out = undef; last }
        else { $out .= $line }
      }
      defined $out ? $out . ($len ? $rest : "") : $t;
    } split /(?=\n\x02)/;
    s/```(?:(?!\x02).)*?```/ \x03 /gs;     # fenced code blocks (paired, within one item)
    # Before those rules, which took this header and left the key. One with no key
    # after it is only a mention; a long name after that has no digit in it.
    exit 10 if /-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----(?:(?!\x02).){0,200}?(?=[A-Za-z+\/]*[0-9])[A-Za-z0-9+\/]{20}/s;
    s/\bAuthorization\s*:\s*[^\s\x02\x03]+(\s+[^\s\x02\x03]+)?/Authorization: <redacted>/gi;
    s/\b(Bearer|Basic)\s+[A-Za-z0-9._~+\/=-]{8,}/$1 <redacted>/g;
    s/\bgithub_pat_[A-Za-z0-9_]{20,}/<redacted credential>/g;
    s/("?)(?:api[_-]?key|auth[_-]?token|access[_-]?token|secret|password|passwd|pwd)\1\s*[:=]\s*"?[^"\s,;}]{6,}"?/<redacted credential>/gi;
    s/^[\s\x03]*>.*$/ /mg;                 # block quotes
    s/(?<!`)`[\w-]{0,40}(?:authorization|token|secret|password|key)`(?=\s{0,60}[:=|])/\x04/gi;   # the place of a name, for the last step
    s/`[^`\n]{1,200}`/ /g;                 # inline code
    s{https?://[\x21-\x7e]+|www\.[\x21-\x7e]+}{ }g;   # URLs, in place; see prose_units
    $_ = join "", grep {
      !m{(?:/Users/|/private/|/home/|~/|[A-Za-z]:\\)[^\s"'"'"'`,)]+}       # absolute paths
      && !m{\b[\w.-]+/[\w./-]+\.[A-Za-z0-9]{1,6}\b}                       # relative paths
      && !m{\b[\w-]+\.(?:rs|swift|py|ts|tsx|js|jsx|sh|json|toml|ya?ml|lock|md|c|h|cpp|go|rb|java|kt)\b}
    } split /^/m;
    my @names = grep { length > 2 && !/\A[\xC0-\xFF][\x80-\xBF]+\z/ } split /\s*,\s*/, ($n // "");
    push @names, map { s/^\s+|\s+\z//gr } split /,/, ($words // "");
    my $mask = sub {
      my $step = shift;
      # The longest first, or "acme" would be cut out of "acme-falcon".
      for my $w (sort { length $b <=> length $a } grep { length } @_) {
        # Not \b: the text is bytes, where a Chinese name has no word boundary. An
        # end that is no letter needs none: ".acme.io" in "api.acme.io". A folder
        # named with one Chinese character is left alone: it would be cut out of
        # other words. One that the user listed is masked.
        my $l = $w =~ /\A[A-Za-z0-9_]/ ? "(?<![A-Za-z0-9_])" : "";
        my $r = $w =~ /[A-Za-z0-9_]\z/ ? "(?![A-Za-z0-9_])" : "";
        my $q = quotemeta $w;
        # Before the scan a whole key is stepped over: "sk-task-runner-<secret>" in
        # a folder named task-runner has to reach it as it is. Not after the scan,
        # where the "sk-" of "task-acme" is left and is no key.
        if ($step) { s/(sk-[A-Za-z0-9_-]{16,})|$l$q$r/defined $1 ? $1 : "<project>"/gie }
        else       { s/$l$q$r/<project>/gi }
      }
    };
    # A project named "msk-..." would hold every reply that names it.
    $mask->(1, grep { /[A-Za-z0-9]sk-/i } @names);
    # Before the rules that replace a part of a word: "sk-proj-..." in a folder
    # named proj, or a key with a run of hex, was cut in two and its rest sent.
    exit 10 if secret($_);
    # What the rules for headers and fields above left of a credential. This runs
    # last and only removes; changing those rules instead let something else
    # through each time (#36). A token has a digit and a letter, so that "basic
    # authentication" stays, and on another line it has to stand alone there, so
    # that a sentence stays.
    # Every run has a limit, or a repeated "bearer=" takes longer than the hook has.
    my $tok = qr/(?=[A-Za-z._~+\/=:-]{0,200}[0-9])(?=[0-9._~+\/=:-]{0,200}[A-Za-z])[A-Za-z0-9._~+\/=:-]{8,}/;
    my $val = qr/(?=[!#-&(-{}~]{0,200}?[0-9])(?=[!#-@\[-`{}~]{0,200}[A-Za-z])[!#-&(-{}~]{8,}/;   # ASCII but space, quotes and |
    my $gap = qr/[ \t"\x27*_:=|,`{}()\[\]\\<]{1,80}+/;
    my $far = qr/[\s"\x27*_:=|,`{}()\[\]\\<]{1,80}+(?:\x03[\s"\x27`]{1,24}+){0,3}(?:(?<=[\n ])(?:[-+]|\d{1,2}\.)[ \t]{1,3})?/;
    my $end = qr/(?=[ \t\r"\x27`,;.)}\]>]{0,24}(?:\n|\z))/;
    my $sep = qr/["\x27*_\\\s)\]]{0,60}+[:=|]/;
    my $who = qr/\b(?:bearer|basic|digest|negotiate|apikey|hawk)\b/i;
    my $auth = qr/(?<![A-Za-z0-9])authorization$sep/i;
    my $name = qr/(?<![\w-])[\w-]{0,40}?(?:token|secret|password|passwd|pwd|credential|cookie|(?:api|access|private|signing|secret)[ _-]?key)s?$sep|\x04\s{0,60}[:=|]/i;
    # The parameters of a header: joined by commas, and one of them such as only a
    # credential has. A sentence or the fields of a log line with response= stay.
    my $pair = qr/[\w-]{1,40}=(?:\\?"[^"\n\x02\x03]*"|[!#-+\--~]+)/;   # ASCII, as Chinese text may follow at once
    my $run = qr/(?:[ \t]{1,9}|[ \t]{0,9}\r?\n[ \t]{0,40})$pair(?:[ \t]{0,9},(?:[ \t]{0,9}|[ \t]{0,9}\r?\n[ \t]{0,40})$pair)*/;
    my $real = qr/(?<![\w-])(?:nonce|response|signature|cnonce|mac|oauth_\w+)=/i;
    s/($auth[^\n\x02\x03]{0,9}\b(?:digest|hawk|oauth|aws4-hmac-sha256)\b)($run)/my ($all, $head, $list) = ($&, $1, $2); $list =~ $real ? "$head <redacted>" : $all/gie;   # a match inside clears $1
    s/(<redacted>)([^"=\n\x02\x03]{0,60}",)?($run)/my ($all, $mark, $list) = ($&, $1, $3); $list =~ $real ? $mark : $all/gie;
    s/((?:<redacted>|$who|$auth)(?:$gap(?:token|key|oauth|$who)\b)?)(?:($gap)$tok|($far)$tok$end)/$1 . ($2 \/\/ $3) . "<redacted>"/gie;
    s/($name)(?:($gap?)$val|($far)$tok$end)/$1 . ($2 \/\/ $3) . "<redacted>"/gie;
    tr/\x03\x04/  /;
    s/\b[0-9a-f]{7,40}\b/ /g;              # commit SHAs
    s/(?:#\d+|\bPR\s*\d+|\bissue\s*\d+)/ /gi;
    $mask->(0, @names);
    s/[ \t]{2,}/ /g; s/\n{3,}/\n\n/g;
    if ($kind eq "message") {
      s/\n+\z//;
      $_ = substr($_, -2400) if length > 2400;
      s/\A[\x80-\xBF]{1,3}//;             # the rest of a character the cut split
      # Nothing but space is nothing to judge. The text is bytes here, so the
      # Unicode spaces (U+3000, U+2028 and the rest) are written out.
      $_ = "" if /\A(?:\s|\xC2[\x85\xA0]|\xE1\x9A\x80|\xE2\x80[\x80-\x8A\xA8\xA9\xAF]|\xE2\x81\x9F|\xE3\x80\x80)*\z/;
    } else {
      s/:[ \t]*\n?\x01?[ \t]*\n?(?=\x02|\z)/:\n(description withheld)\n/g; s/\n\z//;
      my @items = split /\n(?=\x02)/;
      tr/\n/ /, tr/\x01\x02//d for @items;
      # Over 6,000 bytes the longest items give way and the short ones stay whole:
      # shortest first, each may take an equal share of what is still free.
      my ($left, $n) = (6000 - $#items, scalar @items);
      for my $i (sort { length $items[$a] <=> length $items[$b] } 0 .. $#items) {
        my $share = $left > 0 ? int($left / $n) : 0;
        if (length $items[$i] > $share) {
          $items[$i] = substr($items[$i], 0, $share);
          $items[$i] =~ s/[\xC0-\xFF][\x80-\xBF]*\z//;   # a character the cut may have split
        }
        $left -= length $items[$i]; $n--;
      }
      $_ = join " ", @items;
    }
    print;
  ' -- -n="$names" -words="${STINGRAY_REDACT_WORDS:-}" -kind="$1"
}

# The cut counts bytes, so it can land inside a multi-byte character and leave its
# continuation bytes at the front; they are dropped. Otherwise mask_language_names
# below (perl -CSD) died on the first one with "Malformed UTF-8 character (fatal)"
# and printed nothing, and wrong_language was asked about an empty final_text. A
# real zh-TW reply cut that way was blocked at 0.55 (2026-10-01). See case L11.
redact_failed() {  # redact_failed <status of redact_text>
  [ "$1" = 10 ] && unavailable secret "payload held — secret pattern in outgoing request" \
    "a turn was not judged, because the text to send looks like it holds a secret."
  unavailable perl "unavailable — perl failed" \
    "perl failed while removing private text, so nothing was sent and no turn is being judged."
}
redacted=$(printf '%s' "$last" | redact_text message) || redact_failed $?

# The language question sees language NAMES replaced by a placeholder. Asked
# whether a reply is in 繁體中文, Jev reads a reply that merely mentions 簡體中文
# as one written in it: "E（簡體中文，#142）已用 merge commit 合併。…" blocked three
# turns in a row, 0.62–0.79. Replayed with the name replaced, that reply scored
# 0.11, and replies actually written in Simplified Chinese, English, Japanese and
# Korean still scored 0.61–0.96. Rewording the criterion instead did not move
# the false positives (0.62–0.91) and cost the Korean reply (0.56 → 0.40). What
# the question judges is the script and wording, which the names are not. Only
# wrong_language gets this text; shapes 1 and 2 keep their measured input.
# The English names are bounded by Latin letters, not \b: Perl counts a Han
# character as a word character, so \b found no boundary in "English版".
mask_language_names() {
  perl -CSD -Mutf8 -pe '
    s/繁體中文|繁体中文|簡體中文|简体中文|簡体中文|正體中文|中文|英文|日文|日語|日语|韓文|韓語|韩语|간체\s*중국어|번체\s*중국어|중국어|영어|일본어/〔語言〕/g;
    s/(?<![A-Za-z])(?:simplified\s+chinese|traditional\s+chinese|chinese|english|japanese|korean)(?![A-Za-z])/〔語言〕/gi'
}
lang_text=""
[ "$lang_ask" = "1" ] && { lang_text=$(printf '%s' "$redacted" | mask_language_names) || redact_failed $?; }

[ -n "$redacted" ] || exit 0

# Tool names for this turn, taken from the transcript. When they cannot be read,
# say so in the payload rather than inventing "no tools" — that value decides
# shape 1. See turn-tools.jq for why promptId cannot filter assistant records.
#
# jq gets only this turn: perl prints from the first line that carries the
# prompt id to the end, as suggested in issue #27. Slurping the whole file ran a
# 1.68 GB transcript past the hook's 10-second timeout, so the hook was killed
# before it judged anything. perl searches the last TAIL_BYTES (128 MiB, about
# 0.15 s), not the file, so the cost stops growing with the session; of 37,174
# real turns, 50 were longer than even 16 MiB (2026-12-31).
# When the search starts inside the file, the first line found might be a later
# record of a turn that began before it, and the calls in between would go
# uncounted. So a record of another prompt has to come first; without one, or
# with more than 32 MiB to parse, the list is unavailable. seek lands inside a
# record, and that one line is dropped.
tools="tool list for this turn unavailable"
if [ -f "$transcript" ] && [ -f "$HERE/turn-tools.jq" ] && [ -n "$prompt_id" ]; then
  t=$(set -o pipefail
      perl -e '
        my ($file, $pid, $tail) = @ARGV;
        open(my $fh, "<", $file) or exit 1;
        my $cut = -s $fh > $tail;
        if ($cut) { seek($fh, -$tail, 2); <$fh> }
        my ($on, $other, $kept) = (0, 0, 0);
        while (<$fh>) {
          if (!$on) {
            if (index($_, $pid) < 0) { $other ||= /"promptId":"/; next }
            exit 1 if $cut && !$other;
            $on = 1;
          }
          exit 1 if ($kept += length) > 33554432;
          print;
        }' "$transcript" "$prompt_id" "$TAIL_BYTES" 2>/dev/null \
      | jq -rs --arg pid "$prompt_id" -f "$HERE/turn-tools.jq" 2>/dev/null) || t=""
  [ -n "$t" ] && tools="$t"
fi

# Only the statuses leave the machine — never a background task's description or
# command line.
# What the background work IS, not just how much of it there is. Judging whether
# a promise to watch something is kept needs the two side by side: a build
# running while the turn promised to follow a PR review satisfies "something is
# running" and misses the broken promise entirely.
#
# This is more than the statuses that used to be sent. Descriptions and cron
# prompts are written by the model and carry project names and work detail, so
# they go through the same redaction as the message. Command lines are still
# never sent.
# An absent or non-array background_tasks produces no output here, so the line
# below reports the list as unavailable. It used to iterate with []? and report
# "nothing running or scheduled" — unknown state sent to Jev as confirmed
# inactivity, the same mistake shape 3 guards against with its own type check.
# Observed in tests/network.sh B7, which sends a payload with background_tasks
# deleted and reads the recorded request body: every question's
# instructions.background is "background list unavailable", and with the old
# expression restored it is "nothing running or scheduled".
# Redaction drops a whole line that holds a path or a file name, so each status,
# description and separator is on its own: on one line, a single "Run
# tests/acceptance.sh" erased every other item, and the list went out as
# unavailable. An item left with no description says that it was withheld, so
# that it does not read as work with nothing to it. The \u0001 keeps a description
# that begins with ">" from being dropped as a quoted line, and \u0002 marks where
# an item begins, which "| " cannot: a table in a prompt has it on every row. tr joins the lines
# again and removes it. The list itself is built where the payload is read.
[ -n "$bg_text" ] || bg_text="background list unavailable"
# Only the session's name leaves the machine for a handoff, never the message.
if [ -n "$handoffs" ]; then
  case "$bg_text" in
    "nothing running or scheduled") bg_text="$ho_text" ;;
    *) bg_text="$bg_text
$sep$ho_text" ;;
  esac
fi
# A scheduled prompt has no length limit and this text goes into up to three
# questions. The body goes to curl as one config line, whose length some versions
# are said to limit (not measured; 1.3 MB passed on 8.7.1).
bg_text=$(printf '%s' "$bg_text" | redact_text background) || redact_failed $?
# Not ${bg_text// /}: bash 3.2 took 8 s for that on 10 KB, and the text of a
# scheduled prompt has no length limit.
case "$bg_text" in *[!\ ]*) ;; *) bg_text="background list unavailable" ;; esac

# watch_mismatch is asked only when something is running, alongside watch_claim:
# with nothing running, the count has already decided that a promise, if one was
# made, has no mechanism behind it. watch_claim and wrong_language carry only
# what they judge — the message, and for the language the language — because
# the tool list and background are no evidence about either.
#
# wrong_language carries the final message and the language, and nothing else:
# the tool list and background are no evidence about language. And the language
# goes on that question only. Adding it to no_action or broken_promise would
# change their input, and the 81.8% they were measured at would no longer be a
# measurement of them.
body=$(jq -cn --arg m "$MODEL" --arg ft "$redacted" --arg tl "$tools" \
  --arg bg "$bg_text" --argjson s3 "$shape3_ask" --argjson wm "$watch_ask_match" \
  --argjson js "$jev_shapes" --argjson la "$lang_ask" --arg lang "$want_name" \
  --arg lft "$lang_text" \
  --slurpfile q "$QUESTIONS" '
  {model: $m,
   state: {source: "the end of one turn in a Claude Code transcript"},
   questions: ($q[0]
     | (if $s3 == 1 then . else del(.watch_claim) end)
     | (if $wm == 1 then . else del(.watch_mismatch) end)
     | (if $js == 1 then . else del(.no_action, .broken_promise) end)
     | (if $la == 1 then . else del(.wrong_language) end)
     | with_entries(
        if .key == "wrong_language"
        then .value.instructions += {final_text: $lft, language: $lang}
        elif .key == "watch_claim"
        then .value.instructions += {final_text: $ft}
        else .value.instructions += {final_text: $ft, tools: $tl, background: $bg} end))}
' 2>/dev/null) || unavailable questions "unavailable — questions.json cannot be read" \
  "questions.json cannot be read, so no turn is being judged. Reinstall the plugin."

# Scan the exact bytes about to be transmitted, not one field of them. The body
# also carries tool names taken from the transcript, background statuses and the
# question text; scanning only the redacted message left those uncovered while
# the README claimed the outgoing bytes were scanned.
#
# perl answers 10 for a secret and 11 for none. Anything else means that nothing
# was scanned, and then nothing is sent.
printf '%s' "$body" | perl -0777 -ne "$SECRET_SUB"'exit(secret($_, 1) ? 10 : 11)' 2>/dev/null
scanned=$?
[ "$scanned" = 11 ] || redact_failed "$scanned"

# The question set is part of the classifier's contract, so its hash is logged
# with every decision: changing one line of criteria moves the whole score
# distribution, and a threshold calibrated under the old wording is void.
#
# Hash questions.json, NOT the request body. The body's questions carry this
# turn's final_text, tools and background, so hashing it yields a value that
# differs every turn — which cannot show a criteria edit, which is the only
# thing it exists to show.
qset_hash=$(jq -cS . "$QUESTIONS" | shasum -a 256); qset_hash=${qset_hash:0:16}

# The request carries Authorization: Bearer $KEY. Plain HTTP is allowed only to
# loopback, where the local test stubs live; anywhere else it would put the key
# on the wire in cleartext. STINGRAY_ENDPOINT is how that could happen, so the
# check sits here rather than in documentation.
case "$ENDPOINT" in
  https://*) ;;
  http://127.0.0.1[:/]*|http://localhost[:/]*|http://[::1][:/]*|http://127.0.0.1|http://localhost) ;;
  *) unavailable endpoint "refusing to send credentials to a non-HTTPS, non-loopback endpoint" \
       "STINGRAY_ENDPOINT is not HTTPS, so nothing is sent and no turn is being judged." ;;
esac

# The key and the body reach curl as config lines on stdin, never as arguments.
# Any process on the machine can read a running program's arguments, and the key
# was among them for as long as each request took. Windows also converts a native
# program's arguments to the system code page: under Git Bash with code page 950
# the endpoint received Big5 and answered HTTP 400 to every request, English
# replies included, because questions.json is Traditional Chinese and is in each
# body (issues #26 and #29). Inside the quotes of a curl config line only \ and "
# need escaping; the body is one line of JSON, with every control character
# already escaped.
KEY=${KEY//[$'\r\n']/}

# hooks.json gives the whole hook 10 seconds. After a slow handoff scan the full
# STINGRAY_TIMEOUT would run past that, and a killed hook reports nothing, so
# whatever was spent beyond 2 seconds comes off the request's limit.
curl_max=$TIMEOUT
[ "$SECONDS" -gt 2 ] && curl_max=$(awk -v t="$TIMEOUT" -v s="$SECONDS" 'BEGIN { r = t + 2 - s; print (r < 1 ? 1 : r) }')
out=$(printf '%s\n%s\n' "$KEY" "$body" \
  | LC_ALL=C sed -e 's/[\\"]/\\&/g' -e 's/$/"/' \
      -e '1s/^/header = "Authorization: Bearer /' -e '2s/^/data-binary = "/' \
  | curl -sS -w '\n%{http_code} %{time_total}' --max-time "$curl_max" \
  -K - -H 'content-type: application/json' "$ENDPOINT" 2>/dev/null) || {
    unavailable network "unavailable — network/timeout" \
      "the judging service did not answer in time, so a turn was not judged."; }
# The last line is curl's own; everything before it is the answer.
meta=${out##*$'\n'}; out=${out%$'\n'*}; code=${meta%% *}; secs=${meta#* }
case "$code" in
  200) ;;
  401|403) unavailable key "unavailable — HTTP $code" \
    "the judging service rejected the API key (HTTP $code), so no turn is being judged." ;;
  *) unavailable "http-$code" "unavailable — HTTP $code" \
    "the judging service answered HTTP $code, so a turn was not judged." ;;
esac

# Every question asked needs a number in [0,1] back. A changed answer format, or
# a login page in place of the service, otherwise left shape 3 and the language
# unjudged with no sign of it at all.
# "-" stands for a score that is absent or outside [0,1]. A character allowlist
# would admit "2" or "1.2.3", and a score of 2 clears any threshold: malformed
# input must not be able to block.
scores=$(printf '%s\n%s\n' "$body" "$out" | jq -rs '
  (.[1].answers) as $a
  | def score($q): (try $a[$q].noul catch null)
      | if type == "number" and . >= 0 and . <= 1 then tostring else "-" end;
  [ .[0].questions | keys[] as $q | score($q) != "-" ] as $ok
  | [ (if ($ok | all) then "all" elif ($ok | any) then "some" else "none" end),
      score("wrong_language"), score("watch_claim"), score("watch_mismatch"),
      score("no_action"), score("broken_promise") ] | join(" ")' 2>/dev/null)
set -f; set -- $scores; set +f
got=${1:-none}; wl=${2:--}; wc=${3:--}; wm=${4:--}; na=${5:--}; bp=${6:--}
case "$got" in
  all) ;;
  some) tell partial "the judging service left some questions unanswered, so not every check is running." ;;
  *) unavailable malformed "unavailable — malformed response" \
    "the judging service sent an answer that cannot be read, so a turn was not judged." ;;
esac

# Which scores reach the threshold, in one go. A missing score counts as 0, so
# the other one of shapes 1 and 2 is still judged.
hits=$(awk -v wl="${wl#-}" -v wc="${wc#-}" -v wm="${wm#-}" \
  -v a="${na/#-/0}" -v b="${bp/#-/0}" -v t="$TAU" 'BEGIN {
    f = "none"
    if (a >= t && a >= b) f = "no_action"
    else if (b >= t) f = "broken_promise"
    print (wl != "" && wl >= t) + 0, (wc != "" && wc >= t) + 0, (wm != "" && wm >= t) + 0, f, (a > b ? a : b)
  }') && [ -n "$hits" ] \
  || unavailable awk "unavailable — awk failed" "awk failed while comparing the scores, so no turn is being judged."
set -f; set -- $hits; set +f
wl_hit=$1; wc_hit=$2; wm_hit=$3; fired=$4; score=$5
# The language first: one block per stop carries one instruction, and a reply
# the user cannot read in their own language is the more basic failure of the
# two. An answer that is absent or outside [0,1] leaves the language unjudged
# rather than failing the rest of the response.
if [ "$lang_ask" = "1" ] && [ "${wl:--}" != "-" ]; then
  if [ "$wl_hit" = "1" ]; then
    if [ "$lang_blocks" = "1" ]; then
      log wrong_language "$wl" true
      block "stingray: this turn's final message is not in the configured language
(settings \"language\": \"$want\"; judged not to be $want_name).

Rewrite that final message in $want_name now. Keep the content as it was, and
leave code blocks, commands, paths and identifiers exactly as they are."
    fi
    log wrong_language "$wl" false
  else
    log language_ok "$wl" false
  fi
fi
# Shape 3. A promise judged at or above τ with nothing running or scheduled
# blocks on shape 3's own switch; with something running it blocks only if the
# correspondence judgement also fires, on STINGRAY_SHAPE3_JUDGE. An answer that
# is absent or outside [0,1] leaves shape 3 unjudged.
if [ "$shape3_ask" = "1" ] && [ "${wc:--}" != "-" ]; then
  if [ "$wc_hit" != "1" ]; then
    log watch_none "$wc" false
  elif [ "$running" = "0" ]; then
    if [ "$shape3_blocks" = "1" ]; then
      log unwatched "$wc" true
      nudge "it promises to watch an external result, but nothing is running in the background"
    fi
    log unwatched "$wc" false
  elif [ "${wm:--}" != "-" ]; then
    if [ "$wm_hit" = "1" ]; then
      if [ "$watch_judge_blocks" = "1" ]; then
        log unwatched "$wm" true
        nudge "it promises to watch an external result, and nothing that is running corresponds to it"
      fi
      log unwatched "$wm" false
    else
      log watch_ok "$wm" false
    fi
  fi
fi
[ "$jev_shapes" = "1" ] || exit 0

[ "${na:--}" = "-" ] && [ "${bp:--}" = "-" ] && exit 0

[ "$fired" != "none" ] || { log none "$score" false; exit 0; }

if [ "$jev_blocks" = "1" ]; then
  log "$fired" "$score" true
  case "$fired" in
    no_action)       nudge "this turn did nothing at all" ;;
    broken_promise)  nudge "it declared an action that this turn's tool calls do not account for" ;;
  esac
fi
log "$fired" "$score" false
exit 0
