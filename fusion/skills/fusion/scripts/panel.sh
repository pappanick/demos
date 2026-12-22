#!/usr/bin/env bash
# Run a Fusion panel in parallel and print a roll-call summary.
#
# Usage:
#   panel.sh <run-dir> <plan|review|write> [seats...] [-- pass-through...]
#   panel.sh .fusion/runs/20260101-120000 review                 the default panel
#   panel.sh .fusion/runs/20260101-120000 review +deepseek       default plus a seat
#   panel.sh .fusion/runs/20260101-120000 review full            every seat
#   panel.sh .fusion/runs/20260101-120000 review kimi glm codex  exactly these
#   panel.sh <run-dir> plan -- --timeout 600
#   panel.sh --check [seats...]   preflight only: spends no tokens, exits 1 on any FAIL
#
# Default seats: agy codex; `full` adds kimi glm qwen mimo deepseek. Both add claude
# outside Claude Code (inside it, the judge seats Opus as a subagent). FUSION_SEATS
# overrides the default and takes the same words.
# Quorum: FUSION_QUORUM, default 3. Prints DEGRADED when fewer seats return blocks;
# inside Claude Code the Opus subagent, which this script cannot see, is counted as
# pending.
#
# The judge must still read every results/<seat>.md itself. This script never
# summarizes a block and never writes LEDGER.md.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_seats="agy codex"
full_seats="kimi glm qwen mimo deepseek agy codex"
if [ "${CLAUDECODE:-}" != 1 ]; then
  default_seats="$default_seats claude"
  full_seats="$full_seats claude"
fi

# Seat words -> `seats`: `default` and `full` name a panel, `+seat` adds to the default
# (or to whatever else is named), a bare seat is taken as is. Duplicates collapse.
seats=()
expand_seats() { # [words...]
  local w s list="" named=0 words=()
  [ $# -eq 0 ] && read -r -a words <<<"${FUSION_SEATS:-default}" && set -- "${words[@]}"
  for w in "$@"; do case $w in +full) ;; +*) ;; *) named=1 ;; esac; done
  for w in "$@"; do [ "$w" = +full ] && named=1; done
  [ $named = 0 ] && set -- default "$@"
  for w in "$@"; do
    case ${w#+} in
      default) list="$list $default_seats" ;;
      full) list="$list $full_seats" ;;
      *) list="$list ${w#+}" ;;
    esac
  done
  seats=()
  for s in $list; do
    case " ${seats[*]:-} " in *" $s "*) ;; *) seats+=("$s") ;; esac
  done
}

