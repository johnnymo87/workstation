package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func hasRule(vs []Violation, rule RuleID) bool {
	for _, v := range vs {
		if v.Rule == rule {
			return true
		}
	}
	return false
}

func TestBackticksAnywhere(t *testing.T) {
	// Sanitized fixtures covering the 12-16 prod incident + all 14 real Rule 1 corpus shapes.
	mustRefuse := []struct {
		name string
		cmd  string
	}{
		{"12-16 bd note backtick incident", "bd note mono-1234 \"Run `gcloud iam service-accounts keys disable KEY` after deploy\""},
		{"bd update --append-notes backticks", "bd update proj-1 --append-notes \"Updated `config.yaml` and ran `systemctl restart`\""},
		{"git commit -m backticks", "git commit -m \"Fix `foo` in bar\""},
		{"gh pr create --body backticks", "gh pr create --title \"T\" --body \"Touches `a.nix`\""},
		{"gh api -f body backticks", "gh api -X POST repos/o/r/pulls/1/comments/2/replies -f body=\"Fixed in `sig_on_signal`\""},
		{"unquoted backtick cmdsubst", "echo `uname -s`"},
		{"unquoted heredoc backticks", "cat <<EOF\nRun `date` now\nEOF"},
		{"sw message backticks", "./sw message ses_abc \"Check `foo` please\""},
		{"rg double-quoted backtick", "rg -i \"foo`?.`?bar\" src/"},
		{"python3 -c double-quoted backticks", "python3 -c \"print(`id`)\""},
		{"backtick inside $(...) cmdsubst", "id=$(bd create --title \"T\" --description \"see `foo`\")"},
		{"nested backtick in if", "if true; then echo \"`whoami`\"; fi"},
	}
	for _, tc := range mustRefuse {
		t.Run("refuse/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if !hasRule(vs, RuleBackticks) {
				t.Fatalf("expected RuleBackticks, got %+v", vs)
			}
		})
	}

	mustAllow := []struct {
		name string
		cmd  string
	}{
		{"single-quoted backticks", "echo 'Run `gcloud delete` safely'"},
		{"single-quoted heredoc bd note --stdin", "bd note proj-1 --stdin <<'EOF'\nRun `gcloud iam service-accounts keys delete KEY` and $(rm -rf /)\nEOF"},
		{"double-quoted heredoc delimiter", "bd note proj-1 --stdin <<\"EOF\"\nRun `gcloud delete`\nEOF"},
		{"backslash-quoted heredoc delimiter", "bd note proj-1 --stdin <<\\EOF\nRun `gcloud delete`\nEOF"},
		{"dash single-quoted heredoc", "bd note proj-1 --stdin <<-'EOF'\n\tRun `gcloud delete`\nEOF"},
		{"escaped backticks in double quotes", "echo \"literal \\`backticks\\`\""},
		{"backticks in shell comment", "# mention `gcloud delete` in comment\necho ok"},
		{"modern $(...) in normal command", "sha=$(git rev-parse HEAD) && echo \"$sha\""},
	}
	for _, tc := range mustAllow {
		t.Run("allow/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if len(vs) != 0 {
				t.Fatalf("expected 0 violations, got %+v", vs)
			}
		})
	}
}

