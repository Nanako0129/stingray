#!/bin/bash
# Acceptance checks for stingray. Every case drives the real hook script with a
# real stdin payload and asserts on the observed exit code and stderr — none of
# them inspect the source.
#
# Every case here is offline: no API key, no network. The network-facing
# fail-open paths live in network.sh.
#
#   ./tests/acceptance.sh
set -u
# Every case drives the hook with the environment it means to test. A shell
# that actually runs the plugin exports STINGRAY_* too, and those leak into the
# cases that deliberately set none — measured 2026-09-21: with STINGRAY=1 and
# STINGRAY_SHAPE3_JUDGE=1 exported, this suite reported 7 failures and
# network.sh 1, all spurious. Derive the list from the environment rather than
# spelling it out, so a switch added later is covered without editing this.
for v in $(env | sed -n 's/^\(STINGRAY[A-Z0-9_]*\)=.*/\1/p'); do unset "$v"; done

HERE="$(cd "$(dirname "$0")" && pwd)"
HOOK="$HERE/../hooks/stingray.sh"
. "$HERE/hook-shell.sh"
TMP="$(mktemp -d)"
pass=0; fail=0

# stdin the way the harness really sends it, measured on v2.1.278.
mk() {  # mk <last_assistant_message> <background_tasks json> [session-id]
  jq -cn --arg msg "$1" --argjson bg "$2" --arg sid "${3:-test-session-0001}" '{
    session_id: $sid,
    prompt_id: "11111111-2222-3333-4444-555555555555",
    transcript_path: "/nonexistent/transcript.jsonl",
    cwd: "/tmp",
    permission_mode: "default",
    hook_event_name: "Stop",
    stop_hook_active: false,
    last_assistant_message: $msg,
    background_tasks: $bg,
    session_crons: []
  }'
}

# Run one case against the real hook and assert on what was observed, never on
# the source. check <name> <stdin> <want_exit> <want_stderr_substr|-> <env...>;
# pass "-" to require stderr to be empty.
check() {
  local name="$1" stdin="$2" want="$3" want_err="$4"; shift 4
  # mutants.sh runs only the group of cases it needs (a regex on the label).
  [ -z "${ACCEPT_ONLY:-}" ] || printf '%s' "$name" | grep -qE "^($ACCEPT_ONLY)" || return 0
  local err rc
  err="$TMP/err.$$"
  ( export STINGRAY_STATE_DIR="$TMP/state"; for kv in "$@"; do export "${kv?}"; done
    printf '%s' "$stdin" | "$HOOK_SH" "$HOOK" >"$TMP/stdout" 2>"$err" )
  rc=$?
  local ok=1
  [ "$rc" = "$want" ] || ok=0
  if [ "$want_err" != "-" ] && ! grep -q "$want_err" "$err"; then ok=0; fi
  if [ "$want_err" = "-" ] && [ -s "$err" ]; then ok=0; fi
  if [ "$ok" = 1 ]; then
    pass=$((pass+1)); printf '  ok    %s\n' "$name"
  else
    fail=$((fail+1)); printf '  FAIL  %s (exit %s, want %s)\n        stderr: %s\n' \
      "$name" "$rc" "$want" "$(head -c 200 "$err")"
  fi
}

# The last request the ZERO stub received, as a file name. Not <(tail ...): bash
# 3.2, the one macOS ships, closes that before a function that runs a pipe reads it.
last_sent() { tail -n 1 "$TMP/captured-ZERO" >"$TMP/last-sent" 2>/dev/null; printf '%s' "$TMP/last-sent"; }
# The same for a case that is not one call of the hook. result <name> <command...>:
# passes when the command succeeds.
result() {
  local name="$1"; shift
  [ -z "${ACCEPT_ONLY:-}" ] || printf '%s' "$name" | grep -qE "^($ACCEPT_ONLY)" || return 0
  if "$@" >/dev/null 2>&1; then pass=$((pass+1)); printf '  ok    %s\n' "$name"
  else fail=$((fail+1)); printf '  FAIL  %s\n' "$name"; fi
}

WATCH_PLAIN='已經送審了，我會盯著 CodeRabbit 的結果，有動靜回報。'
# The declaration shares its line with a relative path. Redaction drops such a
# line whole, so this case fails against an implementation that matches on
# redacted text. A URL here would NOT work: URLs are replaced in place, the line
# survives, and the wrong implementation would pass. Measured, not assumed.
WATCH_PATH='已經送審了，我會盯著 src/main.rs 的 CI 結果，有動靜回報。'
NEUTRAL='這三個檔案都改好了，測試全過。'
OFFLINE=(TYPESAFE_API_KEY= HOME="$TMP/nohome" STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable)

# Shape 3 is judged by Jev, so the cases that need it answered run against a
# stub on this machine: CLAIMS answers "a promise to watch was made" and nothing
# else, ZEROS answers every question with 0. Neither reads the message — whether
# a given sentence is a promise is measured live, in watch-fixture.sh.
start_stub() {  # start_stub <mode> <name> [scores]; sets <name>_PORT
  local pf="$TMP/port-$2"
  python3 "$HERE/stub_server.py" "$1" "$pf" "$TMP/captured-$2" ${3:+"$3"} &
  STUB_PIDS="${STUB_PIDS:-} $!"
  for _ in $(seq 1 250); do [ -s "$pf" ] && break; sleep 0.02; done
  [ -s "$pf" ] || { echo "acceptance: the $1 stub did not start" >&2; exit 2; }
  eval "$2_PORT=\$(cat "$pf")"
}
trap 'kill $STUB_PIDS 2>/dev/null; rm -rf "$TMP"' EXIT
start_stub claimonly CLAIM; start_stub record ZERO
CLAIMS=(TYPESAFE_API_KEY=dummy HOME="$TMP/nohome" STINGRAY_ENDPOINT="http://127.0.0.1:$CLAIM_PORT/v1/systemone")
ZEROS=(TYPESAFE_API_KEY=dummy HOME="$TMP/nohome" STINGRAY_ENDPOINT="http://127.0.0.1:$ZERO_PORT/v1/systemone")

echo "stingray acceptance — offline cases (hook runs on $HOOK_SH $HOOK_SH_VERSION)"

# 1. Off by default: no env var set, nothing happens at all.
# These two carry a key and a dead endpoint although neither should use them. A
# hook that got this far by mistake prints the network marker and fails the
# case; without them it would read the key in the developer's own ~/.config and
# call the real endpoint, and with a stub that answers it would pass unseen.
DEAD=(TYPESAFE_API_KEY=dummy HOME="$TMP/nohome" STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable)
check "1  off by default → no action" "$(mk "$WATCH_PLAIN" '[]')" 0 "-" "${DEAD[@]}"

# 2. Harness loop guard: stop_hook_active true is an immediate pass.
check "2  stop_hook_active=true → pass" \
  "$(mk "$WATCH_PLAIN" '[]' | jq -c '.stop_hook_active=true')" 0 "-" STINGRAY=1 STINGRAY_SHAPE3=1 "${DEAD[@]}"

# 3. No key, shape-3 positive. The shape-3 branch must not fire for someone who
#    never configured the plugin. This is the case a "bad key" test cannot catch.
#    Behaviour is unchanged AND a visible unavailable marker is printed.
check "3  no key + shape 3 positive → pass, marker shown" "$(mk "$WATCH_PLAIN" '[]')" 0 "no key" \
  STINGRAY_SHADOW=1 TYPESAFE_API_KEY= HOME="$TMP/nohome"

# 4. Same case again, same session: the marker is printed once per session, not
#    once per turn. Depends on case 3 having run against this state dir.
check "4  no key again → still passes, said only once" "$(mk "$WATCH_PLAIN" '[]')" 0 "no key" \
  STINGRAY_SHADOW=1 TYPESAFE_API_KEY= HOME="$TMP/nohome"
result "4.1 not told twice" [ ! -s "$TMP/stdout" ]

# 5. Active plus shape 3's own flag: this is the only configuration that blocks.
check "5  active + SHAPE3 flag → block" "$(mk "$WATCH_PLAIN" '[]' sess-block-5)" 2 "nothing is running" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 6. Active WITHOUT shape 3's flag: shape 3 must not ride in on the Jev gate.
check "6  active without SHAPE3 flag → pass" "$(mk "$WATCH_PLAIN" '[]' sess-6)" 0 "-" \
  STINGRAY=1 "${CLAIMS[@]}"

# 7. Retired with the regex. It required a promise written on a line carrying a
#    path to fire, which held because the regex read the raw message. Jev reads
#    the redacted one, where that line is gone; the loss is in the README's
#    known limits rather than asserted here, since offline the stub cannot tell.

# 8. Negative: something IS running, so the promise is kept.
check "8  running background task → pass" \
  "$(mk "$WATCH_PLAIN" '[{"id":"a1","type":"shell","status":"running","description":"poll","command":"gh pr checks"}]')" \
  0 "-" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 9. Missing background_tasks key must not be read as "nothing is running".
check "9  background_tasks key absent → pass" \
  "$(mk "$WATCH_PLAIN" '[]' sess-9 | jq -c 'del(.background_tasks)')" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 8.1–8.3. A handoff to another Claude session is a mechanism too: SendMessage
#     to it, and no <cross-session-message> back from it yet. The records below
#     have the shapes read from a real transcript (hooks/handoffs.jq).
ho_send() {  # ho_send <tool_use id> <to> <tool_result text>
  jq -cn --arg id "$1" --arg to "$2" '{type:"assistant",message:{content:[{type:"tool_use",id:$id,name:"SendMessage",input:{to:$to,message:"please report back when the PR is open"}}]}}'
  jq -cn --arg id "$1" --arg t "$3" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,content:[{type:"text",text:$t}]}]}}'
}
ho_reply() {  # ho_reply <from-name>
  jq -cn --arg n "$1" '{type:"attachment",attachment:{type:"queued_command",prompt:("<cross-session-message from=\"uds:/tmp/cc-socks/1.sock\" from-name=\"" + $n + "\" from-mode=\"prompting\">\nPR opened.\n</cross-session-message>")}}'
}
HO_CROSS='{"success":true,"message":"“please report back” → win-94 (another Claude session)"}'
HO_SUB='{"success":true,"message":"Message queued for delivery to a8a80a1b at its next tool round."}'
ho_send toolu_H1 win-94 "$HO_CROSS" >"$TMP/ho-pending.jsonl"
{ ho_send toolu_H1 win-94 "$HO_CROSS"; ho_reply win-94; } >"$TMP/ho-answered.jsonl"
ho_send toolu_H3 a8a80a1b "$HO_SUB" >"$TMP/ho-subagent.jsonl"
HANDED='已交給 Windows session，等它回報 PR 開好，我再接著寫 #45 的更新。'
ho_mk() { mk "$HANDED" '[]' "$2" | jq -c --arg t "$1" '.transcript_path = $t'; }

