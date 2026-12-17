package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
)

// RefusalExitCode is the single reserved exit code that tells goose-tool-shell
// and ro-shell "this command was intentionally refused by policy". Every other
// non-zero exit code (Go runtime fatal exit 2, missing binary 127, OOM 137,
// signals) is treated as fail-open by the callers.
const RefusalExitCode = 86

const maxHookInputBytes = 4 * 1024 * 1024

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, stdin io.Reader, stdout, stderr io.Writer) (exitCode int) {
	stateDir := resolveStateDir()
	defer func() {
		if r := recover(); r != nil {
			logParseError(stateDir, "panic", "", false, fmt.Sprintf("%T", r), "")
			exitCode = 0
		}
	}()

	if len(args) == 0 {
		return 0
	}

	switch args[0] {
	case "check-bash":
		bashArgs := args[1:]
		if len(bashArgs) > 0 && bashArgs[0] == "--" {
			bashArgs = bashArgs[1:]
		}
		cmd, ok := extractBashCommand(bashArgs)
		if !ok || cmd == "" {
			return 0
		}
		if msg, refused := evaluateCommand(cmd, stateDir); refused {
			fmt.Fprintln(stderr, msg)
			return RefusalExitCode
		}
		return 0

	case "check-cmd":
		if len(args) < 2 || args[1] == "" {
			return 0
		}
		if msg, refused := evaluateCommand(args[1], stateDir); refused {
			fmt.Fprintln(stderr, msg)
			return RefusalExitCode
		}
		return 0

	case "claude-hook":
		return runClaudeHook(stdin, stdout, stateDir)

	default:
		// Unknown subcommand: fail open so we never brick a caller.
		return 0
	}
}

// extractBashCommand finds the command string passed to `bash ... -c <cmd> ...`.
// Fast path: goose always invokes `$GOOSE_SHELL -c <command_line>`.
func extractBashCommand(args []string) (string, bool) {
	if len(args) >= 2 && args[0] == "-c" {
		return args[1], true
	}
	sawC := false
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--" {
			i++
			break
		}
		if a == "-o" || a == "+o" || a == "--rcfile" || a == "--init-file" {
			i += 2
			continue
		}
		if strings.HasPrefix(a, "--") {
			i++
			continue
		}
		if (strings.HasPrefix(a, "-") || strings.HasPrefix(a, "+")) && len(a) > 1 {
			if strings.HasPrefix(a, "-") && strings.ContainsRune(a[1:], 'c') {
				sawC = true
			}
			i++
			continue
		}
		break
	}
	if sawC && i < len(args) {
		return args[i], true
	}
	return "", false
}

// evaluateCommand runs the guard against cmd, respecting the disabled kill
// switch, per-rule modes, fail-open on parse error, and privacy-safe logging.
func evaluateCommand(cmd, stateDir string) (refusalMsg string, refused bool) {
	if isDisabled(stateDir) {
		return "", false
	}
	violations, err := AnalyzeCommand(cmd)
	if err != nil {
		kind, pos, incomplete, feature := classifyParseError(err)
		logParseError(stateDir, kind, pos, incomplete, feature, cmd)
		return "", false
	}
	if len(violations) == 0 {
		return "", false
	}
	modes := loadModeConfig(stateDir)
	for _, v := range violations {
		switch modes.modeFor(v.Rule) {
		case ModeOff:
			continue
		case ModeLogOnly:
			logEvent(stateDir, "would-refuse", v, cmd)
		case ModeEnforce:
			logEvent(stateDir, "refused", v, cmd)
			return v.FormatMessage(), true
		}
	}
	return "", false
}

type claudeHookInput struct {
	ToolName  string `json:"tool_name"`
	ToolInput struct {
		Command string `json:"command"`
	} `json:"tool_input"`
}

type claudeHookOutput struct {
	HookSpecificOutput claudeHookSpecific `json:"hookSpecificOutput"`
}

type claudeHookSpecific struct {
	HookEventName            string `json:"hookEventName"`
	PermissionDecision       string `json:"permissionDecision"`
	PermissionDecisionReason string `json:"permissionDecisionReason"`
}

// runClaudeHook implements the Claude Code PreToolUse Bash hook protocol.
// Always returns exit code 0: refusal is signaled ONLY via structured JSON on
// stdout, so any crash/panic/non-zero exit wrapped with `|| exit 0` fails open.
func runClaudeHook(stdin io.Reader, stdout io.Writer, stateDir string) int {
	raw, err := io.ReadAll(io.LimitReader(stdin, maxHookInputBytes))
	if err != nil || len(strings.TrimSpace(string(raw))) == 0 {
		return 0
	}
	var payload claudeHookInput
	if err := json.Unmarshal(raw, &payload); err != nil {
		return 0
	}
	if payload.ToolName != "Bash" || payload.ToolInput.Command == "" {
		return 0
	}
	if msg, refused := evaluateCommand(payload.ToolInput.Command, stateDir); refused {
		out := claudeHookOutput{
			HookSpecificOutput: claudeHookSpecific{
				HookEventName:            "PreToolUse",
				PermissionDecision:       "deny",
				PermissionDecisionReason: msg,
			},
		}
		if data, err := json.Marshal(out); err == nil {
			_, _ = stdout.Write(append(data, '\n'))
		}
	}
	return 0
}
