#!/usr/bin/env python3
"""Generate goose role recipes from the agent role .md files (assets/agents/roles).

Read-only class comes from the source's own `permission: {write: deny, edit: deny}`,
so a new reviewer is read-only by construction. Every unexpected shape dies
(house style: the Nix build fails rather than shipping a degraded role).
Twin families are data-driven from users/dev/agent-twin-models.nix (passed as
--twins-json): adding a new family is one Nix entry, with no Python edits.
Design: docs/plans/2026-10-20-goose-subagent-roles-design.md
"""
import argparse
import json
import os
import re
import sys

import yaml

ROLES = ["oracle", "adversarial-reviewer", "code-reviewer", "spec-reviewer", "implementer"]
TWIN_BASES = ["oracle", "adversarial-reviewer"]

DEFAULT_TWIN_MODEL_PATTERN = r"[a-z0-9][a-z0-9.-]*"
TWIN_NAME_PATTERN = r"[a-z0-9]+"

READ_ONLY_NOTE = """

## Running under goose (read-only role)

You are a delegated goose subagent in a read-only role. You have no write or edit
tool. Your `shell` tool is ro-shell: git is limited to read-only subcommands and
anything else is refused. Do not try to work around the refusal.
throwaway repos you create under $TMPDIR (your private scratch dir) are unrestricted, except pushing to non-local remotes;
test scripts that need git in other places may fail here — report that as an environment limitation, not as a test failure.
You cannot ask the caller questions mid-task, so state your assumptions and proceed.
Your final message is your whole report to the caller."""

IMPLEMENTER_NOTE = """

## Running under goose

You are a delegated goose subagent. You cannot ask the caller questions mid-task.
If the task is ambiguous or blocked, stop and report what you need instead of guessing.
Your final message is your whole report to the caller."""

# settings.max_turns outranks GOOSE_SUBAGENT_MAX_TURNS (summon.rs build_task_config;
# only the delegate call's own max_turns beats it). goose's built-in default is 25,
# and all 48 real SDD subagent runs on 2026-11-16 needed more (workstation-e0vz).
# Bounded on purpose: a runaway delegate should stop, not run to 1000.
IMPLEMENTER_MAX_TURNS = 250
READ_ONLY_MAX_TURNS = 80

DEFAULT_THINKING_EFFORT = "high"

# settings.thinking_effort (goose fork patch, workstation-6w7i.20) overrides the
# effort a delegate would otherwise inherit from its lead (INHERITED_SESSION_PARAM_KEYS).
#
# Per T6 benchmark (2026-12-20-sdd-helium-benchmark.md § 1 & § 6, private workstation-notes repo):
# spec-reviewer achieved 8/8 (100% precision/recall) at low thinking effort in 12.8s
# (3.5x faster than high at 45.4s, 6.9x faster than Flash at 88.4s) at $0.038/run.
# All other SDD roles (implementer, code-reviewer, oracle, adversarial-reviewer)
# run high thinking effort for maximum architectural depth, reasoning pauses, and
# edge-case detection. Twin roles (oracle-*, adversarial-reviewer-*) inherit their
# base role's high thinking effort.
#
# Scope fence (R5): spec-reviewer runs at "low" ONLY for Gemini models on
# gcp_vertex_ai. On the anthropic provider (devbox, claude-sonnet-5-5), all roles
# remain at "high" so devbox has zero diff in its generated role YAML files.
ROLE_THINKING_EFFORT = {
    "oracle": "high",
    "adversarial-reviewer": "high",
    "code-reviewer": "high",
    "implementer": "high",
    "spec-reviewer": "low",
}


def resolve_thinking_effort(role, role_model, role_provider):
    base_role = role
    for base in TWIN_BASES:
        if role.startswith(f"{base}-"):
            base_role = base
            break
    effort = ROLE_THINKING_EFFORT.get(base_role, DEFAULT_THINKING_EFFORT)
    # R5 scope fence: anthropic / non-Gemini models (e.g. devbox claude-sonnet-5-5)
    # remain at high so devbox has zero diff in generated role YAMLs.
    if effort == "low" and not role_model.startswith("gemini-"):
        return "high"
    return effort


class GenError(Exception):
    pass


def split_frontmatter(text):
    if not text.startswith("---\n"):
        raise GenError("no frontmatter")
    end = text.find("\n---\n", 4)
    if end < 0:
        raise GenError("unterminated frontmatter")
    return yaml.safe_load(text[4:end]) or {}, text[end + 5:]


