#!/usr/bin/env bash
# Run one Fusion panelist seat and record its block, stderr, and provider attribution.
#
# Usage:
#   seat.sh <run-dir> <seat> <plan|review|write> [options]
#
# Seats: kimi glm qwen mimo deepseek agy codex claude
# Options:
#   --cwd DIR        run the seat in DIR (writer worktrees). Default: $PWD
#   --paste FILE     append FILE verbatim to the seat prompt (rebuttal rounds). Repeatable.
#   --round K        rebuttal round number (writes prompts/<seat>.r<K>.md and results/round-0K/<seat>.md)
#   --prompt FILE    use FILE as the whole prompt instead of _shared.md + PROMPT.md
#   --timeout SECS   wall-clock cap (default 300)
#   --tag NAME       status/result label (default: seat name; use for duplicates like agy2)
#
# Env overrides: FUSION_AGY_MODEL, FUSION_CODEX_MODEL, FUSION_CLAUDE_MODEL, FUSION_TIMEOUT,
#   FUSION_RESOLVE_LATEST=0 (skip latest-model lookup; use the pinned defaults below)
#
# Model resolution: every opencode and codex seat runs on the NEWEST model in its
# family and tier, looked up at call time (the OpenCode Go model list, `agy models`,
# the Codex CLI's models_cache.json). The IDs below are pinned defaults used when the lookup
# fails. Tier never changes (a -max seat never resolves to -flash). No seat runs on
# a free tier.
#
# Output (under <run-dir>): prompts/<seat>.md, results/<seat>.md, results/<seat>.err,
# results/<seat>.jsonl (pi and claude seats), results/status.tsv (append-only).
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
# One spelling per tree (the unsafe-tree list below matches it exactly).
cwd=$(cd "$cwd" 2>/dev/null && pwd -P) || { echo "seat.sh: no such dir: $cwd" >&2; exit 2; }

# Per-seat default caps: codex is the slowest seat (observed ~190s on a trivial
# prompt); claude reads files with tools, so it gets as long.
if [ -z "$timeout_s" ]; then
  case $seat in codex|claude) timeout_s=600 ;; *) timeout_s=300 ;; esac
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

# ---------- a writer's git metadata ----------
# The runner commits a writer's branch itself, outside any sandbox, so whatever
# git metadata the writer left is code that would run in the runner's git, or
# later in the user's. The pi sandbox blocks .git writes; agy's and codex's
# sandboxes may not. So the runner pins its git to the gitdir it found BEFORE
# the run, compares that gitdir before and after, and checks the tree.
fusion_commit=""; seat_tmp=""; start_stamp=""; git_dir=""; git_common=""; base_head=""; base_layouts=""; wgit_index=""
base_index=""; config_before=""
git_state_before=""; unsafe_git=""

# git on a writer's tree, from outside the sandbox: never rediscovering the
# repository through the tree's .git, nor its common dir through a commondir
# file (the writer may have replaced either), without system config or replace
# refs, with every pathspec taken literally (a planted path named `[x]` or
# `:(exclude)x` must not match something else), and with hooks, fsmonitor,
# signing and submodule recursion off. $wgit_index, when set, replaces the
# writer's index.
wgit() {
  [ -n "$git_dir" ] || return 1
  env GIT_COMMON_DIR="$git_common" GIT_CONFIG_NOSYSTEM=1 GIT_LITERAL_PATHSPECS=1 \
      GIT_NO_REPLACE_OBJECTS=1 ${wgit_index:+GIT_INDEX_FILE="$wgit_index"} \
    git -C "$cwd" --git-dir="$git_dir" --work-tree="$cwd" \
    -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgsign=false \
    -c diff.ignoreSubmodules=all -c submodule.recurse=false -c core.quotePath=false \
    -c core.splitIndex=false -c core.untrackedCache=false "$@"
}

# Type, link target and content of each path: a symlink swapped in for a file
# with the same content still differs.
fingerprint() { # <path>...
  local f
  for f in "$@"; do
    if [ -L "$f" ]; then printf 'link %s -> %s %s\n' "$f" "$(readlink "$f")" "$(shasum <"$f" 2>&1)"
    elif [ -e "$f" ]; then printf 'file %s %s\n' "$f" "$(shasum <"$f" 2>&1)"
    else printf 'none %s\n' "$f"; fi
  done
}