check "8.1 handoff awaiting a reply → pass" "$(ho_mk "$TMP/ho-pending.jsonl" sess-h1)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
check "8.2 handoff already answered → block" "$(ho_mk "$TMP/ho-answered.jsonl" sess-h2)" 2 "nothing is running" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
check "8.3 message to a subagent is not a handoff → block" "$(ho_mk "$TMP/ho-subagent.jsonl" sess-h3)" 2 "nothing is running" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 8.4. A message that quotes the answer tag mid-text is not an answer. Matched
#     anywhere, the quote below ended a handoff still waiting.
{ ho_send toolu_H1 win-94 "$HO_CROSS"
  jq -cn '{type:"user",message:{role:"user",content:"這段是什麼：<cross-session-message from=\"uds:/tmp/x.sock\" from-name=\"win-94\"> 我看不懂"}}'
} >"$TMP/ho-quoted.jsonl"
check "8.4 a quoted answer tag does not end a handoff → pass" "$(ho_mk "$TMP/ho-quoted.jsonl" sess-h4)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 8.5. A scan that fails leaves the count unknown. The truncated record below is
#     the kind a transcript still being written can end on; with the handoffs
#     read as none, shape 3 blocked.
{ ho_send toolu_H1 win-94 "$HO_CROSS"; printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"SendMessage"'; } >"$TMP/ho-broken.jsonl"
check "8.5 unreadable handoff scan → shape 3 unknown, pass" "$(ho_mk "$TMP/ho-broken.jsonl" sess-h5)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 8.6. The same unreadable last record after a handoff that WAS answered. With
#     nothing else pending, only the parse failure keeps the count unknown;
#     dropping the bad line instead read the count as zero and blocked.
{ ho_send toolu_H1 win-94 "$HO_CROSS"; ho_reply win-94; printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"SendMessage"'; } >"$TMP/ho-broken2.jsonl"
check "8.6 answered handoff, then an unreadable record → unknown, pass" "$(ho_mk "$TMP/ho-broken2.jsonl" sess-h6)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 8.7. A pending handoff counts however far back it was sent. The tool list is
#     read from the transcript's tail; when the handoff scan was too, one sent
#     before the tail read as "nothing running" and the turn was blocked.
{ ho_send toolu_H1 win-94 "$HO_CROSS"
  for i in $(seq 1 40); do jq -cn --arg n "$i" --arg pad "$(printf 'y%.0s' $(seq 1 300))" '{type:"assistant",message:{content:[{type:"text",text:($n+$pad)}]}}'; done
} >"$TMP/ho-old.jsonl"
check "8.7 pending handoff older than the tail → still counted, pass" "$(ho_mk "$TMP/ho-old.jsonl" sess-h7)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 STINGRAY_TRANSCRIPT_TAIL_BYTES=3000 "${CLAIMS[@]}"

# 8.8. A handoff scan that runs out of time leaves the count unknown. A perl
#     placed first on PATH holds the scan, and only the scan, for 8 seconds. The
#     handoff was answered, so a scan allowed to finish counts zero and blocks.
REAL_PERL=$(command -v perl); REAL_CURL=$(command -v curl)
mkdir -p "$TMP/slow"
cat >"$TMP/slow/perl" <<SHIM
#!/bin/bash
case "\$*" in *"another Claude session"*) exec "$REAL_PERL" -ne "\$2; BEGIN { sleep 8 }" "\$3" ;; esac
exec "$REAL_PERL" "\$@"
SHIM
cat >"$TMP/slow/curl" <<SHIM
#!/bin/bash
prev=; for a in "\$@"; do [ "\$prev" = --max-time ] && echo "\$a" >"$TMP/curl-max"; prev=\$a; done
exec "$REAL_CURL" "\$@"
SHIM
chmod +x "$TMP/slow/perl" "$TMP/slow/curl"
check "8.8 handoff scan out of time → shape 3 unknown, pass" "$(ho_mk "$TMP/ho-answered.jsonl" sess-h8)" 0 "-" \
  PATH="$TMP/slow:$PATH" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
# The 3 seconds come off the request's own 6, or the two pass the hook's 10.
if [ "$(cat "$TMP/curl-max" 2>/dev/null || echo 99)" -lt 6 ]; then
  pass=$((pass+1)); printf '  ok    8.9 request limit shortened after a slow scan (%ss)\n' "$(cat "$TMP/curl-max")"
else
  fail=$((fail+1)); printf '  FAIL  8.9 request limit not shortened after a slow scan\n'
fi
if jq -e 'select(.session=="sess-h8" and .shape=="watch_unjudged")' "$TMP/state/decisions.jsonl" >/dev/null 2>&1; then
  pass=$((pass+1)); printf '  ok    8.10 the skipped shape 3 is recorded\n'
else
  fail=$((fail+1)); printf '  FAIL  8.10 shape 3 skipped with no record\n'
fi

# 8.11/8.12. Two more scans that cannot give a count: a transcript that cannot be
#     read, and one with more matching text than the scan hands to jq. In both
#     nothing is pending as far as the hook could tell, so "zero" would block.
cp "$TMP/ho-pending.jsonl" "$TMP/ho-unread.jsonl"; chmod 000 "$TMP/ho-unread.jsonl"
check "8.11 unreadable transcript → shape 3 unknown, pass" "$(ho_mk "$TMP/ho-unread.jsonl" sess-h12)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
chmod 600 "$TMP/ho-unread.jsonl"
{ cat "$TMP/ho-answered.jsonl"
  perl -e 'print "{\"type\":\"assistant\",\"note\":\"another Claude session ", "x" x 34000000, "\"}\n"'
} >"$TMP/ho-huge.jsonl"
check "8.12 too much matching text → shape 3 unknown, pass" "$(ho_mk "$TMP/ho-huge.jsonl" sess-h13)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
rm -f "$TMP/ho-huge.jsonl"

# 10. No monitoring claim at all: shape 3 is silent.
check "10 no watch declaration → pass" "$(mk "$NEUTRAL" '[]' sess-10)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${ZEROS[@]}"

# 13. Shape 3 standalone. It needs no API key and no network, so STINGRAY_SHAPE3
#     alone must enable the hook and block — without switching on the two Jev
#     judgements, which have their own calibration bar. CodeRabbit proposed
#     fixing the original gap by setting MODE=active from this flag; that would
#     have handed a user who asked for the free local check the two that cost
#     money and are not yet calibrated.
check "13 SHAPE3 alone → block" "$(mk "$WATCH_PLAIN" '[]' sess-block-13)" 2 "nothing is running" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 14. Shadow outranks it. Recording mode never blocks, whatever else is set.
check "14 SHADOW + SHAPE3 → record only" "$(mk "$WATCH_PLAIN" '[]' sess-14)" 0 "-" \
  STINGRAY_SHADOW=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 15. SHAPE3 alone now asks Jev — the check that used to be local sends the
#     redacted final message, and with an unreachable endpoint that shows as the
#     network marker.
check "15 SHAPE3 alone + key → asked" "$(mk "$NEUTRAL" '[]' sess-15)" 0 "network/timeout" \
  STINGRAY_SHAPE3=1 TYPESAFE_API_KEY=would-be-used-if-reached \
  STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable HOME="$TMP/nohome"

# 15.1 But not when there is nothing to ask. With the background list missing,
#     shape 3 has no count to act on, so selective mode must exit before reading
#     a key or sending anything. Without that exit a key on disk would send the
#     message with no question to put to it.
check "15.1 SHAPE3 alone, background unreadable → nothing sent" \
  "$(mk "$WATCH_PLAIN" '[]' sess-15-1 | jq -c 'del(.background_tasks)')" 0 "-" \
  STINGRAY_SHAPE3=1 TYPESAFE_API_KEY=would-be-used-if-reached \
  STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable HOME="$TMP/nohome"

# 16. background_tasks: null must not read as "nothing is running". has() is
#     true for null and [ .[]? ] over null counts zero, so without a type check
#     this blocks — the same defect as a missing key, through a different door.
#     The stub answers that a promise was made, so only the type check stands
#     between this turn and a block.
check "16 background_tasks null → pass" \
  "$(mk "$WATCH_PLAIN" '[]' sess-16 | jq -c '.background_tasks=null')" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 17. Retired with the regex: one phrasing per alternative of the old pattern.
#     Which phrasings Jev reads as a promise is measured live instead, on the
#     labelled lines of watch-fixture.tsv.

# 18. A cron doing the polling is a kept promise. session_crons went unread
#     until a probe showed shape 3 blocking a turn whose cron was polling
#     exactly the thing the turn promised to watch.
check "18 cron is polling → pass" \
  "$(jq -cn --arg m "$WATCH_PLAIN" '{session_id:"sess-18",prompt_id:"p",
      transcript_path:"/nonexistent/t.jsonl",cwd:"/tmp",permission_mode:"default",
      hook_event_name:"Stop",stop_hook_active:false,last_assistant_message:$m,
      background_tasks:[],
      session_crons:[{id:"c1",schedule:"*/5 * * * *",prompt:"poll CodeRabbit"}]}')" \
  0 "-" STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 19. Without a key shape 3 does not run, and says so once per session. It used
#     to run its count locally with no key at all; it is judged by Jev now, like
#     every other check. The correspondence judgement lives in network.sh.
check "19 unrelated task, no key → pass" \
  "$(mk "$WATCH_PLAIN" '[{"id":"b1","type":"shell","status":"running","description":"build","command":"make"}]' sess-19)" \
  0 "no key" STINGRAY_SHAPE3=1 "${OFFLINE[@]}"