func TestProseCmdSubstAndExemptions(t *testing.T) {
	mustRefuse := []struct {
		name string
		cmd  string
		want string // expected substring in safe idiom
	}{
		{"bd note $(cat file)", `bd note proj-1 "$(cat /tmp/note.md)"`, "--stdin"},
		{"bd comment $(cat file)", `bd comment proj-1 "$(cat /tmp/c.md)"`, "--stdin"},
		{"bd comments add $(cat file)", `bd comments add proj-1 "$(cat /tmp/c.md)"`, "--stdin"},
		{"bd update --append-notes $(cat file)", `bd update proj-1 --append-notes "$(cat /tmp/n.md)"`, "bd note"},
		{"bd update --notes $(bd show)", `bd update proj-1 --notes "$(bd show proj-1 --json)"`, "bd note"},
		{"bd create -d $(cat file)", `bd create "Title" -d "$(cat /tmp/d.md)"`, "--body-file -"},
		{"bd create --description=$(cat file)", `bd create "Title" --description="$(cat /tmp/d.md)"`, "--body-file -"},
		{"bd update --design $(cat file)", `bd update proj-1 --design "$(cat /tmp/r.md)"`, "--design-file -"},
		{"bd close --reason $(date)", `bd close proj-1 --reason "Done at $(date)"`, "--reason-file -"},
		{"bd close -r$(date) attached", `bd close proj-1 -r"Done $(date)"`, "--reason-file -"},
		{"gh pr create --body $(git log)", `gh pr create --title "T" --body "$(git log -1 --format=%b)"`, "--body-file -"},
		{"gh pr comment -b $(cat file)", `gh pr comment 12 -b "$(cat /tmp/b.md)"`, "--body-file -"},
		{"gh pr review --body=$(cat file)", `gh pr review 12 --comment --body="$(cat /tmp/r.md)"`, "--body-file -"},
		{"gh pr close -c $(date)", `gh pr close 12 -c "Closed $(date)"`, "cat <<'EOF'"},
		{"gh pr merge --body $(cat file)", `gh pr merge 12 --body "$(cat /tmp/m.md)"`, "--body-file -"},
		{"gh release create -n $(cat file)", `gh release create v1 -n "$(cat /tmp/n.md)"`, "--notes-file -"},
		{"gh api -f body=$(cat file)", `gh api -X POST repos/o/r/issues/1/comments -f body="$(cat /tmp/r.md)"`, "-F body=@-"},
		{"gh api -fbody=$(cat file) attached", `gh api -X POST repos/o/r/issues/1/comments -fbody="$(cat /tmp/r.md)"`, "-F body=@-"},
		{"gh api --raw-field=body=$(date)", `gh api -X POST repos/o/r/issues/1/comments --raw-field=body="at $(date)"`, "-F body=@-"},
		{"git commit -m $(cat file)", `git commit -m "$(cat /tmp/msg.txt)"`, "git commit -F -"},
		{"git -C /repo commit -am $(date)", `git -C /repo commit -am "built $(date)"`, "git commit -F -"},
		{"git commit -m$(date) attached", `git commit -m"built $(date)"`, "git commit -F -"},
		{"git tag -am $(date)", `git tag -am "rel $(date)" v1.0`, "git tag -F -"},
		{"git notes add -m $(date)", `git notes add -m "note $(date)"`, "git notes -F -"},
		{"unquoted $(...) in prose arg", `bd note proj-1 $(cat /tmp/note.md)`, "--stdin"},
		{"arithmetic $((1+1)) in prose arg", `git commit -m "fix $((1+1)) bugs"`, "git commit -F -"},
		{"env wrapper around bd", `env BEADS_DIR=/tmp/.beads bd note proj-1 "$(cat /tmp/n.md)"`, "--stdin"},
		{"timeout wrapper around gh", `timeout 30 gh pr create --title "T" --body "$(cat /tmp/b.md)"`, "--body-file -"},
		{"bd create --acceptance $(cat file)", `bd create "T" --acceptance "$(cat /tmp/a.md)"`, "cat <<'EOF'"},
		{"bd create positional title $(cmd)", `bd create -t task -p 1 "Fix $(uname)"`, "single quotes"},
	}
	for _, tc := range mustRefuse {
		t.Run("refuse/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if !hasRule(vs, RuleProseCmdSubst) {
				t.Fatalf("expected RuleProseCmdSubst, got %+v", vs)
			}
			msg := vs[0].FormatMessage()
			if !strings.Contains(msg, tc.want) {
				t.Fatalf("expected message to contain %q, got:\n%s", tc.want, msg)
			}
		})
	}

	// Safe idioms and exemptions that MUST PASS.
	mustAllow := []struct {
		name string
		cmd  string
	}{
		{"$(cat <<'EOF') in git commit -m", "git commit -m \"$(cat <<'EOF'\nFix `foo` and $100\nEOF\n)\""},
		{"$(cat <<'EOF') in bd update --notes", "bd update proj-1 --notes \"$(cat <<'EOF'\nReplaced notes with `cmd`\nEOF\n)\""},
		{"$(cat <<'EOF') in bd create --acceptance", "bd create \"T\" --acceptance \"$(cat <<'EOF'\nAll tests pass\nEOF\n)\""},
		{"$(cat <<-'EOF') dash heredoc", "gh pr create --title \"T\" --body \"$(cat <<-'EOF'\n\tBody text\nEOF\n)\""},
		{"bd note --stdin <<'EOF'", "bd note proj-1 --stdin <<'EOF'\nBody with `cmd` and $(foo) and $100\nEOF"},
		{"bd create --body-file - <<'EOF'", "bd create \"Title\" --body-file - <<'EOF'\nDesc\nEOF"},
		{"gh pr create --body-file - <<'EOF'", "gh pr create --title 'T' --body-file - <<'EOF'\nBody\nEOF"},
		{"gh api -F body=@- <<'EOF'", "gh api -X POST repos/o/r/issues/1/comments -F body=@- <<'EOF'\nBody\nEOF"},
		{"git commit -F - <<'EOF'", "git commit -F - <<'EOF'\nSubject\nEOF"},
		{"git revert -m 1 (not a message flag!)", "git revert -m \"$(echo 1)\" abc123"},
		{"gh pr view -q with $(...)", "gh pr view 12 --json title -q \"$(echo .title)\""},
		{"plain double-quoted prose without expansions", `git commit -m "Simple fix for issue #12!"`},
		{"single-quoted $(...) in prose", `bd note proj-1 'Mentioned $(rm -rf /) safely'`},
		{"non-prose command $(cat file)", `curl -H "Authorization: Bearer $(cat /run/secrets/tok)" https://example.com`},
	}
	for _, tc := range mustAllow {
		t.Run("allow/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if len(vs) != 0 {
				t.Fatalf("expected 0 violations, got %+v", vs)
			}
		})
	}
}