# What decides which repository git uses in $cwd and what it runs there: the
# .git entry itself (type, and a gitdir pointer's content), the user's global
# git config and attributes, then every file under the common gitdir that
# carries config, attributes, hooks or a pointer to another gitdir (worktree
# gitdirs and submodules live there too). Not refs, index or objects: parallel
# writers' commits change those legitimately. Any letter case: APFS hands git
# CONFIG.WORKTREE when it asks for config.worktree. No git calls: this runs
# after the writer, too.
git_state() {
  local e=$cwd/.git xdg=${XDG_CONFIG_HOME:-$HOME/.config}
  if [ -L "$e" ]; then printf 'link %s\n' "$(readlink "$e")"
  elif [ -f "$e" ]; then printf 'file %s\n' "$(cat "$e")"
  elif [ -d "$e" ]; then echo dir
  else echo none; fi
  fingerprint "$HOME/.gitconfig" "$xdg/git/config" "$xdg/git/attributes"
  [ -n "$git_common" ] || return 0
  ( cd "$git_common" 2>/dev/null && find . -path ./objects -prune -o \
      \( -iname config -o -iname config.worktree -o -iname commondir -o -iname gitdir \
         -o -ipath '*/hooks/*' -o -ipath '*/info/*' \) \( -type f -o -type l \) -print 2>/dev/null \
    | LC_ALL=C sort | while IFS= read -r f; do fingerprint "$f"; done )
}

# Agent and editor config: files that make a tool run code when a session
# opens in a tree, before anyone reads a diff (hooks, apiKeyHelper and MCP
# servers in .claude/ and .mcp.json, pi extensions in .pi/, folder-open tasks
# in .vscode/, direnv's .envrc, and the like). Every one in the tree, at any
# depth and in any case, with each file's type, link target and content
# (symlinked directories followed). No git: this runs after the writer, too.
# Fails if the tree cannot be read. Not covered: other files such config runs
# (a hook's script, package.json scripts); review the diff before opening a tool.
CONFIG_NAMES=(.claude .mcp.json .pi .codex .gemini .agents .dsh .opencode opencode.json opencode.jsonc
  .cursor .windsurf .continue .kiro .amazonq .roo .zed .idea .vscode '*.code-workspace' .devcontainer
  .qwen .cline .clinerules .kilocode .goose .crush crush.json .devcontainer.json
  .envrc .config .mise mise mise.toml .mise.toml mise.local.toml .mise.local.toml .tool-versions
  .husky .githooks .pre-commit-config.yaml lefthook.yml .lefthook.yml lefthook-local.yml
  lefthook.yaml .lefthook.yaml lefthook-local.yaml .aider.conf.yml)
config_state() {
  local names=() n tops
  for n in "${CONFIG_NAMES[@]}"; do names+=(${names[@]+-o} -iname "$n"); done
  tops=$(cd "$cwd" && find . -path ./.git -prune -o \( "${names[@]}" \) -prune -print 2>/dev/null) || return 1
  [ -n "$tops" ] || return 0
  ( cd "$cwd" && printf '%s\n' "$tops" | while IFS= read -r t; do
      find -L "$t" \( ! -type d -o -empty \) -print 2>/dev/null || echo "unreadable $t"
    done | LC_ALL=C sort | while IFS= read -r f; do fingerprint "$f"; done )
}

seat_cleanup() {
  [ -n "$seat_tmp" ] && fusion_sandbox_cleanup "$seat_tmp"
}
trap seat_cleanup EXIT

# Flags stay up for the whole run: the next round's "before" would otherwise
# take the planted state as its baseline. A flagged tree gets no git and no
# writer; a flagged common gitdir (shared config or hooks changed) taints every
# worktree of that repository. A human inspects, then removes the line.
unsafe_trees=$run_dir/results/unsafe-trees.txt
GITDIR_CHANGED=".git (the repository's pointer, config, attributes or hooks changed during the run)"
refuse_if_flagged() { # <path>
  [ -f "$unsafe_trees" ] && grep -qxF "$1" "$unsafe_trees" || return 0
  printf 'fusion: %s was flagged for unsafe git metadata earlier in this run. Inspect it by hand, then remove its line from %s.\n' \
    "$1" "$unsafe_trees" >>"$err_path"
  record "SKIPPED (unsafe git metadata)" "" "" 0; exit 1
}