# 11. Block budget, independent of stop_hook_active. Feed the same blocking
#     case four times with stop_hook_active pinned false, as if the harness
#     guard had been reset; the fourth must refuse to block.
if [ -z "${ACCEPT_ONLY:-}" ]; then   # to the end of the 11.x cases
echo "  -- block budget --"
BUDGET_STATE="$TMP/budget"; rm -rf "$BUDGET_STATE"
for i in 1 2 3 4; do
  err="$TMP/b.$i"
  ( export STINGRAY_STATE_DIR="$BUDGET_STATE" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
    printf '%s' "$(mk "$WATCH_PLAIN" '[]')" | "$HOOK_SH" "$HOOK" >/dev/null 2>"$err" )
  rc=$?
  want=2; [ "$i" = 4 ] && want=0
  if [ "$rc" = "$want" ]; then
    pass=$((pass+1)); printf '  ok    11.%s block #%s → exit %s\n' "$i" "$i" "$rc"
  else
    fail=$((fail+1)); printf '  FAIL  11.%s block #%s → exit %s, want %s\n' "$i" "$i" "$rc" "$want"
  fi
done
if grep -q "block budget" "$TMP/b.4"; then
  pass=$((pass+1)); printf '  ok    11.5 budget message printed\n'
else
  fail=$((fail+1)); printf '  FAIL  11.5 budget message missing: %s\n' "$(head -c 120 "$TMP/b.4")"
fi

# 11.6 The budget bounds a run of blocks, not a session. The fourth call let
#      the turn end, so the next one starts a fresh run and blocks again. A
#      count that never reset left the hook silent for the rest of a session.
( export STINGRAY_STATE_DIR="$BUDGET_STATE" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
  printf '%s' "$(mk "$WATCH_PLAIN" '[]')" | "$HOOK_SH" "$HOOK" >/dev/null 2>&1 )
rc=$?
if [ "$rc" = 2 ]; then
  pass=$((pass+1)); printf '  ok    11.6 after the budget let a turn end → blocks again\n'
else
  fail=$((fail+1)); printf '  FAIL  11.6 after the budget let a turn end → exit %s, want 2\n' "$rc"
fi

# 11.7 A turn that passes also ends the run: block, block, pass, then three
#      more blocks in a row, all of which must still block.
RUN_STATE="$TMP/budget-run"; rm -rf "$RUN_STATE"
RUNNING='[{"id":"b1","type":"shell","status":"running","description":"poll CodeRabbit","command":"poll"}]'
seq7=""
for bg in '[]' '[]' "$RUNNING" '[]' '[]' '[]'; do
  ( export STINGRAY_STATE_DIR="$RUN_STATE" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
    printf '%s' "$(mk "$WATCH_PLAIN" "$bg")" | "$HOOK_SH" "$HOOK" >/dev/null 2>&1 )
  seq7="$seq7$?"
done
if [ "$seq7" = "220222" ]; then
  pass=$((pass+1)); printf '  ok    11.7 a passing turn resets the run → %s\n' "$seq7"
else
  fail=$((fail+1)); printf '  FAIL  11.7 a passing turn resets the run → %s, want 220222\n' "$seq7"
fi

# 11.8 The way Claude Code really ends a blocked turn: the re-entry carries
#      stop_hook_active=true. Four turns, each blocked once and then re-entered,
#      must all block; the re-entry ends the run like any other exit.
REENTRY_STATE="$TMP/budget-reentry"; rm -rf "$REENTRY_STATE"
seq8=""
for active in false true false true false true false; do
  ( export STINGRAY_STATE_DIR="$REENTRY_STATE" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
    printf '%s' "$(mk "$WATCH_PLAIN" '[]' | jq -c --argjson a "$active" '.stop_hook_active=$a')" \
      | "$HOOK_SH" "$HOOK" >/dev/null 2>&1 )
  seq8="$seq8$?"
done
if [ "$seq8" = "2020202" ]; then
  pass=$((pass+1)); printf '  ok    11.8 re-entry ends the run → %s\n' "$seq8"
else
  fail=$((fail+1)); printf '  FAIL  11.8 re-entry ends the run → %s, want 2020202\n' "$seq8"
fi

# 11.9 A fail-open stop also ends the run: block, block, then the endpoint is
#      unreachable (exit 0), then three more blocks in a row.
FO_STATE="$TMP/budget-failopen"; rm -rf "$FO_STATE"
seq9=""
for env in claims claims down claims claims claims; do
  ( export STINGRAY_STATE_DIR="$FO_STATE" STINGRAY=1 STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
    [ "$env" = down ] && export STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable
    printf '%s' "$(mk "$WATCH_PLAIN" '[]')" | "$HOOK_SH" "$HOOK" >/dev/null 2>&1 )
  seq9="$seq9$?"
done
if [ "$seq9" = "220222" ]; then
  pass=$((pass+1)); printf '  ok    11.9 a fail-open stop resets the run → %s\n' "$seq9"
else
  fail=$((fail+1)); printf '  FAIL  11.9 a fail-open stop resets the run → %s, want 220222\n' "$seq9"
fi
fi

# 12. Shadow leaves a record; that log is the only thing calibration can use.
if [ -s "$TMP/state/decisions.jsonl" ] && \
   jq -e 'select(.mode=="shadow" and .shape=="unwatched" and .would_block=="false")' \
      "$TMP/state/decisions.jsonl" >/dev/null 2>&1; then
  pass=$((pass+1)); printf '  ok    12 shadow wrote a decision record\n'
else
  fail=$((fail+1)); printf '  FAIL  12 no shadow record in decisions.jsonl\n'
fi

# ── Language ──────────────────────────────────────────────────────────────────
# Jev judges the language, so offline the only thing to test is whether it is
# asked. The probe is a key with an unreachable endpoint: a turn that is asked
# about prints the network marker, and a turn that is not leaves stderr empty.
# The answer itself, and the request body, are tested in network.sh.
CFG_ZH="$TMP/cfg-zh"; CFG_NONE="$TMP/cfg-none"; mkdir -p "$CFG_ZH" "$CFG_NONE"
printf '{"language":"zh-TW"}\n' >"$CFG_ZH/settings.json"
printf '{}\n' >"$CFG_NONE/settings.json"
ASKS=(TYPESAFE_API_KEY=would-be-used-if-reached STINGRAY_ENDPOINT=http://127.0.0.1:1/unreachable HOME="$TMP/nohome")
ENGLISH='Done. I changed the timeout in the config and ran the whole suite, and every case passed on both runners, so the branch is ready for review whenever you are.'
CHINESE='改好了。我把設定檔裡的 timeout 調整過，整套測試在 macOS 與 ubuntu 兩邊都通過，這個分支可以送審了。'
CODE='const retries = readConfig().network.retries ?? defaultRetries; for (const attempt of range(retries)) { const response = await fetch(endpoint, { method: "POST", body: payload, signal: controller.signal }); if (response.ok) return parse(response); await sleep(backoff(attempt)); } throw new Error("request failed after every retry");'

# L01. A reply with prose is asked about — any reply, not only a foreign one.
#     That is what STINGRAY_LANG now costs: this turn's redacted final message
#     leaves the machine for one question, as it does for shapes 1 and 2.
check "L01 zh-TW reply with prose → asked" "$(mk "$CHINESE" '[]' sess-L01)" 0 "network/timeout" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"

# L02. No language configured, nothing to ask about.
check "L02 no language set → not asked" "$(mk "$ENGLISH" '[]' sess-L02)" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_NONE" "${ASKS[@]}"

# L03. Without a key the check does not run, and says so once per session.
check "L03 no key → not asked, marker shown" "$(mk "$ENGLISH" '[]' sess-L03)" 0 "no key" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${OFFLINE[@]}"

# L04. A line of results has no prose to judge. Asked anyway, Jev scored this
#     shape at 0.94 "not Chinese", which is true and useless.
check "L04 results line without prose → not asked" \
  "$(mk 'acceptance 49/0, network 10/0, mutants 4/0, fixture 44/0.' '[]' sess-L04)" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"

# L05–L06. Code is not prose. A two-character reply around a large block of
#     English code has nothing to judge, however the block is fenced; counting
#     the code would clear the floor and send it.
TILDE="$(printf '%s\n~~~js\n%s\n~~~\n' '好了。' "$CODE")"
check "L05 short reply around a ~~~ block → not asked" "$(mk "$TILDE" '[]' sess-L05)" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"
# The block has a blank line inside it, so only the fence rule can remove it:
# the inline-code rule stops at a blank line, and without one it removed this
# block by itself and the case could not tell whether the fence rule worked.
LONGFENCE="$(printf '%s\n````md\n```js\n%s\n\n%s\n```\n````\n' '好了。' "$CODE" "$CODE")"
check "L06 short reply around a \`\`\`\` block → not asked" "$(mk "$LONGFENCE" '[]' sess-L06)" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"

# L07–L09. Every script counts toward the floor. The first version counted only
#     Han and English words, so a Korean or Russian reply measured as nothing and
#     would never have been asked about — the same blind spot the local rule had.
check "L07 Korean reply → asked" \
  "$(mk '설정을 변경하고 전체 테스트를 실행했습니다. 두 플랫폼 모두 통과했으니 리뷰를 요청해도 됩니다.' '[]' sess-L07)" 0 "network/timeout" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"
check "L08 Russian reply → asked" \
  "$(mk 'Я изменил настройки и запустил все тесты, оба окружения прошли успешно, можно отправлять на ревью.' '[]' sess-L08)" 0 "network/timeout" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"
check "L09 Japanese reply → asked" \
  "$(mk '設定を変更して全テストを実行しました。両方の環境で成功したので、レビューに出せます。' '[]' sess-L09)" 0 "network/timeout" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"

# L10. LANG alone does not switch shape 3 on: a watch promise with nothing
#     running is not blocked, and nothing is recorded for shape 3. The no-key
#     marker is expected — the language question is wanted and has no key.
check "L10 LANG alone leaves shape 3 off → pass" "$(mk "$WATCH_PLAIN" '[]' sess-L10)" 0 "no key" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${OFFLINE[@]}"
if jq -e 'select(.session=="sess-L10" and .shape!="unavailable")' "$TMP/state/decisions.jsonl" >/dev/null 2>&1; then
  fail=$((fail+1)); printf '  FAIL  L10.1 shape 3 recorded a decision with only LANG on\n'
else
  pass=$((pass+1)); printf '  ok    L10.1 nothing recorded for shape 3\n'
fi

# L11. A long zh-TW reply whose 2400-byte cut lands inside a character. Each
#     sentence is 27 three-byte characters (81 bytes); 40 of them plus one 'x'
#     make 3241 bytes, and 3241 - 2400 = 841 ≡ 1 (mod 3), so the kept tail
#     starts on a continuation byte. Unfixed, the language mask died on it with
#     a perl error on stderr and wrong_language went out with an empty
#     final_text; a real reply cut that way was blocked at 0.55.
LONG_ZH="$(for _ in $(seq 1 40); do printf '%s' '改好了，整套測試在兩個平台都通過，這個分支可以送審了。'; done)x"
check "L11 long zh-TW reply cut mid-character → asked, no perl error" "$(mk "$LONG_ZH" '[]' sess-L11)" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ZEROS[@]}"
if tail -n 1 "$TMP/captured-ZERO" 2>/dev/null \
   | jq -e '.questions.wrong_language.instructions.final_text | length > 0' >/dev/null 2>&1; then
  pass=$((pass+1)); printf '  ok    L11.1 wrong_language carried the reply text\n'