func TestProseParamExpPolicy(t *testing.T) {
	mustRefuse := []struct {
		name string
		cmd  string
	}{
		{"dollar amount $100/yr", `bd create "T" -d "Costs $100/yr"`},
		{"dollar amount $17.40/$1,500", `bd note proj-1 "Spend today $17.40/$1,500"`},
		{"dollar amount $0.86", `bd note proj-1 "Baseline $0.86/run"`},
		{"secret var leak $DD_PAT", `gh pr create --title "T" --body "Uses $DD_PAT for metrics"`},
		{"mixed $SHORT_SHA in gh api body", `gh api -X POST repos/o/r/issues/1/comments -f body="Fixed in ${SHORT_SHA}"`},
		{"mixed $PR_URL in bd note", `bd note proj-1 "Opened $PR_URL"`},
		{"pure special param $0", `bd note proj-1 "$0"`},
		{"pure special param $?", `bd note proj-1 "$?"`},
		{"bd create positional title with $60", `bd create -t task "Withdraw $60-100/mo estimate"`},
		{"unquoted mixed $VAR", `bd note proj-1 opened-$PR_URL`},
	}
	for _, tc := range mustRefuse {
		t.Run("refuse/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if !hasRule(vs, RuleProseParamExp) {
				t.Fatalf("expected RuleProseParamExp, got %+v", vs)
			}
		})
	}

	mustAllow := []struct {
		name string
		cmd  string
	}{
		{"pure $BODY in bd note", `bd note proj-1 "$BODY"`},
		{"pure $3 in bd create helper fn", `f() { bd create -t task -p "$1" "$2" -d "$3"; }`},
		{"pure $BODY in gh api -f body=", `gh api -X POST repos/o/r/issues/1/comments -f body="$BODY"`},
		{"pure $BODY in gh api -f \"body=$BODY\"", `gh api -X POST repos/o/r/issues/1/comments -f "body=$BODY"`},
		{"pure $DESC in --description=", `bd update proj-1 --description="$DESC"`},
		{"pure $MSG in git commit -m", `git commit -m "$MSG"`},
		{"escaped dollar in double quotes", `bd note proj-1 "Costs \$100/yr and uses \$DD_PAT"`},
		{"single-quoted dollar", `bd note proj-1 'Costs $100/yr and uses $DD_PAT'`},
		{"gh pr view -q with $n", `gh pr view "$n" --json state -q "\"$n \(.state)\""`},
		{"git log --format with $d", `git log -1 --format="$d %cs %h" origin/main`},
		{"bd create --parent $EPIC (non-prose flag)", `bd create -t task --parent "$EPIC" "Plain title"`},
	}
	for _, tc := range mustAllow {
		t.Run("allow/"+tc.name, func(t *testing.T) {
			vs, err := AnalyzeCommand(tc.cmd)
			if err != nil {
				t.Fatalf("unexpected parse error: %v", err)
			}
			if len(vs) != 0 {
				t.Fatalf("expected 0 violations, got %+v", vs)
			}
		})
	}
}