# The git metadata a tree would check out, one "<mode> <oid>\t<path>" per line:
# its entries under every directory holding a file git would take as a gitdir
# marker (HEAD, commondir, gitdir; any case), every submodule (gitlink), and
# every path with a .git component. A path holding a newline comes out as an
# extra "odd" line, so it can never pass for another entry.
layout_entries() { # <tree-ish>
  wgit ls-tree -r -z --full-tree "$1" | tr '\0' '\n' | awk '
    { t = index($0, "\t")
      if (t == 0) { odd[++nodd] = $0; next }
      split(substr($0, 1, t - 1), m, " "); meta[++n] = m[1] " " m[3]; path[n] = substr($0, t + 1)
      keep[n] = m[1] == "160000" || tolower("/" path[n] "/") ~ /\/\.git\//
      k = split(path[n], part, "/"); b = tolower(part[k])
      if (b == "head" || b == "commondir" || b == "gitdir")
        dirs[k > 1 ? substr(path[n], 1, length(path[n]) - length(part[k]) - 1) : "."] = 1 }
    END { for (i = 1; i <= n; i++) {
            hit = keep[i]
            for (d in dirs) if (!hit && (d == "." || index(path[i], d "/") == 1)) hit = 1
            if (hit) print meta[i] "\t" path[i] }
          for (i = 1; i <= nodd; i++) print "odd\t" odd[i] }'
}

# The index as git would use it: mode, object, stage, path, and the flags that
# make git keep an entry whatever the disk holds (skip-worktree, assume-unchanged).
# A newline in a path comes out as \001, which the rebuild refuses.
index_listing() { wgit ls-files -s -v -z | tr '\n\0' '\001\n'; }

# Before a writer runs, while the tree is still the base, record everything the
# check compares against, and keep it in this shell, not on disk: a writer
# outside the pi sandbox (codex may write $TMPDIR) could rewrite a file, and
# could touch the object store or refs that a later read of the base would use.
if [ "$mode" = write ]; then
  refuse_if_flagged "$cwd"
  # The start time as a UTC date, the one form BSD and GNU find both read for
  # -newerct, taken a whole second before the writer can start (a filesystem
  # may keep whole seconds only). Then proven: a file made after it must count
  # as newer, or the stamp is dropped and nothing is vouched for.
  start_stamp=$(date -u '+%Y-%m-%d %H:%M:%S UTC'); sleep 1
  stamp_probe=$(mktemp "$run_dir/results/.stamp-probe.XXXXXX") \
    && [ -n "$(find "$stamp_probe" -newerct "$start_stamp" 2>/dev/null)" ] || start_stamp=""
  rm -f -- "$stamp_probe"
  git_dir=$(git -C "$cwd" rev-parse --absolute-git-dir 2>/dev/null) || git_dir=""
  git_common=$(cd "$cwd" 2>/dev/null && c=$(git rev-parse --git-common-dir 2>/dev/null) \
    && cd "$c" && pwd -P) || git_common=""
  [ -n "$git_common" ] && refuse_if_flagged "$git_common"
  base_head=$(wgit rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) || base_head=""
  if [ -n "$base_head" ]; then
    base_layouts=$(layout_entries "$base_head") || start_stamp=""   # fail closed
  fi
  [ -z "$git_dir" ] || base_index=$(index_listing) || start_stamp=""   # fail closed
  config_before=$(config_state) || start_stamp=""   # fail closed
  git_state_before=$(git_state)
fi