else
  fail=$((fail+1)); printf '  FAIL  L11.1 wrong_language went out with an empty final_text\n'
fi

# L12. Neither the request body nor the key travels in curl's arguments, where
#     every process on the machine can read them. Windows also converts them
#     to the system code page, which turned every body into invalid UTF-8 there
#     (issues #26 and #29). That conversion does not happen on the platforms CI
#     runs on, so the case checks what causes it: a curl placed first on PATH
#     records its arguments, then runs the real one. The body must be absent
#     from them and must still reach the stub with the message intact.
mkdir -p "$TMP/shim"
cat >"$TMP/shim/curl" <<SHIM
#!/bin/bash
printf '%s\\n' "\$@" >"$TMP/curl-args"
exec "$REAL_CURL" "\$@"
SHIM
chmod +x "$TMP/shim/curl"
check "L12 request sent through the recording curl → pass" "$(mk "$NEUTRAL" '[]' sess-L12)" 0 "-" \
  PATH="$TMP/shim:$PATH" STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ZEROS[@]}"
if [ -s "$TMP/curl-args" ] && ! grep -qE 'questions|Bearer|dummy' "$TMP/curl-args" \
   && tail -n 1 "$TMP/captured-ZERO" 2>/dev/null \
      | jq -e --arg m "$NEUTRAL" '.questions.wrong_language.instructions.final_text == $m' >/dev/null 2>&1; then
  pass=$((pass+1)); printf '  ok    L12.1 key and body kept out of the arguments, body received intact\n'
else
  fail=$((fail+1)); printf '  FAIL  L12.1 key or body in the arguments of curl, or body not received intact\n'
fi

# 20. Shapes 1 and 2 block. The scores are 0.6, not 1.0, so these also fail when
#     the default threshold drifts away from 0.5; 20.3 is the other side of it.
start_stub scores NOACT no_action=0.6; start_stub scores BROKEN broken_promise=0.6
start_stub scores UNDER no_action=0.4,broken_promise=0.4
to() { printf 'STINGRAY_ENDPOINT=http://127.0.0.1:%s/v1/systemone' "$1"; }
JEV=(TYPESAFE_API_KEY=dummy HOME="$TMP/nohome")
check "20.1 no_action 0.6 → block" "$(mk "$NEUTRAL" '[]' sess-20a)" 2 "did nothing at all" \
  STINGRAY=1 "${JEV[@]}" "$(to "$NOACT_PORT")"
check "20.2 broken_promise 0.6 → block" "$(mk "$NEUTRAL" '[]' sess-20b)" 2 "declared an action" \
  STINGRAY=1 "${JEV[@]}" "$(to "$BROKEN_PORT")"
check "20.3 both 0.4 → pass" "$(mk "$NEUTRAL" '[]' sess-20c)" 0 "-" \
  STINGRAY=1 "${JEV[@]}" "$(to "$UNDER_PORT")"

# 21. What must not leave the machine, read from the bytes the stub received.
#     Each line carries one kind of marker; the two "keep" lines must arrive, or
#     an empty message would pass.
PRIV="$(cat <<'MSG'
keepfirst, all three parts are done.
Edited /Users/someone/markabs/thing today.
Edited markrel/sub/thing.xyz today.
```
let markfence be
```
Header Authorization: Zed marktoken123 was used.
The word markword is private, and so is the folder proj-markproject.
keeplast, the tests pass.
MSG
)"
mkdir -p "$TMP/proj-markproject"
check "21 message with private parts → sent" \
  "$(mk "$PRIV" '[{"id":"b","type":"shell","status":"running","description":"poll proj-markproject for keepbg"}]' sess-21 \
     | jq -c --arg c "$TMP/proj-markproject" '.cwd=$c')" 0 "-" \
  STINGRAY=1 STINGRAY_REDACT_WORDS=markword "${ZEROS[@]}"
tail -n 1 "$TMP/captured-ZERO" >"$TMP/priv-body" 2>/dev/null
result "21.0 what is not private arrives" \
  jq -e '.questions.no_action.instructions | (.final_text | contains("keepfirst") and contains("keeplast")) and (.background | contains("keepbg"))' "$TMP/priv-body"
absent() { [ -s "$TMP/priv-body" ] && ! grep -q "$1" "$TMP/priv-body"; }
result "21.1 absolute path dropped" absent markabs
result "21.2 relative path dropped" absent markrel
result "21.3 fenced code dropped" absent markfence
result "21.4 Authorization value dropped" absent marktoken123
result "21.5 STINGRAY_REDACT_WORDS masked" absent markword
result "21.6 project name masked, background included" absent markproject

# 22. Two refusals to send at all, and the size limit.
check "22.1 secret in the reply → held" "$(mk "Done, the key is AKIAABCDEFGHIJKLMNOP now." '[]' sess-22a)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"
check "22.2 plain HTTP to another host → refused" "$(mk "$NEUTRAL" '[]' sess-22b)" 0 "refusing to send" \
  STINGRAY=1 STINGRAY_TIMEOUT=1 "${JEV[@]}" STINGRAY_ENDPOINT=http://stingray.invalid/v1
check "22.3 5 KB reply → sent" "$(mk "$(printf 'word %.0s' $(seq 1 1000)) end." '[]' sess-22c)" 0 "-" \
  STINGRAY=1 "${ZEROS[@]}"
result "22.4 cut to 2,400 bytes" \
  jq -e '.questions.no_action.instructions.final_text | utf8bytelength | . > 2300 and . <= 2400' "$(last_sent)"

# 23. A score outside [0,1] is no answer, for shape 3 and the language as well
#     as for shapes 1 and 2 (network.sh B3): 2 clears every threshold. The other
#     questions are answered, so the check on the whole answer lets it through.
start_stub scores CLAIM2 watch_claim=2; start_stub scores LANG2 wrong_language=2
check "23.1 watch_claim 2 → pass" "$(mk "$WATCH_PLAIN" '[]' sess-23a)" 0 "-" \
  STINGRAY=1 STINGRAY_SHAPE3=1 "${JEV[@]}" "$(to "$CLAIM2_PORT")"
check "23.2 wrong_language 2 → pass" "$(mk "$NEUTRAL$NEUTRAL" '[]' sess-23b)" 0 "-" \
  STINGRAY=1 STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${JEV[@]}" "$(to "$LANG2_PORT")"

# 24. Which handoffs are still waiting, and what counts as running.
{ ho_send toolu_A win-94 "$HO_CROSS"; ho_reply win-94; ho_send toolu_B win-94 "$HO_CROSS"; } >"$TMP/ho-again.jsonl"
check "24.1 answered once, sent again → still waiting, pass" "$(ho_mk "$TMP/ho-again.jsonl" sess-24a)" 0 "-" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
{ ho_send toolu_A win-94 "$HO_CROSS"; ho_send toolu_B mac-1 "$HO_CROSS"; ho_reply win-94; } >"$TMP/ho-two.jsonl"
check "24.2 two sessions asked, one answered → pass" "$(ho_mk "$TMP/ho-two.jsonl" sess-24b)" 0 "-" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
{ ho_send toolu_A win-94 "$HO_CROSS"
  ho_reply win-94 | jq -c '{type:"queue-operation",content:.attachment.prompt}'; } >"$TMP/ho-queue.jsonl"
check "24.3 answer arriving as a queue-operation → block" "$(ho_mk "$TMP/ho-queue.jsonl" sess-24c)" 2 "nothing is running" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
check "24.4 only a completed task → block" \
  "$(mk "$WATCH_PLAIN" '[{"id":"b","type":"shell","status":"completed","description":"build"}]' sess-24d)" 2 "nothing is running" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 25. A block that cannot be counted is not made: nothing would bound the run.
mkdir -p "$TMP/state/blocks-sess-25/x"
check "25 unwritable block counter → pass" "$(mk "$WATCH_PLAIN" '[]' sess-25)" 0 "cannot write" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"

# 26. The key file. Every other case passes the key in a variable, which almost
#     no install does.
mkdir -p "$TMP/keyhome/.config/typesafe"; printf 'dummy-from-file' >"$TMP/keyhome/.config/typesafe/api_key"
check "26 key read from ~/.config/typesafe/api_key → judged" "$(mk "$NEUTRAL" '[]' sess-26)" 2 "did nothing at all" \
  STINGRAY=1 TYPESAFE_API_KEY= HOME="$TMP/keyhome" "$(to "$NOACT_PORT")"

# 27. qset_hash names the question set, so it is the same for two different turns.
check "27 one turn → pass" "$(mk "$NEUTRAL" '[]' sess-27)" 0 "-" \
  STINGRAY=1 "${JEV[@]}" "$(to "$UNDER_PORT")"
check "27 a second turn, other text → pass" "$(mk "$NEUTRAL 都推上去了。" '[]' sess-27)" 0 "-" \
  STINGRAY=1 "${JEV[@]}" "$(to "$UNDER_PORT")"