def validate_twins(twins):
    if not isinstance(twins, dict):
        raise GenError(f"twins must be a mapping, got {type(twins).__name__}")
    for name, cfg in twins.items():
        if not isinstance(name, str) or not re.fullmatch(TWIN_NAME_PATTERN, name):
            raise GenError(f"invalid twin name {name!r} (must match {TWIN_NAME_PATTERN})")
        if not isinstance(cfg, dict):
            raise GenError(f"twin {name!r} config must be a mapping")
        model = cfg.get("model")
        if not isinstance(model, str) or not model:
            raise GenError(f"twin {name!r} requires non-empty string 'model'")
        prov = cfg.get("provider")
        if prov is not None and (not isinstance(prov, str) or not prov):
            raise GenError(f"twin {name!r} 'provider' must be null or a non-empty string")
        pat = cfg.get("modelPattern")
        if pat is not None:
            if not isinstance(pat, str) or not pat:
                raise GenError(f"twin {name!r} 'modelPattern' must be a non-empty string")
            try:
                re.compile(pat)
            except re.error as e:
                raise GenError(f"twin {name!r} invalid modelPattern {pat!r}: {e}") from e
        strip = cfg.get("tagStripPrefix")
        if strip is not None and not isinstance(strip, str):
            raise GenError(f"twin {name!r} 'tagStripPrefix' must be a string")


def map_model(model, opus_model, sonnet_model, provider, *, twin_name=None, twin_cfg=None):
    if twin_cfg is not None:
        if not re.fullmatch(r"anthropic/claude-opus-\d+(?:-\d+)*", model or ""):
            raise GenError(f"{twin_name} twin requires source pin anthropic/claude-opus-*, got {model!r}")
        target = twin_cfg.get("model")
        pattern = twin_cfg.get("modelPattern") or DEFAULT_TWIN_MODEL_PATTERN
        if not re.fullmatch(pattern, target or ""):
            raise GenError(f"unexpected {twin_name} target model {target!r} (must match {pattern!r})")
        if target.startswith("gemini-") and provider != "gcp_vertex_ai":
            raise GenError(f"{target} needs provider gcp_vertex_ai, not {provider}")
        return target
    elif re.fullmatch(r"anthropic/claude-opus-\d+(?:-\d+)*", model or ""):
        target = opus_model
    elif re.fullmatch(r"anthropic/claude-sonnet-\d+(?:-\d+)*", model or ""):
        target = sonnet_model
    else:
        raise GenError(f"unmapped model {model!r}")
    # Gemini is reachable only through Vertex (gcp_vertex_ai); a Gemini role on the
    # anthropic provider would fail every delegate, with no fallback.
    if target.startswith("gemini-") and provider != "gcp_vertex_ai":
        raise GenError(f"{target} needs provider gcp_vertex_ai, not {provider}")
    if not re.fullmatch(r"(?:claude|gemini)-[a-z0-9.-]+", target):
        raise GenError(f"unexpected target model {target!r}")
    return target


def is_read_only(fm):
    perm = fm.get("permission") or {}
    w, e = perm.get("write"), perm.get("edit")
    if w == "deny" and e == "deny":
        return True
    if w is None and e is None:
        return False
    raise GenError(f"inconsistent write/edit permissions: write={w!r} edit={e!r}")


def clean_description(desc):
    d = str(desc).split("<example>")[0]
    d = re.sub(r"\s*Examples:\s*$", "", d.strip())
    d = re.sub(r"\s*\((?:opus|sonnet|fable|gpt)[^)]*model\)", "", d)
    d = re.sub(r"\s+", " ", d).strip()
    if not d:
        raise GenError("empty description")
    return d


def ro_extensions(ro_shell_cmd):
    return [
        {"type": "platform", "name": "developer", "available_tools": ["tree", "read_image"]},
        {"type": "platform", "name": "analyze"},
        {"type": "platform", "name": "skills"},
        # timeout: 600 matches ro_shell.py MAX_TIMEOUT=540 (gives 60s headroom for clean timeout)
        {"type": "stdio", "name": "ro-shell", "cmd": ro_shell_cmd, "args": [], "timeout": 600,
         "description": "Read-only shell", "available_tools": ["shell"]},
    ]


def rw_extensions():
    return [{"type": "platform", "name": n} for n in ("developer", "analyze", "skills")]


def _assert_extensions(exts):
    for e in exts:
        if "available_tools" in e and not e["available_tools"]:
            raise GenError(f"{e['name']}: empty available_tools means ALL tools")
        if e["name"] == "summon":
            raise GenError("roles must not get summon")


