# em-curator-tree: a checkout of its own for each eternal-machinery curator (devbox).
#
# WHY. The curators used to run from the primary root (~/projects/eternal-machinery),
# which is also the code the live game stack boots from. That went wrong both ways:
#   - the root was behind main in the curator's paths, so due runs skipped, for up to
#     eight hours, and a character met people her books did not know yet (192 skipped
#     ticks from 12-17 to 12-31, eternal-machinery bead qxhmj);
#   - the nightly runs fast-forwarded the root under a running stack, unapplied
#     migrations included (eternal-machinery bead ff9xk).
# So each curator has a detached worktree of its own, put at origin/main before a run.
# Nothing here changes the root's files, index or branch: only `git fetch` (its
# origin/main) and the worktree list. The runner of the live window moves the root.
#
# USAGE: tree="$(em-curator-tree NAME)" [--existing]
#   Prints the path. NAME is one curator (journal, skill, persona), and the caller
#   holds that curator's lock, so nobody moves a tree under a run. `--existing` keeps
#   a tree that is there at the commit it has, with no fetch (for a cheap look every
#   ten minutes); without a tree it makes one.
#   Exit 10: git fetch failed. Exit 11: the tree could not be made or moved.
#
# The tree is a machine's: edits to its tracked files are overwritten. A tree that was
# removed or broken is made again. Two things stay the root's: the Python venv
# (bin/agentos-venv), passed as AGENTOS_VENV_PYTHON, and the tapes, which git ignores
# and every curator reads at log/sessions of its own code (the fact check fails, and a
# run holds, without them), so the tree has a link there.
{ pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-curator-tree" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -uo pipefail
      PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.findutils pkgs.git pkgs.openssh ]}:$PATH"

      NAME="''${1:-}"
      case "$NAME" in ""|*[!a-z-]*) echo "usage: em-curator-tree NAME [--existing]" >&2; exit 2 ;; esac
      ROOT="''${EM_CURATOR_ROOT:-$HOME/projects/eternal-machinery}"
      TREE="''${EM_CURATOR_TREES:-$HOME/.local/state/em-curator-trees}/$NAME"
      REF=refs/remotes/origin/main

      # No hooks: the root's (prek, devenv) are for a person's checkout. `-C TREE` would
      # answer for an enclosing repo if TREE were not one, so its top is compared.
      g() { git -c core.hooksPath=/dev/null "$@"; }
      usable() { [ "$(g -C "$TREE" rev-parse --show-toplevel 2>/dev/null)" = "$(realpath -m "$TREE")" ] && g -C "$TREE" rev-parse --verify --quiet HEAD >/dev/null; }

      if [ "''${2:-}" = --existing ] && usable; then
        printf '%s\n' "$TREE"
        exit 0
      fi

      timeout 120 git -C "$ROOT" fetch --quiet origin main >&2 || { echo "em-curator-tree: git fetch origin main failed in $ROOT" >&2; exit 10; }

      if ! usable; then
        rm -rf -- "$TREE"
        mkdir -p "$(dirname "$TREE")"
        # --force: the path may still be listed for a tree that was deleted by hand.
        g -C "$ROOT" worktree add --quiet --force --detach "$TREE" "$REF" >&2 || { echo "em-curator-tree: could not make $TREE" >&2; exit 11; }
      fi
      # A run killed in the middle of a git command leaves the index lock behind. The
      # caller's lock says no other run is there.
      rm -f -- "$(g -C "$TREE" rev-parse --absolute-git-dir)/index.lock"
      if ! g -C "$TREE" checkout --quiet --force --detach "$REF" >&2 \
         || ! g -C "$TREE" diff --quiet "$REF" --; then
        echo "em-curator-tree: could not put $TREE at origin/main" >&2
        exit 11
      fi
      mkdir -p "$TREE/log" && ln -sfn "$ROOT/log/sessions" "$TREE/log/sessions"
      if [ -z "$(find -L "$TREE/log/sessions" -type f -print -quit 2>/dev/null)" ]; then
        echo "em-curator-tree: no tapes at $ROOT/log/sessions" >&2
        exit 11
      fi
      printf '%s\n' "$TREE"
    '';
  };
}
