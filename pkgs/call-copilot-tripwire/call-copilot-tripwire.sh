#!/usr/bin/env bash
# Hook entry point for pkgs/call-copilot-tripwire (bead call-copilot-729.41).
#
# WHY A WRAPPER: both harnesses read EXIT 2 as "deny", and exit 2 is also what
# python3 itself returns for a usage error (a bad shebang flag did exactly
# that in development) -- which would have denied EVERY shell command. So the
# classifier never signals with its exit code: it exits 0 and prints "DENY" on
# its first stdout line, then the reason. Only that turns into exit 2 here;
# every other outcome (crash, missing python, garbage) allows. Fail-open.
py="@python3@"
script="@script@"
case "$py" in @*) py=python3 ;; esac
case "$script" in @*) script="$(dirname "$0")/tripwire.py" ;; esac

out="$("$py" -I -S "$script" 2>/dev/null)"
rc=$?
if [ "$rc" -eq 0 ] && [ "${out%%$'\n'*}" = "DENY" ]; then
  printf '%s\n' "${out#*$'\n'}" >&2
  exit 2
fi
exit 0
