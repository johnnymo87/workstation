# goose-shell-guard: AST-based shell guard (mvdan.cc/sh/v3) refusing backtick
# command substitution everywhere and unsafe expansions in bd/gh/git prose args
# (bead workstation-iw47).
#
# Invoked by:
#   - pkgs/goose-tool-shell (GOOSE_SHELL on cloudbox/devbox goose-serve)
#   - pkgs/ro-shell (read-only subagent roles)
#   - users/dev/breakglass.nix (Claude Code PreToolUse Bash hook on devbox)
#
# Fail-open contract:
#   - check-bash / check-cmd exit 86 ONLY on intentional policy refusal (stderr).
#     Every other non-zero exit (Go runtime fatal exit 2, missing binary 127,
#     OOM 137, signals) is ignored by callers so the guard never bricks a shell.
#   - claude-hook ALWAYS exits 0 and signals refusal via structured JSON on stdout.
# Operator controls (all under ~/.local/state/goose-shell-guard, or
# $GOOSE_SHELL_GUARD_STATE_DIR):
#   - Kill switch (instant rollback, no restart):
#       touch ~/.local/state/goose-shell-guard/disabled
#   - Per-rule mode file (~/.local/state/goose-shell-guard/mode):
#       one default mode (`enforce` | `log-only` | `off`) and/or per-rule
#       overrides (`backticks=enforce`, `prose_cmdsubst=log-only`,
#       `prose_paramexp=log-only`, `unquoted_heredoc=enforce`).
#   - Privacy-safe capped logs (5 MiB rotating, hashes/lengths/pos only, zero
#     command text): events.jsonl and parse-errors.jsonl.
{ lib, buildGoModule }:

buildGoModule {
  pname = "goose-shell-guard";
  version = "0.1.0";

  src = ./src;

  vendorHash = "sha256-3um8dMIGFVymu9dBNWxw9s844RSu2NIYmveVONZcHbI=";

  checkPhase = ''
    runHook preCheck
    go test -v ./...
    runHook postCheck
  '';

  ldflags = [ "-s" "-w" ];

  meta = {
    description = "AST-based shell guard refusing backticks and unsafe prose expansions in agent tool shells";
    license = lib.licenses.mit;
    mainProgram = "goose-shell-guard";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
