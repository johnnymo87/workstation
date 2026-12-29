#!/usr/bin/env python3
"""Tests for update-cfp-sources.py.

The bug under test is a SILENT one -- a crossed asset id/hash pair still
verifies in Nix and only fails on the affected machine at exec time -- so the
regression oracle here is "each block kept its OWN id and hash", not merely
"the script ran".

Run: python3 .github/scripts/test_update_cfp_sources.py
"""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("update-cfp-sources.py")
REAL_NIX = Path(__file__).resolve().parents[2] / "pkgs/claude-failover-proxy/default.nix"

spec = importlib.util.spec_from_file_location("update_cfp_sources", SCRIPT)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


FIXTURE = '''{
  lib,
}:

let
  version = "0.9.4";

  sources = {
    "aarch64-linux" = fetchurl {
      name = "claude-failover-proxy-${version}-linux-arm64";
      url = "https://api.github.com/repos/o/r/releases/assets/111";
      hash = "sha256-LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLQ=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
    };

    "aarch64-darwin" = fetchurl {
      name = "claude-failover-proxy-${version}-darwin-arm64";
      url = "https://api.github.com/repos/o/r/releases/assets/222";
      hash = "sha256-DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDQ=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
    };
  };

  shaperSources = {
    "aarch64-linux" = fetchurl {
      name = "cfp-shaper-${version}-linux-arm64";
      url = "https://api.github.com/repos/o/r/releases/assets/555";
      hash = "sha256-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSQ=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
    };

    "x86_64-linux" = fetchurl {
      name = "cfp-shaper-${version}-linux-x64";
      url = "https://api.github.com/repos/o/r/releases/assets/666";
      hash = "sha256-XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXQ=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
    };
  };
in
{ }
'''

NEW = {
    "aarch64-linux": ("333", "sha256-NEWLINUXNEWLINUXNEWLINUXNEWLINUXNEWLINUXXQ="),
    "aarch64-darwin": ("444", "sha256-NEWDARWINNEWDARWINNEWDARWINNEWDARWINNEWDQ="),
    "cfp-shaper-linux": ("777", "sha256-NEWSHAPERNEWSHAPERNEWSHAPERNEWSHAPERNEWSQ="),
    "cfp-shaper-x64": ("888", "sha256-NEWSHAPERX64NEWSHAPERX64NEWSHAPERX64NEWSHX6Q="),
}


class RewriteTest(unittest.TestCase):
    def test_each_block_keeps_its_own_id_and_hash(self) -> None:
        out = mod.rewrite(FIXTURE, "0.9.4", "0.9.5", NEW)

        sources_part, shaper_part = out.split("shaperSources")
        linux_block, darwin_block = sources_part.split('"aarch64-darwin"')
        shaper_linux_block, shaper_x64_block = shaper_part.split('"x86_64-linux"')

        self.assertIn("releases/assets/333", linux_block)
        self.assertIn(NEW["aarch64-linux"][1], linux_block)
        self.assertIn("releases/assets/444", darwin_block)
        self.assertIn(NEW["aarch64-darwin"][1], darwin_block)
        self.assertIn("releases/assets/777", shaper_linux_block)
        self.assertIn(NEW["cfp-shaper-linux"][1], shaper_linux_block)
        self.assertIn("releases/assets/888", shaper_x64_block)
        self.assertIn(NEW["cfp-shaper-x64"][1], shaper_x64_block)

        # None of the blocks bleed into each other
        blocks = {
            "aarch64-linux": linux_block,
            "aarch64-darwin": darwin_block,
            "cfp-shaper-linux": shaper_linux_block,
            "cfp-shaper-x64": shaper_x64_block,
        }
        for target, (asset_id, sri) in NEW.items():
            for other, block in blocks.items():
                if other != target:
                    self.assertNotIn(f"releases/assets/{asset_id}", block)
                    self.assertNotIn(sri, block)

    def test_four_blocks_rewritten_independently(self) -> None:
        """Explicit test that all four source blocks update independently."""
        out = mod.rewrite(FIXTURE, "0.9.4", "0.9.5", NEW)

        self.assertIn("releases/assets/333", out)
        self.assertIn("releases/assets/444", out)
        self.assertIn("releases/assets/777", out)
        self.assertIn("releases/assets/888", out)

        sources_part, shaper_part = out.split("shaperSources")
        linux_block, darwin_block = sources_part.split('"aarch64-darwin"')
        shaper_linux_block, shaper_x64_block = shaper_part.split('"x86_64-linux"')
        blocks = {
            "aarch64-linux": linux_block,
            "aarch64-darwin": darwin_block,
            "cfp-shaper-linux": shaper_linux_block,
            "cfp-shaper-x64": shaper_x64_block,
        }
        for target, (_, sri) in NEW.items():
            for other, block in blocks.items():
                if other != target:
                    self.assertNotIn(sri, block)

    def test_version_bumped_once(self) -> None:
        out = mod.rewrite(FIXTURE, "0.9.4", "0.9.5", NEW)
        self.assertIn('version = "0.9.5"', out)
        self.assertNotIn('version = "0.9.4"', out)

    def test_identical_hashes_across_targets_are_rejected(self) -> None:
        """A shared hash is the corruption signature, so refuse to write it."""
        same = "sha256-SAMESAMESAMESAMESAMESAMESAMESAMESAMESAMEBQ="
        with self.assertRaises(SystemExit):
            mod.rewrite(
                FIXTURE,
                "0.9.4",
                "0.9.5",
                {
                    "aarch64-linux": ("333", same),
                    "aarch64-darwin": ("444", "sha256-diff1="),
                    "cfp-shaper-linux": ("777", same),
                    "cfp-shaper-x64": ("888", "sha256-diff2="),
                },
            )

    def test_missing_block_is_fatal(self) -> None:
        with self.assertRaises(SystemExit):
            mod.rewrite_source(FIXTURE, "riscv64-linux", "999", "sha256-x")

    def test_wrong_current_version_is_fatal(self) -> None:
        with self.assertRaises(SystemExit):
            mod.rewrite(FIXTURE, "0.0.0", "0.9.5", NEW)

    def test_runs_against_the_real_default_nix(self) -> None:
        """Guards the block-delimiter assumption against real formatting."""
        text = REAL_NIX.read_text()
        current = text.split('version = "')[1].split('"')[0]
        out = mod.rewrite(text, current, "9.9.9", NEW)
        self.assertIn('version = "9.9.9"', out)
        self.assertIn("releases/assets/333", out)
        self.assertIn("releases/assets/444", out)
        self.assertIn("releases/assets/777", out)
        self.assertIn("releases/assets/888", out)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False, verbosity=2).result.wasSuccessful() else 1)
