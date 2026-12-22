# Fusion — a local multi-model panel

`/fusion:fusion` runs your task past a panel of models and adjudicates the
results, instead of trusting one model alone. You are the **judge**; the panel is:

| Panelist | How it runs |
| --- | --- |
| Claude Opus (latest, via the `opus` alias) | in Claude Code, the `fusion-opus-panelist` subagent; in any other harness, the `claude` seat (`claude` CLI, your Claude login) |
| Antigravity (latest `gemini-*-neon-high`, default `gemini-4-neon-high`) | `agy` CLI |
| Codex (latest `gpt-*-astra`, default `gpt-6.3-astra`) | `codex` CLI |
| Kimi (`kimi-k3.1-pro`) | `pi` → OpenCode Go, fallback OpenRouter `moonshotai/kimi-k3.1-pro` |
| GLM (`glm-5.3`) | `pi` → OpenCode Go, fallback OpenRouter `z-ai/glm-5.3` |
| Qwen (`qwen4-max`) | `pi` → OpenCode Go, fallback OpenRouter `qwen/qwen4-max` |
| MiMo (`mimo-v2.6-pro`) | `pi` → OpenCode Go, fallback OpenRouter `xiaomi/mimo-v2.6-pro` |
| DeepSeek (`deepseek-v4.1-flash`) | `pi` → OpenCode Go, fallback OpenRouter `deepseek/deepseek-v4.1-flash` |

**The default panel is the first three: Opus, Gemini Neon and Codex Astra.** The
other five run only when you ask:

```
/fusion:fusion plan: <task>             # Opus, Neon, Astra
/fusion:fusion plan +deepseek: <task>   # those three plus DeepSeek (any seat works)
/fusion:fusion full plan: <task>        # all eight
```

Antigravity, Codex, Kimi, GLM, Qwen, MiMo, and DeepSeek are all agentic CLIs with
local file/worktree access, so they are equal members in every mode — including
writing code in isolated worktrees during parallel execution. The five OpenCode Go
seats are five distinct labs. Each runs on the OpenCode Go subscription first;
when quota, rate limit, or auth fails, that seat retries on the same model via
OpenRouter, and the ledger records which provider it actually ran on. No seat
runs on a free tier.

**Always latest.** The model IDs above are pinned defaults. Every run resolves
each seat to the newest model in its family and tier — the OpenCode Go model
list for the OpenCode Go seats, `~/.codex/models_cache.json` for Codex, `agy models`
for Antigravity — and reports any seat that has moved past its default. A tier
never changes (a `-max` seat never becomes `-flash`). Set
`FUSION_RESOLVE_LATEST=0` to pin.

The Claude Fable 5 seat is archived in [`archive/`](archive/README.md) and can
be restored when the subscription covers it.

## Install

```
/plugin marketplace add pappanick/demos
/plugin install fusion@demos
```

That is the whole install. It brings the skill and the Opus panelist subagent. No
files to copy, no paths to get right.

Since this repo holds several demos, you can check out only what Fusion needs:

```
/plugin marketplace add pappanick/demos --sparse .claude-plugin fusion
```

### pi and DSH (DeepSeek Harness)

The same skill runs in pi and DSH: the host agent is the judge and drives the
panelists as headless seats through `scripts/seat.sh`. Opus joins as the
`claude` seat, a headless `claude -p --restricted --safe-mode` session on your
Claude login (never OpenRouter): no settings files, CLAUDE.md, plugins, MCP
servers, skills or hooks, read-only tools in `plan:` and `review:`, and edit
tools but no shell as a writer, which cannot write settings, git or tool config. `fusion/pi/skills/fusion` and `fusion/dsh/skills/fusion` are
symlinks to `fusion/skills/fusion`. Install with:

```
git clone git@github.com:pappanick/demos.git ~/demos
~/demos/install.sh --harness pi    # or --harness dsh
```

That links the skill into `~/.pi/agent/skills/fusion` (override with
`PI_CODING_AGENT_DIR`). Re-run it after a `git pull`; it is idempotent. Pi then
exposes the skill as `/skill:fusion`.

For DSH, `./install.sh --harness dsh` links it into `~/.dsh/skills/fusion`
(override with `DSH_HOME`). DSH scans that root natively — it also reads
`~/.agents/skills`, `<repo>/.dsh/skills`, and `<repo>/.agents/skills`, and watches
them live — so no cordis patch or profile edit is involved. Because the skill
sets `disable-model-invocation: true`, DSH lists it as user-only: you invoke it by
typing `/fusion` (or picking it from the `/` menu), and the model will not select
it on its own. DSH's skill entry path is `/name`, not pi's `/skill:name`.

Note that the five OpenCode Go seats run through the `pi` CLI: on a box with DSH but
no `pi`, they degrade to skips (agy and codex still run). That is a property of
the shared seat script, not of DSH.

### Codex and opencode

The same skill, linked the same way:

```
~/demos/install.sh --harness codex      # -> $CODEX_HOME/skills/fusion (~/.codex)
~/demos/install.sh --harness opencode   # -> ~/.config/opencode/skills/fusion
```

Invoke it as `$fusion <mode>: <task>` in Codex and `/fusion <mode>: <task>` in
opencode. It stays explicit-only in both: opencode honours
`disable-model-invocation`, and Codex reads `agents/openai.yaml` beside the
skill, which sets `allow_implicit_invocation: false`. As in pi, the session is
the judge and every seat runs through `scripts/seat.sh`. In Codex the `codex`
seat is still a separate headless session with its own context.

