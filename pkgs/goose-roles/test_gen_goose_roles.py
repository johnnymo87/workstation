#!/usr/bin/env python3
import json, os, sys, tempfile, unittest
import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_goose_roles as g

RO = """---
description: Read-only advisor (opus-5-5 model) — architecture
mode: subagent
model: anthropic/claude-opus-5-5
variant: high
permission:
  write: deny
  edit: deny
  bash:
    "*": allow
---
You advise.
"""
RW = """---
description: Implementer — does one task
mode: subagent
model: anthropic/claude-sonnet-5-5
tools:
  datadog*: false
---
You implement.
"""
EXAMPLES = """---
description: |
  Use this agent when a step is done. Examples: <example>Context: x user: "y"</example>
model: anthropic/claude-sonnet-5-5
permission:
  write: deny
  edit: deny
---
Review.
"""
KW = dict(ro_shell_cmd="/nix/store/x-ro-shell/bin/ro-shell", provider="gcp_vertex_ai",
          opus_model="claude-opus-5-5", sonnet_model="gemini-helium")

DEFAULT_TWINS = {
    "astra": {
        "provider": "codex_lb",
        "model": "gpt-6-astra",
        "modelPattern": "gpt-[a-z0-9.-]+",
    },
    "fable": {
        "provider": None,
        "model": "claude-fable-5-2",
        "modelPattern": "claude-[a-z0-9.-]+",
        "tagStripPrefix": "claude-",
    },
}


