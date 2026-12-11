#!/usr/bin/env bash
# hand-relay.sh <slug> [조사|설계|실행] ["<one-line memo>"] --root <dir> --words-file <file> [flags...]
#   Relay launcher for the hand-bg skill. One document, many hands:
#   each leg spawns a fresh hand through the codex-bg runner
#   (skills/codex-bg/scripts/run.mjs), the hand rewrites the document
#   head line, and this script judges convergence from that line.
#   Stage default is 실행; max-legs default is 20, min-legs default is 5
#   (--max-legs/--min-legs override; an explicit --max-legs below the
#   floor wins — the effective convergence floor is min(min, max)).
# Flags (overrides, rarely needed): --words-file <file> [--root <dir>]
#   [--rules <file>] [--runner <run.mjs>] [--sandbox <mode>]
#   [--model <id>] [--timeout-seconds <n>] [--stage <word>]
#   [--max-legs <n>] [--min-legs <n>] [--memo "<text>"]
#
# Public-edition adaptations (the baton mechanics are unchanged):
#  - the hand runner is the sibling codex-bg run.mjs (override with
#    --runner or $HAND_RELAY_RUNNER); a health check fails fast before
#    any document exists
#  - --root (the hand workdir) and --words-file (the request words) are
#    required at creation; nothing is extracted from a session and no
#    working copy is opened — the caller names both explicitly
#  - relay homes live under $HAND_RELAY_HOME, default
#    ~/.local/state/hand-relay
#  - sandbox defaults by stage (조사·설계 read-only, 실행
#    danger-full-access) and --sandbox overrides; model and timeout
#    pass through to the runner, whose config owns the rest
#  - convergence needs this launch's floor (default 5 legs) AND two
#    consecutive breaking legs (i>=2) reporting found_fatal=0 and
#    fatal_open=0, with the current leg's more=no — one clean breaking
#    leg is not convergence, and a resumed relay's first leg cannot
#    converge its own fresh work unbroken
#  - three consecutive legs of this launch leaving the same positive
#    fatal_open stop the relay as stuck
#  - per-slug flock is taken before any side effect, so a stacking
#    launcher exits 75 having touched nothing
#  - stage/root of the last launch persist in relay-launch.txt so a
#    resume can omit them and continue the same stage in the same root
#  - snap-before-<i>.md is copied before every leg; snap-before-1.md
#    is the start copy; a relaunch resumes leg numbering after the
#    highest existing snap-before-<k>.md
#  - an empty or whitespace-only --words-file is refused
# The rule owner is the runner-rules file the templates point to; this
# script owns only the baton mechanics. Templates hand-relay-first.tmpl /
# hand-relay-next.tmpl sit beside it.
set -uo pipefail

slug="${1:-}"
[ -n "$slug" ] || { echo "usage: hand-relay.sh <slug> [조사|설계|실행] [\"<memo>\"] --root <dir> --words-file <file>" >&2; exit 2; }
shift
# Positional grammar: <slug> [stage] [memo] [flags...]. The stage slot
# is one of 조사|설계|실행; the memo slot is a single token (quote it) that
# does not start with --. A memo that is exactly a stage word is taken
# as the stage — use --memo for that text.
stage=""; stage_pos=0; max=""; minlegs=""; memo=""
if [ $# -gt 0 ]; then
  case "$1" in 조사|설계|실행) stage="$1"; stage_pos=1; shift ;; esac
fi
if [ $# -gt 0 ]; then
  case "$1" in --*) ;; *) memo="$1"; shift ;; esac
