#!/bin/bash
# Do the guards still guard?
#
# Some acceptance cases exist to catch one specific implementation mistake each.
# A test that cannot fail is worse than no test: it reports a guarantee nobody
# holds. So each mistake is re-introduced into a copy of the hook, and the case
# that exists to catch it must fail.
#
# This is not hypothetical. Case 7's first version used a URL in the
# declaration line and was worthless — URLs are replaced in place, the line
# survives, and the broken implementation passed. It only came out because
# someone built the mutant.
#
#   ./tests/mutants.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

# Break the hook on purpose, then require the case that exists to catch that
# break to fail. mutate <name> <case-label> <anchor> <replacement> [file under
# hooks/, default stingray.sh]: the anchor
# must still be present in the hook, so a refactor that moves the code under
# test fails loudly here instead of quietly disarming the mutant.
#
# Four run at a time; the results print in the order written below.
names=()
mutate() {
  local group="${2%% *}"; group="${group%%.*}"
  local base="$TMP/base-$group"
  # Only the case's own group runs (8.9 needs 8.8; L12.1 needs L12): the whole
  # of acceptance.sh per mutant took over two minutes. The group runs once on
  # the real hook first, because a case that fails there would "catch" every
  # mutant.
  [ -f "$base" ] || ACCEPT_ONLY="$group[. ]" bash "$ROOT/tests/acceptance.sh" >"$base" 2>&1
  names+=("$1")
  run_mutant "$base" "$group[. ]" "$@" >"$TMP/$1.result" 2>&1 &
  [ $((${#names[@]} % 4)) -ne 0 ] || wait
}
run_mutant() {
  local base="$1" only="$2"; shift 2
  local name="$1" want_case="$2" anchor="$3" replacement="$4" file="${5:-stingray.sh}"
  local dir="$TMP/$name"
  mkdir -p "$dir"
  cp -R "$ROOT/hooks" "$ROOT/tests" "$ROOT/questions.json" "$dir/"

  ANCHOR="$anchor" REPLACEMENT="$replacement" python3 - "$dir/hooks/$file" <<'PY'
import os, pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
anchor, replacement = os.environ["ANCHOR"], os.environ["REPLACEMENT"]
if anchor not in text:
    sys.exit(f"mutant anchor not found, the hook changed shape: {anchor!r}")
path.write_text(text.replace(anchor, replacement, 1))
PY
  [ $? -eq 0 ] || { printf '  FAIL  %s — could not build mutant\n' "$name"; return; }
  # A mutant that does not parse fails cases too, for a reason that proves
  # nothing: bash exits 2 on a syntax error, the code that means "block".
  case "$file" in
    *.sh) /bin/bash -n "$dir/hooks/$file" 2>/dev/null ;;
    *.jq) jq -rs --arg pid x -f "$dir/hooks/$file" </dev/null >/dev/null 2>&1 ;;
  esac || { printf '  FAIL  %s — the mutant does not parse\n' "$name"; return; }

  local out="$TMP/$name.out"
  if ! grep -qE "^  ok    $want_case" "$base"; then
    printf '  FAIL  %-22s case %s does not pass on the real hook\n' "$name" "$want_case"; return
  fi
  ACCEPT_ONLY="$only" bash "$dir/tests/acceptance.sh" >"$out" 2>&1
  if grep -qE "^  FAIL  $want_case" "$out"; then
    printf '  ok    %-22s case %s fails, as it must\n' "$name" "$want_case"
  else
    printf '  FAIL  %-22s case %s still passed against a broken hook\n' "$name" "$want_case"
    printf '        (that case cannot catch the mistake it exists for)\n'
  fi
}

echo "stingray mutation checks"

# Mutant 1 — the background count ignored. Every promise judged made would then
# block as if nothing were running, including one kept by a running poll. Case 8
# has a poll running and a stub that judges the promise made, so it fails.
mutate "running-ignored" "8 " \
  'elif [ "$running" = "0" ]; then' \
  'elif true; then'

# Mutant 2 — a missing background_tasks key read as "nothing is running". That
# turns shape 3 into "block whenever a promise is judged"; case 9 is the only
# thing standing between that and a wrong block on ordinary turns.
mutate "absent-key-is-empty" "9 " \
  'if (.background_tasks | type) != "array" then empty else' \
  'if false then empty else .background_tasks //= [] |'

# Mutant 3 — background_tasks: null read as "nothing is running". has() is true
# for null and [ .[]? ] over null counts zero, so reverting the type check to a
# presence check reopens the same hole through a different door.
mutate "null-is-empty-array" "16" \
  'if (.background_tasks | type) != "array" then empty else' \
  'if has("background_tasks") | not then empty else .background_tasks //= [] |'

# Mutant 4 — selective mode sends with nothing to ask. With the background list
# unreadable shape 3 has no count to act on, and the exit before the request
# path is what keeps a key on disk from sending the message anyway. An earlier
# form of this exit is the regression that shipped once: a switch that promised
# no request while a key made one.
mutate "selective-sends-anyway" "15.1" \
  '[ "$MODE" = "selective" ] && [ "$lang_ask" != "1" ] && [ "$shape3_ask" != "1" ] && exit 0' \
  ':'

# Mutants 5–7 — the cross-session handoff. Ignoring handoffs brings back the
# block on a turn that handed its work to another session (8.1); ignoring the
# answer keeps a finished handoff counted as running forever (8.2); counting a
# message to an in-process subagent turns every subagent nudge into cover for
# an empty promise (8.3).
mutate "handoffs-ignored" "8.1" \
  'running=$((running + 1))' \
  ':'
mutate "answer-ignored" "8.2" \
  '| select(($answered[$snd.to] // -1) < $snd.k)' \
  '' \
  handoffs.jq
mutate "subagent-counted" "8.3" \
  '| select($cross[$snd.id | tostring])' \
  '' \
  handoffs.jq
mutate "quote-is-answer" "8.4" \
  'capture("^(?:Another' \
  'capture("(?:Another' \
  handoffs.jq
mutate "failed-scan-is-none" "8.5" \
  'handoffs=""; running=-1' \
  'handoffs=""'

# The handoff scan limited to a tail again (8.7), and the scan without its time
# limit (8.8).
mutate "handoffs-tail-only" "8.7" \
  '"$transcript" 2>/dev/null \' \
  '<(tail -c "$TAIL_BYTES" "$transcript" | sed 1d) 2>/dev/null \'
mutate "scan-uncapped" "8.8" \
  'alarm 3 }' \
  '}'
# What surrounds that limit: the request not shortened (8.9), an unreadable file
# taken for one without handoffs (8.11), and no bound on what jq is given (8.12).
mutate "request-not-shortened" "8.9" \
  '--max-time "$curl_max"' \
  '--max-time "$TIMEOUT"'
mutate "unreadable-is-none" "8.11" \
  '[ -r "$transcript" ] || exit 1' \
  ':'
mutate "jq-input-unbounded" "8.12" \
  'exit 1 if ($kept += length) > 33554432; print' \
  'print'

# Mutant 9 — the byte cut left as it was. A cut inside a character reaches the
# language mask, which dies on it; case L11 is cut exactly there.
mutate "cut-splits-char" "L11" 's/\A[\x80-\xBF]{1,3}//;' ''

# Mutant 10 — the request body back in curl's arguments, where Windows converts
# it to the system code page. Nothing else fails on Linux or macOS; case L12.1
# reads the arguments curl was given.
mutate "body-in-argv" "L12.1" \
  "-K - -H 'content-type: application/json'" \
  "-d \"\$body\" -K - -H 'content-type: application/json'"
mutate "key-in-argv" "L12.1" \
  "-K - -H 'content-type: application/json'" \
  "-H \"Authorization: Bearer \$KEY\" -K - -H 'content-type: application/json'"

# Mutants for cases 20–28. Every one of these passed all the suites until
# 2026-12-31, the first two with STINGRAY=1 never blocking on shapes 1 and 2.
mutate "off-still-sends" "1 " '[ "$MODE" = "off" ] && exit 0' ':'
mutate "reentry-ignored" "2 " '[ "$reentry" = "true" ] && exit 0' ':'
mutate "jev-never-blocks" "20.1" 'if [ "$jev_blocks" = "1" ]; then' 'if false; then'
mutate "broken-promise-dead" "20.2" 'else if (b >= t) f =' 'else if (0) f ='
mutate "tau-strict" "20.1" 'STINGRAY_TAU:-0.5' 'STINGRAY_TAU:-0.9'
mutate "tau-loose" "20.3" 'STINGRAY_TAU:-0.5' 'STINGRAY_TAU:-0.3'
mutate "abs-path-sent" "21.1" '!m{(?:/Users/' '1 || !m{(?:/Users/'
mutate "rel-path-sent" "21.2" '&& !m{\b[\w.-]+/[\w./-]+' '&& 1 || !m{\b[\w.-]+/[\w./-]+'
mutate "secret-unknown" "22.1" 'return 1 if $t =~ /gh' 'return 0 if $t =~ /gh'
mutate "last-scan-off" "50" 'secret($_, 1) ? 10 : 11' '11'
mutate "any-endpoint" "22.2" '  https://*) ;;' '  http*://*) ;;'
mutate "no-size-cut" "22.4" 'if length > 2400' 'if 0'
mutate "claim-range-unchecked" "23.1" 'type == "number" and . >= 0 and . <= 1 then tostring' 'type == "number" then tostring'
mutate "lang-range-unchecked" "23.2" 'type == "number" and . >= 0 and . <= 1 then tostring' 'type == "number" then tostring'
mutate "any-answer-ends-it" "24.1" '(($answered[$snd.to] // -1) < $snd.k)' '($answered[$snd.to] == null)' handoffs.jq
mutate "completed-is-running" "24.4" '["completed",' '["ended",'
mutate "uncounted-block" "25" '2>/dev/null >"$count_file" || cannot_write' '2>/dev/null >"$count_file" || :'
mutate "key-file-typo" "26" '/.config/typesafe/api_key' '/.config/typesafe/apikey'
mutate "hash-of-the-body" "27.1" 'qset_hash=$(jq -cS . "$QUESTIONS"' 'qset_hash=$(printf "%s" "$body"'
mutate "language-from-cwd" "29.1" '${CLAUDE_PROJECT_DIR:-$hook_cwd}' '$hook_cwd'
mutate "task-is-a-key" "30.1" '(?:[Tt]a|[Dd]i|' '(?:[Dd]i|'
mutate "escape-is-a-word" "51.4" '[^A-Za-z0-9%\\\x1b#]' '[^A-Za-z%\\\x1b#]'
mutate "hex-letters-are-a-word" "52.2" '\\(?![xuUcN])' '\\'
mutate "json-read-as-text" "52.11" 'if ($json) {' 'if (0) {'
mutate "line-start-is-not-a-word" "52.7" '|\\[nrt]|' '|'
mutate "failed-scan-is-clean" "47" '[ "$scanned" = 11 ] ||' '[ "$scanned" != 10 ] ||'
mutate "list-cut-at-the-end" "46.1" 'if (length $items[$i] > $share) {' 'if (0) {'
mutate "table-row-is-an-item" "48.2" 'split /\n(?=\x02)/' 'split /\n(?=\x02|\| )/'
mutate "equal-shares" "48.4" 'int($left / $n)' 'int(6000 / @items)'
mutate "leftover-token" "56.4.1" 's/((?:<redacted>|$who|$auth)' 's/((?:<redactedX>|X$who|X$auth)'
mutate "leftover-params" "56.3.1" 's/(<redacted>)([^' 's/(<redactedX>)([^'
mutate "leftover-field" "56.8.1" 'my $name = qr/(?<![\w-])[\w-]{0,40}?(?:token|secret|' 'my $name = qr/(?<![\w-])(?:tokenX|'
mutate "short-fence-closes-long" "57.14" 'length $1 >= $len) {' '1) {'
mutate "fences-by-pairs-only" "57.14" 'defined $out ? $out' '0 ? $out'
mutate "line-start-only" "57.14" '/^([^`]*)(`{3,})[^`\s]*' '/^(\x01? {0,3})(`{3,})[^`\s]*'
mutate "value-in-any-script" "57.10.1" '(?=[!#-&(-{}~]{0,200}?[0-9])(?=[!#-@\[-`{}~]{0,200}[A-Za-z])[!#-&(-{}~]{8,}/;' '(?=\S*[0-9])\S{6,}/;'
mutate "any-parameter-goes" "57.21.1" '$list =~ $real ? "$head <redacted>" : $all' '"$head <redacted>"'
mutate "label-goes" "57.26" '"$head <redacted>"' '"$1 <redacted>"'
mutate "mark-goes" "57.27" '$list =~ $real ? $mark :' '$list =~ $real ? $1 :'
mutate "quote-is-a-parameter" "57.23.1" '{0,60}",)?($run)/my ($all, $mark, $list)' '{0,60}")?([^\n]+)/my ($all, $mark, $list)'
mutate "a-number-is-a-value" "57.22.1" '(?=[!#-@\[-`{}~]{0,200}[A-Za-z])[!#-&(-{}~]{8,}/;' '[!#-&(-{}~]{6,}/;'
mutate "name-in-backticks-sent" "57.18" 's/(?<!`)`[\w-]{0,40}(?:authorization|token|secret|password|key)`(?=\s{0,60}[:=|])/\x04/gi' 's/`([\w-]{0,40}secret)`/$1/gi'
mutate "next-line-is-a-token" "57.5.1" 'my $end = qr/(?=[ \t\r"\x27`,;.)}\]>]{0,24}(?:\n|\z))/;' 'my $end = qr//;'
mutate "names-before-scan" "53.1" '    exit 10 if secret($_);' '    s/\bproj\b/<project>/g; exit 10 if secret($_);'
mutate "marks-are-deleted" "53.6" 'tr/\x01\x02/  / if' 'tr/\x01\x02//d if'
mutate "marks-are-deleted-in-list" "53.7" '"[\u0001\u0002]"; " "' '"[\u0001\u0002]"; ""'
mutate "pem-not-looked-for" "53.8" '    exit 10 if /-----BEGIN' '    0 if /-----BEGIN'
mutate "short-names-first" "53.20" 'sort { length $b <=> length $a }' 'sort { length $a <=> length $b }'
mutate "pem-mention-is-a-key" "53.9" '(?=[A-Za-z+\/]*[0-9])' ''
mutate "project-name-is-a-key" "53.21" '$mask->(1, grep { /[A-Za-z0-9]sk-/i } @names);' ''
mutate "name-inside-a-key" "53.24" '(sk-[A-Za-z0-9_-]{16,})|$l' '(\x04)|$l'
mutate "block-leaves-no-mark" "53.26" '$out .= " \x03 " .' '$out .= " " .'
mutate "punctuation-needs-a-gap" "53.23" ': "";' ': "(?<![a-z])";'
mutate "ascii-names-only" "53.12" 'else       { s/$l$q$r/' 'else       { s/\b$q\b/'
mutate "scan-over-still-steps" "53.32" '$mask->(0, @names)' '$mask->(1, @names)'
mutate "header-eats-next-item" "54.6" ':\s*[^\s\x02\x03]+(' ':\s*\S+('
mutate "wrapped-token" "56.12.1" 'Authorization\s*:\s*' 'Authorization\s*:[ \t]*'
mutate "one-letter-name" "53.14" ' && !/\A[\xC0-\xFF][\x80-\xBF]+\z/ }' ' }'
mutate "fence-across-items" "54.2" '(?:(?!\x02).)*?```/' '.*?```/'
mutate "handoff-on-one-line" "54.4" 'Claude session:
$mark$one' 'Claude session: $one'
mutate "failed-mask-is-empty" "55" '| mask_language_names) || redact_failed $?' '| mask_language_names)'
mutate "failed-units-is-short" "55" '"$last") || unavailable perl' '"$last") || : perl'
mutate "cut-before-scan" "49.1" 'exit 10 if secret($_);' ''
mutate "tau-unchecked" "31.1" '|| TAU=0.5' '|| :'
mutate "tau-zero" "31.4" '[0-9]*[1-9][0-9]*|1' '[0-9]+|1'
mutate "remote-from-cwd-only" "32.5" 'for d in "${hook_cwd:-}" "${CLAUDE_PROJECT_DIR:-}"; do' 'for d in "${hook_cwd:-}"; do'
mutate "background-on-one-line" "32.3" 'join("\n\u0002| ")' 'join(" | ")'
mutate "told-on-stderr-only" "34.2" 'jq -cn --arg m "stingray: $to_tell" '"'{systemMessage: "'$m}'"'" ':'
mutate "told-every-turn" "34.4" '[ -e "$STATE_DIR/stingray-told-$1-$session" ] && return' ':'
mutate "toast-file-ignored" "35.1" '[ -n "$(find "$STATE_DIR/toast-$session" -mmin -1 2>/dev/null)" ]' 'false'
mutate "stale-toast-file" "41.1" '-mmin -1' ''
mutate "unusable-answer-silent" "36.2" '  *) unavailable malformed' '  *) : malformed'
mutate "told-though-blocked" "39.5" '  else return; fi' '  fi'
mutate "backslash-path" "44.1" 'names="${hook_cwd//\\//}"' 'names="$hook_cwd"'
mutate "unread-input-silent" "43.1" '[ -n "$fields" ] || { session' 'true || { session'
mutate "failed-perl-is-empty" "45.2" 'redact_text message) || redact_failed $?' 'redact_text message)'
mutate "no-background-unsaid" "45.6" '&& tell no-background' '&& : no-background'
mutate "perl-unchecked" "38.1" 'for c in jq perl curl awk sed; do' 'for c in jq; do'

wait
for n in "${names[@]}"; do
  cat "$TMP/$n.result"
  if grep -q '^  ok ' "$TMP/$n.result"; then pass=$((pass+1)); else fail=$((fail+1)); fi
done

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" = 0 ]