# Whether anything at or under <path> differs from the recorded base: an extra,
# missing or changed file or link, by mode and content, or any empty directory
# or special file (the base commit has neither; an empty objects/ or refs/ is
# all git needs to take a directory for a gitdir). Hashes come from the files
# on disk; nothing is read from the index or the object store.
dirty_vs_base() { # <path relative to the tree>
  local want have
  want=$(printf '%s\n' "$base_layouts" | awk -v d="$1" '
    { p = substr($0, index($0, "\t") + 1) } p == d || index(p, d "/") == 1' | LC_ALL=C sort)
  have=$(cd "$cwd" && find "./$1" \( ! -type d -o -empty \) -print 2>/dev/null | sed 's#^\./##' \
    | while IFS= read -r f; do
        if [ -L "$f" ]; then
          printf '120000 %s\t%s\n' "$(printf '%s' "$(readlink "$f")" | wgit hash-object --stdin)" "$f"
        elif [ -d "$f" ]; then printf 'empty-dir\t%s\n' "$f"
        elif [ -f "$f" ] && [ -x "$f" ]; then printf '100755 %s\t%s\n' "$(wgit hash-object --no-filters -- "$f")" "$f"
        elif [ -f "$f" ]; then printf '100644 %s\t%s\n' "$(wgit hash-object --no-filters -- "$f")" "$f"
        else printf 'special\t%s\n' "$f"; fi
      done | LC_ALL=C sort)
  [ "$want" != "$have" ]
}

# Git metadata a writer left in its tree, one path per line; empty means safe
# to commit. git runs a repository's config and hooks whenever anyone runs git
# inside it, so each of these is code waiting to run outside the sandbox:
#   - any change to the .git entry, the global git config, or a config,
#     attributes, hooks or gitdir-pointer file under the gitdir. Checked first:
#     nothing else here may run git on such a tree;
#   - a .git below the top (a nested repository), in any letter case, as APFS
#     ignores case. A linked (fusion) worktree is fresh from the base commit, so
#     every one there is the writer's; in a main checkout, any whose entry or
#     contents were created or changed during the run (ctime, which `touch`
#     cannot backdate);
#   - anything git would take for a gitdir, as git itself decides: HEAD beside
#     objects, refs or a commondir file (which borrows another dir's objects
#     and refs), and any commondir or gitdir file, in any case, unless that
#     directory is exactly as the base commit has it, by mode and content (an
#     extra empty directory counts): judged against the snapshot taken before
#     the run, whenever it was planted (an earlier round in the same worktree
#     counts). A tree root laid out as a gitdir is always refused.
writer_git_suspects() {
  [ -n "$start_stamp" ] || { echo "(no start time or base snapshot: cannot vouch for the tree)"; return; }
  if [ "$(git_state)" != "$git_state_before" ]; then
    echo "$GITDIR_CHANGED"; return
  fi
  local cfg
  if ! cfg=$(config_state); then
    echo "(could not read the tree's agent and editor config: cannot vouch for it)"; return
  fi
  if [ "$cfg" != "$config_before" ]; then   # decided here; the paths below are detail only
    echo "(agent or editor config changed during the run: a tool runs it when a session opens here)"
    printf '%s\n%s\n' "$config_before" "$cfg" | LC_ALL=C sort | uniq -u | awk 'NF {print $2}' | sort -u
    return
  fi
  # Every listing here is one path per line: a name holding a newline could
  # split into two, so such a tree is not vouched for at all.
  local odd
  odd=$(cd "$cwd" && find . -path ./.git -prune -o -name $'*\n*' -print -quit 2>/dev/null) \
    || { echo "(could not scan the whole tree: cannot vouch for it)"; return; }
  [ -z "$odd" ] || { echo "(a file name in the tree holds a newline: cannot vouch for it)"; return; }
  # Writers are told not to commit; one that did would be committing past the
  # base. Its plant is still judged against the recorded base below.
  if [ -n "$git_dir" ] \
     && [ "$(wgit rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null)" != "$base_head" ]; then
    echo "HEAD (moved during the run: something committed in this tree)"; return
  fi
  local since=(-newerct "$start_stamp") found p d
  case $git_state_before in file\ *) since=() ;; esac
  # Collected first: a find that fails (unreadable directory, unknown option)
  # must not read as an empty, clean tree.
  found=$(cd "$cwd" && find . -path ./.git -prune \
      -o \( -iname .git -o -ipath '*/.git/*' \) ${since[@]+"${since[@]}"} -print \
      -o \( -iname HEAD -o -iname commondir -o -iname gitdir \) -print 2>/dev/null) \
    || { echo "(could not scan the whole tree: cannot vouch for it)"; return; }
  [ -n "$found" ] || return 0
  printf '%s\n' "$found" | while IFS= read -r p; do
      p=${p#./}
      case $(printf '%s' "$p" | tr '[:upper:]' '[:lower:]') in
        .git|*/.git|.git/*|*/.git/*)   # report the repository, not each file in it
          printf '%s\n' "$p" | sed -E 's#^((.*/)?\.[gG][iI][tT])(/.*)?$#\1#'; continue ;;
        commondir|*/commondir|gitdir|*/gitdir) d=$p ;;
        *) d=$(dirname "$p")         # HEAD: a gitdir only beside these (any case: APFS)
           [ -e "$cwd/$d/objects" ] || [ -e "$cwd/$d/refs" ] || [ -e "$cwd/$d/commondir" ] || continue
           [ "$d" = . ] && { echo ". (the tree's own root is laid out as a gitdir)"; continue; }
           # One that can reach outside itself is refused even when it is exactly
           # the base's: a commondir file, a config (which can include files or
           # name a hooks path) or any symlink, as what it points at may be the
           # writer's. A tracked repository fixture with a config counts.
           if [ -n "$(find "$cwd/$d" -maxdepth 1 \( -iname commondir -o -iname config \
                        -o -iname config.worktree \) -print 2>/dev/null)$(find "$cwd/$d" -type l -print 2>/dev/null)" ]; then
             printf '%s (laid out as a repository whose commondir, config or symlinks reach outside it)\n' "$d"; continue
           fi ;;
      esac
      if [ -z "$git_dir" ] || dirty_vs_base "$d"; then printf '%s\n' "$d"; fi
    done | sort -u
}

