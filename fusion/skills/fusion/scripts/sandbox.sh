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
#   - never a .git, at any depth and in any letter case: hooks, config
#     (core.fsmonitor, core.hooksPath) and a worktree's gitdir pointer all run
#     code the next time anyone runs git there. seat.sh commits a writer's branch
#     itself, outside the sandbox, hooks off;
#   - never agent config (~/.claude, ~/.pi, ...): a hook or extension planted
#     there runs on the agent's next start;
#   - never shared build caches: a poisoned package runs on the next install.
#     Caches are redirected into the private temp dir instead (fusion_sandbox_env);
#   - never credential stores, by link path AND real path (dotfiles symlink
#     them), nor the Keychain through securityd (file rules cannot stop that);
#   - never anything that starts code outside the sandbox: launchd jobs,
#     LaunchServices (`open`), Apple Events (`osascript` driving Terminal);
#   - never a local service by unix socket (ssh-agent, Docker, ...) except DNS;
#   - never the user's terminals (TIOCSTI on a tty injects keystrokes);
#   - nothing from the caller's environment but an allowlist: no tokens, no
#     SSH_AUTH_SOCK, no DOCKER_HOST.
# SBPL applies the LAST matching rule, so the order below is load-bearing.
# Known limits: the network stays open (the agent must reach its model API, and
# SBPL cannot filter by hostname), TCP services on localhost stay reachable
# (tests start servers), and the agent can read its own API key and any file not
# denied below. The Secrets rule in the seat prompt is the guard against
# exfiltrating those.
#
# FUSION_SANDBOX=0 disables the sandbox (seat.sh then drops the shell tool).
# FUSION_SANDBOX_EXTRA_SECRETS=path:path adds paths the writer may not read.

fusion_sandbox_available() {
  [ "${FUSION_SANDBOX:-1}" != 0 ] && [ "$(uname -s)" = Darwin ] \
    && [ -x /usr/bin/sandbox-exec ]
}

# Credential stores and secret-bearing state, relative to $HOME: never readable
# or writable by a writer. That includes pi's real auth.json: a sandboxed pi
# writer runs on a throwaway agent dir holding only the API keys it needs.
FUSION_SANDBOX_SECRETS=(.ssh .aws .gnupg .config/gh .config/gcloud .azure .docker .kube
  .netrc .npmrc .pypirc .git-credentials .config/git/credentials .password-store
  .vault-token .config/op .terraform.d Library/Keychains Library/Cookies
  .codex/auth.json .claude/.credentials.json .claude.json .gemini/oauth_creds.json
  .local/share/opencode/auth.json .pi/agent/auth.json
  .zsh_history .bash_history .local/share/fish/fish_history .config/fish/fish_variables
  "Library/Application Support/Google/Chrome" "Library/Application Support/Firefox"
  "Library/Application Support/BraveSoftware" "Library/Application Support/Arc"
  "Library/Application Support/Microsoft Edge")

# The same stores where an env var relocates them, plus FUSION_SANDBOX_EXTRA_SECRETS.
fusion_sandbox_secret_paths() { # -> absolute paths, one per line
  local p xdg_c=${XDG_CONFIG_HOME:-$HOME/.config} xdg_d=${XDG_DATA_HOME:-$HOME/.local/share}
  for p in "${FUSION_SANDBOX_SECRETS[@]}"; do printf '%s\n' "$HOME/$p"; done
  printf '%s\n' "${CODEX_HOME:-$HOME/.codex}/auth.json" \
    "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" \
    "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/auth.json" \
    "$xdg_d/opencode/auth.json" "$xdg_c/gh" "$xdg_c/gcloud" "$xdg_c/op" "$xdg_c/git/credentials"
  for p in "${GH_CONFIG_DIR:-}" "${CLOUDSDK_CONFIG:-}" "${GNUPGHOME:-}" "${DOCKER_CONFIG:-}" \
           "${AWS_SHARED_CREDENTIALS_FILE:-}" "${AWS_CONFIG_FILE:-}" "${PASSWORD_STORE_DIR:-}" \
           "${NETRC:-}" "${GOOGLE_APPLICATION_CREDENTIALS:-}" "${NPM_CONFIG_USERCONFIG:-}"; do
    [ -n "$p" ] && printf '%s\n' "$p"
  done
  local IFS=:
  for p in ${KUBECONFIG:-} ${FUSION_SANDBOX_EXTRA_SECRETS:-}; do [ -n "$p" ] && printf '%s\n' "$p"; done
}

# SBPL string literal: escape backslashes, then double quotes.
_fusion_sb_q() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

# A path as a regex prefix: every regex metacharacter escaped.
_fusion_sb_re() { printf '%s' "$1" | sed 's/[][\.*^$?+(){}|]/\\&/g'; }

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
    *[\"$'\n']*) echo "sandbox: refusing a path with a quote or newline: $dir" >&2; return 1 ;;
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
  printf '  (literal "/dev/null") (regex #"^/dev/fd/"))\n'
  # git metadata anywhere in the writable dir, any case (APFS is case-
  # insensitive, so .GIT is .git): a dir in a main checkout or a nested repo, a
  # gitdir pointer file in a linked worktree. All are code-execution vectors.
  printf '(deny file-write* (regex #"^%s/(.*/)?[.][gG][iI][tT](/|$)"))\n' "$(_fusion_sb_re "$dir")"
  while IFS= read -r p; do secrets+=("$p"); done < <(fusion_sandbox_secret_paths)
  printf '(deny file-read* file-write*\n'
  _fusion_sb_paths "${secrets[@]}"
  printf ')\n'
  cat <<'SBPL'
(deny file-read* file-write* file-ioctl (literal "/dev/tty") (regex #"^/dev/ttys[0-9]+$"))
(deny job-creation)
(deny lsopen)
(deny appleevent-send)
(deny process-exec (literal "/usr/bin/open") (literal "/bin/launchctl")
  (literal "/usr/bin/osascript") (literal "/usr/bin/osacompile") (literal "/usr/bin/shortcuts")
  (literal "/usr/bin/automator") (literal "/usr/bin/security"))
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd")
  (global-name "com.apple.coreservices.launchservicesd") (global-name-prefix "com.apple.lsd.")
  (global-name "com.apple.pasteboard.1"))
(deny network-outbound (remote unix-socket))
(allow network-outbound (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))
SBPL
}

# Variables a writer inherits; everything else is dropped (env -i). The two API
# keys are the only credentials pi reads from the environment.
FUSION_SANDBOX_PASSENV=(PATH HOME USER LOGNAME SHELL LANG TERM TZ COLORTERM NO_COLOR
  HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY http_proxy https_proxy no_proxy all_proxy
  NODE_EXTRA_CA_CERTS SSL_CERT_FILE SSL_CERT_DIR OPENCODE_API_KEY OPENROUTER_API_KEY)

# The whole environment of a writer, for `env -i`: the allowlist above (and
# LC_*), with temp files and build caches moved into its private temp dir, so
# it never writes (or poisons) a shared cache.
fusion_sandbox_env() { # <private-tmp> -> NAME=value words on stdout, one per line
  local t=$1 v
  for v in "${FUSION_SANDBOX_PASSENV[@]}" $(compgen -e | grep '^LC_'); do
    [ -n "${!v+x}" ] && printf '%s=%s\n' "$v" "${!v}"
  done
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
      ( cd "$dir" && env -i "${env_words[@]}" /usr/bin/sandbox-exec -p "$profile" "$@" )
      rc=$?
      fusion_sandbox_cleanup "$t"
      exit $rc ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
fi
