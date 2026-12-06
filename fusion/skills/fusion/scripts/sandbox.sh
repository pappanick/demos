#!/usr/bin/env bash
# Confine a Fusion WRITER seat to its worktree with macOS sandbox-exec.
#
# Sourced by seat.sh. Also runnable on its own, to inspect or test the policy
# without spending a model call:
#   sandbox.sh available                 exit 0 if a writer can be sandboxed here
#   sandbox.sh profile <dir> [<tmp>]     print the SBPL profile for a writer in <dir>
#   sandbox.sh run <dir> -- cmd...       run cmd confined to <dir> (fresh temp dir)
#
# Threat model: the writer is an agent with a shell. It must not be able to make
# anything run LATER, OUTSIDE the sandbox, and it must not read credentials.
# So it may write exactly two places — its worktree and a private temp dir — and:
#   - never <dir>/.git: hooks, config (core.fsmonitor, core.hooksPath) and a
#     worktree's gitdir pointer all execute code the next time anyone runs git.
#     seat.sh commits a writer's branch itself, outside the sandbox, hooks off;
#   - never agent config (~/.claude, ~/.pi, ...): a hook or extension planted
#     there runs on the agent's next start;
#   - never shared build caches: a poisoned package runs on the next install.
#     Caches are redirected into the private temp dir instead (fusion_sandbox_env);
#   - never credential stores, by link path AND real path (dotfiles symlink
#     them), nor the Keychain through securityd (file rules cannot stop that).
# SBPL applies the LAST matching rule, so the order below is load-bearing.
# Known limit: the network stays open (the agent must reach its model API, and
# SBPL cannot filter by hostname), and the agent can read its own API key. The
# Secrets rule in the seat prompt is the guard against exfiltrating either.
#
# FUSION_SANDBOX=0 disables the sandbox (seat.sh then drops the shell tool).

fusion_sandbox_available() {
  [ "${FUSION_SANDBOX:-1}" != 0 ] && [ "$(uname -s)" = Darwin ] \
    && command -v sandbox-exec >/dev/null 2>&1
}

# Credential stores, relative to $HOME: never readable or writable by a writer.
# That includes pi's real auth.json: a sandboxed pi writer runs on a throwaway
# agent dir holding only the API keys it needs (seat.sh).
FUSION_SANDBOX_SECRETS=(.ssh .aws .gnupg .config/gh .config/gcloud .azure .docker .kube
  .netrc .npmrc .pypirc .git-credentials .config/git/credentials .password-store
  .vault-token .config/op .terraform.d Library/Keychains
  .codex/auth.json .claude/.credentials.json .gemini/oauth_creds.json
  .local/share/opencode/auth.json .pi/agent/auth.json)

# SBPL string literal: escape backslashes, then double quotes.
_fusion_sb_q() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

# Print `(subpath "<path>")` for a path and, if it resolves elsewhere, its target.
_fusion_sb_paths() { # <path>...
  local p real
  for p in "$@"; do
    printf '  (subpath %s)\n' "$(_fusion_sb_q "$p")"
    real=$(cd "$p" 2>/dev/null && pwd -P) \
      || real=$( [ -e "$p" ] && cd "$(dirname "$p")" && printf '%s/%s' "$(pwd -P)" "$(basename "$p")")
    if [ -n "$real" ] && [ "$real" != "$p" ]; then
      printf '  (subpath %s)\n' "$(_fusion_sb_q "$real")"
    fi
  done
}

fusion_sandbox_profile() { # <dir> [<private-tmp>] -> SBPL on stdout; nonzero if unsafe
  local dir tmp home p secrets=()
  dir=$(cd "$1" 2>/dev/null && pwd -P) || { echo "sandbox: no such dir: $1" >&2; return 1; }
  home=$(cd "$HOME" && pwd -P)
  case $dir in
    / | "$home") echo "sandbox: refusing to make $dir writable (use a worktree)" >&2; return 1 ;;
  esac
  case $home/ in
    "$dir"/*) echo "sandbox: refusing $dir: it contains \$HOME" >&2; return 1 ;;
  esac
  if [ -n "${2:-}" ]; then
    tmp=$(cd "$2" 2>/dev/null && pwd -P) || { echo "sandbox: no such dir: $2" >&2; return 1; }
  fi

  printf '(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n'
  printf '  (subpath %s)\n' "$(_fusion_sb_q "$dir")"
  [ -n "${tmp:-}" ] && printf '  (subpath %s)\n' "$(_fusion_sb_q "$tmp")"
  printf '  (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/") (regex #"^/dev/ttys"))\n'
  # git metadata inside the writable dir: a dir in a main checkout, a gitdir
  # pointer file in a linked worktree. Both are code-execution vectors.
  printf '(deny file-write* (literal %s) (subpath %s))\n' \
    "$(_fusion_sb_q "$dir/.git")" "$(_fusion_sb_q "$dir/.git")"
  for p in "${FUSION_SANDBOX_SECRETS[@]}"; do secrets+=("$home/$p"); done
  printf '(deny file-read* file-write*\n'
  _fusion_sb_paths "${secrets[@]}"
  printf ')\n(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd"))\n'
}

# Env assignments that move a writer's temp files and build caches into its
# private temp dir, so it never writes (or poisons) a shared cache.
fusion_sandbox_env() { # <private-tmp> -> NAME=value words on stdout, one per line
  local t=$1
  printf '%s\n' "TMPDIR=$t/" "XDG_CACHE_HOME=$t/cache" "npm_config_cache=$t/cache/npm" \
    "BUN_INSTALL_CACHE_DIR=$t/cache/bun" "UV_CACHE_DIR=$t/cache/uv" \
    "PIP_CACHE_DIR=$t/cache/pip" "GOCACHE=$t/cache/go-build" "GOMODCACHE=$t/cache/go-mod" \
    "CARGO_HOME=$t/cache/cargo" "GRADLE_USER_HOME=$t/cache/gradle"
}

# Remove a private temp dir made by `mktemp -d "$TMPDIR/fusion-seat.XXXXXX"`,
# and nothing else.
fusion_sandbox_cleanup() { # <private-tmp>
  case ${1##*/} in fusion-seat.??????) [ -d "$1" ] && rm -rf -- "$1" ;; esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  case ${1:-} in
    available) fusion_sandbox_available ;;
    profile)   fusion_sandbox_profile "${2:?usage: sandbox.sh profile <dir> [<tmp>]}" "${3:-}" ;;
    run)
      dir=${2:?usage: sandbox.sh run <dir> -- cmd...}; shift 2
      [ "${1:-}" = -- ] && shift
      fusion_sandbox_available || { echo "sandbox: unavailable on this host" >&2; exit 2; }
      t=$(mktemp -d "${TMPDIR:-/tmp}/fusion-seat.XXXXXX") || exit 2
      profile=$(fusion_sandbox_profile "$dir" "$t") || { fusion_sandbox_cleanup "$t"; exit 2; }
      env_words=(); while IFS= read -r w; do env_words+=("$w"); done < <(fusion_sandbox_env "$t")
      ( cd "$dir" && env "${env_words[@]}" sandbox-exec -p "$profile" "$@" )
      rc=$?
      fusion_sandbox_cleanup "$t"
      exit $rc ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
fi