class GenTest(unittest.TestCase):
    def test_read_only_role(self):
        r = g.build_role("oracle", RO, **KW)
        self.assertEqual(r["settings"], {"goose_provider": "gcp_vertex_ai", "goose_model": "claude-opus-5-5",
                                         "max_turns": 80, "thinking_effort": "high"})
        self.assertEqual(r["description"], "Read-only advisor — architecture")
        exts = {e["name"]: e for e in r["extensions"]}
        self.assertEqual(set(exts), {"developer", "analyze", "skills", "ro-shell"})
        self.assertEqual(exts["developer"]["available_tools"], ["tree", "read_image"])
        self.assertEqual(exts["ro-shell"]["cmd"], KW["ro_shell_cmd"])
        self.assertEqual(exts["ro-shell"]["available_tools"], ["shell"])
        self.assertTrue(r["instructions"].startswith("You advise."))
        self.assertIn("read-only", r["instructions"])
        self.assertIn("throwaway repos you create under $TMPDIR (your private scratch dir) are unrestricted, except pushing to non-local remotes", r["instructions"])
        self.assertIn("environment limitation, not as a test failure", r["instructions"])

    def test_implementer_role(self):
        r = g.build_role("implementer", RW, **KW)
        exts = {e["name"]: e for e in r["extensions"]}
        self.assertEqual(set(exts), {"developer", "analyze", "skills"})
        self.assertNotIn("available_tools", exts["developer"])

    def test_max_turns_per_role(self):
        # goose's subagent default is 25 turns; every real SDD run on 2026-11-16 took more.
        self.assertEqual(g.build_role("implementer", RW, **KW)["settings"]["max_turns"], 250)
        for src in (RO, EXAMPLES):
            self.assertEqual(g.build_role("x", src, **KW)["settings"]["max_turns"], 80)

    def test_every_role_thinks_high(self):
        # A medium worker lead must not drag its roles down (workstation-6w7i.20).
        for src in (RO, RW, EXAMPLES):
            self.assertEqual(g.build_role("x", src, **KW)["settings"]["thinking_effort"], "high")

    def test_no_role_gets_summon(self):
        for src in (RO, RW, EXAMPLES):
            names = [e["name"] for e in g.build_role("x", src, **KW)["extensions"]]
            self.assertNotIn("summon", names)

    def test_examples_stripped_from_description(self):
        self.assertEqual(g.build_role("cr", EXAMPLES, **KW)["description"], "Use this agent when a step is done.")

    def test_inconsistent_permissions_rejected(self):
        bad = RO.replace("  edit: deny\n", "")
        with self.assertRaises(g.GenError):
            g.build_role("x", bad, **KW)

    def test_template_syntax_rejected(self):
        for tok in ("{{", "{%", "{#"):
            with self.subTest(tok=tok), self.assertRaises(g.GenError):
                g.build_role("x", RO.replace("You advise.", f"bad {tok} x"), **KW)

    def test_unknown_model_rejected(self):
        with self.assertRaises(g.GenError):
            g.build_role("x", RO.replace("anthropic/claude-opus-5-5", "openai/gpt-6-astra"), **KW)

    def test_twin_roles_generation(self):
        base_role = g.build_role("oracle", RO, **KW)
        for provider in ("gcp_vertex_ai", "anthropic"):
            kw = dict(KW, provider=provider)
            # astra twin
            r_astra = g.build_role("oracle", RO, twin="astra", twin_cfg=DEFAULT_TWINS["astra"], **kw)
            self.assertEqual(r_astra["title"], "oracle-astra")
            self.assertEqual(r_astra["settings"]["goose_provider"], "codex_lb")
            self.assertEqual(r_astra["settings"]["goose_model"], "gpt-6-astra")
            self.assertEqual(r_astra["settings"]["max_turns"], 80)
            self.assertEqual(r_astra["settings"]["thinking_effort"], "high")
            self.assertEqual(r_astra["instructions"], base_role["instructions"])
            self.assertEqual(r_astra["extensions"], base_role["extensions"])
            self.assertIn("CAUTION — use this gpt-6-astra variant ONLY when the user explicitly asks for it; otherwise default to oracle", r_astra["description"])

            # fable twin
            r_fable = g.build_role("oracle", RO, twin="fable", twin_cfg=DEFAULT_TWINS["fable"], **kw)
            self.assertEqual(r_fable["title"], "oracle-fable")
            self.assertEqual(r_fable["settings"]["goose_provider"], provider)
            self.assertEqual(r_fable["settings"]["goose_model"], "claude-fable-5-2")
            self.assertEqual(r_fable["settings"]["max_turns"], 80)
            self.assertEqual(r_fable["settings"]["thinking_effort"], "high")
            self.assertEqual(r_fable["instructions"], base_role["instructions"])
            self.assertEqual(r_fable["extensions"], base_role["extensions"])
            self.assertIn("CAUTION — use this fable-5-2 variant ONLY when the user explicitly asks for it; otherwise default to oracle", r_fable["description"])

    def test_data_driven_new_twin_family_and_provider_gating(self):
        # Adding a new family (e.g. gemini) is one table entry with no Python edits.
        # Hosts that do not configure gcp_vertex_ai (devbox) skip it automatically.
        agents = os.environ.get("GOOSE_ROLES_AGENTS_DIR")
        if not agents:
            self.skipTest("set GOOSE_ROLES_AGENTS_DIR")
        twins = dict(DEFAULT_TWINS, gemini={
            "provider": "gcp_vertex_ai",
            "model": "gemini-4-argon",
        })
        out_vertex = tempfile.mkdtemp()
        g.generate(agents, out_vertex, g.ROLES, twins=twins,
                   available_providers=["gcp_vertex_ai", "codex_lb"], **KW)
        vertex_files = set(os.listdir(os.path.join(out_vertex, "roles")))
        self.assertIn("oracle-gemini.yaml", vertex_files)
        self.assertIn("adversarial-reviewer-gemini.yaml", vertex_files)
        with open(os.path.join(out_vertex, "roles", "oracle-gemini.yaml")) as fh:
            rg = yaml.safe_load(fh)
        self.assertEqual(rg["settings"]["goose_provider"], "gcp_vertex_ai")
        self.assertEqual(rg["settings"]["goose_model"], "gemini-4-argon")
        self.assertIn("CAUTION — use this gemini-4-argon variant ONLY when the user explicitly asks for it; otherwise default to oracle", rg["description"])

        out_devbox = tempfile.mkdtemp()
        g.generate(agents, out_devbox, g.ROLES, twins=twins,
                   available_providers=["anthropic", "codex_lb"],
                   **dict(KW, provider="anthropic", sonnet_model="claude-sonnet-5-5"))
        devbox_files = set(os.listdir(os.path.join(out_devbox, "roles")))
        self.assertNotIn("oracle-gemini.yaml", devbox_files)
        self.assertNotIn("adversarial-reviewer-gemini.yaml", devbox_files)
        self.assertIn("oracle-astra.yaml", devbox_files)
        self.assertIn("oracle-fable.yaml", devbox_files)

    def test_twin_validation_rejects_bad_configs(self):
        for bad_twins in (
            {"bad-name": {"provider": None, "model": "x"}},
            {"ok": {"provider": None, "model": ""}},
            {"ok": {"provider": "", "model": "x"}},
            {"ok": {"provider": None, "model": "x", "modelPattern": "[unclosed"}},
        ):
            with self.subTest(bad_twins=bad_twins), self.assertRaises(g.GenError):
                g.validate_twins(bad_twins)
        with self.assertRaises(g.GenError):
            g.build_role("oracle", RO, twin="astra",
                         twin_cfg={"provider": "codex_lb", "model": "claude-opus-5-5", "modelPattern": "gpt-[a-z0-9.-]+"},
                         **KW)
        with self.assertRaises(g.GenError):
            g.build_role("oracle", RO, twin="gemini",
                         twin_cfg={"provider": "anthropic", "model": "gemini-4-argon"},
                         **dict(KW, provider="anthropic"))

    def test_twin_source_without_opus_pin_dies(self):
        for bad_src in (RW, RO.replace("anthropic/claude-opus-5-5", "anthropic/claude-sonnet-5-5"),
                        RO.replace("anthropic/claude-opus-5-5", "openai/gpt-6-astra")):
            with self.subTest(src=bad_src):
                with self.assertRaises(g.GenError):
                    g.build_role("oracle", bad_src, twin="astra", twin_cfg=DEFAULT_TWINS["astra"], **KW)
                with self.assertRaises(g.GenError):
                    g.build_role("oracle", bad_src, twin="fable", twin_cfg=DEFAULT_TWINS["fable"], **KW)

    def test_base_role_rejects_gpt_model(self):
        # map_model accepts gpt-* ids ONLY for twins whose modelPattern allows them, never for base roles
        with self.assertRaises(g.GenError):
            g.build_role("oracle", RO, **dict(KW, opus_model="gpt-6-astra"))

    def test_gemini_worker_model(self):
        # cloudbox: sonnet-tier roles run Gemini on gcp_vertex_ai.
        kw = dict(KW, sonnet_model="gemini-helium")
        self.assertEqual(g.build_role("implementer", RW, **kw)["settings"]["goose_model"], "gemini-helium")
        self.assertEqual(g.build_role("oracle", RO, **kw)["settings"]["goose_model"], "claude-opus-5-5")

    def test_gemini_needs_vertex_provider(self):
        # The anthropic provider (devbox) cannot serve Gemini; the role would fail every delegate.
        with self.assertRaises(g.GenError):
            g.build_role("implementer", RW, **dict(KW, provider="anthropic", sonnet_model="gemini-helium"))

    def test_unscoped_recipe_is_read_only_set(self):
        u = g.build_unscoped(KW["ro_shell_cmd"])
        self.assertEqual(sorted(e["name"] for e in u["extensions"]), ["analyze", "developer", "ro-shell", "skills"])

    def test_real_assets(self):
        agents = os.environ.get("GOOSE_ROLES_AGENTS_DIR")
        if not agents:
            self.skipTest("set GOOSE_ROLES_AGENTS_DIR")
        out = tempfile.mkdtemp()
        g.generate(agents, out, g.ROLES, twins=DEFAULT_TWINS,
                   available_providers=["gcp_vertex_ai", "codex_lb"], **KW)
        expected_roles = sorted(
            list(g.ROLES)
            + [f"{b}-astra" for b in g.TWIN_BASES]
            + [f"{b}-fable" for b in g.TWIN_BASES]
        )
        files = sorted(os.listdir(os.path.join(out, "roles")))
        self.assertEqual(files, sorted(f"{r}.yaml" for r in expected_roles))
        for role in expected_roles:
            with open(os.path.join(out, "roles", f"{role}.yaml")) as fh:
                r = yaml.safe_load(fh)
            ro = "ro-shell" in [e["name"] for e in r["extensions"]]
            self.assertEqual(ro, role != "implementer", role)
            self.assertEqual(r["settings"]["max_turns"], 80 if ro else 250, role)
            expected_effort = "low" if role == "spec-reviewer" else "high"
            self.assertEqual(r["settings"]["thinking_effort"], expected_effort, role)
        self.assertTrue(os.path.isfile(os.path.join(out, "unscoped.yaml")))

    def test_unreachable_provider_rejected(self):
        # The recipe provider outranks every fallback, so a typo must fail the build.
        argv = sys.argv
        sys.argv = ["gen", "--agents-dir", "x", "--out", "y", "--ro-shell-cmd", "z",
                    "--provider", "gcp_vertex", "--opus-model", "m", "--sonnet-model", "m",
                    "--twins-json", "t.json"]
        try:
            with self.assertRaises(SystemExit):
                g.main()
        finally:
            sys.argv = argv

    def _load_deployed_twins(self):
        raw = os.environ.get("DEPLOYED_TWINS_JSON")
        if not raw:
            self.skipTest("set DEPLOYED_TWINS_JSON")
        return json.loads(raw)

    def test_role_thinking_effort(self):
        # Per T6 benchmark (2026-12-20-sdd-helium-benchmark.md, private workstation-notes repo):
        # spec-reviewer on gcp_vertex_ai (gemini-helium) gets low thinking effort;
        # implementer, code-reviewer, oracle, adversarial-reviewer (and twins) get high.
        # On anthropic (devbox), all roles keep high (R5 scope fence).
        vertex_kw = dict(KW, provider="gcp_vertex_ai", sonnet_model="gemini-helium", opus_model="claude-opus-5-5")
        anthropic_kw = dict(KW, provider="anthropic", sonnet_model="claude-sonnet-5-5", opus_model="claude-opus-5-5")

        # gcp_vertex_ai (cloudbox)
        self.assertEqual(g.build_role("spec-reviewer", RW, **vertex_kw)["settings"]["thinking_effort"], "low")
        for role, src in [("implementer", RW), ("code-reviewer", EXAMPLES), ("oracle", RO), ("adversarial-reviewer", RO)]:
            self.assertEqual(g.build_role(role, src, **vertex_kw)["settings"]["thinking_effort"], "high", role)

        # twins on gcp_vertex_ai get high
        for twin_name in ("astra", "fable"):
            r_twin = g.build_role("oracle", RO, twin=twin_name, twin_cfg=DEFAULT_TWINS[twin_name], **vertex_kw)
            self.assertEqual(r_twin["settings"]["thinking_effort"], "high", f"oracle-{twin_name}")
            r_adv_twin = g.build_role("adversarial-reviewer", RO, twin=twin_name, twin_cfg=DEFAULT_TWINS[twin_name], **vertex_kw)
            self.assertEqual(r_adv_twin["settings"]["thinking_effort"], "high", f"adversarial-reviewer-{twin_name}")

        # anthropic (devbox) — all roles remain high
        for role, src in [("spec-reviewer", RW), ("implementer", RW), ("code-reviewer", EXAMPLES), ("oracle", RO), ("adversarial-reviewer", RO)]:
            self.assertEqual(g.build_role(role, src, **anthropic_kw)["settings"]["thinking_effort"], "high", f"devbox-{role}")
        for twin_name in ("astra", "fable"):
            r_twin = g.build_role("oracle", RO, twin=twin_name, twin_cfg=DEFAULT_TWINS[twin_name], **anthropic_kw)
            self.assertEqual(r_twin["settings"]["thinking_effort"], "high", f"devbox-oracle-{twin_name}")

    def test_deployed_roles_model_per_host(self):
        # The sonnet-tier roles mirror the host's worker tier: cloudbox Gemini
        # via the gateway; devbox claude-sonnet-5-5 (Jonathan 2026-11-23,
        # workstation-6w7i.29). oracle/adversarial-reviewer: Opus on both.
        # Twins are derived from DEPLOYED_TWINS_JSON (users/dev/agent-twin-models.nix)
        # so bumping a twin pin or adding a family needs zero Python edits.
        missing = [k for k in ("DEPLOYED_ROLES_DEVBOX", "DEPLOYED_ROLES_CLOUDBOX") if not os.environ.get(k)]
        if missing:
            self.skipTest(f"set {', '.join(missing)}")
        twins = self._load_deployed_twins()
        sonnet_tier = {"implementer", "code-reviewer", "spec-reviewer"}
        host_cfg = {
            "DEPLOYED_ROLES_CLOUDBOX": ("gcp_vertex_ai", {"gcp_vertex_ai", "codex_lb"}, "gemini-helium", "claude-opus-5-6"),
            "DEPLOYED_ROLES_DEVBOX": ("anthropic", {"anthropic", "codex_lb"}, "claude-sonnet-5-5", "claude-opus-5-6"),
        }
        for var, (base_provider, avail, sonnet_model, opus_model) in host_cfg.items():
            roles_dir = os.path.join(os.environ[var], "roles")
            expected = {r: (sonnet_model if r in sonnet_tier else opus_model) for r in g.ROLES}
            for twin_name, cfg in twins.items():
                resolved_provider = cfg.get("provider") or base_provider
                if resolved_provider in avail:
                    for base in g.TWIN_BASES:
                        expected[f"{base}-{twin_name}"] = cfg["model"]
            self.assertEqual(sorted(os.listdir(roles_dir)), sorted(f"{r}.yaml" for r in expected), var)
            for role, want_model in expected.items():
                with self.subTest(host=var, role=role):
                    with open(os.path.join(roles_dir, f"{role}.yaml")) as fh:
                        self.assertEqual(yaml.safe_load(fh)["settings"]["goose_model"], want_model)

    def test_deployed_roles_thinking_effort_per_host(self):
        missing = [k for k in ("DEPLOYED_ROLES_DEVBOX", "DEPLOYED_ROLES_CLOUDBOX") if not os.environ.get(k)]
        if missing:
            self.skipTest(f"set {', '.join(missing)}")
        # cloudbox: spec-reviewer is low, all other roles are high
        cloudbox_dir = os.path.join(os.environ["DEPLOYED_ROLES_CLOUDBOX"], "roles")
        for fname in os.listdir(cloudbox_dir):
            if not fname.endswith(".yaml"):
                continue
            role_name = fname[:-5]
            with open(os.path.join(cloudbox_dir, fname)) as fh:
                data = yaml.safe_load(fh)
            want = "low" if role_name == "spec-reviewer" else "high"
            self.assertEqual(data["settings"]["thinking_effort"], want, f"cloudbox {role_name}")

        # devbox: all roles must be high (R5 scope fence)
        devbox_dir = os.path.join(os.environ["DEPLOYED_ROLES_DEVBOX"], "roles")
        for fname in os.listdir(devbox_dir):
            if not fname.endswith(".yaml"):
                continue
            role_name = fname[:-5]
            with open(os.path.join(devbox_dir, fname)) as fh:
                data = yaml.safe_load(fh)
            self.assertEqual(data["settings"]["thinking_effort"], "high", f"devbox {role_name}")

    def test_deployed_roles_provider_per_host(self):
        # What home-manager actually deploys on each host (flake check wiring):
        # devbox has no Vertex, so its roles must not name gcp_vertex_ai.
        # Twin providers are derived from DEPLOYED_TWINS_JSON.
        host_cfg = {
            "DEPLOYED_ROLES_DEVBOX": ("anthropic", {"anthropic", "codex_lb"}),
            "DEPLOYED_ROLES_CLOUDBOX": ("gcp_vertex_ai", {"gcp_vertex_ai", "codex_lb"}),
        }
        missing = [k for k in host_cfg if not os.environ.get(k)]
        if missing:
            self.skipTest(f"set {', '.join(missing)}")
        twins = self._load_deployed_twins()
        for var, (base_provider, avail) in host_cfg.items():
            roles_dir = os.path.join(os.environ[var], "roles")
            expected = {r: base_provider for r in g.ROLES}
            for twin_name, cfg in twins.items():
                resolved_provider = cfg.get("provider") or base_provider
                if resolved_provider in avail:
                    for base in g.TWIN_BASES:
                        expected[f"{base}-{twin_name}"] = resolved_provider
            for role, want_provider in expected.items():
                with self.subTest(host=var, role=role):
                    with open(os.path.join(roles_dir, f"{role}.yaml")) as fh:
                        r = yaml.safe_load(fh)
                    self.assertEqual(r["settings"]["goose_provider"], want_provider)


if __name__ == "__main__":
    unittest.main(verbosity=2)