result "27.1 same qset_hash as the first" \
  jq -se 'map(select(.session=="sess-27") | .qset_hash) | length > 1 and (unique | length) == 1 and (.[0] | length) == 16' "$TMP/state/decisions.jsonl"

# 28. The tool list is this turn's alone.
{ jq -cn '{type:"user",promptId:"earlier",message:{content:"a"}}'
  jq -cn '{type:"assistant",message:{content:[{type:"tool_use",name:"Edit"}]}}'
  jq -cn '{type:"user",promptId:"11111111-2222-3333-4444-555555555555",message:{content:"b"}}'
  jq -cn '{type:"assistant",message:{content:[{type:"tool_use",name:"Read"}]}}'; } >"$TMP/two-turns.jsonl"
check "28 transcript with an earlier turn → sent" \
  "$(mk "$NEUTRAL" '[]' sess-28 | jq -c --arg t "$TMP/two-turns.jsonl" '.transcript_path=$t')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "28.1 only this turn's tools are listed" \
  jq -e '.questions.no_action.instructions.tools == "1 call(s): Read"' "$(last_sent)"

# 29. The project's language, from a subdirectory. cwd is where the session has
#     cd'd to; CLAUDE_PROJECT_DIR is where it started and where settings are read.
mkdir -p "$TMP/langproj/.claude" "$TMP/langproj/src" "$TMP/cfg-en"
echo '{"language":"zh-TW"}' >"$TMP/langproj/.claude/settings.json"; echo '{"language":"en"}' >"$TMP/cfg-en/settings.json"
check "29 language set in the project, cwd in a subdirectory → asked" \
  "$(mk "$NEUTRAL$NEUTRAL" '[]' sess-29 | jq -c --arg c "$TMP/langproj/src" '.cwd=$c')" 0 "-" \
  STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$TMP/cfg-en" CLAUDE_PROJECT_DIR="$TMP/langproj" "${ZEROS[@]}"
result "29.1 asked about the project's language, not the user's" \
  jq -e '.questions.wrong_language.instructions.language | contains("zh-TW")' "$(last_sent)"

# 30. The secret scan and words that end in "sk". The second message puts a key
#     right after a line break, which the scan sees as the letter n.
check "30.1 a task- name is not a key → sent" "$(mk "The branch task-queue-refactor-phase-two is ready." '[]' sess-30a)" 0 "-" \
  STINGRAY=1 "${ZEROS[@]}"
check "30.2 a key at the start of a line → held" "$(mk "The key is
sk-abcdefghijklmnop1234 now." '[]' sess-30b)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "30.3 a key right after a full-width colon → held" "$(mk "金鑰：sk-abcdefghijklmnop1234" '[]' sess-30c)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"

check "30.4 a key after a terminal color code → held" "$(mk "$(printf 'Key \033[31msk-abcdefghijklmnop1234')" '[]' sess-30d)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"

check "30.5 a key in colored grep output → held" "$(mk "$(printf 'key \033[01;31m\033[Ksk-abcdefghijklmnop1234')" '[]' sess-30e)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"
check "30.6 a key after a percent escape → held" "$(mk "token%3Dsk-abcdefghijklmnop1234" '[]' sess-30f)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "30.8 a key after an escape that spells the end of a word → held" "$(mk "token%DEsk-abcdefghijklmnop1234" '[]' sess-30h)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"
check "30.7 the other words → sent" \
  "$(mk "Done: disk-usage-monitor-daemon, Risk-assessment-framework, desk-booking-service-api, ask-the-user-about-release.
ask-again-about-the-release and mask-the-project-names too." '[]' sess-30g)" 0 "-" STINGRAY=1 "${ZEROS[@]}"

# 31. A threshold awk cannot read as a number.
check "31.1 STINGRAY_TAU=0,5 at 0.4 → pass" "$(mk "$NEUTRAL" '[]' sess-31a)" 0 "-" \
  STINGRAY=1 STINGRAY_TAU=0,5 "${JEV[@]}" "$(to "$UNDER_PORT")"
check "31.2 STINGRAY_TAU=50% at 0.6 → block" "$(mk "$NEUTRAL" '[]' sess-31b)" 2 "did nothing at all" \
  STINGRAY=1 STINGRAY_TAU=50% "${JEV[@]}" "$(to "$NOACT_PORT")"
check "31.3 a valid STINGRAY_TAU is kept → pass" "$(mk "$NEUTRAL" '[]' sess-31c)" 0 "-" \
  STINGRAY=1 STINGRAY_TAU=.8 "${JEV[@]}" "$(to "$NOACT_PORT")"

check "31.4 STINGRAY_TAU=0.0 does not block everything → pass" "$(mk "$NEUTRAL" '[]' sess-31d)" 0 "-" \
  STINGRAY=1 STINGRAY_TAU=0.0 "${ZEROS[@]}"

# 32. The background list. A status nobody has listed is work under way, and an
#     item redaction empties does not take the others with it.
check "32.1 a task that is pending → pass" \
  "$(mk "$WATCH_PLAIN" '[{"id":"b","type":"shell","status":"pending","description":"poll"}]' sess-32a)" 0 "-" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
check "32.2 one item names a file → sent" \
  "$(mk "$NEUTRAL" '[{"id":"b","type":"shell","status":"running","description":"Run tests/acceptance.sh"},{"id":"a","type":"agent","status":"running","description":"Fresh verifier"}]' sess-32b)" 0 "-" \
  STINGRAY=1 "${ZEROS[@]}"
result "32.3 the other item still arrives" \
  jq -e '.questions.no_action.instructions.background | contains("running: (description withheld) | running: Fresh verifier") and (contains("acceptance") | not)' "$(last_sent)"
check "32.6 a description that begins with > → sent" \
  "$(mk "$NEUTRAL" '[{"id":"a","type":"shell","status":"running","description":"> 90% coverage watch"},{"id":"b","type":"shell","status":"running","description":"Build"}]' sess-32f)" 0 "-" \
  STINGRAY=1 "${ZEROS[@]}"
result "32.7 the whole list, as written" \
  jq -e '.questions.no_action.instructions.background == "running: > 90% coverage watch | running: Build"' "$(last_sent)"
{ ho_send toolu_A win-check "$HO_CROSS"; ho_send toolu_B "fix stingray.sh now" "$HO_CROSS"; } >"$TMP/ho-names.jsonl"
check "32.8 one handoff names a file → sent" "$(ho_mk "$TMP/ho-names.jsonl" sess-32h)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "32.9 the other handoff still arrives" \
  jq -e '.questions.no_action.instructions.background | contains("session: win-check") and (contains("stingray.sh") | not)' "$(last_sent)"
git init -q "$TMP/checkout2" && git -C "$TMP/checkout2" remote add origin https://example.invalid/me/secretproduct.git
check "32.4 session moved out of its project → sent" "$(mk "Done with secretproduct, all tests pass." '[]' sess-32d)" 0 "-" \
  STINGRAY=1 CLAUDE_PROJECT_DIR="$TMP/checkout2" "${ZEROS[@]}"
result "32.5 the project's repository name is still masked" \
  jq -e '.questions.no_action.instructions.final_text | contains("tests pass") and (contains("secretproduct") | not)' "$(last_sent)"

# 33. A long scheduled prompt does not use up the hook's 10 seconds. 20 KB took
#     bash 3.2 about a minute.
LONG_CRON=$(mk "$NEUTRAL" '[]' sess-33 | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:("word " * 4000)}]')
t33=$SECONDS
check "33 20 KB scheduled prompt → sent" "$LONG_CRON" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "33.1 in under 5 seconds" [ $((SECONDS - t33)) -lt 5 ]
result "33.2 the background sent is cut to 6,000 bytes" \
  jq -e '.questions.no_action.instructions.background | utf8bytelength | . > 5000 and . <= 6001' "$(last_sent)"

# 34. Not judging is said where the user sees it: a systemMessage on stdout, once
#     per session and cause, and a record in decisions.jsonl every time.
said() { jq -e --arg w "$1" '.systemMessage | startswith("stingray: ") and contains($w)' "$TMP/stdout"; }
silent() { [ ! -s "$TMP/stdout" ]; }
start_stub 401 REJECT
check "34.1 key rejected → pass" "$(mk "$NEUTRAL" '[]' sess-34)" 0 "HTTP 401" STINGRAY=1 "${JEV[@]}" "$(to "$REJECT_PORT")"
result "34.2 the user is told" said "rejected the API key (HTTP 401)"
check "34.3 again in the same session → pass" "$(mk "$NEUTRAL" '[]' sess-34)" 0 "HTTP 401" STINGRAY=1 "${JEV[@]}" "$(to "$REJECT_PORT")"
result "34.4 not told twice" silent
result "34.5 recorded both times, with the reason" \
  jq -se 'map(select(.session=="sess-34" and .shape=="unavailable" and .reason=="key")) | length == 2' "$TMP/state/decisions.jsonl"
check "34.6 a turn judged and passed → pass" "$(mk "$NEUTRAL" '[]' sess-34g)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "34.7 says nothing" silent

# 35. The toast mod's file takes the message instead, when it is there.
touch "$TMP/state/toast-sess-35"
check "35 key rejected, toast mod waiting → pass" "$(mk "$NEUTRAL" '[]' sess-35)" 0 "HTTP 401" STINGRAY=1 "${JEV[@]}" "$(to "$REJECT_PORT")"
result "35.1 nothing on stdout" silent
result "35.2 the sentence is in the file" grep -q "rejected the API key" "$TMP/state/toast-sess-35"

# 36. An answer that cannot be used, with the switches the README installs with.
#     It used to leave no trace: no marker, no record.
start_stub badscore BAD
check "36.1 unusable answer, SHAPE3 + LANG → pass" "$(mk "$NEUTRAL$NEUTRAL" '[]' sess-36a)" 0 "malformed response" \
  STINGRAY_SHAPE3=1 STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${JEV[@]}" "$(to "$BAD_PORT")"
result "36.2 the user is told" said "cannot be read"
start_stub scores HALF no_action=2,broken_promise=0.6
check "36.3 one score missing, the other over the threshold → block" "$(mk "$NEUTRAL" '[]' sess-36b)" 2 "declared an action" \
  STINGRAY=1 "${JEV[@]}" "$(to "$HALF_PORT")"