fi
need_val() {
  [ "${2:-}" ] || { echo "hand-relay: $1 needs a value" >&2; exit 2; }
  case "${2:-}" in --*) echo "hand-relay: $1 needs a value (got $2)" >&2; exit 2 ;; esac
}
words=""; root_arg=""; rules=""; runner_arg=""; sandbox_arg=""; model_arg=""; timeout_arg=""
seen=""
[ -z "$memo" ] || seen=" --memo"
while [ $# -gt 0 ]; do
  arg="$1"; inline=""; has_inline=0
  case "$arg" in *=*) inline="${arg#*=}"; has_inline=1; arg="${arg%%=*}" ;; esac
  case "$arg" in
    --words-file|--memo|--root|--rules|--runner|--sandbox|--model|--timeout-seconds|--stage|--max-legs|--min-legs)
      case " $seen " in *" $arg "*) echo "hand-relay: duplicate argument: $arg" >&2; exit 2 ;; esac
      [ "$arg" != "--stage" ] || [ "$stage_pos" = 0 ] || { echo "hand-relay: duplicate argument: --stage" >&2; exit 2; }
      seen="$seen $arg"
      if [ "$has_inline" = 1 ]; then val="$inline"; else need_val "$arg" "${2:-}"; val="$2"; shift; fi
      need_val "$arg" "$val"
      case "$arg" in
        --words-file) words="$val" ;;
        --memo) memo="$val" ;;
        --root) root_arg="$val" ;;
        --rules) rules="$val" ;;
        --runner) runner_arg="$val" ;;
        --sandbox) sandbox_arg="$val" ;;
        --model) model_arg="$val" ;;
        --timeout-seconds) timeout_arg="$val" ;;
        --stage) stage="$val" ;;
        --max-legs) max="$val" ;;
        --min-legs) minlegs="$val" ;;
      esac
      shift ;;
    *) echo "hand-relay: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$slug" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "hand-relay: bad slug: $slug" >&2; exit 2; }
case "$stage" in ''|조사|설계|실행) ;; *) echo "hand-relay: bad --stage: $stage (want 조사|설계|실행)" >&2; exit 2 ;; esac
[ -n "$max" ] || max=20
[[ "$max" =~ ^[0-9]+$ ]] || { echo "hand-relay: bad max-legs: $max" >&2; exit 2; }
# Normalize leading zeros: bare $((...)) reads them as octal (010 became 8
# in template counts while [ -lt ] read decimal 10).
while [ "${#max}" -gt 1 ] && [ "${max#0}" != "$max" ]; do max="${max#0}"; done
{ [ "$max" -ge 1 ] && [ "${#max}" -le 6 ]; } || { echo "hand-relay: bad max-legs: $max" >&2; exit 2; }
# Min-legs mirrors max-legs validation. The effective floor is capped
# by max: an explicit --max-legs below the floor (e.g. 1 for a
# single-runner launch) wins over the default or explicit minimum.
[ -n "$minlegs" ] || minlegs=5
[[ "$minlegs" =~ ^[0-9]+$ ]] || { echo "hand-relay: bad min-legs: $minlegs" >&2; exit 2; }
while [ "${#minlegs}" -gt 1 ] && [ "${minlegs#0}" != "$minlegs" ]; do minlegs="${minlegs#0}"; done
{ [ "$minlegs" -ge 1 ] && [ "${#minlegs}" -le 6 ]; } || { echo "hand-relay: bad min-legs: $minlegs" >&2; exit 2; }
eff_min="$minlegs"; [ "$eff_min" -le "$max" ] || eff_min="$max"
case "$sandbox_arg" in
  ''|read-only|workspace-write|danger-full-access) ;;
  *) echo "hand-relay: bad --sandbox: $sandbox_arg (want read-only, workspace-write, or danger-full-access)" >&2; exit 2 ;;
esac
case "$timeout_arg" in
  '') ;;
  *[!0-9]*) echo "hand-relay: bad --timeout-seconds: $timeout_arg (want a positive integer)" >&2; exit 2 ;;
  *)
    stripped="${timeout_arg#"${timeout_arg%%[!0]*}"}"
    [ -n "$stripped" ] || { echo "hand-relay: bad --timeout-seconds: $timeout_arg (want a positive integer)" >&2; exit 2; }
    # The runner rejects values above 2147483 at leg time (stop=failed
    # after the document exists); refuse the same values here instead.
    { [ "${#stripped}" -le 7 ] && [ "$((stripped))" -le 2147483 ]; } || { echo "hand-relay: bad --timeout-seconds: $timeout_arg (want a positive integer <= 2147483)" >&2; exit 2; }
    ;;
esac

KIT="$(cd "$(dirname "$0")" && pwd)"
RELAY_HOME="${HAND_RELAY_HOME:-}"
if [ -z "$RELAY_HOME" ]; then
  [ -n "${HOME:-}" ] || { echo "hand-relay: HOME is not set; pass HAND_RELAY_HOME explicitly" >&2; exit 2; }
  RELAY_HOME="$HOME/.local/state/hand-relay"