def build_role(role, text, *, ro_shell_cmd, provider, opus_model, sonnet_model,
               twin=None, twin_cfg=None):
    fm, body = split_frontmatter(text)
    for tok in ("{{", "{%", "{#"):
        if tok in body:
            raise GenError(f"{role}: body contains template syntax {tok!r}")

    ro = is_read_only(fm)
    exts = ro_extensions(ro_shell_cmd) if ro else rw_extensions()
    _assert_extensions(exts)

    clean_desc = clean_description(fm.get("description", ""))

    if twin is not None:
        if role not in TWIN_BASES:
            raise GenError(f"unsupported twin base {role!r}")
        if twin_cfg is None:
            raise GenError(f"missing twin config for {twin!r}")
        validate_twins({twin: twin_cfg})
        title = f"{role}-{twin}"
        role_provider = twin_cfg.get("provider") or provider
        role_model = map_model(fm.get("model"), opus_model, sonnet_model, role_provider,
                               twin_name=twin, twin_cfg=twin_cfg)
        strip_prefix = twin_cfg.get("tagStripPrefix") or ""
        tag = role_model.removeprefix(strip_prefix) if strip_prefix else role_model
        caution = f"CAUTION — use this {tag} variant ONLY when the user explicitly asks for it; otherwise default to {role}"
        desc = f"{clean_desc.rstrip('.')}. {caution}"
    else:
        title = role
        desc = clean_desc
        role_provider = provider
        role_model = map_model(fm.get("model"), opus_model, sonnet_model, role_provider)

    return {
        "version": "1.0.0",
        "title": title,
        "description": desc,
        "instructions": body.strip() + (READ_ONLY_NOTE if ro else IMPLEMENTER_NOTE),
        "extensions": exts,
        "settings": {"goose_provider": role_provider,
                     "goose_model": role_model,
                     "max_turns": READ_ONLY_MAX_TURNS if ro else IMPLEMENTER_MAX_TURNS,
                     "thinking_effort": resolve_thinking_effort(role, role_model, role_provider)},
    }


def build_unscoped(ro_shell_cmd):
    exts = ro_extensions(ro_shell_cmd)
    _assert_extensions(exts)
    return {
        "version": "1.0.0",
        "title": "unscoped delegate",
        "description": "Extension set for delegates that declare none (GOOSE_SUBAGENT_DEFAULT_RECIPE)",
        "instructions": "Read-only delegated task." + READ_ONLY_NOTE,
        "extensions": exts,
    }


def _dump(obj, path):
    with open(path, "w") as fh:
        yaml.safe_dump(obj, fh, sort_keys=False, allow_unicode=True, width=1000)


def generate(agents_dir, out_dir, roles, twin_bases=TWIN_BASES, twins=None,
             available_providers=None, **kw):
    twins = twins or {}
    validate_twins(twins)
    avail = set(available_providers) if available_providers is not None else None
    os.makedirs(os.path.join(out_dir, "roles"), exist_ok=True)
    for role in roles:
        with open(os.path.join(agents_dir, f"{role}.md")) as fh:
            text = fh.read()
        recipe = build_role(role, text, **kw)
        _dump(recipe, os.path.join(out_dir, "roles", f"{role}.yaml"))
        if role in twin_bases:
            for twin_name, twin_cfg in twins.items():
                resolved_provider = twin_cfg.get("provider") or kw["provider"]
                if avail is not None and resolved_provider not in avail:
                    continue
                twin_recipe = build_role(role, text, twin=twin_name, twin_cfg=twin_cfg, **kw)
                _dump(twin_recipe, os.path.join(out_dir, "roles", f"{role}-{twin_name}.yaml"))
    _dump(build_unscoped(kw["ro_shell_cmd"]), os.path.join(out_dir, "unscoped.yaml"))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--agents-dir", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--ro-shell-cmd", required=True)
    # Only providers some host here can actually reach: a typo would otherwise
    # ship roles every delegate fails on (the recipe provider has no fallback).
    p.add_argument("--provider", default="gcp_vertex_ai", choices=["gcp_vertex_ai", "anthropic"])
    p.add_argument("--opus-model", required=True)
    p.add_argument("--sonnet-model", required=True)
    p.add_argument("--twins-json", required=True,
                   help="Path to JSON file encoding users/dev/agent-twin-models.nix")
    p.add_argument("--available-providers", default=None,
                   help="Comma-separated providers configured on this host; twins whose resolved "
                        "provider is absent are skipped.")
    a = p.parse_args()
    try:
        with open(a.twins_json) as fh:
            twins = json.load(fh)
        avail = (
            [x.strip() for x in a.available_providers.split(",") if x.strip()]
            if a.available_providers is not None
            else None
        )
        generate(a.agents_dir, a.out, ROLES, twins=twins, available_providers=avail,
                 ro_shell_cmd=a.ro_shell_cmd, provider=a.provider,
                 opus_model=a.opus_model, sonnet_model=a.sonnet_model)
    except (GenError, OSError, json.JSONDecodeError) as e:
        sys.exit(f"gen_goose_roles: {e}")


if __name__ == "__main__":
    main()