# ---------- --check: zero-token preflight ----------
# Answers "would this panel run?" without spending a token: every CLI present
# and logged in, every pinned or resolved model offered where its seat looks for
# it, and the guards that keep seats read-only in place. FAIL means the seat
# would be skipped; WARN means it runs with less than it should.
preflight() { # [seats...]
  local s n_fail=0 n_warn=0
  expand_seats "$@"
  line() { printf '  %-9s %-5s %s\n' "$1" "$2" "$3"
           case $2 in FAIL) n_fail=$((n_fail + 1)) ;; WARN) n_warn=$((n_warn + 1)) ;; esac; }
  have() { command -v "$1" >/dev/null 2>&1; }

  printf 'FUSION PREFLIGHT (no tokens spent)\n'
  for t in jq curl timeout git; do have "$t" || line host FAIL "$t not on PATH: seat.sh needs it"; done
  if [ -x /usr/bin/sandbox-exec ]; then line host ok "sandbox-exec: pi writers keep a shell, inside the sandbox"
  else line host WARN "no sandbox-exec: pi writers run without a shell tool"; fi
  case $(git config --global safe.bareRepository 2>/dev/null) in
    explicit) line host ok "safe.bareRepository=explicit: a planted bare repository cannot run on discovery" ;;
    *) line host WARN "safe.bareRepository is not explicit: git config --global safe.bareRepository explicit" ;;
  esac

  # The OpenCode Go public list, once, for every pi seat.
  local go_list="" seat_rows
  go_list=$(curl -fsS --max-time 10 https://opencode.ai/inference/go/v1/models 2>/dev/null \
    | jq -r '.data[]?.id // empty' 2>/dev/null)
  seat_rows=$(sed -nE "s/^ *([a-z]+)\) +go_id=([^;]+); +vendor=([^;]+); +pat='([^']*)' ;;\$/\1 \2 \3 \4/p" \
    "$here/seat.sh")

  # pi's logins, once for all five pi seats.
  local go_ready=0 or_ready=0 pi_seats=0
  for s in "${seats[@]}"; do case $s in kimi|glm|qwen|mimo|deepseek) pi_seats=1 ;; esac; done
  if [ $pi_seats = 1 ] && have pi; then
    [ "$(pi auth check --provider opencode-go --no-refresh 2>/dev/null)" = ready ] && go_ready=1
    [ "$(pi auth check --provider openrouter --no-refresh 2>/dev/null)" = ready ] && or_ready=1
    if [ $go_ready = 0 ] && [ $or_ready = 0 ]; then
      line pi FAIL "no opencode-go or openrouter login: pi auth login opencode-go --api-key"
    elif [ $go_ready = 0 ]; then line pi WARN "no OpenCode Go login: every pi seat runs on OpenRouter"
    elif [ $or_ready = 0 ]; then line pi WARN "no OpenRouter fallback: pi auth login openrouter --api-key"
    else line pi ok "OpenCode Go, with OpenRouter as fallback"; fi
  fi

  for s in "${seats[@]}"; do
    case $s in
      kimi|glm|qwen|mimo|deepseek)
        local row go vendor pat latest
        row=$(printf '%s\n' "$seat_rows" | awk -v s="$s" '$1 == s')
        read -r _ go vendor pat <<<"$row"
        have pi || { line "$s" FAIL "pi not on PATH"; continue; }
        latest=$(printf '%s\n' "$go_list" | grep -E "$pat" | sort -V | tail -1)
        if [ -z "$go_list" ]; then line "$s" WARN "OpenCode Go model list unreachable: runs on the pinned $go"
        elif [ -n "$latest" ] && [ "$latest" != "$go" ]; then line "$s" ok "resolves to $latest (pinned $go)"; go=$latest
        elif [ -n "$latest" ]; then line "$s" ok "opencode-go/$go"
        else line "$s" WARN "OpenCode Go no longer lists $go: only OpenRouter can serve it"; fi
        if [ $go_ready = 0 ] && [ $or_ready = 0 ]; then
          line "$s" FAIL "no pi login (see pi above)"
        elif [ $or_ready = 1 ] && ! timeout 30 pi --list-models "$go" 2>/dev/null \
               | awk -v m="$vendor/$go" '$1 == "openrouter" && $2 == m' | grep -q .; then
          line "$s" WARN "pi's catalog lacks openrouter/$vendor/$go: pi update --models"
        fi ;;
      agy)
        have agy || { line agy FAIL "agy not on PATH"; continue; }
        local neon
        neon=$(timeout 30 agy models 2>/dev/null | awk -F'\t' '{print $1}' \
          | grep -E '^gemini-[0-9]+([.-][0-9]+)*-neon-high$' | sort -V | tail -1)
        if [ -n "$neon" ]; then line agy ok "$neon"
        else line agy FAIL "agy models lists no gemini-*-neon-high: not logged in, or the tier moved"; fi
        local f allow
        for f in "$HOME/.gemini/antigravity-cli/settings.json"; do
          [ -f "$f" ] || continue
          allow=$(jq -r '.permissions.allow // [] | length' "$f" 2>/dev/null)
          [ "${allow:-0}" = 0 ] \
            || line agy WARN "$f has permissions.allow rules: headless agy may write in plan/review"
        done ;;
      codex)
        have codex || { line codex FAIL "codex not on PATH"; continue; }
        codex login status >/dev/null 2>&1 || { line codex FAIL "codex is not logged in: codex login"; continue; }
        local astra
        astra=$(jq -r '.models[]?.slug // empty' "${CODEX_HOME:-$HOME/.codex}/models_cache.json" 2>/dev/null \
          | grep -E '^gpt-[0-9.]+-astra$' | sort -V | tail -1)
        if [ -n "$astra" ]; then line codex ok "$astra"
        else line codex WARN "no gpt-*-astra in codex's model cache: runs on the pinned default"; fi ;;
      claude)
        have claude || { line claude FAIL "claude not on PATH"; continue; }
        if [ "$(claude auth status --json 2>/dev/null | jq -r '.loggedIn // false' 2>/dev/null)" = true ]; then
          line claude ok "logged in; the opus alias (latest Opus)"
        else line claude FAIL "claude is not logged in: claude auth login"; fi
        [ "${CLAUDECODE:-}" = 1 ] \
          && line claude WARN "inside Claude Code: the judge seats Opus as its subagent; this seat duplicates it" ;;
      *) line "$s" FAIL "unknown seat" ;;
    esac
  done
  printf 'PREFLIGHT: %s seat(s), %s FAIL, %s WARN\n' "${#seats[@]}" "$n_fail" "$n_warn"
  [ "$n_fail" -eq 0 ]
}