func TestUnquotedHeredocOnBdGhGit(t *testing.T) {
	// Unquoted heredoc with $(...) on bd/gh/git -> refused.
	vs, err := AnalyzeCommand("bd note proj-1 --stdin <<EOF\nRan $(gcloud delete)\nEOF")
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if !hasRule(vs, RuleUnquotedHeredoc) {
		t.Fatalf("expected RuleUnquotedHeredoc, got %+v", vs)
	}

	// Unquoted heredoc with ONLY $VAR on gh api -> allowed (explicit interpolation escape hatch).
	vs, err = AnalyzeCommand("gh api -X POST repos/o/r/pulls/1/reviews --input - <<EOF\n{\"commit_id\":\"$SHA\"}\nEOF")
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if len(vs) != 0 {
		t.Fatalf("expected 0 violations for $VAR-only unquoted heredoc, got %+v", vs)
	}
}

func TestFailOpenOnParseErrorAndPrivacySafeLogging(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("GOOSE_SHELL_GUARD_STATE_DIR", dir)

	// Real corpus parse-error shapes, including inputs where mvdan.cc/sh embeds
	// raw tokens into ParseError.Text (e.g. `[[ $a ghp_SECRETTOKEN123 $b ]]`).
	broken := []string{
		`GH_TOKEN=ghp_SUPERSECRET1234567890 grep -n "fun ` + "`" + `" file.kt`,
		`[[ $a ghp_SECRETTOKEN123 $b ]]`,
		`declare -A m=([a.b]=1)`,
		`echo "unclosed`,
	}
	for _, cmd := range broken {
		var out, errBuf bytes.Buffer
		rc := run([]string{"check-bash", "--", "-c", cmd}, strings.NewReader(""), &out, &errBuf)
		if rc != 0 {
			t.Fatalf("expected fail-open exit 0 for %q, got %d (stderr=%q)", cmd, rc, errBuf.String())
		}
		if out.Len() != 0 || errBuf.Len() != 0 {
			t.Fatalf("expected silent fail-open, got stdout=%q stderr=%q", out.String(), errBuf.String())
		}
	}

	raw, err := os.ReadFile(filepath.Join(dir, "parse-errors.jsonl"))
	if err != nil {
		t.Fatalf("expected parse-errors.jsonl to exist: %v", err)
	}
	for _, secret := range []string{"SUPERSECRET", "SECRETTOKEN123", "ghp_"} {
		if strings.Contains(string(raw), secret) {
			t.Fatalf("parse-errors.jsonl leaked command token %q! got:\n%s", secret, string(raw))
		}
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) != len(broken) {
		t.Fatalf("expected %d parse error log lines, got %d", len(broken), len(lines))
	}
}