fi
# Absolutize a relative relay home against this process's cwd: the paths
# written into each prompt are resolved by the hand inside --root, where
# a relative relay home would point at the wrong tree (and the runner
# refuses relative prompt/run directories outright).
case "$RELAY_HOME" in
  /*) ;;
  *) RELAY_HOME="$(pwd)/$RELAY_HOME" ;;
esac
D="$RELAY_HOME/$slug"
doc="$D/doc.md"
# Only the relay dir itself exists before the lock (the lock file lives
# in it); every other side effect — subdirs, extraction, root checks
# that write — happens after flock, so a stacking launcher exits 75
# having touched nothing.
mkdir -p "$D" || exit 1
command -v flock >/dev/null 2>&1 || { echo "hand-relay: flock not found (util-linux is required)" >&2; exit 2; }
exec 9>"$D/.lock"
if ! flock -n 9; then
  echo "hand-relay: relay $slug already running (lock held)" >&2
  exit 75
fi
mkdir -p "$D/draft" "$D/raw/prompts" "$D/runs" || exit 1

# Last launch's stage/root persist beside the hold (relay-launch.txt):
# a resume without a stage word or --root continues the same stage in
# the same root. Explicit flags win over the record.
recorded_stage=""; recorded_root=""
if [ -f "$D/relay-launch.txt" ]; then
  recorded_stage="$(sed -n 's/^stage=//p' "$D/relay-launch.txt" | head -n 1)"
  recorded_root="$(sed -n 's/^root=//p' "$D/relay-launch.txt" | head -n 1)"
fi
if [ -z "$stage" ]; then stage="${recorded_stage:-실행}"; fi
case "$stage" in
  조사|설계|실행) ;;
  *) echo "hand-relay: bad recorded stage: $stage (want 조사|설계|실행)" >&2; exit 2 ;;
esac
if [ -n "$root_arg" ]; then
  [ -d "$root_arg" ] || { echo "hand-relay: --root not a directory: $root_arg" >&2; exit 2; }
  ROOT="$(cd "$root_arg" && pwd)" || exit 2
elif [ -n "$recorded_root" ] && [ -d "$recorded_root" ]; then
  ROOT="$(cd "$recorded_root" && pwd)" || exit 2
elif [ -n "$recorded_root" ]; then
  echo "hand-relay: --root <workdir> is required (recorded root no longer exists: $recorded_root)" >&2
  exit 2
else
  echo "hand-relay: --root <workdir> is required (no recorded root to resume)" >&2
  exit 2
fi
printf 'stage=%s\nroot=%s\n' "$stage" "$ROOT" > "$D/relay-launch.txt" || exit 1

# Fail fast on a broken install before any document is created:
# templates live beside this script, the runner-rules file must exist,
# and the codex-bg runner must answer health (CLI version + login,
# no model request). A launch that fails here leaves no document.
{ [ -f "$KIT/hand-relay-first.tmpl" ] && [ -f "$KIT/hand-relay-next.tmpl" ]; } || { echo "hand-relay: relay templates not found beside $KIT (hand-relay-first.tmpl/hand-relay-next.tmpl)" >&2; exit 2; }
if [ -n "$rules" ]; then
  case "$rules" in /*) ;; *) rules="$ROOT/$rules" ;; esac
else
  rules="$ROOT/.claude/skills/hand-bg/hand-runner-rules.md"
  [ -f "$rules" ] || rules="$KIT/../hand-runner-rules.md"
fi
[ -f "$rules" ] || { echo "hand-relay: runner rules not found: $rules (pass --rules <file>)" >&2; exit 2; }
RUNNER="${runner_arg:-${HAND_RELAY_RUNNER:-$KIT/../../codex-bg/scripts/run.mjs}}"
[ -f "$RUNNER" ] || { echo "hand-relay: hand runner not found: $RUNNER (install the codex-bg skill beside hand-bg, or pass --runner <run.mjs>)" >&2; exit 2; }
NODE_BIN="$(command -v node || true)"
[ -n "$NODE_BIN" ] || { echo "hand-relay: node not found in PATH (the codex-bg runner needs Node 20+)" >&2; exit 2; }
node_major="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]' 2>/dev/null || true)"
case "$node_major" in ''|*[!0-9]*) echo "hand-relay: cannot read node version" >&2; exit 2 ;; esac
[ "$node_major" -ge 20 ] || { echo "hand-relay: node $("$NODE_BIN" --version) is too old (the codex-bg runner needs Node 20+)" >&2; exit 2; }
if ! "$NODE_BIN" "$RUNNER" health >/dev/null 2>&1; then
  echo "hand-relay: hand runner health check failed: $RUNNER health" >&2
  echo "hand-relay: confirm the Codex CLI is installed and logged in, then relaunch" >&2
  exit 2
fi
# Sandbox default by stage; --sandbox overrides. The document lives in
# the relay home outside --root, so the write stage defaults to
# danger-full-access — pass --sandbox workspace-write when the relay
# home sits inside a writable root and you want the narrower box.
sandbox="$sandbox_arg"
if [ -z "$sandbox" ]; then
  case "$stage" in 실행) sandbox="danger-full-access" ;; *) sandbox="read-only" ;; esac
fi

# Words are consumed only when creating the document. On a resume they
# are ignored (fixed sections stay), so a caller whose words file was
# cleaned up can still resume the same slug.
has_words() { [ -f "$1" ] && [ -s "$1" ] && grep -q '[^[:space:]]' "$1"; }
if [ ! -e "$doc" ]; then
  [ -n "$words" ] || { echo "hand-relay: --words-file <file> is required to create a relay document" >&2; exit 2; }
  has_words "$words" || { echo "hand-relay: --words-file must exist and be non-empty: $words" >&2; exit 2; }
  if [ -n "$memo" ]; then
    printf '%s\n' "$memo" > "$D/caller-memo.md" || exit 1
  fi
  {
    echo "# relay: $slug"; echo
    echo "## 사용자 원문 (고정 — 고치지 않는다)"; echo; cat "$words"; echo
    echo "## 발주자 메모 (고정 — 고치지 않는다)"; echo
    if [ -n "$memo" ]; then printf '%s\n' "$memo"; echo; else echo "(없음)"; echo; fi
    echo "## 지금 상태"; echo; echo "relay: leg=0"; echo
    echo "## 본문"; echo
    echo "## 결정 기록 (덧붙이기만)"; echo
    echo "## 교정 기록 (덧붙이기만)"; echo
    echo "## 발주자·사용자만 답할 물음 (덧붙이기만)"; echo
    echo "## 발주자 처분 (발주자와 마지막 눈만 쓴다)"; echo
  } > "$doc" || exit 1
else
  if [ -n "$words$memo" ]; then
    echo "hand-relay: resuming existing document $doc; --words-file/--memo inputs are ignored (fixed sections unchanged)" >&2
  fi
fi

# Resume offset: continue leg numbering after the highest existing
# snap-before-<k>.md so a relaunch never overwrites the start copy
# (snap-before-1.md) and continuation legs get next.tmpl.
base=0
for s in "$D"/snap-before-*.md; do
  [ -e "$s" ] || continue
  n="${s##*snap-before-}"; n="${n%.md}"
  case "$n" in ''|*[!0-9]*) continue ;; esac
  [ "$n" -gt "$base" ] && base="$n"
done
sed_esc() { printf '%s' "$1" | sed 's/[\&|\\]/\\&/g'; }
# The relay line lives as the first line of the 「지금 상태」 head (runner
# rules own it). Read only inside that section: the fixed sections before
# it carry request words/memo text, which may itself contain a line starting
# "relay: leg=" — or even a whole quoted head section — and must never be
# mistaken for the head line. A created document always places the fixed
# sections before the real head, so the LAST head section wins and its
# first relay line is the line; a later ordinary section never resets it.
relay_head_line() {
  awk '/^## 지금 상태/{f=1;line="";seen=0;next} /^## /{f=0} f&&/^relay: leg=/{if(!seen){line=$0;seen=1}} END{print line}' "$doc"
}
stop="cap"; rc=0; i=0; g="$base"; fatal_hist=""
zero_streak=0; stuck_streak=0; prev_open=""
# The template's repository-write allowance is carried only at the
# 실행 stage; audit/review templates must not contradict the runner's
# read-only sandbox with a standing "writes in {ROOT}".
write_root=""; [ "$stage" != "실행" ] || write_root=" and in $ROOT"
extra_args=()
[ -z "$model_arg" ] || extra_args+=(--model "$model_arg")
[ -z "$timeout_arg" ] || extra_args+=(--timeout-seconds "$timeout_arg")
while [ "$i" -lt "$max" ]; do
  i=$((i + 1)); g=$((base + i))
  cp "$doc" "$D/snap-before-$g.md"
  tmpl="$KIT/hand-relay-next.tmpl"
  if [ "$i" -eq 1 ] && [ "$base" -eq 0 ]; then tmpl="$KIT/hand-relay-first.tmpl"; fi
  prompt="$D/raw/prompts/relay-$slug-$g.txt"
  sed -e "s|{I}|$(sed_esc "$g")|g" -e "s|{N}|$(sed_esc "$((base + max))")|g" \
      -e "s|{DOC}|$(sed_esc "$doc")|g" -e "s|{DIR}|$(sed_esc "$D")|g" -e "s|{ROOT}|$(sed_esc "$ROOT")|g" \
      -e "s|{RULES}|$(sed_esc "$rules")|g" -e "s|{STAGE}|$(sed_esc "$stage")|g" \
      -e "s|{WRITE_ROOT}|$(sed_esc "$write_root")|g" \
    "$tmpl" > "$prompt" || { stop="template_failed:leg$g"; rc=1; break; }
  # The sibling runner creates the run dir itself and rejects any
  # existing path (its SKILL.md contract), so hand it a fresh name
  # only: mktemp without -d prints a unique name without creating
  # it. Each leg's artifacts (prompt.md, result.md, status.json)
  # stay for inspection.
  run_dir="$(mktemp -u "$D/runs/leg-$g.XXXXXXXX")" || { stop="failed:leg$g"; rc=1; break; }
  if ! "$NODE_BIN" "$RUNNER" run --workdir "$ROOT" --prompt-file "$prompt" \
      --run-dir "$run_dir" --sandbox "$sandbox" "${extra_args[@]}"; then
    stop="failed:leg$g"; rc=1; break
  fi
  if ! grep -Eq '"state"[[:space:]]*:[[:space:]]*"completed"' "$run_dir/status.json" 2>/dev/null; then
    stop="failed:leg$g"; rc=1; break
  fi
  line="$(relay_head_line || true)"
  if [ -z "$line" ] || [[ "$line" != "relay: leg=$g "* ]]; then
    stop="missing_relay_line:leg$g"; rc=1; break
  fi
  ff="$(printf '%s' "$line" | sed -n 's/.*found_fatal=\([0-9][0-9]*\).*/\1/p')"
  fo="$(printf '%s' "$line" | sed -n 's/.*fatal_open=\([0-9][0-9]*\).*/\1/p')"
  fatal_hist="${fatal_hist:+$fatal_hist,}$g:${ff:-?}/${fo:-?}"
  # Streaks over THIS launch's legs only (i counts this launch; a
  # resume starts both streaks at zero). A breaking leg (i>=2) with
  # found/open both 0 extends the clean streak; anything else —
  # including this launch's first leg, which broke no predecessor —
  # resets it. The stuck streak counts legs leaving the same positive
  # fatal_open; a zero or unparseable count resets it.
  if [ "$i" -ge 2 ] && [ "${ff:-}" = "0" ] && [ "${fo:-}" = "0" ]; then
    zero_streak=$((zero_streak + 1))
  else
    zero_streak=0
  fi
  case "${fo:-}" in
    ''|*[!0-9]*)
      stuck_streak=0; prev_open="" ;;
    *)
      if [ "$fo" -gt 0 ] && [ "$fo" = "$prev_open" ]; then
        stuck_streak=$((stuck_streak + 1))
      elif [ "$fo" -gt 0 ]; then
        stuck_streak=1; prev_open="$fo"
      else
        stuck_streak=0; prev_open=""
      fi ;;
  esac
  # Convergence is counted per THIS launch (i, not the global leg
  # number g): a resumed relay's first leg must not converge its own
  # fresh work before any runner has broken it. It also needs the
  # floor (eff_min, default 5) and two consecutive clean breaking
  # legs (zero_streak>=2) — the current leg's more=no on top of its
  # own found/open 0 (already in the streak) closes it.
  if [ "$zero_streak" -ge 2 ] && [ "$i" -ge "$eff_min" ] && [[ "$line" =~ (^|[[:space:]])more=no([[:space:]]|$) ]]; then
    stop="converged"; break
  fi
  # No net fatal progress for three legs: stop as stuck instead of
  # burning legs to the cap. A reported stop like cap (exit 0); the
  # caller reads the head and routes the remaining fatal.
  if [ "$stuck_streak" -ge 3 ]; then
    stop="stuck"; break
  fi
done

done_line="RELAY_DONE slug=$slug stage=$stage legs_run=$g stop=$stop fatal=$fatal_hist doc=$doc last=\"$(relay_head_line || true)\""
printf '%s\n' "$done_line" | tee "$D/relay-done.txt"
# stdout must keep RELAY_DONE as its last line for the caller seat.
exit "$rc"