if [ "${1:-}" = --check ]; then shift; preflight "$@"; exit; fi

run_dir=${1:?usage: panel.sh <run-dir> <plan|review|write> [seats...] | panel.sh --check [seats...]}
mode=${2:?missing mode}
shift 2

words=()
while [ $# -gt 0 ]; do
  case $1 in
    --) shift; break ;;
    -*) echo "panel.sh: unknown option $1" >&2; exit 2 ;;
    *) words+=("$1"); shift ;;
  esac
done
if [ ${#words[@]} -eq 0 ]; then expand_seats; else expand_seats "${words[@]}"; fi
extra=("$@")

run_dir=$(cd "$run_dir" && pwd)
mkdir -p "$run_dir/results"
rm -f "$run_dir/results/status.tsv"

for s in "${seats[@]}"; do
  "$here/seat.sh" "$run_dir" "$s" "$mode" "${extra[@]}" &
done
wait

quorum=${FUSION_QUORUM:-3}
returned=0; total=0; rows=()
while IFS=$'\t' read -r ts seat m status provider model secs bytes; do
  total=$((total + 1))
  [ "$status" = "returned" ] && returned=$((returned + 1))
  rows+=("$(printf '%-9s %-22s %-34s %5ss  %s' "$seat" "$status" "${provider:-—}/${model:-—}" "$secs" "results/$seat.md")")
done <"$run_dir/results/status.tsv"

printf 'PANEL ROLL-CALL (%s, %s)\n' "$mode" "$(basename "$run_dir")"
for r in "${rows[@]}"; do printf '  %s\n' "$r"; done
# Inside Claude Code the judge runs Opus as a subagent, so its block is not in
# status.tsv: count it as pending rather than calling a healthy default panel degraded.
pending=0
[ "${CLAUDECODE:-}" = 1 ] && case " ${seats[*]} " in *" claude "*) ;; *) pending=1 ;; esac
printf 'QUORUM: %s/%s returned (threshold %s)' "$returned" "$total" "$quorum"
[ $pending = 1 ] && printf ', plus the Opus subagent if it returns'
printf '\n'
if [ "$returned" -lt "$quorum" ] && [ $((returned + pending)) -ge "$quorum" ]; then
  printf 'VERDICT: PENDING OPUS — a real panel only if fusion-opus-panelist returns its block; DEGRADED if not.\n'
elif [ "$returned" -lt "$quorum" ]; then
  printf 'VERDICT: DEGRADED — fewer than %s independently prompted panelists returned blocks.\n' "$quorum"
  printf 'CONVERGENCE: fallback path only; the convergence test cannot pass on a degraded panel.\n'
else
  printf 'VERDICT: real panel. Run the CONVERGENCE TEST over the blocks yourself.\n'
fi
