# Fusion — a local multi-model panel

`/fusion:fusion` runs your task past a panel of models and adjudicates the
results, instead of trusting one model alone. You are the **judge**; the panel is:

| Panelist | How it runs |
| --- | --- |
| Claude Opus (`fusion-opus-panelist`) | Claude Code subagent |
| Antigravity (`Gemini 4 Argon (High)`) | `agy` CLI |
| Codex (latest `gpt-*-sol`, default `gpt-6.2-sol`) | `codex` CLI |
| Kimi (`kimi-k3.1-pro`) | `opencode run` → OpenCode Go, fallback OpenRouter `moonshotai/kimi-k3.1-pro` |
| GLM (`glm-5.3`) | `opencode run` → OpenCode Go, fallback OpenRouter `z-ai/glm-5.3` |
| Qwen (`qwen4-max`) | `opencode run` → OpenCode Go, fallback OpenRouter `qwen/qwen4-max` |
| MiMo (`mimo-v2.6-pro`) | `opencode run` → OpenCode Go, fallback OpenRouter `xiaomi/mimo-v2.6-pro` |
| DeepSeek (`deepseek-v4.1-flash-free`) | `opencode run` → OpenCode Zen free, fallback OpenCode Go `deepseek-v4.1-flash`, then OpenRouter `deepseek/deepseek-v4.1-flash` |

Antigravity, Codex, Kimi, GLM, Qwen, MiMo, and DeepSeek are all agentic CLIs with
local file/worktree access, so they are equal members in every mode — including
writing code in isolated worktrees during parallel execution. The five opencode
seats are five distinct labs. Each runs on the OpenCode Go subscription first
(DeepSeek: the free OpenCode Zen model first); when quota, rate limit, or auth
fails, that seat retries on the same model via the next provider, and the ledger
records which provider it actually ran on.

**Always latest.** The model IDs above are pinned defaults. Every run resolves
each seat to the newest model in its family and tier — OpenCode Go / Zen model
lists for the opencode seats, `~/.codex/models_cache.json` for Codex, `agy models`
for Antigravity — and reports any seat that has moved past its default. A tier
never changes (a `-max` seat never becomes `-flash`). In the pi port, set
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

The pi port is a sibling variant under `pi/`: the host agent is the judge and
drives the panelists as `pi` headless seats through `scripts/seat.sh`, so there is
no Claude subagent seat. Install it with:

```
git clone git@github.com:pappanick/demos.git ~/demos
~/demos/install.sh --harness pi    # or --harness dsh
```

That links `fusion/pi/skills/fusion` into `~/.pi/agent/skills/fusion` (override
with `PI_CODING_AGENT_DIR`). Re-run it after a `git pull`; it is idempotent. Pi
then exposes the skill as `/skill:fusion`, and the variant ships with the
provider fallback extension assumed by its seat script.

DSH consumes the same variant (`fusion/dsh/skills/fusion` is a symlink to it).
Install with `./install.sh --harness dsh` to link it into `~/.dsh/skills/fusion`
(override with `DSH_HOME`). DSH scans that root natively — it also reads
`~/.agents/skills`, `<repo>/.dsh/skills`, and `<repo>/.agents/skills`, and watches
them live — so no cordis patch or profile edit is involved. Because the variant
sets `disable-model-invocation: true`, DSH lists it as user-only: you invoke it by
typing `/fusion` (or picking it from the `/` menu), and the model will not select
it on its own. DSH's skill entry path is `/name`, not pi's `/skill:name`.

Note that the five opencode seats shell out to the `pi` CLI: on a box with DSH but
no `pi`, they degrade to skips (agy and codex still run). That is a property of
the shared seat script, not of DSH.

### Codex

No Codex variant yet — `fusion/codex/` does not exist, so `install.sh` installs
nothing for it. When it lands, it is one directory plus a `codex)` case in the
installer, and CI (`scripts/check-consistency.py`) will enforce that its seat
models match the Claude and pi variants.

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

**Install one external CLI and the panel becomes real.** `plan:` needs two
external seats to clear the quorum threshold; `review:` wants two as well.

| Seat | Needs | Seats added |
| --- | --- | --- |
| Opus | nothing — ships with the plugin | 1 (but see above) |
| Antigravity | [`agy`](https://antigravity.google) on `PATH` | 1 |
| Codex | [`codex`](https://github.com/openai/codex) on `PATH` | 1 |
| Kimi + GLM + Qwen + MiMo + DeepSeek | [opencode](https://opencode.ai), **plus** OpenCode Go / OpenCode Zen and/or OpenRouter auth, **and** the fallback registration below | 5 |

### Enabling the Kimi, GLM, Qwen, MiMo, and DeepSeek seats

The primaries (`opencode-go/kimi-k3.1-pro`, `opencode-go/glm-5.3`,
`opencode-go/qwen4-max`, `opencode-go/mimo-v2.6-pro`) come from the
[OpenCode Go](https://opencode.ai) subscription; DeepSeek runs first on the free
OpenCode Zen model `opencode/deepseek-v4.1-flash-free`, then on
`opencode-go/deepseek-v4.1-flash`. None need config — just `opencode auth login`
for OpenCode Go and OpenCode Zen. The Zen free model is free for a limited time
and free tiers may retain prompts; keep sensitive packets off that seat.

The OpenRouter fallbacks must be registered, because opencode rejects models not
in its config. Merge [`opencode/opencode.jsonc`](opencode/opencode.jsonc) into
your `~/.config/opencode/opencode.jsonc`:

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "openrouter": {
      "models": {
        "moonshotai/kimi-k3.1-pro":     { "name": "Kimi K3.1 Pro (OpenRouter)" },
        "z-ai/glm-5.3":                 { "name": "GLM 5.3 (OpenRouter)" },
        "qwen/qwen4-max":               { "name": "Qwen4 Max (OpenRouter)" },
        "xiaomi/mimo-v2.6-pro":         { "name": "MiMo V2.6 Pro (OpenRouter)" },
        "deepseek/deepseek-v4.1-flash": { "name": "DeepSeek V4.1 Flash (OpenRouter)" }
      }
    }
  }
}
```

Then check `opencode auth list` shows OpenCode Go, OpenCode Zen, and OpenRouter.
When a seat resolves to a newer model than these pinned defaults, register its
OpenRouter id too, or that seat has no fallback for the run. Falling back from Go to OpenRouter keeps the same
model; if both fail, that panelist is skipped and noted in the ledger rather than
silently swapped for a different model.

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
├── skills/fusion/SKILL.md              # Claude Code protocol (judge instructions)
├── pi/skills/fusion/SKILL.md           # pi protocol variant (pi is the judge)
├── pi/skills/fusion/scripts/           # seat.sh (one seat), panel.sh (whole panel)
├── dsh/skills/fusion                   # symlink: DSH reads the pi variant
├── agents/fusion-opus-panelist.md      # Claude Opus seat
├── archive/fusion-fable-panelist.md    # Claude Fable 5 seat (archived, not loaded)
└── opencode/opencode.jsonc             # OpenRouter fallback registration (opt-in)
```

## License

MIT — see [LICENSE](../LICENSE).