flag_unsafe() { # <findings>
  printf 'fusion: NOT committing: the writer left git metadata or agent config that would run outside its sandbox. Inspect by hand before running git, or opening an agent, in %s:\n%s\n' \
    "$cwd" "$1" >>"$err_path"
  printf '%s\n' "$cwd" >>"$unsafe_trees"
  case $1 in "$GITDIR_CHANGED"*) [ -n "$git_common" ] && printf '%s\n' "$git_common" >>"$unsafe_trees" ;; esac
  unsafe_git=1
}

# A parallel writer works on a fusion/<run>/<seat> branch but may not touch .git
# (hooks and config there run code later, outside any sandbox). So the runner
# commits its output itself (wgit, plumbing only: no hooks, no commit path that
# rereads the index after the check) and refuses to commit at all if the writer
# left git metadata behind, on disk or in the tree to be committed.
commit_writer_branch() {
  [ "$mode" = write ] || return 0
  local branch bad now tip
  bad=$(writer_git_suspects)
  [ -z "$bad" ] || { flag_unsafe "$bad"; return 0; }
  branch=$(wgit symbolic-ref --short -q HEAD 2>/dev/null) || branch=""
  case $branch in
    fusion/*) ;;
    *)  restore_user_index; return 0 ;;
  esac
  fusion_commit=""
  commit_fusion_branch "$branch"
  [ -z "$unsafe_git" ] || return 0   # quarantined: left as found, for a human
  # Whatever was or was not committed, the writer's index (which it may have
  # filled with entries that are not on disk) is not left behind: it becomes
  # the branch tip's, so a later commit, checkout or stash cannot use it.
  tip=${fusion_commit:-$base_head}
  wgit read-tree ${tip:-"--empty"} 2>/dev/null \
    || printf 'fusion: could not reset the index on %s: run no git there before a human looks\n' "$branch" >>"$err_path"
}

# The judge's own checkout: its index is the user's and may hold their
# staging, so it is never reset to a commit. It is rebuilt from the listing
# taken before the run: entries, stages and skip-worktree or assume-unchanged
# flags come back exactly, while stat data, extensions (untracked cache,
# fsmonitor) and a split index the writer left are dropped, so git rehashes
# every file before calling it clean. A stale entry could otherwise hide a
# change from `git status` and `git diff`, which is how the judge reviews.
restore_user_index() {
  local dir now ok=1
  [ -n "$git_dir" ] || return 0
  # Every line must parse, or the rebuild could lose the user's staging.
  if [ -n "$base_index" ] && printf '%s\n' "$base_index" \
       | LC_ALL=C grep -qvE $'^[A-Za-z] [0-7]{6} [0-9a-f]{40}([0-9a-f]{24})? [0-3]\t[^\001]+$'; then
    flag_unsafe "(the index listing from before the run does not parse, so the index cannot be rebuilt or vouched for)"
    return 0
  fi
  if [ -L "$git_dir/index" ] || { [ -e "$git_dir/index" ] && [ ! -f "$git_dir/index" ]; }; then
    flag_unsafe "(the index is not a regular file: cannot vouch for it)"; return 0
  fi
  now=$(index_listing 2>/dev/null) || now="(unreadable)"
  # Built inside the gitdir, which no sandboxed writer can reach, then renamed.
  dir=$(mktemp -d "$git_dir/fusion-index.XXXXXX") \
    || { flag_unsafe "(no private index to rebuild the user's: cannot vouch for it)"; return 0; }
  wgit_index=$dir/index
  if [ -z "$base_index" ]; then wgit read-tree --empty
  else
    printf '%s\n' "$base_index" | sed 's/^[A-Za-z] //' | wgit update-index --index-info \
      && printf '%s\n' "$base_index" | awk '/^[a-z] /' | cut -f2- | wgit update-index --assume-unchanged --stdin \
      && printf '%s\n' "$base_index" | awk '/^[Ss] /' | cut -f2- | wgit update-index --skip-worktree --stdin
  fi 2>>"$err_path" && [ "$(index_listing)" = "$base_index" ] && mv -f -- "$dir/index" "$git_dir/index" || ok=0
  wgit_index=""; rm -rf -- "$dir"
  [ $ok = 1 ] && [ ! -L "$git_dir/index" ] && [ "$(index_listing)" = "$base_index" ] || ok=0
  if [ $ok = 0 ]; then
    flag_unsafe "(could not rebuild the index from its pre-run listing: cannot vouch for it)"; return 0
  fi
  [ "$now" = "$base_index" ] \
    || printf 'fusion: the writer changed the index; rebuilt it from the listing taken before the run\n' >>"$err_path"
}

commit_fusion_branch() { # <branch>
  local branch=$1 bad idx_dir tree base_tree layouts commit msg="fusion: $tag writer output"
  # Stage into a private index rebuilt from the base commit, never the writer's:
  # an entry there can be marked skip-worktree or assume-unchanged, or carry
  # stat data that makes git skip rehashing the file, and so commit content that
  # is not on disk. From a fresh index git hashes every file it stages. Made
  # only now, after the writer has returned, inside the gitdir (out of its reach).
  idx_dir=$(mktemp -d "$git_dir/fusion-index.XXXXXX") \
    || { printf 'fusion: no private index for %s\n' "$branch" >>"$err_path"; return 0; }
  wgit_index=$idx_dir/index
  if ! wgit read-tree ${base_head:-"--empty"} 2>>"$err_path" || ! wgit add -A 2>>"$err_path" \
     || ! tree=$(wgit write-tree 2>>"$err_path"); then
    wgit_index=""; rm -rf -- "$idx_dir"
    printf 'fusion: could not stage the writer output on %s\n' "$branch" >>"$err_path"; return 0
  fi
  wgit_index=""; rm -rf -- "$idx_dir"
  # Again, now that git has run: a process the writer left behind may have
  # changed the tree meanwhile. Inside the pi sandbox it still cannot touch any
  # .git; for agy and codex writers this narrows that race, it cannot close it.
  bad=$(writer_git_suspects)
  [ -z "$bad" ] || { flag_unsafe "$bad"; return 0; }
  # Commit exactly the tree checked here, and only one whose git metadata is
  # the base's. A listing that fails must not read as "none" (pipefail is on).
  if ! layouts=$(layout_entries "$tree" 2>/dev/null); then
    flag_unsafe "(could not list the tree to be committed: cannot vouch for it)"; return 0
  fi
  if [ "$layouts" != "$base_layouts" ]; then
    flag_unsafe "(the tree would commit a gitdir layout, a .git path or a submodule the base commit does not have)"
    return 0
  fi
  base_tree=$(wgit rev-parse --verify -q "${base_head:-4b825dc642cb6eb9a060e54bf8d69288fbee4904}^{tree}" 2>/dev/null)
  [ "$tree" != "$base_tree" ] || return 0   # the writer changed nothing
  if commit=$(wgit commit-tree "$tree" ${base_head:+-p "$base_head"} -m "$msg" 2>/dev/null) \
     && wgit update-ref -m "$msg" "refs/heads/$branch" "$commit" "$base_head"; then
    fusion_commit=$commit
    printf 'fusion: committed %s on %s\n' "$(wgit rev-parse --short "$commit")" "$branch" >>"$err_path"
  else
    printf 'fusion: could not commit the writer output on %s\n' "$branch" >>"$err_path"
  fi
}

WRITER_NOTE="Do not run git commit and do not touch .git; the runner commits your worktree changes after you return."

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

# Containment for pi seats.
# - Every seat: --no-mcp, because MCP tools survive a --tools allowlist, and
#   --no-skills, because a seat that loads skills could load fusion itself.
# - plan/review: read,grep,find,ls only — no write tool, no shell.
# - write: the default tools (shell included, so the writer can run tests) inside
#   a sandbox-exec profile that lets it write only its worktree (never .git) and
#   a private temp dir that also holds its build caches (sandbox.sh). The runner
#   commits its branch afterwards (commit_writer_branch).
#   Where no sandbox is available the shell tool is dropped instead.
. "$(dirname "${BASH_SOURCE[0]}")/sandbox.sh"
pi_tools=(); pi_wrap=()
if [ -z "$go_id" ]; then
  :  # not a pi seat
elif [ "$mode" != "write" ]; then
  pi_tools=(--tools read,grep,find,ls)
elif fusion_sandbox_available; then
  seat_tmp=$(mktemp -d "${TMPDIR:-/tmp}/fusion-seat.XXXXXX") \
    || { record "SKIPPED (no temp dir)" "" "" 0; exit 1; }
  if ! sb_profile=$(fusion_sandbox_profile "$cwd" "$seat_tmp" 2>>"$err_path"); then
    record "SKIPPED (sandbox refused $cwd)" "" "" 0; exit 1
  fi
  # pi takes lock files beside its settings and credentials even to read them,
  # but ~/.pi must stay unwritable (an extension planted there runs on pi's next
  # start). So the writer gets a throwaway agent dir holding only what a seat
  # needs, and only the API keys it can use: no OAuth tokens, nothing else to
  # steal, nothing whose refresh could rotate the user's real login.
  pi_home=${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}
  pi_agent=$seat_tmp/pi-agent
  mkdir -p "$pi_agent"
  for f in settings.json models-store.json models.json AGENTS.md; do
    [ -f "$pi_home/$f" ] && cp -p "$pi_home/$f" "$pi_agent/$f"
  done
  ( umask 077
    jq '{"opencode-go": .["opencode-go"], "openrouter": .openrouter}
        | with_entries(select(.value.type? == "api_key"))' "$pi_home/auth.json" \
      >"$pi_agent/auth.json" 2>>"$err_path" ) \
    || { record "SKIPPED (no pi credentials)" "" "" 0; exit 1; }
  # A clean environment: the sandbox allowlist only (no tokens, no agent sockets).
  pi_wrap=(env -i "PI_CODING_AGENT_DIR=$pi_agent")
  while IFS= read -r w; do pi_wrap+=("$w"); done < <(fusion_sandbox_env "$seat_tmp")
  pi_wrap+=(/usr/bin/sandbox-exec -p "$sb_profile")
else
  pi_tools=(--tools read,grep,find,ls,edit,write)
  echo "fusion: no sandbox on this host; writer runs without a shell tool" >>"$err_path"
fi

pi_sys="You are one panelist in a Fusion panel. Return exactly one FUSION RESULT BLOCK in the format the prompt requires; never act as the judge."
[ "$mode" = write ] && pi_sys="$pi_sys $WRITER_NOTE"

run_pi() { # model
  local m=$1
  ( cd "$cwd" && timeout "$timeout_s" ${pi_wrap[@]+"${pi_wrap[@]}"} pi --mode json -p --no-session \
      --model "$m" --no-mcp --no-skills ${pi_tools[@]+"${pi_tools[@]}"} \
      --append-system-prompt "$pi_sys" \
      "$(cat "$prompt_path")" < /dev/null ) >"$jsonl_path" 2>>"$err_path"
  # stdin must be closed: `pi -p` waits to append piped stdin to the message, so
  # under an open pipe (background jobs, panel.sh's `&`) it blocks until timeout.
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
      # keep each failed attempt's stderr and event stream auditable before retrying
      cp "$err_path" "$out_dir/$tag.try$n.err" 2>/dev/null
      cp "$jsonl_path" "$out_dir/$tag.try$n.jsonl" 2>/dev/null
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
  commit_writer_branch

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif [ -n "$unsafe_git" ]; then status="SKIPPED (unsafe git metadata)"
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
  commit_writer_branch

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif [ -n "$unsafe_git" ]; then status="SKIPPED (unsafe git metadata)"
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
  commit_writer_branch

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif [ -n "$unsafe_git" ]; then status="SKIPPED (unsafe git metadata)"
  elif have_block; then status="returned"
  elif [ $rc -ne 0 ]; then status="SKIPPED (exit $rc)"
  else status="SKIPPED (no block)"; fi
  record "$status" "$provider" "$model" "$(wc -c <"$block_path")"
  [ "$status" = "returned" ] && exit 0 || exit 1
fi

# ---------- claude (Claude Code CLI, the user's own login) ----------
# The Opus seat for judges other than Claude Code, which seats Opus as its
# fusion-opus-panelist subagent instead. Never via OpenRouter: if the claude
# CLI fails, the seat is skipped. Its cwd is a tree an earlier writer may have
# touched, so nothing there is loaded:
#   --restricted  no user, project or local settings files (a planted
#                 .claude/settings.json could name an apiKeyHelper, env, hooks
#                 or permissions), file tools confined to the cwd, and writes to
#                 settings, git and tool-config files denied, as -p cannot ask;
#   --safe-mode   no CLAUDE.md, plugins, hooks, MCP servers or custom agents,
#                 while the user's own login still works (--bare would drop it);
# and no saved session, slash commands or skills. The pi writer's sandbox-exec
# cannot hold it: that profile denies the Keychain the login lives in.
if [ "$seat" = "claude" ]; then
  claude_model=${FUSION_CLAUDE_MODEL:-opus}   # the alias follows the latest Opus
  claude_args=(-p --model "$claude_model" --restricted --safe-mode --strict-mcp-config
    --no-session-persistence --disable-slash-commands --settings '{"disableAllHooks":true}'
    --output-format json)
  if [ "$mode" = write ]; then
    # Edits only, no shell, so nothing it starts outlives it; the runner
    # commits its branch afterwards (commit_writer_branch).
    claude_args+=(--tools Read,Grep,Glob,Edit,Write --permission-mode acceptEdits
      --append-system-prompt "$WRITER_NOTE")
  else
    claude_args+=(--tools Read,Grep,Glob --permission-mode dontAsk)
  fi
  ( cd "$cwd" && env -u CLAUDECODE timeout "$timeout_s" claude "${claude_args[@]}" < "$prompt_path" ) \
    >"$jsonl_path" 2>>"$err_path"
  rc=$?
  jq -r 'select(.is_error | not) | .result // empty' "$jsonl_path" >"$block_path" 2>/dev/null
  # The model that did the work: background calls may add a smaller one.
  model=$(jq -r '.modelUsage // {} | to_entries | max_by(.value.outputTokens // 0) | .key // empty' \
    "$jsonl_path" 2>/dev/null)
  model=${model:-$claude_model}; provider=anthropic
  denied=$(jq -r '.permission_denials // [] | map(.tool_input.file_path // .tool_name) | join(", ")' \
    "$jsonl_path" 2>/dev/null)
  [ -z "$denied" ] \
    || printf 'fusion: claude was denied (outside its cwd, or settings, git or tool config): %s\n' "$denied" >>"$err_path"
  commit_writer_branch

  if [ $rc -eq 124 ]; then status="SKIPPED (TIMEOUT)"
  elif [ -n "$unsafe_git" ]; then status="SKIPPED (unsafe git metadata)"
  elif have_block; then status="returned"
  elif [ $rc -ne 0 ]; then status="SKIPPED (exit $rc)"
  elif jq -e '.is_error' "$jsonl_path" >/dev/null 2>&1; then status="SKIPPED (claude error)"
  else status="SKIPPED (no block)"; fi
  record "$status" "$provider" "$model" "$(wc -c <"$block_path")"
  [ "$status" = "returned" ] && exit 0 || exit 1
fi

echo "seat.sh: unknown seat '$seat' (use kimi|glm|qwen|mimo|deepseek|agy|codex|claude)" >&2
exit 2
