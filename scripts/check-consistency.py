#!/usr/bin/env python3
"""Assert the published Fusion plugin is internally consistent.

The failure this exists to prevent actually happened: the repo shipped a
config registering `moonshotai/kimi-k2.7-code` while the skill invoked
`moonshotai/kimi-k3`, so two of six seats died with a model-not-found error
for anyone who installed it.

Pinned model IDs live in three places, and they must agree exactly:

  1. fusion/skills/fusion/scripts/seat.sh  — what actually runs (source of truth)
  2. fusion/skills/fusion/SKILL.md          — the Panel Roster the judge reads
  3. fusion/README.md                       — what users are told they pay for

Sets are compared in both directions: a stale extra is as wrong as a missing
one. An earlier version tested `model in readme_text` against the wrong site
and passed on the exact regression above.

Run: python3 scripts/check-consistency.py
"""

import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MARKETPLACE = ROOT / ".claude-plugin" / "marketplace.json"
PLUGIN = ROOT / "fusion" / ".claude-plugin" / "plugin.json"
SKILL = ROOT / "fusion" / "skills" / "fusion" / "SKILL.md"
PLUGIN_README = ROOT / "fusion" / "README.md"

# One skill for every harness: fusion/skills/fusion is canonical (the Claude Code
# plugin reads it there) and each other harness dir, fusion/<harness>/skills/fusion,
# is a symlink to it. A second authored copy drifts; this is the guard.
SKILL_DIR = SKILL.parent
# Agent Skills spec limit; harnesses truncate or reject longer descriptions.
DESCRIPTION_MAX = 1024
SCRIPTS = ROOT / "fusion" / "skills" / "fusion" / "scripts"
SCRIPT_FILES = ("seat.sh", "panel.sh", "sandbox.sh")
SEAT = SCRIPTS / "seat.sh"
INSTALLER = ROOT / "install.sh"
# Harnesses install.sh knows how to link into. Adding <plugin>/<harness>/skills/
# without teaching the installer about the harness silently ships dead weight.
KNOWN_HARNESSES = ("pi", "dsh", "codex", "opencode")
FRONTMATTER_RE = re.compile(r"\A---\n(.*?)\n---\n", re.DOTALL)
NAME_RE = re.compile(r"^name:\s*(\S+)\s*$", re.MULTILINE)
ROSTER_RE = re.compile(r"^## Panel Roster\n(.*?)(?=^## )", re.DOTALL | re.MULTILINE)


def roster_seat_models(text):
    """Model IDs from the seat table only.

    Whole-file extraction is wrong: the Harnesses section names pi's judge model
    (`openrouter/deepseek/deepseek-v4.1-flash-1017`), which is a local
    preference, not a panelist registration.
    """
    section = ROSTER_RE.search(text)
    if not section:
        return set(), set()
    return (set(MODEL_RE.findall(section.group(1))),
            set(GO_MODEL_RE.findall(section.group(1))))

REQUIRED_AGENTS = ("fusion-opus-panelist",)

# Seats retired to fusion/archive/. They must exist there (so they can be
# restored) and must NOT be under agents/, where the plugin would load them.
ARCHIVED_AGENTS = ("fusion-fable-panelist",)

# `openrouter/vendor/model`. The generic placeholder `openrouter/<id>` has no
# inner slash and no word characters in `<id>`, so it is correctly ignored.
MODEL_RE = re.compile(r"openrouter/([\w.-]+/[\w.-]+)")

# Primary seats run on the OpenCode Go subscription. These need no registration,
# but every one must be named in the README so users know what they are paying for.
GO_MODEL_RE = re.compile(r"opencode-go/([\w.-]+)")

# seat.sh's pinned defaults: the OpenCode Go seat table, then the agy and codex pins.
# Claude and OpenAI models run only on their own CLIs (claude, codex), never on
# OpenRouter: a seat on such a route is skipped, not rerouted.
FORBIDDEN_ROUTE_RE = re.compile(r"openrouter/(?:anthropic|openai)/[\w.-]*")
FORBIDDEN_VENDORS = ("anthropic", "openai")

SEAT_ROW_RE = re.compile(r"^\s*(\w+)\)\s+go_id=([\w.-]+);\s+vendor=([\w.-]+);", re.MULTILINE)
PIN_RE = {"agy": re.compile(r'^\s*agy_pinned="([^"]+)"', re.MULTILINE),
          "codex": re.compile(r"^\s*codex_pinned=([\w.-]+)", re.MULTILINE)}

failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


def compare(expected, found, label, source="seat.sh"):
    """Assert a site names exactly the pinned set, both directions."""
    for missing in sorted(expected - found):
        check(False, f"{label}: {source} pins {missing} but it is missing here")
    for stale in sorted(found - expected):
        check(False, f"{label}: names {stale}, which {source} does not pin — "
                     f"a stale entry sends readers to a model that never runs")


def main():
    for path in (MARKETPLACE, PLUGIN, SKILL, SEAT, PLUGIN_README):
        check(path.exists(), f"missing required file: {path.relative_to(ROOT)}")
    if failures:
        return report()

    marketplace = json.loads(MARKETPLACE.read_text())
    plugin = json.loads(PLUGIN.read_text())
    skill_text = SKILL.read_text()
    readme_text = PLUGIN_README.read_text()

    # --- manifests agree with each other and point at a real plugin ---
    entries = {p["name"]: p for p in marketplace.get("plugins", [])}
    check(
        plugin["name"] in entries,
        f"plugin.json name {plugin['name']!r} is not listed in marketplace.json "
        f"(listed: {sorted(entries)})",
    )
    if plugin["name"] in entries:
        source = ROOT / entries[plugin["name"]]["source"]
        check(source.is_dir(), f"marketplace.json source is not a directory: {source}")
        # A source that merely exists is not enough — it must BE a plugin.
        manifest = source / ".claude-plugin" / "plugin.json"
        check(
            manifest.exists(),
            f"marketplace.json source {source.name!r} has no "
            f".claude-plugin/plugin.json — install would resolve but load nothing",
        )
        if manifest.exists():
            check(
                json.loads(manifest.read_text())["name"] == plugin["name"],
                f"plugin name at {manifest} disagrees with marketplace entry",
            )

    # --- conventional component dirs are where Claude Code looks ---
    plugin_dir = ROOT / "fusion"
    check(
        (plugin_dir / "skills" / "fusion" / "SKILL.md").exists(),
        "skill must live at fusion/skills/fusion/SKILL.md for auto-discovery",
    )
    for agent in REQUIRED_AGENTS:
        check(
            (plugin_dir / "agents" / f"{agent}.md").exists(),
            f"missing agent fusion/agents/{agent}.md — the skill's Panel Roster "
            f"names it, so shipping without it yields a seat that cannot start",
        )

    for agent in ARCHIVED_AGENTS:
        check(
            (plugin_dir / "archive" / f"{agent}.md").exists(),
            f"archived agent fusion/archive/{agent}.md is missing — it cannot be restored",
        )
        check(
            not (plugin_dir / "agents" / f"{agent}.md").exists(),
            f"archived agent {agent} is also under fusion/agents/ — the plugin would load it",
        )

    # --- the pinned models agree: seat.sh, the Panel Roster, the README ---
    seat_text = SEAT.read_text()
    rows = SEAT_ROW_RE.findall(seat_text)
    check(rows, "no go_id/vendor rows found in seat.sh — SEAT_ROW_RE stale?")
    pinned_go = {go for _, go, _ in rows}
    pinned_or = {f"{vendor}/{go}" for _, go, vendor in rows}

    skill_models, go_models = roster_seat_models(skill_text)
    check(skill_models, "no openrouter model IDs in the SKILL.md Panel Roster — regex stale?")
    compare(pinned_go, go_models, "SKILL.md Panel Roster (OpenCode Go)")
    compare(pinned_or, skill_models, "SKILL.md Panel Roster (OpenRouter fallbacks)")
    for model in sorted(pinned_go | pinned_or):
        check(model in readme_text, f"fusion/README.md never mentions {model}")
    check("opencode run" not in readme_text,
          "fusion/README.md still says seats run through `opencode run`; they run through pi")

    for seat, pin_re in PIN_RE.items():
        pin = pin_re.search(seat_text)
        check(pin, f"no {seat} pinned default in seat.sh — PIN_RE stale?")
        if pin:
            check(pin.group(1) in skill_text,
                  f"SKILL.md never names {seat}'s pinned default {pin.group(1)!r}")
            check(pin.group(1) in readme_text,
                  f"fusion/README.md never names {seat}'s pinned default {pin.group(1)!r}")

    # --- Claude and OpenAI never ride OpenRouter ---
    for _, go, vendor in rows:
        check(vendor not in FORBIDDEN_VENDORS,
              f"seat.sh would fall back to openrouter/{vendor}/{go} — Claude and "
              f"OpenAI models run only on their own CLIs")
    for path, text in ((SEAT, seat_text), (SKILL, skill_text), (PLUGIN_README, readme_text)):
        for route in sorted(set(FORBIDDEN_ROUTE_RE.findall(text))):
            check(False, f"{path.relative_to(ROOT)} names {route} — Claude and OpenAI "
                         f"models run only on their own CLIs, never on OpenRouter")

    # --- the one skill: loadable everywhere, reached by every harness ---
    front = FRONTMATTER_RE.match(skill_text)
    check(front, "SKILL.md has no YAML frontmatter — harnesses will not load it")
    meta = front.group(1) if front else ""
    declared = NAME_RE.search(meta)
    check(declared and declared.group(1) == SKILL_DIR.name,
          f"SKILL.md must declare `name: {SKILL_DIR.name}`, matching its directory")
    desc = re.search(r'^description:\s*"?(.*?)"?\s*$', meta, re.MULTILINE)
    check(desc and desc.group(1), "SKILL.md has no description — harnesses will not advertise it")
    if desc:
        check(len(desc.group(1)) <= DESCRIPTION_MAX,
              f"SKILL.md description is {len(desc.group(1))} chars; the limit is {DESCRIPTION_MAX}")
    check("scripts/seat.sh" in skill_text and "scripts/panel.sh" in skill_text,
          "SKILL.md does not reference scripts/seat.sh and scripts/panel.sh")
    for harness_dir in sorted((ROOT / "fusion").glob("*/skills/*")):
        rel = harness_dir.relative_to(ROOT)
        check(harness_dir.is_symlink() and harness_dir.resolve() == SKILL_DIR.resolve(),
              f"{rel} must be a symlink to {SKILL_DIR.relative_to(ROOT)} — one skill "
              f"for every harness, never a second copy")

    for name in SCRIPT_FILES:
        script = SCRIPTS / name
        rel = script.relative_to(ROOT)
        check(script.exists(), f"missing {rel} — the skill invokes it")
        check(script.exists() and os.access(script, os.X_OK), f"{rel} is not executable")
        # Every harness skill dir must reach the SAME runner, not a stale copy.
        for manifest in sorted((ROOT / "fusion").glob("*/skills/*/SKILL.md")):
            linked = manifest.parent / "scripts" / name
            check(linked.exists() and linked.resolve() == script.resolve(),
                  f"{linked.relative_to(ROOT)} does not resolve to {rel}")

    # --- installer covers every harness directory that ships skills ---
    check(INSTALLER.exists(), "missing install.sh — other harnesses cannot install skills")
    check(INSTALLER.exists() and os.access(INSTALLER, os.X_OK),
          "install.sh is not executable")
    if INSTALLER.exists():
        installer_text = INSTALLER.read_text()
        for harness in KNOWN_HARNESSES:
            check(re.search(rf"^\s*{harness}\)", installer_text, re.MULTILINE),
                  f"install.sh has no skills_dir_for case for harness {harness!r}")

    shopt = sorted(
        p.relative_to(ROOT / "fusion").parts[0]
        for p in (ROOT / "fusion").glob("*/skills/*/SKILL.md")
    )
    for harness in shopt:
        check(harness in KNOWN_HARNESSES,
              f"fusion/{harness}/skills/ ships a skill but {harness!r} is not a known "
              f"harness — add it to install.sh and KNOWN_HARNESSES")

    return report(skill_models, go_models)


def report(models=(), go_models=()):
    if failures:
        print(f"FAIL — {len(failures)} consistency problem(s):", file=sys.stderr)
        for f in failures:
            print(f"  - {f}", file=sys.stderr)
        return 1
    print(f"OK — manifests agree; {len(models)} pinned seat model(s) consistent "
          f"across seat.sh, the SKILL.md roster and the README; every harness "
          f"links the one skill; scripts and install.sh present")
    for m in sorted(models):
        print(f"  openrouter/{m}")
    for m in sorted(go_models):
        print(f"  opencode-go/{m}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
