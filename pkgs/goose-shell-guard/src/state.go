package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type RuleID string

const (
	RuleBackticks       RuleID = "backticks"
	RuleProseCmdSubst   RuleID = "prose_cmdsubst"
	RuleProseParamExp   RuleID = "prose_paramexp"
	RuleUnquotedHeredoc RuleID = "unquoted_heredoc"
)

type RuleMode string

const (
	ModeEnforce RuleMode = "enforce"
	ModeLogOnly RuleMode = "log-only"
	ModeOff     RuleMode = "off"
)

const maxLogBytes = 5 * 1024 * 1024 // 5 MiB cap per JSONL log file

// resolveStateDir returns the state directory for kill-switch, mode, and logs.
// Returns "" if HOME cannot be resolved (e.g. stripped env), in which case
// the guard still enforces defaults and silently skips file I/O.
func resolveStateDir() string {
	if override := os.Getenv("GOOSE_SHELL_GUARD_STATE_DIR"); override != "" {
		return override
	}
	home := os.Getenv("HOME")
	if home == "" {
		if h, err := os.UserHomeDir(); err == nil {
			home = h
		}
	}
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".local", "state", "goose-shell-guard")
}

func isDisabled(stateDir string) bool {
	if stateDir == "" {
		return false
	}
	_, err := os.Stat(filepath.Join(stateDir, "disabled"))
	return err == nil
}

type modeConfig struct {
	defaultMode RuleMode
	perRule     map[RuleID]RuleMode
}

func parseModeValue(s string) (RuleMode, bool) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "enforce":
		return ModeEnforce, true
	case "log-only", "log_only", "log":
		return ModeLogOnly, true
	case "off", "disabled":
		return ModeOff, true
	default:
		return "", false
	}
}

func loadModeConfig(stateDir string) modeConfig {
	cfg := modeConfig{
		defaultMode: ModeEnforce,
		perRule:     map[RuleID]RuleMode{},
	}
	if stateDir == "" {
		return cfg
	}
	raw, err := os.ReadFile(filepath.Join(stateDir, "mode"))
	if err != nil {
		return cfg
	}
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if k, v, ok := strings.Cut(line, "="); ok {
			if m, ok := parseModeValue(v); ok {
				cfg.perRule[RuleID(strings.TrimSpace(k))] = m
			}
			continue
		}
		if m, ok := parseModeValue(line); ok {
			cfg.defaultMode = m
		}
	}
	return cfg
}

func (c modeConfig) modeFor(rule RuleID) RuleMode {
	if m, ok := c.perRule[rule]; ok {
		return m
	}
	return c.defaultMode
}

func hashCommand(cmd string) string {
	sum := sha256.Sum256([]byte(cmd))
	return hex.EncodeToString(sum[:8]) // 16 hex chars
}

// appendJSONL writes one JSON line to <stateDir>/<filename>, rotating to .1
// if the file exceeds maxLogBytes. All errors are silently ignored (e.g.
// read-only /homeless-shelter in nix build sandboxes).
func appendJSONL(stateDir, filename string, record any) {
	if stateDir == "" {
		return
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return
	}
	path := filepath.Join(stateDir, filename)
	if info, err := os.Stat(path); err == nil && info.Size() >= maxLogBytes {
		_ = os.Rename(path, path+".1")
	}
	data, err := json.Marshal(record)
	if err != nil {
		return
	}
	data = append(data, '\n')
	f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = f.Write(data)
}

type eventLogEntry struct {
	TS        string `json:"ts"`
	Action    string `json:"action"` // "refused" | "would-refuse"
	Rule      RuleID `json:"rule"`
	Tool      string `json:"tool,omitempty"`
	Subcmd    string `json:"subcmd,omitempty"`
	Flag      string `json:"flag,omitempty"`
	CmdLen    int    `json:"cmd_len"`
	CmdSHA256 string `json:"cmd_sha256"`
}

type parseErrorLogEntry struct {
	TS         string `json:"ts"`
	Kind       string `json:"kind"` // "parse_error" | "lang_error" | "error" | "panic"
	Pos        string `json:"pos,omitempty"`
	Incomplete bool   `json:"incomplete,omitempty"`
	Feature    string `json:"feature,omitempty"`
	CmdLen     int    `json:"cmd_len"`
	CmdSHA256  string `json:"cmd_sha256"`
}

func logEvent(stateDir, action string, v Violation, cmd string) {
	appendJSONL(stateDir, "events.jsonl", eventLogEntry{
		TS:        time.Now().UTC().Format(time.RFC3339),
		Action:    action,
		Rule:      v.Rule,
		Tool:      v.Tool,
		Subcmd:    v.Subcmd,
		Flag:      v.Flag,
		CmdLen:    len(cmd),
		CmdSHA256: hashCommand(cmd),
	})
}

func logParseError(stateDir, kind, pos string, incomplete bool, feature, cmd string) {
	appendJSONL(stateDir, "parse-errors.jsonl", parseErrorLogEntry{
		TS:         time.Now().UTC().Format(time.RFC3339),
		Kind:       kind,
		Pos:        pos,
		Incomplete: incomplete,
		Feature:    feature,
		CmdLen:     len(cmd),
		CmdSHA256:  hashCommand(cmd),
	})
}
