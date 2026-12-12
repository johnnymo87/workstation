# call-copilot tripwire: a PreToolUse hook (goose plugin + Claude Code
# break-glass) that refuses agent shell commands minting a call-copilot login
# ticket or reading its secrets. Bead call-copilot-729.41; see tripwire.py for
# the rules and what this is not, and call-copilot-tripwire.sh for why the
# exit-code contract lives in a wrapper. Deployed by
# users/dev/call-copilot-tripwire.nix.
{ lib, runCommand, python3, bash }:

runCommand "call-copilot-tripwire" {
  meta = {
    description = "Fail-open PreToolUse hook refusing agent commands that mint call-copilot login tickets or read its secrets";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
    mainProgram = "call-copilot-tripwire";
  };
} ''
  mkdir -p $out/bin $out/libexec/call-copilot-tripwire
  cp ${./tripwire.py} $out/libexec/call-copilot-tripwire/tripwire.py
  { echo "#!${bash}/bin/bash"; tail -n +2 ${./call-copilot-tripwire.sh}; } \
    | sed -e "s|@python3@|${python3}/bin/python3|" \
          -e "s|@script@|$out/libexec/call-copilot-tripwire/tripwire.py|" \
    > $out/bin/call-copilot-tripwire
  chmod +x $out/bin/call-copilot-tripwire
''
