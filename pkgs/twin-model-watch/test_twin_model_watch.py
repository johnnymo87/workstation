#!/usr/bin/env python3
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import twin_model_watch as w


SAMPLE_NIX = """# Header comment
let
  codexLb = import ./codex-lb-models.nix;
in
{
  astra = {
    provider = codexLb.provider;
    model = "gpt-6-astra";
    modelPattern = "gpt-[a-z0-9.-]+";
    watch = {
      source = "codex_lb";
      pattern = "^gpt-(\\\\d+(?:[.-]\\\\d+)*)-astra$";
    };
  };
  fable = {
    provider = null; # comment with { brace }
    model = "claude-fable-5-2";
    modelPattern = "claude-[a-z0-9.-]+";
    tagStripPrefix = "claude-";
    watch = {
      source = "anthropic";
      pattern = "^claude-fable-(\\\\d+(?:-\\\\d+)*)$";
    };
  };
}
"""


class TwinModelWatchTest(unittest.TestCase):
    def test_parse_version(self):
        self.assertEqual(w.parse_version("5"), (5,))
        self.assertEqual(w.parse_version("5-2"), (5, 2))
        self.assertEqual(w.parse_version("6.3"), (6, 3))
        self.assertEqual(w.parse_version("6-3"), (6, 3))
        self.assertEqual(w.parse_version("6.0"), (6,))
        self.assertGreater(w.parse_version("5-10"), w.parse_version("5-2"))
        self.assertGreater(w.parse_version("6.3"), w.parse_version("6"))
        with self.assertRaises(ValueError):
            w.parse_version("5-2-beta")

    def test_find_newer_model_anthropic_fable(self):
        pat = r"^claude-fable-(\d{1,3}(?:-\d{1,3})*)$"
        # Current live list (including dated snapshot of 5-2): no newer canonical release
        live = [
            "claude-fable-5-2",
            "claude-fable-5-2-20261201",
            "claude-fable-5-1",
            "claude-fable-5",
            "claude-opus-5-5",
        ]
        self.assertIsNone(w.find_newer_model("claude-fable-5-2", pat, live))
        # Newer 5-3 and 5-10 appear -> picks 5-10 (numeric compare, not lexicographic)
        newer = live + ["claude-fable-5-3", "claude-fable-5-10", "claude-fable-5-10-20261201"]
        self.assertEqual(w.find_newer_model("claude-fable-5-2", pat, newer), "claude-fable-5-10")

    def test_find_newer_model_codex_lb_astra(self):
        pat = r"^gpt-(\d+(?:[.-]\d+)*)-astra$"
        # Real current codex-lb models (no gpt-6-*-astra yet)
        live = ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5"]
        self.assertIsNone(w.find_newer_model("gpt-6-astra", pat, live))
        # Both dot and dash styles handled
        self.assertEqual(
            w.find_newer_model("gpt-6-astra", pat, live + ["gpt-6-astra", "gpt-6.3-astra"]),
            "gpt-6.3-astra",
        )
        self.assertEqual(
            w.find_newer_model("gpt-6-astra", pat, live + ["gpt-6-3-astra"]),
            "gpt-6-3-astra",
        )
        # 6.0 is NOT newer than 6
        self.assertIsNone(w.find_newer_model("gpt-6-astra", pat, ["gpt-6.0-astra"]))

    def test_find_newer_model_rejects_bad_pattern(self):
        with self.assertRaises(ValueError):
            w.find_newer_model("claude-fable-5-2", r"^claude-fable-5-2$", [])
        with self.assertRaises(ValueError):
            w.find_newer_model("wrong-id", r"^claude-fable-(\d+(?:-\d+)*)$", [])

    def test_rewrite_nix_file_single_and_multi(self):
        out = w.rewrite_nix_file(SAMPLE_NIX, {"fable": ("claude-fable-5-2", "claude-fable-5-3")})
        self.assertIn('model = "claude-fable-5-3";', out)
        self.assertIn('model = "gpt-6-astra";', out)
        self.assertNotIn('model = "claude-fable-5-2";', out)

        out2 = w.rewrite_nix_file(SAMPLE_NIX, {
            "astra": ("gpt-6-astra", "gpt-6.3-astra"),
            "fable": ("claude-fable-5-2", "claude-fable-5-3"),
        })
        self.assertIn('model = "gpt-6.3-astra";', out2)
        self.assertIn('model = "claude-fable-5-3";', out2)

    def test_rewrite_nix_file_fails_loud_on_mismatch(self):
        with self.assertRaises(ValueError):
            w.rewrite_nix_file(SAMPLE_NIX, {"fable": ("claude-fable-9-9", "claude-fable-10-0")})
        with self.assertRaises(ValueError):
            w.rewrite_nix_file(SAMPLE_NIX, {"nonexistent": ("a", "b")})

    def test_compute_bumps_skips_down_provider_cleanly(self):
        twins = {
            "astra": {
                "provider": "codex_lb",
                "model": "gpt-6-astra",
                "watch": {"source": "codex_lb", "pattern": r"^gpt-(\d+(?:[.-]\d+)*)-astra$"},
            },
            "fable": {
                "provider": None,
                "model": "claude-fable-5-2",
                "watch": {"source": "anthropic", "pattern": r"^claude-fable-(\d+(?:-\d+)*)$"},
            },
        }
        def fail_codex():
            raise ConnectionRefusedError("codex-lb not running")
        fetchers = {
            "codex_lb": fail_codex,
            "anthropic": lambda: ["claude-fable-5-2", "claude-fable-5-3"],
        }
        bumps, statuses, ok_cnt, total_cnt = w.compute_bumps(twins, fetchers)
        self.assertEqual(bumps, {"fable": ("claude-fable-5-2", "claude-fable-5-3")})
        self.assertIn("skipped (codex_lb unavailable", statuses["astra"])
        self.assertEqual((ok_cnt, total_cnt), (1, 2))

    def test_branch_and_title_formatting(self):
        bumps = {"fable": ("claude-fable-5-2", "claude-fable-5-3")}
        self.assertEqual(w.make_branch_name(bumps), "auto/model-bump-fable-claude-fable-5-3")
        self.assertEqual(w.make_pr_title(bumps), "[NO-JIRA] twin-models: bump fable -> claude-fable-5-3")

    def test_validate_new_model_rejects_unsafe_ids(self):
        for bad in ('claude-fable-5-3"; x = "', "claude-${foo}", "claude fable", "UPPER", ""):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                w.rewrite_nix_file(SAMPLE_NIX, {"fable": ("claude-fable-5-2", bad)})
        with self.assertRaises(ValueError):
            w.rewrite_nix_file(
                SAMPLE_NIX,
                {"fable": ("claude-fable-5-2", "gpt-9-wrong")},
                twins={"fable": {"modelPattern": "claude-[a-z0-9.-]+"}},
            )

    def test_rewrite_real_agent_twin_models_nix(self):
        nix_path = os.environ.get("TWIN_MODELS_NIX")
        twins_json = os.environ.get("TWIN_MODELS_JSON")
        if not nix_path or not twins_json:
            self.skipTest("set TWIN_MODELS_NIX and TWIN_MODELS_JSON")
        with open(nix_path) as fh:
            real_text = fh.read()
        twins = json.loads(twins_json)
        for name, cfg in twins.items():
            watch = cfg.get("watch")
            if not watch:
                continue
            # Current pinned model must match its own watch pattern.
            self.assertIsNone(w.find_newer_model(cfg["model"], watch["pattern"], [cfg["model"]]))
            # Simulated bump of this twin rewrites cleanly on the real Nix file.
            bumped = cfg["model"] + "-99" if "-" in cfg["model"] else cfg["model"] + ".99"
            rewritten = w.rewrite_nix_file(real_text, {name: (cfg["model"], bumped)}, twins=twins)
            self.assertIn(f'model = "{bumped}";', rewritten)
            self.assertNotEqual(rewritten, real_text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
