#!/usr/bin/env bash
# Run one Fusion panelist seat and record its block, stderr, and provider attribution.
#
# Usage:
#   seat.sh <run-dir> <seat> <plan|review|write> [options]
#
# Seats: kimi glm qwen mimo deepseek agy codex
# Options:
#   --cwd DIR        run the seat in DIR (writer worktrees). Default: $PWD
#   --paste FILE     append FILE verbatim to the seat prompt (rebuttal rounds). Repeatable.
#   --round K        rebuttal round number (writes prompts/<seat>.r<K>.md and results/round-0K/<seat>.md)
#   --prompt FILE    use FILE as the whole prompt instead of _shared.md + PROMPT.md
#   --timeout SECS   wall-clock cap (default 300)
#   --tag NAME       status/result label (default: seat name; use for duplicates like agy2)
#
# Env overrides: FUSION_AGY_MODEL, FUSION_CODEX_MODEL, FUSION_TIMEOUT,
#   FUSION_RESOLVE_LATEST=0 (skip latest-model lookup; use the pinned defaults below)
#
# Model resolution: every opencode and codex seat runs on the NEWEST model in its
# family and tier, looked up at call time (the OpenCode Go model list, `agy models`,
# the Codex CLI's models_cache.json). The IDs below are pinned defaults used when the lookup
# fails. Tier never changes (a -max seat never resolves to -flash). No seat runs on
# a free tier.
#
# Output (under <run-dir>): prompts/<seat>.md, results/<seat>.md, results/<seat>.err,
# results/<seat>.jsonl (pi seats), results/status.tsv (append-only).
# Exit 0 always; read results/status.tsv for the verdict.
set -uo pipefail

run_dir=${1:?usage: seat.sh <run-dir> <seat> <plan|review|write> [options]}
seat=${2:?missing seat}
mode=${3:?missing mode (plan|review|write)}
shift 3

cwd=$PWD
round=""
prompt_file=""
tag=$seat
timeout_s=${FUSION_TIMEOUT:-}
pastes=()

while [ $# -gt 0 ]; do
  case $1 in
    --cwd) cwd=$2; shift 2 ;;
    --paste) pastes+=("$2"); shift 2 ;;
    --round) round=$2; shift 2 ;;
    --prompt) prompt_file=$2; shift 2 ;;
    --timeout) timeout_s=$2; shift 2 ;;
    --tag) tag=$2; shift 2 ;;
    *) echo "seat.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

# Per-seat default caps: codex is the slowest seat (observed ~190s on a trivial prompt).
if [ -z "$timeout_s" ]; then
  case $seat in codex) timeout_s=600 ;; *) timeout_s=300 ;; esac
fi

run_dir=$(cd "$run_dir" && pwd)
mkdir -p "$run_dir/prompts" "$run_dir/results"
out_dir=$run_dir/results
[ -n "$round" ] && out_dir=$run_dir/results/round-0$round
mkdir -p "$out_dir"

suffix=""
[ -n "$round" ] && suffix=".r$round"
prompt_path=$run_dir/prompts/$tag$suffix.md
block_path=$out_dir/$tag.md
err_path=$out_dir/$tag.err
jsonl_path=$out_dir/$tag.jsonl
: >"$block_path"; : >"$err_path"

# ---------- compose the seat prompt ----------
if [ -n "$prompt_file" ]; then
  cp "$prompt_file" "$prompt_path"
else
  : >"$prompt_path"
  [ -f "$run_dir/prompts/_shared.md" ] && cat "$run_dir/prompts/_shared.md" >>"$prompt_path"
  cat "$run_dir/PROMPT.md" >>"$prompt_path"
  for p in "${pastes[@]:-}"; do
    [ -n "$p" ] || continue
    printf '\n\n===== %s =====\n' "$(basename "$p")" >>"$prompt_path"
    cat "$p" >>"$prompt_path"
  done
fi

stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
start=$(date +%s)
status=""; provider=""; model=""

record() { # status provider model block_bytes
  local secs=$(( $(date +%s) - start ))
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(stamp)" "$tag" "$mode" "$1" "${2:--}" "${3:--}" "$secs" "${4:--}" >>"$run_dir/results/status.tsv"
  printf 'SEAT: %s\nSTATUS: %s\nPROVIDER: %s\nMODEL: %s\nSECONDS: %s\nBLOCK: %s\n' \
    "$tag" "$1" "${2:--}" "${3:--}" "$secs" "${block_path#$run_dir/}"
}

have_block() { grep -q '^PANELIST:' "$block_path" 2>/dev/null; }