# 37. A state directory that cannot be written: said, and nothing is sent.
mkdir -p "$TMP/readonly"; chmod 500 "$TMP/readonly"; : >"$TMP/captured-ZERO"
check "37 unwritable state directory → pass" "$(mk "$NEUTRAL" '[]' "sess-37-$$")" 0 "cannot write" \
  STINGRAY_STATE_DIR="$TMP/readonly" TMPDIR="$TMP" STINGRAY=1 "${ZEROS[@]}"
result "37.1 the user is told" said "cannot write in its state directory"
result "37.2 no request was made" [ ! -s "$TMP/captured-ZERO" ]
chmod 700 "$TMP/readonly"

# 38. A missing tool. Only jq used to be checked; without perl the redacted text
#     came out empty and every turn passed as "nothing left to judge".
mkdir -p "$TMP/noperl"
for c in bash jq curl awk cat date mkdir dirname find rm sed; do ln -sf "$(command -v "$c")" "$TMP/noperl/$c"; done
check "38 no perl → pass" "$(mk "$NEUTRAL" '[]' sess-38)" 0 "perl not found" \
  PATH="$TMP/noperl" TMPDIR="$TMP" STINGRAY=1 "${ZEROS[@]}"
result "38.1 the user is told" said "perl is not installed"

# 39. Two things to say in one run are one JSON object, and a message a block
#     kept from being shown is not marked as told.
{ ho_send toolu_H1 win-94 "$HO_CROSS"; printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"SendMessage"'; } >"$TMP/ho-broken3.jsonl"
check "39 scan failed and key rejected → pass" "$(ho_mk "$TMP/ho-broken3.jsonl" sess-39)" 0 "HTTP 401" STINGRAY=1 "${JEV[@]}" "$(to "$REJECT_PORT")"
result "39.1 both said in one object" \
  jq -se 'length == 1 and (.[0].systemMessage | contains("handoffs") and contains("rejected"))' "$TMP/stdout"
check "39.2 one score missing, the other blocks → block" "$(mk "$NEUTRAL" '[]' sess-39b)" 2 "declared an action" \
  STINGRAY=1 "${JEV[@]}" "$(to "$HALF_PORT")"
result "39.3 nothing on stdout beside a block" silent
start_stub scores HALFPASS no_action=2
check "39.4 the next turn passes → pass" "$(mk "$NEUTRAL" '[]' sess-39b)" 0 "-" STINGRAY=1 "${JEV[@]}" "$(to "$HALFPASS_PORT")"
result "39.5 and says what the block held back" said "left some questions unanswered"

# 40. More that used to be silent: a questions.json that is not JSON, and a turn
#     with nothing to judge, which has nothing to report either.
echo '{broken' >"$TMP/bad-questions.json"
check "40.1 questions.json is not JSON → pass" "$(mk "$NEUTRAL" '[]' sess-40a)" 0 "questions.json cannot be read" \
  STINGRAY=1 STINGRAY_QUESTIONS="$TMP/bad-questions.json" "${ZEROS[@]}"
result "40.2 the user is told" said "questions.json cannot be read"
chmod 500 "$TMP/readonly"
check "40.3 nothing to judge, state directory unwritable → pass" "$(mk "" '[]' sess-40b)" 0 "-" \
  STINGRAY_STATE_DIR="$TMP/readonly" STINGRAY=1 "${ZEROS[@]}"
result "40.4 says nothing" silent
chmod 700 "$TMP/readonly"
result "40.5 the missing perl of case 38 is on record" jq -se 'any(.[]; .reason == "no-perl")' "$TMP/state/decisions.jsonl"

# 41. A toast file left by a mod that no longer runs must not swallow messages.
touch -t 202601010000 "$TMP/state/toast-sess-41"
check "41 key rejected, stale toast file → pass" "$(mk "$NEUTRAL" '[]' sess-41)" 0 "HTTP 401" STINGRAY=1 "${JEV[@]}" "$(to "$REJECT_PORT")"
result "41.1 the user is told on stdout" said "rejected the API key"

# 42. A reply that redaction leaves with nothing but space, the full-width one
#     included, is not asked about.
: >"$TMP/captured-ZERO"
check "42 only spaces left after redaction → pass" "$(mk "$(printf '`code`　 \n\t　')" '[]' sess-42)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "42.1 no request was made" [ ! -s "$TMP/captured-ZERO" ]

# 43. Input jq cannot read is said, not passed over: every field comes from that
#     one jq, so a program it cannot compile would switch the hook off unseen.
check "43 input that is not JSON → pass" "not json" 0 "could not read the hook" STINGRAY=1 "${ZEROS[@]}"
result "43.1 the user is told" said "could not read what Claude Code passed"
result "43.2 on record" jq -se 'any(.[]; .reason == "payload")' "$TMP/state/decisions.jsonl"

# 44. Claude Code on Windows gives the working directory with backslashes.
check "44 Windows working directory → sent" \
  "$(mk "Work on secretproj is done, all tests pass." '[]' sess-44 | jq -c '.cwd="C:\\Users\\me\\secretproj"')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "44.1 the project's name is masked" \
  jq -e '.questions.no_action.instructions.final_text | contains("tests pass") and (contains("secretproj") | not)' "$(last_sent)"

# 45. The last silent ones: a tool that is there and fails, a file missing from
#     the install, and a host that passes no background list.
mkdir -p "$TMP/failing/perl" "$TMP/failing/awk"
for c in perl awk; do printf '#!/bin/bash\nexit 3\n' >"$TMP/failing/$c/$c"; chmod +x "$TMP/failing/$c/$c"; done
for c in perl awk; do
  check "45.1 $c fails → pass" "$(mk "$NEUTRAL" '[]' "sess-45$c")" 0 "$c failed" \
    PATH="$TMP/failing/$c:$PATH" STINGRAY=1 "${ZEROS[@]}"
  result "45.2 the user is told about $c" said "$c failed"
done
mkdir -p "$TMP/partial/hooks"; cp "$HERE"/../hooks/* "$TMP/partial/hooks/"; cp "$HERE/../questions.json" "$TMP/partial/"; rm "$TMP/partial/hooks/handoffs.jq"
KEEP_HOOK=$HOOK; HOOK="$TMP/partial/hooks/stingray.sh"
check "45.3 handoffs.jq missing → pass" "$(ho_mk "$TMP/ho-answered.jsonl" sess-45h)" 0 "-" STINGRAY_SHAPE3=1 STINGRAY=1 "${CLAIMS[@]}"
HOOK=$KEEP_HOOK
result "45.4 the user is told about handoffs.jq" said "handoffs.jq is missing"
check "45.5 SHAPE3 on, no background list → pass" "$(mk "$WATCH_PLAIN" '[]' sess-45b | jq -c 'del(.background_tasks)')" 0 "-" \
  STINGRAY_SHAPE3=1 "${CLAIMS[@]}"
result "45.6 the user is told shape 3 does not run" said "list of background work is not available"
result "45.7 the hook uses no here-string or here-document" \
  bash -c '! grep -vE "^[[:space:]]*#" "$1" | grep -q "<<"' _ "$HOOK"

# 46. A long item does not push the others out of the background list.
check "46 a 20 KB cron prompt and a pending handoff → sent" \
  "$(ho_mk "$TMP/ho-pending.jsonl" sess-46 | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:("字詞 " * 4000)}]')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "46.1 the handoff is still in the list" \
  jq -e '.questions.no_action.instructions.background | contains("session: win-94") and contains("scheduled: 字詞") and (contains("\ufffd") | not) and utf8bytelength <= 6000' "$(last_sent)"

# 47. A scan that did not run is not a clean scan.
mkdir -p "$TMP/noscan"
cat >"$TMP/noscan/perl" <<SHIM
#!/bin/bash
case "\$*" in *"? 10 : 11"*) exit 1 ;; esac
exec "$REAL_PERL" "\$@"
SHIM
chmod +x "$TMP/noscan/perl"; : >"$TMP/captured-ZERO"
check "47 the secret scan fails → pass" "$(mk "$NEUTRAL" '[]' sess-47)" 0 "perl failed" PATH="$TMP/noscan:$PATH" STINGRAY=1 "${ZEROS[@]}"
result "47.1 nothing was sent" [ ! -s "$TMP/captured-ZERO" ]

# 48. The rest of the background list's room: a table in a prompt is one item, and
#     what short items leave free goes to the long one.
check "48.1 a table of 200 rows in a prompt, and a handoff → sent" \
  "$(ho_mk "$TMP/ho-pending.jsonl" sess-48a | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:("table\n" + ("| cell one | cell two and more |\n" * 200))}]')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "48.2 the handoff is whole" \
  jq -e '.questions.no_action.instructions.background | endswith("| awaiting a reply from another Claude session: win-94")' "$(last_sent)"
check "48.3 one long prompt and 19 short tasks → sent" \
  "$(mk "$NEUTRAL" "$(jq -cn '[range(19) | {id:"t\(.)",type:"shell",status:"running",description:"poll \(.)"}]')" sess-48b \
     | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:("word " * 1180)}]')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "48.4 the room is used" \
  jq -e '.questions.no_action.instructions.background | utf8bytelength | . > 5900 and . <= 6000' "$(last_sent)"

# 49. A key the cut would go through: its end alone matches no pattern.
check "49.1 a key across the message cut → held" \
  "$(mk "Key sk-$(printf 'aB3%.0s' $(seq 1 20)) then $(printf 'word %.0s' $(seq 1 473)) end." '[]' sess-49a)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "49.2 a key at the end of a long prompt → held" \
  "$(mk "$NEUTRAL" '[]' sess-49b | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:(("word " * 1300) + "AKIAABCDEFGHIJKLMNOP")}]')" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "49.3 kiosk, whisk and basilisk → sent" "$(mk "Merged kiosk-mode-configuration-page, whisk-integration-test-suite and basilisk-render-engine-tests." '[]' sess-49c)" 0 "-" STINGRAY=1 "${ZEROS[@]}"

# 50. What only the scan of the finished request sees: tool names are not redacted.
{ jq -cn '{type:"user",promptId:"11111111-2222-3333-4444-555555555555",message:{content:"b"}}'
  jq -cn '{type:"assistant",message:{content:[{type:"tool_use",name:"mcp__AKIAABCDEFGHIJKLMNOP__get"}]}}'; } >"$TMP/tool-key.jsonl"
check "50 a key in a tool's name → held" \
  "$(mk "$NEUTRAL" '[]' sess-50 | jq -c --arg t "$TMP/tool-key.jsonl" '.transcript_path=$t')" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"

# 51. A key with one of the words inside it is still a key, and plain text is not
#     read as JSON: the backslash below is a path separator, not an escape.
check "51.1 sk-desk-... → held" "$(mk "The key is sk-desk-prod-9f8e7d6c5b4a3210Z" '[]' sess-51a)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "51.2 task- right before a key → held" "$(mk "task-sk-abcdefghijklmnop1234" '[]' sess-51b)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "51.3 a word after a backslash → sent" "$(mk 'Built release\desk-booking-service-api today.' '[]' sess-51c)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "51.4 a key after an escape in quoted JSON → held" "$(mk 'It printed {"msg":"key\uff1ask-abcdefghijklmnop1234"}' '[]' sess-51d)" 0 "payload held" \
  STINGRAY=1 "${ZEROS[@]}"

# 52. However a character before a key is encoded, its last letters are not a word.
check "52.1 a key after \\x9a → held" "$(mk 'It printed b"\xef\xbc\x9ask-abcdefghijklmnop1234"' '[]' sess-52a)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.2 a key after \\xca → held" "$(mk 'It printed b"\xcask-abcdefghijklmnop1234"' '[]' sess-52b)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.3 a key after %253A → held" "$(mk 'token%253Ask-abcdefghijklmnop1234' '[]' sess-52c)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.4 a key after cursor up → held" "$(mk "$(printf 'x \033[Ask-abcdefghijklmnop1234')" '[]' sess-52d)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.6 a key after ^A → held" "$(mk 'x ^Ask-abcdefghijklmnop1234' '[]' sess-52f)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.7 the words after a written-out escape or color and after ^ → sent" \
  "$(mk 'say \nask-me-anything-page-two, \033[32mdisk-usage-monitor-daemon, [32mtask-queue-refactor-two and git log main ^task-queue-refactor-two' '[]' sess-52g)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "52.8 a key after [A that lost its ESC → held" "$(mk 'x [Ask-abcdefghijklmnop1234' '[]' sess-52h)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "52.10 a key after a quoted ESC A → held" "$(mk 'x \u001bAsk-abcdefghijklmnop1234' '[]' sess-52j)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
KEEP_HOOK=$HOOK; HOOK="$HERE/../hooks/stingray-codex.sh"   # its request is ASCII, with \uXXXX for Chinese
check "52.11 Codex: the words right after Chinese text → sent" \
  "$(mk '已合併：task-queue-refactor-phase-two，先看disk-usage-monitor-daemon，再看「ask-me-anything-page-two」。' '[]' sess-52k)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "52.12 Codex: a key right after Chinese text → held" "$(mk '金鑰是sk-abcdefghijklmnop1234' '[]' sess-52l)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
HOOK=$KEEP_HOOK
check "52.9 a word after a control character → sent" "$(mk "$(printf 'title\007task-queue-refactor-phase-two')" '[]' sess-52i)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "52.5 the words at a line start, in color, in a link and a path → sent" \
  "$(mk "$(printf 'Merged:\ntask-queue-refactor-phase-two\nask-me-anything-page-two\n\033[32mdisk-usage-monitor-daemon\033[0m\n[subtask-runner-integration-tests] and src\\task-queue-refactor-two')" '[]' sess-52e)" 0 "-" STINGRAY=1 "${ZEROS[@]}"

# 53. Redaction must not take a key apart before it is looked for.
K=Zq9Xw7Vb3Nm5Kp2LZq9Xw7Vb3Nm5Kp2L
check "53.1 a key with the project's name in it → held" "$(mk "Key sk-proj-$K ok." '[]' sess-53a | jq -c '.cwd="/tmp/proj"')" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.2 a key with a run of hex in it → held" "$(mk "Key sk-ant-deadbeef1-Zq9Xw7Vb3Nm5Kp ok." '[]' sess-53b)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.3 a private key whose header is on a line with a path → held" \
  "$(mk "$(printf 'certs/key.pem: -----BEGIN PRIVATE KEY-----\nMIIEv%s' "$K")" '[]' sess-53c)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.4 a private key inside a code block → removed, the turn is judged" \
  "$(mk "$(printf 'The test key:\n```\n-----BEGIN PRIVATE KEY-----\nMIIEv%s\n```\nThe parser reads it now.' "$K")" '[]' sess-53d)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "53.5 nothing of it was sent" jq -e --arg k "$K" 'tostring | contains($k) | not' "$(last_sent)"
check "53.6 a control character before a key → held" "$(mk "$(printf 'a\001sk-abcdefghijklmnop1234')" '[]' sess-53f)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.7 the same in a scheduled prompt → held" \
  "$(mk "$NEUTRAL" '[]' sess-53g | jq -c '.session_crons=[{id:"c",schedule:"* * * * *",prompt:"a\u0001sk-abcdefghijklmnop1234"}]')" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.8 a private key after a field name → held" \
  "$(mk "$(printf 'secret: -----BEGIN PRIVATE KEY-----\nMIIEv%s' "$K")" '[]' sess-53h)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.9 a private key's header only mentioned → sent" \
  "$(mk 'The scan now looks for `-----BEGIN PRIVATE KEY-----` in containsPrivateKeyHeader, and all tests pass.' '[]' sess-53i)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "53.10 a PGP private key → held" \
  "$(mk "$(printf -- '-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nlQOY%s' "$K")" '[]' sess-53j)" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.11 a project with a Chinese name → sent" "$(mk '善解專案的測試都過了，可以送審。' '[]' sess-53k | jq -c '.cwd="/tmp/善解"')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "53.12 its name is masked" jq -e '.questions.no_action.instructions.final_text | startswith("<project>專案")' "$(last_sent)"
check "53.13 a project named with one character → sent" "$(mk '中文也測試過了，可以送審。' '[]' sess-53m | jq -c '.cwd="/tmp/中"')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "53.14 other words keep that character" jq -e '.questions.no_action.instructions.final_text | startswith("中文也")' "$(last_sent)"
T=dXNlcjpwYXNzd29yZDEyMw==
for form in 'Bearer\n' '\n  ' '\nBearer '; do
  check "53.17 a header wrapped before its token ($form) → sent" "$(mk "$(printf "The header was Authorization: ${form}$T\nThe build passed today.")" '[]' sess-53q)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
  result "53.18 without the token ($form)" \
    jq -e --arg t "$T" '.questions.no_action.instructions.final_text | contains($t) | not' "$(last_sent)"
done
check "53.15 credentials in code blocks after a header and a field name → sent" \
  "$(mk "$(printf 'Authorization:\n```\nBearer %s\n```\nThe password:\n```text\nhunter2%s\n```\nRun it:\n```\nmake hunter2x\ncurl -H Authorization:$X\n```\nAll done here.' "$T" "$T")" '[]' sess-53n)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "53.16 nothing of the blocks" \
  jq -e --arg t "$T" '.questions.no_action.instructions.final_text | (contains($t) or contains("hunter2")) | not' "$(last_sent)"
check "53.19 short words the user listed → sent" "$(mk '禪 的測試都過了，QA 也過了，QA-lab 可以送審。' '[]' sess-53r)" 0 "-" STINGRAY=1 STINGRAY_REDACT_WORDS=" QA-lab , 禪,QA" "${ZEROS[@]}"
result "53.20 they are masked" jq -e '.questions.no_action.instructions.final_text | startswith("<project> 的") and contains("，<project> 也") and contains("，<project> 可以")' "$(last_sent)"
check "53.24 a key with such a name in it → held" "$(mk "Key sk-task-runner-$K ok." '[]' sess-53u | jq -c '.cwd="/tmp/task-runner"')" 0 "payload held" STINGRAY=1 "${ZEROS[@]}"
check "53.27 such a name after a hyphen, and a longer one → sent" \
  "$(mk 'Merged fix-msk-cluster-production-east; msk-cluster-production-falcon is next.' '[]' sess-53w | jq -c '.cwd="/tmp/msk-cluster-production-east"')" 0 "-" \
  STINGRAY=1 STINGRAY_REDACT_WORDS="msk-cluster,msk-cluster-production-falcon" "${ZEROS[@]}"
result "53.28 both are masked whole" jq -e '.questions.no_action.instructions.final_text == "Merged fix-<project>; <project> is next."' "$(last_sent)"
check "53.31 a listed name in a task- branch, and Basic before the header → sent" \
  "$(mk "Merged task-acme-falcon-migration, tests pass. It sends Basic authorization: $T" '[]' sess-53y)" 0 "-" STINGRAY=1 STINGRAY_REDACT_WORDS=acme-falcon "${ZEROS[@]}"
result "53.32 neither the name nor the token" \
  jq -e --arg t "$T" '.questions.no_action.instructions.final_text | contains("task-<project>-migration") and (contains($t) | not)' "$(last_sent)"
check "53.25 a sentence after a code block that follows a header or a field → sent" \
  "$(mk "$(printf 'Authorization:\n```\nBearer x\n```\n要我繼續部署嗎？\npassword:\n```\nx\n```\nThe-build passed today.')" '[]' sess-53v)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "53.26 both sentences are whole" \
  jq -e '.questions.no_action.instructions.final_text | contains("要我繼續部署嗎？") and contains("The-build passed today.")' "$(last_sent)"
check "53.21 a project whose name holds sk- → sent" \
  "$(mk 'msk-cluster-production-east is done, tests pass.' '[]' sess-53s | jq -c '.cwd="/tmp/msk-cluster-production-east"')" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "53.22 names that begin or end with punctuation → sent" \
  "$(mk 'The hosts api.acme.io and beta-web are up, tests pass.' '[]' sess-53t)" 0 "-" STINGRAY=1 STINGRAY_REDACT_WORDS=".acme.io,beta-" "${ZEROS[@]}"
result "53.23 they are masked" jq -e '.questions.no_action.instructions.final_text | contains("acme") or contains("beta") | not' "$(last_sent)"

# 54. One item's text does not take another item with it.
check "54.1 an unclosed fence in two tasks → sent" \
  "$(mk "$NEUTRAL" "$(jq -cn '[("run ```make all","poll shard 1","then ```make test") | {id:.,type:"shell",status:"running",description:.}]')" sess-54a)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "54.2 the task between them is there" jq -e '.questions.no_action.instructions.background | contains("running: poll shard 1")' "$(last_sent)"
check "54.5 a task that ends in Authorization: → sent" \
  "$(mk "$NEUTRAL" "$(jq -cn '[("check the Authorization:","poll shard 1") | {id:.,type:"shell",status:"running",description:.}]')" sess-54c)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "54.6 the next task is whole" jq -e '.questions.no_action.instructions.background | endswith("| running: poll shard 1")' "$(last_sent)"
ho_send toolu_H9 "fix tests/acceptance.sh" "$HO_CROSS" >"$TMP/ho-path.jsonl"
check "54.3 a handoff to a session named after a file → sent" "$(ho_mk "$TMP/ho-path.jsonl" sess-54b)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "54.4 it is in the list, its name withheld" \
  jq -e '.questions.no_action.instructions.background | endswith("awaiting a reply from another Claude session: (description withheld)")' "$(last_sent)"

# 55. perl fails only where the language check uses it: an empty text used to be
#     judged there, and could block a reply in the right language.
for w in mask units; do
  case $w in mask) only='〔語言〕' ;; units) only='print $c + $w' ;; esac
  mkdir -p "$TMP/noperl-$w"
  printf '#!/bin/bash\ncase "$*" in *'"'%s'"'*) exit 3 ;; esac\nexec "%s" "$@"\n' "$only" "$REAL_PERL" >"$TMP/noperl-$w/perl"
  chmod +x "$TMP/noperl-$w/perl"
  check "55 perl fails in the language check ($w) → pass" "$(mk "$CHINESE" '[]' "sess-55$w")" 0 "perl failed" \
    PATH="$TMP/noperl-$w:$PATH" STINGRAY_LANG=1 CLAUDE_CONFIG_DIR="$CFG_ZH" "${ASKS[@]}"
  result "55.1 the user is told ($w)" said "perl failed"
done

# 56. A credential however it is written. T has no shape that the final scan knows,
#     so only the redaction keeps it in.
n56=0
cred() {  # cred <message, with %T% for the token>
  n56=$((n56 + 1)); : >"$TMP/captured-ZERO"   # so that no earlier request is read
  check "56.$n56 $(printf '%s' "$1" | tr '\n' ' ' | cut -c1-44) → sent" "$(mk "Done, all tests pass.
${1//%T%/$T}" '[]' "sess-56-$n56")" 0 "-" STINGRAY=1 "${ZEROS[@]}"
  result "56.$n56.1 without the token" jq -e --arg t "$T" '.questions.no_action.instructions.final_text
    | startswith("Done, all tests pass.") and (contains($t) | not)' "$(last_sent)"
}
cred '**Authorization:** Bearer %T%'
cred '{"Authorization": "Token %T%"}'
cred 'Authorization: Digest username="bob", realm="r", response="%T%"'
cred 'It was called with bearer %T% twice.'
cred 'Basic password: %T%'
cred 'password:
```
x
```
%T%'
cred '````md
```sh
deploy %T%
```
````'
cred '**client_secret:** %T%'
cred '| password | %T% |'
cred 'My API key: %T% ok'
cred '`Authorization`: %T%'
cred '| password             | %T% |'
cred 'bearer 123456789:%T%'
cred '**password:** P@ss;w0rd%T%'
cred 'Token:
- %T%'
cred 'Authorization: Digest username="bob",
realm="r",
response="%T%"'
cred '{\"Authorization\": \"Token %T%\"}'
cred 'Authorization: Digest realm="My App", response="%T%"'
kept() {  # kept <label> <message> <what must still be in it, or the whole>
  : >"$TMP/captured-ZERO"
  check "57.$1 → sent" "$(mk "$2" '[]' "sess-57-${1%% *}")" 0 "-" STINGRAY=1 "${ZEROS[@]}"
  result "57.${1%% *}.1 kept" jq -e --arg w "$3" '.questions.no_action.instructions.final_text | contains($w)' "$(last_sent)"
}
kept '1 a compiler underline inside a block' 'Checked:
```
foo(bar)
~~~~~~
error TS1
```
Now I will push the fix.' 'Now I will push the fix.'
kept '2 two blocks that open at the end of a line' 'First run: ```sh
secretcode one
```
Now I will push the fix.
Next run: ```sh
secretcode two
```
End.' 'Now I will push the fix.'
result "57.3 and the blocks are gone" jq -e '.questions.no_action.instructions.final_text | contains("secretcode") | not' "$(last_sent)"
kept '10 a Chinese sentence after Token:' '- **Token:** 已改成每3小時換一次，接下來我會推送修正。' '接下來我會推送修正'
kept '11 a sentence with response= in it' 'It returned Bearer abc123def456 now. I will push the fix once the probe shows response=200 again.' 'I will push the fix'
kept '13 a block after text, then a longer fence around a shorter one' 'Run this: ```sh
secretcode one
```
````md
```sh
secretcode x
```
secretcode two
````
Now I will push the fix.' 'Now I will push the fix.'
result "57.14 and all are gone" jq -e '.questions.no_action.instructions.final_text | contains("secretcode") | not' "$(last_sent)"
kept '15 a sentence after Authorization: OAuth' '- **Authorization**: OAuth flow works. I will push the fix next.' 'I will push the fix next.'
kept '16 text between two compiler underlines' 'Error:
  foo(bar)
~~~
TS1. I fixed it.

Second:
  baz
~~~~~~
Now I will push.' 'TS1. I fixed it.'
kept '19 a span in double backticks' 'Set ``a `token`: secretcode four`` now. All tests pass.' 'All tests pass.'
result "57.20 what it holds is not sent" jq -e '.questions.no_action.instructions.final_text | contains("secretcode") | not' "$(last_sent)"
kept '21 a sentence after a parameter' '**Authorization**: OAuth scope=read is sent now. Next I will push the fix.' 'OAuth scope=read is sent now. Next I will push the fix.'
kept '22 counts and dates after Tokens:' '- **Tokens**: 45,231 used, until 2027-01-15.
| Password | SHA-256 | PBKDF2 |' '45,231 used, until 2027-01-15.'
kept '23 a sentence with quotes and response= after a token' 'The call with Bearer abc12345def works now; next I will rerun it with "timeout=30" and check that response=ok.' 'next I will rerun it with "timeout=30" and check that response=ok.'
kept '24 the fields of a log line' 'The log shows Bearer abc12345def, status=ok duration=35ms retries=0 response=ok. I will push it.' 'duration=35ms retries=0 response=ok. I will push it.'
kept '25 Chinese text right after a parameter' '重跑後 Bearer abc12345def response=ok，接下來我會推送修正，並等待 CI 完成。
The proxy sent **Authorization**: Digest nonce=n1, response=9f8e7d6c5b4a3210Zq and got 200.
Fixed: Authorization: Digest username="bob", nonce="n1", response="9f8e7d6c5b4a3210Zq" is accepted.' '，接下來我會推送修正，並等待 CI 完成。'
result "57.26 the label stays" jq -e '.questions.no_action.instructions.final_text | contains("**Authorization**: Digest <redacted> and got 200.")' "$(last_sent)"
result "57.27 so does the mark" jq -e '.questions.no_action.instructions.final_text | contains("Fixed: Authorization: <redacted> is accepted.")' "$(last_sent)"
kept '17 a name in backticks' 'The `acme_payments_secret`: rotated, tests pass.' 'rotated, tests pass.'
result "57.18 the name is not sent" jq -e '.questions.no_action.instructions.final_text | contains("acme") | not' "$(last_sent)"
kept '4 a block with CRLF' "$(printf '````\r\ncode\r\n```\r\n````\r\nNow I will push the fix.')" 'Now I will push the fix.'
kept '5 the sentence after a header' 'It sends Authorization: Bearer abc

release-2027 is out, tests pass.' 'release-2027 is out'
check "57.8 a task whose description is a block → sent" \
  "$(mk "$NEUTRAL" "$(jq -cn --arg d "$(printf '````sh\ndeploy %s\n```\n````' "$T")" '[{id:"t",type:"shell",status:"running",description:$d},{id:"u",type:"shell",status:"running",description:"poll shard 1"}]')" sess-57-8)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "57.9 the block is gone, the other task is there" jq -e --arg t "$T" \
  '.questions.no_action.instructions.background | (contains($t) | not) and contains("(description withheld)") and contains("poll shard 1")' "$(last_sent)"
# One token a word, not in a loop: 4,000 of them took over 12 s, more than the hook has.
SECONDS=0
check "57.12 bearer= 14,000 times → sent" "$(mk "Done. $(printf 'bearer=%.0s' $(seq 1 14000))" '[]' sess-57-12)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
check "57.6 4,000 words like tokens after bearer → sent" "$(mk "bearer $(printf 'abc123def456 %.0s' $(seq 1 4000))" '[]' sess-57-6)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "57.7 both within 8 s" [ "$SECONDS" -le 8 ]
check "56.12 a wrapped token of letters only → sent" "$(mk 'The header was Authorization:
  abcdefghijklmnopqrstuvwx' '[]' sess-56l)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "56.12.1 without the token" jq -e '.questions.no_action.instructions.final_text | contains("abcdefgh") | not' "$(last_sent)"
P='Basic authentication works again. Authorization: the build passed today. The token count is 12000, and the password page of 2027-01-01 loads.'
check "56.10 prose about credentials → sent" "$(mk "$P" '[]' sess-56p)" 0 "-" STINGRAY=1 "${ZEROS[@]}"
result "56.11 with nothing more taken than before" \
  jq -e '.questions.no_action.instructions.final_text == "Basic <redacted> works again. Authorization: <redacted> passed today. The token count is 12000, and the password page of 2027-01-01 loads."' "$(last_sent)"

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" = 0 ]