func TestKillSwitchAndPerRuleModes(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("GOOSE_SHELL_GUARD_STATE_DIR", dir)

	// 1. Default enforce: backticks -> exit 86, event logged.
	var out, errBuf bytes.Buffer
	rc := run([]string{"check-bash", "--", "-c", "echo `id`"}, strings.NewReader(""), &out, &errBuf)
	if rc != RefusalExitCode {
		t.Fatalf("expected exit %d, got %d", RefusalExitCode, rc)
	}
	if out.Len() != 0 {
		t.Fatalf("guard must never write to stdout on check-bash refusal, got %q", out.String())
	}
	if !strings.Contains(errBuf.String(), "goose-shell-guard: refused (backticks)") {
		t.Fatalf("unexpected stderr: %q", errBuf.String())
	}

	// 2. Per-rule mode: backticks=enforce, prose_paramexp=log-only.
	if err := os.WriteFile(filepath.Join(dir, "mode"), []byte("backticks=enforce\nprose_paramexp=log-only\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	errBuf.Reset()
	rc = run([]string{"check-bash", "--", "-c", `bd note x "Costs $100"`}, strings.NewReader(""), &out, &errBuf)
	if rc != 0 {
		t.Fatalf("expected log-only prose_paramexp to exit 0, got %d", rc)
	}
	rc = run([]string{"check-bash", "--", "-c", "echo `id`"}, strings.NewReader(""), &out, &errBuf)
	if rc != RefusalExitCode {
		t.Fatalf("expected backticks to remain enforced, got %d", rc)
	}

	// Check events.jsonl logged both refused and would-refuse without command text.
	evRaw, err := os.ReadFile(filepath.Join(dir, "events.jsonl"))
	if err != nil {
		t.Fatalf("events.jsonl missing: %v", err)
	}
	if !strings.Contains(string(evRaw), `"action":"would-refuse"`) || !strings.Contains(string(evRaw), `"action":"refused"`) {
		t.Fatalf("unexpected events.jsonl:\n%s", string(evRaw))
	}

	// 3. Kill switch: disabled file allows everything.
	if err := os.WriteFile(filepath.Join(dir, "disabled"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	errBuf.Reset()
	rc = run([]string{"check-bash", "--", "-c", "echo `id`"}, strings.NewReader(""), &out, &errBuf)
	if rc != 0 {
		t.Fatalf("expected disabled kill switch to exit 0, got %d", rc)
	}
}

func TestClaudeHookProtocol(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("GOOSE_SHELL_GUARD_STATE_DIR", dir)

	// Refusal -> exit 0 + structured JSON deny on stdout.
	var out, errBuf bytes.Buffer
	in := `{"tool_name":"Bash","tool_input":{"command":"bd note x \"run ` + "`id`" + `\""}}`
	rc := run([]string{"claude-hook"}, strings.NewReader(in), &out, &errBuf)
	if rc != 0 {
		t.Fatalf("claude-hook must always exit 0, got %d", rc)
	}
	var resp claudeHookOutput
	if err := json.Unmarshal(out.Bytes(), &resp); err != nil {
		t.Fatalf("invalid JSON on stdout: %v (raw=%q)", err, out.String())
	}
	if resp.HookSpecificOutput.PermissionDecision != "deny" {
		t.Fatalf("expected deny, got %+v", resp)
	}
	if !strings.Contains(resp.HookSpecificOutput.PermissionDecisionReason, "backticks") {
		t.Fatalf("expected backticks reason, got %q", resp.HookSpecificOutput.PermissionDecisionReason)
	}

	// Safe command -> exit 0 + empty stdout.
	out.Reset()
	in = `{"tool_name":"Bash","tool_input":{"command":"bd note x --stdin <<'EOF'\nrun ` + "`id`" + `\nEOF"}}`
	rc = run([]string{"claude-hook"}, strings.NewReader(in), &out, &errBuf)
	if rc != 0 || out.Len() != 0 {
		t.Fatalf("expected allow (rc=0, empty stdout), got rc=%d stdout=%q", rc, out.String())
	}

	// Non-Bash tool -> exit 0 + empty stdout.
	out.Reset()
	in = `{"tool_name":"Write","tool_input":{"command":"echo ` + "`id`" + `"}}`
	rc = run([]string{"claude-hook"}, strings.NewReader(in), &out, &errBuf)
	if rc != 0 || out.Len() != 0 {
		t.Fatalf("expected non-Bash allow, got rc=%d stdout=%q", rc, out.String())
	}

	// Malformed JSON -> fail open (rc=0, empty stdout).
	out.Reset()
	rc = run([]string{"claude-hook"}, strings.NewReader("{not json"), &out, &errBuf)
	if rc != 0 || out.Len() != 0 {
		t.Fatalf("expected malformed JSON fail-open, got rc=%d stdout=%q", rc, out.String())
	}
}

func TestExtractBashCommand(t *testing.T) {
	cases := []struct {
		args []string
		want string
		ok   bool
	}{
		{[]string{"-c", "echo hi"}, "echo hi", true},
		{[]string{"-c", "echo $1", "_", "arg1"}, "echo $1", true},
		{[]string{"-lc", "echo hi"}, "echo hi", true},
		{[]string{"-e", "-o", "pipefail", "-c", "echo hi"}, "echo hi", true},
		{[]string{"script.sh"}, "", false},
		{[]string{}, "", false},
		{[]string{"-c"}, "", false},
		{[]string{"-o"}, "", false},
	}
	for _, tc := range cases {
		got, ok := extractBashCommand(tc.args)
		if ok != tc.ok || got != tc.want {
			t.Errorf("extractBashCommand(%v) = (%q, %v), want (%q, %v)", tc.args, got, ok, tc.want, tc.ok)
		}
	}
}

func TestDanglingWrapperFlagsDoNotPanic(t *testing.T) {
	for _, cmd := range []string{"env -u", "nice -n", "timeout -s", "env -C", "timeout 5"} {
		if _, err := AnalyzeCommand(cmd); err != nil {
			t.Fatalf("unexpected parse error for %q: %v", cmd, err)
		}
	}
}