# ---------- latest-model lookup ----------
GO_MODELS_URL=https://opencode.ai/inference/go/v1/models
latest_id() { # <models-url> <id-regex> -> newest matching id on stdout, or nothing
  [ "${FUSION_RESOLVE_LATEST:-1}" = 0 ] && return 0
  curl -fsS --max-time 10 "$1" 2>/dev/null | jq -r '.data[]?.id // empty' 2>/dev/null \
    | grep -E "$2" | sort -V | tail -1
}

# ---------- opencode seats, run through pi ----------
# Chain per seat: OpenCode Go (resolved latest) → OpenCode Go (pinned, if
# different) → OpenRouter (same model). Pinned defaults are the IDs below.
go_id=""; vendor=""; pat=""
case $seat in
  kimi)     go_id=kimi-k3.1-pro;       vendor=moonshotai; pat='^kimi-k[0-9.]+-pro$' ;;
  glm)      go_id=glm-5.3;             vendor=z-ai;       pat='^glm-[0-9.]+$' ;;
  qwen)     go_id=qwen4-max;           vendor=qwen;       pat='^qwen[0-9.]+-max$' ;;
  mimo)     go_id=mimo-v2.6-pro;       vendor=xiaomi;     pat='^mimo-v[0-9.]+-pro$' ;;
  deepseek) go_id=deepseek-v4.1-flash; vendor=deepseek;   pat='^deepseek-v[0-9.]+-flash$' ;;
esac

run_pi() { # model out_marker
  local m=$1
  local ro=()
  [ "$mode" != "write" ] && ro=(--tools read,grep,find,ls)
  ( cd "$cwd" && timeout "$timeout_s" pi --mode json -p --no-session \
      --model "$m" "${ro[@]}" \
      --append-system-prompt "You are one panelist in a Fusion panel. Return exactly one FUSION RESULT BLOCK in the format the prompt requires; never act as the judge." \
      "$(cat "$prompt_path")" ) >"$jsonl_path" 2>>"$err_path"
}

pi_provider() { jq -r 'select(.type=="message_end" and .message.role=="assistant") | .message.provider // empty' "$jsonl_path" 2>/dev/null | tail -1; }
pi_model()    { jq -r 'select(.type=="message_end" and .message.role=="assistant") | .message.model // empty' "$jsonl_path" 2>/dev/null | tail -1; }
pi_text()     { jq -rs '[.[] | select(.type=="message_end" and .message.role=="assistant") | .message.content[]? | select(.type=="text") | .text] | last // ""' "$jsonl_path" 2>/dev/null; }

if [ -n "$go_id" ]; then
  pinned_go=$go_id
  r=$(latest_id "$GO_MODELS_URL" "$pat"); [ -n "$r" ] && go_id=$r

  attempts=("opencode-go/$go_id")
  [ "$go_id" != "$pinned_go" ] && attempts+=("opencode-go/$pinned_go")
  attempts+=("openrouter/$vendor/$go_id")

  rc=1; n=0
  for m in "${attempts[@]}"; do
    if [ $n -gt 0 ]; then
      # keep each failed attempt's stderr auditable before retrying
      cp "$err_path" "$run_dir/results/$tag.try$n.err" 2>/dev/null
      : >"$err_path"
    fi
    run_pi "$m"
    rc=$?
    provider=$(pi_provider); model=$(pi_model); pi_text >"$block_path"
    n=$((n + 1))
    # Done on a block; a timeout is a skip, never a fallback trigger.
    { have_block || [ $rc -eq 124 ]; } && break
  done
  # The opencode-go-fallback extension can reroute internally on a Go limit too,
  # so attribute by the provider that actually answered, not by what we asked for.
  if have_block && { [ $n -gt 1 ] || [ "$provider" = "openrouter" ]; }; then
    provider="${provider:-?}(fallback)"
  fi

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif have_block; then status="returned"
  elif [ $rc -ne 0 ]; then status="SKIPPED (exit $rc)"
  else status="SKIPPED (no block)"; fi
  record "$status" "$provider" "$model" "$(wc -c <"$block_path")"
  [ "$status" = "returned" ] && exit 0 || exit 1
fi

