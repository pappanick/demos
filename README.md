# demos

Small, self-contained demos for coding agents. An AI panel beats solo players —
inspired by OpenRouter Fusion.

Each demo is authored once per harness. Claude Code consumes this repo as a plugin
marketplace; every other harness gets its skill through `install.sh`.

## Install

### Claude Code

This repo is a Claude Code plugin marketplace. Add it once:

```
/plugin marketplace add pappanick/demos
```

Then install whichever demo you want:

```
/plugin install fusion@demos
```

### pi, DSH, and Codex (once that variant lands)

```
git clone git@github.com:pappanick/demos.git ~/demos
~/demos/install.sh              # link every harness skill for this machine
```

The installer links each shipped variant into the harness that owns it:

| Harness | Source | Target |
| --- | --- | --- |
| pi | `fusion/pi/skills/fusion` | `$PI_CODING_AGENT_DIR/skills` (default `~/.pi/agent/skills`) |
| DeepSeek Harness (DSH) | `fusion/dsh/skills/fusion` | `$DSH_HOME/skills` (default `~/.dsh/skills`) |
| Codex | — (not yet authored) | `$CODEX_HOME/skills` (default `~/.codex/skills`) |

It is idempotent, so after a `git pull` re-running it is enough. Harnesses whose
config dir does not exist are skipped, so a box that only runs pi never gets a
`~/.dsh`. Useful flags:

```
./install.sh --list            # show skill -> target mapping
./install.sh --harness dsh     # only one harness (creates its dir if absent)
./install.sh --copy            # copy instead of symlink (host without this clone)
./install.sh --force           # replace a real directory in the way
./install.sh --uninstall       # remove the links this script owns
```

Claude Code is intentionally absent from the installer: its plugins are managed
by the marketplace, not by copying files into `~/.claude`.

If you already keep a dotfiles repo, add this to its sync hook so every machine
stays current:

```sh
git -C "$HOME/demos" pull --ff-only -q 2>/dev/null || git clone -q git@github.com:pappanick/demos.git "$HOME/demos"
"$HOME/demos/install.sh" --quiet
```

## Contents

| Plugin | Harnesses | What it does |
| --- | --- | --- |
| [`fusion/`](fusion/) | Claude Code, pi, DSH | A local multi-model panel. One model judges; Claude Opus, Antigravity, Codex, Kimi, GLM, Qwen, and DeepSeek act as panelists for planning, review, and parallel execution. |

Fusion runs with nothing but the host harness installed, though a single-model
panel is a degraded one by the skill's own quorum rules — install one external CLI
and the panel becomes real. See [`fusion/README.md`](fusion/README.md).

## Layout

```
<plugin>/skills/<skill>/SKILL.md          # the skill; Claude Code loads it as a plugin
<plugin>/<harness>/skills/<skill>         # symlink to it, linked by install.sh
```

Each skill is written once. Where harnesses differ (Claude Code adds an Opus
subagent seat; pi and DSH name skills differently), the one `SKILL.md` says so in
a short per-harness section, and every other harness directory is a symlink to
the canonical one rather than a copy to keep in step. `scripts/check-consistency.py`,
which CI runs on every push, fails if a harness directory is anything but that
link, or if the roster, README and seat runner disagree.

## License

MIT — see [LICENSE](LICENSE).