### What you get with nothing else installed

**Runs work immediately with only Claude Code — but a Claude-only panel is a
panel of one, and the protocol will say so on every run.**

A missing CLI is never fatal. The judge records it as a skip, reports the quorum
it actually ran, and proceeds. But be clear about what two seats buy you:

- The skill labels a run `DEGRADED` when fewer than three panelists return
  blocks ([`SKILL.md`](skills/fusion/SKILL.md) — "Timeouts and skips"). With only
  the Opus seat you are permanently under that threshold, so runs route to the
  fallback path rather than the evidence-grounded convergence exit.
- A Claude-only review is a one-model review — which is the thing this skill
  exists to avoid.

**Install `agy` and `codex` and the default panel becomes real.** The threshold is
three seats, so if either is missing or skipped, add another one, such as `+deepseek`.

| Seat | Needs | Seats added |
| --- | --- | --- |
| Opus | nothing in Claude Code (ships with the plugin); elsewhere [`claude`](https://claude.com/claude-code) on `PATH`, logged in | 1 (but see above) |
| Antigravity | [`agy`](https://antigravity.google) on `PATH` | 1 |
| Codex | [`codex`](https://github.com/openai/codex) on `PATH` | 1 |
| Kimi + GLM + Qwen + MiMo + DeepSeek | [`pi`](https://pi.dev) on `PATH`, **plus** OpenCode Go and/or OpenRouter auth in pi (below) | 5 |

### Enabling the Kimi, GLM, Qwen, MiMo, and DeepSeek seats

These five seats run as headless `pi` sessions (`scripts/seat.sh`), whichever
harness is the judge. Each walks a fixed chain on the same model: the
[OpenCode Go](https://opencode.ai) subscription first (`opencode-go/kimi-k3.1-pro`,
`opencode-go/glm-5.3`, `opencode-go/qwen4-max`, `opencode-go/mimo-v2.6-pro`,
`opencode-go/deepseek-v4.1-flash`), then OpenRouter. Give pi the keys once:

```
pi auth login opencode-go --api-key
pi auth login openrouter --api-key
pi auth check --provider opencode-go && pi auth check --provider openrouter
```

Either provider alone is enough to run the seats; with both, a quota, rate-limit,
auth or region failure on Go falls back to OpenRouter. If both fail, that
panelist is skipped and noted in the ledger, never swapped for a different model.
When a seat resolves to a model newer than pi's catalog knows, run
`pi update --models`, or its OpenRouter fallback fails as model-not-found.

To see which seats would run, without spending a token:

```
<skill-dir>/scripts/panel.sh --check            # the default panel
<skill-dir>/scripts/panel.sh --check full       # every seat
<skill-dir>/scripts/panel.sh --check kimi codex # just these
```

It checks each CLI and login, the model each seat would resolve to, pi's
OpenRouter fallback and catalog, agy's write guard, and the host (the writer
sandbox, `safe.bareRepository`). FAIL means that seat would be skipped; it exits
1 on any. It cannot see a provider's remaining quota.

## Modes

Invoke with a prefix after `/fusion:fusion`:

- `plan:` — every panelist analyzes read-only; the judge synthesizes one plan.
- `review:` — every panelist does a strict, file/line-grounded review; the judge
  keeps the valid findings.
- `execute serial:` — one chosen writer implements, then a full review pass.
- `execute parallel:` — each writer implements in its own git worktree/branch;
  the judge diffs them and synthesizes onto the main checkout.

Each run gets `.fusion/runs/<timestamp>/` holding a `PROMPT.md` context packet,
per-panelist prompts and results, and an append-only `LEDGER.md` of structured
result blocks. Add `.fusion/` to your ignore file — run scaffolding inside the
observed tree is otherwise indistinguishable from a panelist writing to it.

## How it avoids agreeing with itself

Most of the protocol is spent preventing the panel from manufacturing a
consensus:

- **Round 1 is blind.** No panelist sees another's answer, or the ledger, or any
  judge deliberation. That is the only independent evidence sample.
- **Agreement is not corroboration.** A finding counts only where the panelist
  cites a file:line it read itself. Eight models reading one wrong sentence in the
  packet is one error with eight voices.
- **Disagreement is resolved by evidence, not by vote.** Rebuttal rounds are
  bounded, and any position change must name the file:line that forced it — an
  unexplained flip is recorded as deference and the claim stays contested.
- **A degraded panel is not a consensus.** Two seats and eight seats produce
  equally confident prose, so the judge always reports which one it ran.

## Files

```
fusion/
├── .claude-plugin/plugin.json          # plugin manifest
├── skills/fusion/SKILL.md              # the protocol (judge instructions), every harness
├── skills/fusion/scripts/              # seat.sh (one seat), panel.sh (panel), sandbox.sh
├── skills/fusion/agents/openai.yaml    # Codex: keep the skill explicit-only
├── pi/skills/fusion                    # symlink to skills/fusion, for pi
├── dsh/skills/fusion                   # symlink to skills/fusion, for DSH
├── codex/skills/fusion                 # symlink to skills/fusion, for Codex
├── opencode/skills/fusion              # symlink to skills/fusion, for opencode
├── agents/fusion-opus-panelist.md      # Claude Opus seat
├── archive/fusion-fable-panelist.md    # Claude Fable 5 seat (archived, not loaded)
```

## License

MIT — see [LICENSE](../LICENSE).