# ---------- agy (Antigravity / Gemini) ----------
if [ "$seat" = "agy" ]; then
  agy_pinned="Gemini 4 Neon (High)"
  agy_model=${FUSION_AGY_MODEL:-}
  if [ -z "$agy_model" ] && [ "${FUSION_RESOLVE_LATEST:-1}" != 0 ]; then
    # newest Neon at High effort; `agy models` prints "<slug>\t<display name>"
    agy_model=$(timeout 30 agy models 2>/dev/null | awk -F'\t' '{print $2}' \
      | grep -E '^Gemini [0-9.]+ Neon \(High\)$' | sort -V | tail -1)
  fi
  agy_model=${agy_model:-$agy_pinned}
  # Read-only modes. agy has no hard read-only mode, and `--mode plan` is no
  # substitute: under --disable-slash-commands agy ignores it ("has no effect"),
  # and without that flag headless agy writes an implementation plan and asks for
  # approval instead of answering. The guards that actually hold:
  #   1. headless agy cannot prompt, so it auto-denies every write/edit tool
  #      (unless a settings.json permissions.allow rule grants one — never add one);
  #   2. --sandbox confines terminal commands;
  #   3. it runs in an empty scratch dir outside the checkout, so no relative
  #      path reaches the user's tree;
  #   4. the prompt is self-contained and forbids tools.
  if [ "$mode" != "write" ]; then
    { printf 'Everything you need is inlined below. Do NOT use any tools: no shell commands, no file reads, no web fetches. Answer from the packet only; where you cannot verify a claim without a tool, say so.\n\n'
      cat "$prompt_path"; } >"$prompt_path.tmp" && mv "$prompt_path.tmp" "$prompt_path"
    agy_cwd=$(mktemp -d "${TMPDIR:-/tmp}/fusion-agy.XXXXXX")
    ( cd "$agy_cwd" && timeout "$timeout_s" agy -p "$(cat "$prompt_path")" \
        --model "$agy_model" --sandbox --disable-slash-commands < /dev/null ) \
        >"$block_path" 2>>"$err_path"
    rc=$?
    # rmdir only succeeds on an empty dir: anything agy wrote stays for the judge.
    rmdir "$agy_cwd" 2>/dev/null \
      || printf 'fusion: agy wrote files in its scratch dir %s\n' "$agy_cwd" >>"$err_path"
  else
    ( cd "$cwd" && timeout "$timeout_s" agy -p "$(cat "$prompt_path")" \
        --model "$agy_model" --mode accept-edits --sandbox --disable-slash-commands < /dev/null ) \
        >"$block_path" 2>>"$err_path"
    rc=$?
  fi
  provider="antigravity"; model=$agy_model

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif have_block; then status="returned"
  elif [ $rc -ne 0 ]; then status="SKIPPED (exit $rc)"
  elif grep -qi 'no output produced' "$err_path" "$block_path"; then status="SKIPPED (no tool access)"
  else status="SKIPPED (no block)"; fi
  record "$status" "$provider" "$model" "$(wc -c <"$block_path")"
  [ "$status" = "returned" ] && exit 0 || exit 1
fi

# ---------- codex (ChatGPT subscription) ----------
if [ "$seat" = "codex" ]; then
  codex_pinned=gpt-6.2-astra
  codex_model=${FUSION_CODEX_MODEL:-}
  if [ -z "$codex_model" ] && [ "${FUSION_RESOLVE_LATEST:-1}" != 0 ]; then
    codex_model=$(jq -r '.models[]?.slug // empty' "${CODEX_HOME:-$HOME/.codex}/models_cache.json" 2>/dev/null \
      | grep -E '^gpt-[0-9.]+-astra$' | sort -V | tail -1)
  fi
  codex_model=${codex_model:-$codex_pinned}
  sandbox=read-only
  [ "$mode" = "write" ] && sandbox=workspace-write
  run_codex() {
    ( cd "$cwd" && timeout "$timeout_s" codex exec -m "$1" -s "$sandbox" \
        --skip-git-repo-check --ephemeral - < "$prompt_path" ) >"$block_path" 2>>"$err_path"
  }
  run_codex "$codex_model"
  rc=$?
  if [ $rc -ne 0 ] && [ $rc -ne 124 ] && ! have_block && [ "$codex_model" != "$codex_pinned" ] \
     && [ -z "${FUSION_CODEX_MODEL:-}" ]; then
    # resolved model rejected for this login: one retry on the pinned default
    cp "$err_path" "$run_dir/results/$tag.try1.err" 2>/dev/null
    : >"$err_path"
    codex_model=$codex_pinned
    run_codex "$codex_model"
    rc=$?
  fi
  provider="codex"; model=$codex_model

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif have_block; then status="returned"
  elif [ $rc -ne 0 ]; then status="SKIPPED (exit $rc)"
  else status="SKIPPED (no block)"; fi
  record "$status" "$provider" "$model" "$(wc -c <"$block_path")"
  [ "$status" = "returned" ] && exit 0 || exit 1
fi

echo "seat.sh: unknown seat '$seat' (use kimi|glm|qwen|mimo|deepseek|agy|codex)" >&2
exit 2
