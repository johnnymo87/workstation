package main

import (
	"errors"
	"fmt"
	"path/filepath"
	"strings"

	"mvdan.cc/sh/v3/syntax"
)

// Violation describes a single guard policy hit on a shell command.
type Violation struct {
	Rule      RuleID
	Tool      string
	Subcmd    string
	Flag      string
	Detail    string
	SafeIdiom string
}

// FormatMessage returns an actionable refusal message for the agent.
func (v Violation) FormatMessage() string {
	var b strings.Builder
	fmt.Fprintf(&b, "goose-shell-guard: refused (%s): %s\n", v.Rule, v.Detail)
	if v.SafeIdiom != "" {
		fmt.Fprintf(&b, "Use the safe idiom instead:\n%s\n", v.SafeIdiom)
	}
	b.WriteString("Literal text inside single-quoted heredocs (<<'EOF') or single quotes ('...') is never expanded by bash.")
	return b.String()
}

// AnalyzeCommand parses cmd as Bash and returns all policy violations.
// Returns (nil, err) if the parser fails (callers MUST fail open).
func AnalyzeCommand(cmd string) ([]Violation, error) {
	parser := syntax.NewParser(syntax.Variant(syntax.LangBash))
	file, err := parser.Parse(strings.NewReader(cmd), "")
	if err != nil {
		return nil, err
	}
	return analyzeFile(file), nil
}

func analyzeFile(file *syntax.File) []Violation {
	var violations []Violation

	// Rule 1: Backtick command substitution anywhere in the AST.
	// Literal backticks in '...', <<'EOF', \`...\`, and # comments do NOT
	// produce a *syntax.CmdSubst node and are allowed.
	hasBacktick := false
	syntax.Walk(file, func(n syntax.Node) bool {
		if hasBacktick {
			return false
		}
		if cs, ok := n.(*syntax.CmdSubst); ok && cs.Backquotes {
			hasBacktick = true
			return false
		}
		return true
	})
	if hasBacktick {
		violations = append(violations, Violation{
			Rule:   RuleBackticks,
			Detail: "backtick (`...`) command substitution is refused everywhere; backticks inside double quotes or unquoted heredocs execute as shell commands.",
			SafeIdiom: "  - For literal markdown/code in bd/gh/git prose, use a single-quoted heredoc:\n" +
				"      bd note <id> --stdin <<'EOF'\n" +
				"      ...\n" +
				"      EOF\n" +
				"      gh pr create --title '...' --body-file - <<'EOF'\n" +
				"      git commit -F - <<'EOF'\n" +
				"  - For actual command substitution in shell code, use $(...) instead of backticks.",
		})
	}

	// Rule 2: Unquoted heredocs and prose expansions on bd/gh/git.
	syntax.Walk(file, func(n syntax.Node) bool {
		stmt, ok := n.(*syntax.Stmt)
		if !ok {
			return true
		}
		call, ok := stmt.Cmd.(*syntax.CallExpr)
		if !ok || len(call.Args) == 0 {
			return true
		}
		args := unwrapCallArgs(call.Args)
		if len(args) == 0 {
			return true
		}
		prog, ok := staticLit(args[0])
		if !ok {
			return true
		}
		base := filepath.Base(prog)
		if base != "bd" && base != "gh" && base != "git" {
			return true
		}

		// Rule 2d: Unquoted heredoc (<<EOF) redirected directly to bd/gh/git containing $(...) or $((...)).
		for _, r := range stmt.Redirs {
			if r.Hdoc == nil || (r.Op != syntax.Hdoc && r.Op != syntax.DashHdoc) {
				continue
			}
			if !isQuotedHeredocWord(r.Word) && heredocHasCmdOrArithSubst(r.Hdoc) {
				violations = append(violations, Violation{
					Rule:   RuleUnquotedHeredoc,
					Tool:   base,
					Detail: fmt.Sprintf("unquoted heredoc (<<EOF) on `%s` contains command or arithmetic substitution; bash executes $(...) inside unquoted heredocs.", base),
					SafeIdiom: fmt.Sprintf("  Quote the heredoc delimiter so nothing expands:\n    %s ... <<'EOF'\n    ...\n    EOF", base),
				})
			}
		}

		// Extract prose argument targets for bd / gh / git.
		targets := extractProseTargets(base, args)
		for _, t := range targets {
			violations = append(violations, inspectProseTarget(t)...)
		}
		return true
	})

	return violations
}

func isQuotedHeredocWord(w *syntax.Word) bool {
	if w == nil {
		return false
	}
	for _, p := range w.Parts {
		switch x := p.(type) {
		case *syntax.SglQuoted, *syntax.DblQuoted:
			return true
		case *syntax.Lit:
			if strings.Contains(x.Value, "\\") {
				return true
			}
		}
	}
	return false
}

func heredocHasCmdOrArithSubst(hdoc *syntax.Word) bool {
	found := false
	syntax.Walk(hdoc, func(n syntax.Node) bool {
		if found {
			return false
		}
		switch n.(type) {
		case *syntax.CmdSubst, *syntax.ArithmExp:
			found = true
			return false
		}
		return true
	})
	return found
}

// staticLit returns the literal string of w if it contains no expansions.
func staticLit(w *syntax.Word) (string, bool) {
	if w == nil {
		return "", false
	}
	var b strings.Builder
	for _, part := range w.Parts {
		switch p := part.(type) {
		case *syntax.Lit:
			b.WriteString(p.Value)
		case *syntax.SglQuoted:
			b.WriteString(p.Value)
		case *syntax.DblQuoted:
			for _, dp := range p.Parts {
				lit, ok := dp.(*syntax.Lit)
				if !ok {
					return "", false
				}
				b.WriteString(lit.Value)
			}
		default:
			return "", false
		}
	}
	return b.String(), true
}

// unwrapCallArgs strips simple wrapper prefixes (`command`, `env`, `timeout`,
// `nohup`, `nice`, `setsid`, `time`) so `env FOO=1 bd note ...` is inspected.
func unwrapCallArgs(args []*syntax.Word) []*syntax.Word {
	i := 0
	for depth := 0; depth < 8 && i < len(args); depth++ {
		lit, ok := staticLit(args[i])
		if !ok {
			break
		}
		base := filepath.Base(lit)
		switch base {
		case "command":
			i++
			for i < len(args) {
				f, ok := staticLit(args[i])
				if !ok || !strings.HasPrefix(f, "-") || f == "-" {
					break
				}
				if f == "--" {
					i++
					break
				}
				i++
			}
		case "nohup", "setsid", "time":
			i++
			for i < len(args) {
				f, ok := staticLit(args[i])
				if !ok || !strings.HasPrefix(f, "-") || f == "-" {
					break
				}
				if f == "--" {
					i++
					break
				}
				i++
			}
		case "nice":
			i++
			for i < len(args) {
				f, ok := staticLit(args[i])
				if !ok || !strings.HasPrefix(f, "-") || f == "-" {
					break
				}
				if f == "--" {
					i++
					break
				}
				if f == "-n" || f == "--adjustment" {
					i += 2
					continue
				}
				i++
			}
		case "timeout":
			i++
			for i < len(args) {
				f, ok := staticLit(args[i])
				if !ok || !strings.HasPrefix(f, "-") || f == "-" {
					break
				}
				if f == "--" {
					i++
					break
				}
				if f == "-s" || f == "--signal" || f == "-k" || f == "--kill-after" {
					i += 2
					continue
				}
				i++
			}
			// Skip the duration positional arg.
			if i < len(args) {
				i++
			}
		case "env":
			i++
			for i < len(args) {
				f, ok := staticLit(args[i])
				if ok && f == "--" {
					i++
					break
				}
				if ok && (f == "-u" || f == "--unset" || f == "-C" || f == "--chdir" || f == "-S" || f == "--split-string") {
					i += 2
					continue
				}
				if ok && strings.HasPrefix(f, "-") && f != "-" {
					i++
					continue
				}
				// Skip VAR=val assignments (literal or dynamic value).
				if wordStartsWithEnvAssign(args[i]) {
					i++
					continue
				}
				break
			}
		default:
			if i >= len(args) {
				return nil
			}
			return args[i:]
		}
	}
	if i >= len(args) {
		return nil
	}
	return args[i:]
}

func wordStartsWithEnvAssign(w *syntax.Word) bool {
	if w == nil || len(w.Parts) == 0 {
		return false
	}
	fl, ok := w.Parts[0].(*syntax.Lit)
	if !ok {
		return false
	}
	eq := strings.IndexByte(fl.Value, '=')
	if eq <= 0 {
		return false
	}
	name := fl.Value[:eq]
	for idx := 0; idx < len(name); idx++ {
		c := name[idx]
		if idx == 0 {
			if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_') {
				return false
			}
		} else {
			if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
				return false
			}
		}
	}
	return true
}

type proseTarget struct {
	tool          string
	subcmd        string
	flag          string
	word          *syntax.Word
	literalPrefix string // e.g. "--body=", "-m", "body=" to ignore when testing pure "$VAR"
	safeIdiom     string
}

type flagSpec struct {
	safeIdiom string
}

var (
	bdGlobalValued = map[string]bool{
		"-C": true, "--directory": true,
		"--db": true, "--database": true,
		"--actor": true, "--dolt-auto-commit": true, "--mem-profile": true,
	}
	ghGlobalValued = map[string]bool{
		"-R": true, "--repo": true, "--hostname": true,
	}
	gitGlobalValued = map[string]bool{
		"-C": true, "-c": true,
		"--git-dir": true, "--work-tree": true, "--namespace": true,
		"--config-env": true, "--super-prefix": true,
	}
	bdCreateBoolFlags = map[string]bool{
		"--allow-empty-description": true, "--dry-run": true, "--ephemeral": true,
		"--force": true, "-h": true, "--help": true,
		"--no-history": true, "--no-inherit-labels": true,
		"--silent": true, "--stdin": true, "--validate": true,
		// Global boolean flags
		"--cpu-profile": true, "--global": true, "--ignore-schema-skew": true,
		"--json": true, "--no-color": true, "-q": true, "--quiet": true,
		"--readonly": true, "--sandbox": true, "-v": true, "--verbose": true,
	}
)

const (
	idiomCatHeredocTemplate = "  %s \"$(cat <<'EOF'\n  ...\n  EOF\n  )\""
	idiomBdNote             = "  bd note <id> --stdin <<'EOF'\n  ...\n  EOF\n  (or: bd note <id> --file <path>)"
	idiomBdComment          = "  bd comment <id> --stdin <<'EOF'\n  ...\n  EOF\n  (or: bd comment <id> --file <path>)"
	idiomBdDesc             = "  bd %s ... --body-file - <<'EOF'\n  ...\n  EOF\n  (or: --stdin <<'EOF', or --body-file <path>)"
	idiomBdDesign           = "  bd %s ... --design-file - <<'EOF'\n  ...\n  EOF\n  (or: --design-file <path>)"
	idiomBdClose            = "  bd close <id> --reason-file - <<'EOF'\n  ...\n  EOF\n  (or: --reason-file <path>)"
	idiomBdAppendNotes      = "  bd note <id> --stdin <<'EOF'\n  ...\n  EOF\n  (or for --append-notes: --append-notes \"$(cat <<'EOF'\\n...\\nEOF\\n)\")"
	idiomBdUpdateNotes      = "  To APPEND notes (almost always what you want):\n    bd note <id> --stdin <<'EOF'\n    ...\n    EOF\n  To intentionally REPLACE the entire notes field:\n    bd update <id> --notes \"$(cat <<'EOF'\\n...\\nEOF\\n)\""
	idiomBdCreateNotes      = "  bd create ... --notes \"$(cat <<'EOF'\n  ...\n  EOF\n  )\""
	idiomBdAcceptance       = "  bd %s ... --acceptance \"$(cat <<'EOF'\n  ...\n  EOF\n  )\""
	idiomBdTitle            = "  Use single quotes ('...') or \"$(cat <<'EOF'\\n...\\nEOF\\n)\" for the title."
	idiomGhBody             = "  gh %s ... --body-file - <<'EOF'\n  ...\n  EOF\n  (or: -F - <<'EOF', or --body-file <path>)"
	idiomGhReleaseNotes     = "  gh %s ... --notes-file - <<'EOF'\n  ...\n  EOF\n  (or: -F - <<'EOF', or --notes-file <path>)"
	idiomGhApiBody          = "  gh api ... -F body=@- <<'EOF'\n  ...\n  EOF\n  (or pipe JSON via: gh api ... --input - <<'EOF')"
	idiomGhInline           = "  Use single quotes ('...') or \"$(cat <<'EOF'\\n...\\nEOF\\n)\" (e.g. %s \"$(cat <<'EOF'\\n...\\nEOF\\n)\")."
	idiomGitFile            = "  git %s -F - <<'EOF'\n  ...\n  EOF\n  (or: git %s -F <path>)"
)

func skipGlobalOpts(args []*syntax.Word, valued map[string]bool) int {
	i := 1
	for i < len(args) {
		lit, ok := staticLit(args[i])
		if !ok || !strings.HasPrefix(lit, "-") || lit == "-" {
			return i
		}
		if lit == "--" {
			return i + 1
		}
		if strings.Contains(lit, "=") {
			i++
			continue
		}
		if valued[lit] {
			i += 2
			continue
		}
		i++
	}
	return i
}

func matchFlagArgs(tool, subcmd string, args []*syntax.Word, start int, specs map[string]flagSpec) []proseTarget {
	var out []proseTarget
	for i := start; i < len(args); i++ {
		w := args[i]
		lit, isLit := staticLit(w)
		if isLit && lit == "--" {
			break
		}
		// Exact match: --flag val or -f val
		if isLit {
			if sp, ok := specs[lit]; ok && i+1 < len(args) {
				out = append(out, proseTarget{
					tool: tool, subcmd: subcmd, flag: lit,
					word: args[i+1], safeIdiom: sp.safeIdiom,
				})
				i++
				continue
			}
			// Short-flag cluster ending in a prose flag, e.g. `git commit -am "..."`
			if len(lit) >= 2 && lit[0] == '-' && lit[1] != '-' {
				last := "-" + lit[len(lit)-1:]
				if sp, ok := specs[last]; ok && i+1 < len(args) {
					out = append(out, proseTarget{
						tool: tool, subcmd: subcmd, flag: last,
						word: args[i+1], safeIdiom: sp.safeIdiom,
					})
					i++
					continue
				}
			}
		}
		// Attached forms: --flag=value or -fvalue (e.g. -m"...", -d"...", -b"...")
		if len(w.Parts) > 0 {
			if fl, ok := w.Parts[0].(*syntax.Lit); ok {
				if eq := strings.IndexByte(fl.Value, '='); eq > 0 {
					flagName := fl.Value[:eq]
					if sp, ok := specs[flagName]; ok {
						out = append(out, proseTarget{
							tool: tool, subcmd: subcmd, flag: flagName,
							word: w, literalPrefix: fl.Value[:eq+1], safeIdiom: sp.safeIdiom,
						})
						continue
					}
				}
				// Attached short flag: -m"...", -am"...", -d"...", -b"...", -r"..."
				if len(fl.Value) >= 2 && fl.Value[0] == '-' && fl.Value[1] != '-' {
					// Scan short flag letters up to the first one in specs.
					for k := 1; k < len(fl.Value); k++ {
						cand := "-" + fl.Value[k:k+1]
						if sp, ok := specs[cand]; ok {
							// Only treat as attached value if there is remaining text in this word
							// (either more chars in fl.Value or more word parts after Parts[0]).
							if k+1 < len(fl.Value) || len(w.Parts) > 1 {
								out = append(out, proseTarget{
									tool: tool, subcmd: subcmd, flag: cand,
									word: w, literalPrefix: fl.Value[:k+1], safeIdiom: sp.safeIdiom,
								})
							}
							break
						}
					}
				}
			}
		}
	}
	return out
}

func extractProseTargets(base string, args []*syntax.Word) []proseTarget {
	switch base {
	case "bd":
		return extractBdTargets(args)
	case "gh":
		return extractGhTargets(args)
	case "git":
		return extractGitTargets(args)
	default:
		return nil
	}
}

func extractBdTargets(args []*syntax.Word) []proseTarget {
	si := skipGlobalOpts(args, bdGlobalValued)
	if si >= len(args) {
		return nil
	}
	sub, ok := staticLit(args[si])
	if !ok {
		return nil
	}
	switch sub {
	case "note", "comment":
		idiom := idiomBdNote
		if sub == "comment" {
			idiom = idiomBdComment
		}
		var out []proseTarget
		pos := 0
		endOfFlags := false
		for i := si + 1; i < len(args); i++ {
			lit, isLit := staticLit(args[i])
			if !endOfFlags && isLit && lit == "--" {
				endOfFlags = true
				continue
			}
			if !endOfFlags && isLit && strings.HasPrefix(lit, "-") && lit != "-" {
				if !strings.Contains(lit, "=") && (lit == "--file" || lit == "-f" || bdGlobalValued[lit]) {
					i++
				}
				continue
			}
			pos++
			if pos >= 2 {
				out = append(out, proseTarget{
					tool: "bd", subcmd: sub, flag: "<positional>",
					word: args[i], safeIdiom: idiom,
				})
			}
		}
		return out

	case "comments":
		if si+1 >= len(args) {
			return nil
		}
		sub2, ok := staticLit(args[si+1])
		if !ok || sub2 != "add" {
			return nil
		}
		var out []proseTarget
		pos := 0
		endOfFlags := false
		for i := si + 2; i < len(args); i++ {
			lit, isLit := staticLit(args[i])
			if !endOfFlags && isLit && lit == "--" {
				endOfFlags = true
				continue
			}
			if !endOfFlags && isLit && strings.HasPrefix(lit, "-") && lit != "-" {
				if !strings.Contains(lit, "=") && (lit == "-f" || lit == "--file" || lit == "-a" || lit == "--author" || bdGlobalValued[lit]) {
					i++
				}
				continue
			}
			pos++
			if pos >= 2 {
				out = append(out, proseTarget{
					tool: "bd", subcmd: "comments add", flag: "<positional>",
					word: args[i], safeIdiom: idiomBdComment,
				})
			}
		}
		return out

	case "create":
		specs := map[string]flagSpec{
			"-d":            {fmt.Sprintf(idiomBdDesc, "create")},
			"--description": {fmt.Sprintf(idiomBdDesc, "create")},
			"--body":        {fmt.Sprintf(idiomBdDesc, "create")},
			"-m":            {fmt.Sprintf(idiomBdDesc, "create")},
			"--message":     {fmt.Sprintf(idiomBdDesc, "create")},
			"--design":      {fmt.Sprintf(idiomBdDesign, "create")},
			"--notes":       {idiomBdCreateNotes},
			"--append-notes": {idiomBdAppendNotes},
			"--acceptance":  {fmt.Sprintf(idiomBdAcceptance, "create")},
			"--context":     {fmt.Sprintf(idiomCatHeredocTemplate, "bd create ... --context")},
			"--title":       {idiomBdTitle},
		}
		out := matchFlagArgs("bd", "create", args, si+1, specs)
		// Also check positional title (#1 positional arg to `bd create`).
		endOfFlags := false
		for i := si + 1; i < len(args); i++ {
			lit, isLit := staticLit(args[i])
			if !endOfFlags && isLit && lit == "--" {
				endOfFlags = true
				continue
			}
			if !endOfFlags && isLit && strings.HasPrefix(lit, "-") && lit != "-" {
				if !strings.Contains(lit, "=") && !bdCreateBoolFlags[lit] {
					i++
				}
				continue
			}
			// Skip attached --flag=val where val has dynamic parts.
			if !endOfFlags && !isLit && len(args[i].Parts) > 0 {
				if fl, ok := args[i].Parts[0].(*syntax.Lit); ok && strings.HasPrefix(fl.Value, "-") {
					continue
				}
			}
			out = append(out, proseTarget{
				tool: "bd", subcmd: "create", flag: "<title>",
				word: args[i], safeIdiom: idiomBdTitle,
			})
			break
		}
		return out

	case "update":
		specs := map[string]flagSpec{
			"-d":            {fmt.Sprintf(idiomBdDesc, "update <id>")},
			"--description": {fmt.Sprintf(idiomBdDesc, "update <id>")},
			"--body":        {fmt.Sprintf(idiomBdDesc, "update <id>")},
			"-m":            {fmt.Sprintf(idiomBdDesc, "update <id>")},
			"--message":     {fmt.Sprintf(idiomBdDesc, "update <id>")},
			"--design":      {fmt.Sprintf(idiomBdDesign, "update <id>")},
			"--notes":       {idiomBdUpdateNotes},
			"--append-notes": {idiomBdAppendNotes},
			"--acceptance":  {fmt.Sprintf(idiomBdAcceptance, "update <id>")},
			"--title":       {idiomBdTitle},
		}
		return matchFlagArgs("bd", "update", args, si+1, specs)

	case "close":
		specs := map[string]flagSpec{
			"-r":       {idiomBdClose},
			"--reason": {idiomBdClose},
		}
		return matchFlagArgs("bd", "close", args, si+1, specs)
	}
	return nil
}

func extractGhTargets(args []*syntax.Word) []proseTarget {
	si := skipGlobalOpts(args, ghGlobalValued)
	if si >= len(args) {
		return nil
	}
	sub1, ok := staticLit(args[si])
	if !ok {
		return nil
	}
	if sub1 == "api" {
		return extractGhApiTargets(args, si+1)
	}
	if si+1 >= len(args) {
		return nil
	}
	sub2, ok := staticLit(args[si+1])
	if !ok {
		return nil
	}
	full := sub1 + " " + sub2
	switch full {
	case "pr create", "pr comment", "pr edit", "pr review",
		"issue create", "issue comment", "issue edit":
		specs := map[string]flagSpec{
			"-b":      {fmt.Sprintf(idiomGhBody, full)},
			"--body":  {fmt.Sprintf(idiomGhBody, full)},
			"-t":      {fmt.Sprintf(idiomGhInline, "--title")},
			"--title": {fmt.Sprintf(idiomGhInline, "--title")},
		}
		return matchFlagArgs("gh", full, args, si+2, specs)
	case "pr close", "issue close":
		specs := map[string]flagSpec{
			"-c":        {fmt.Sprintf(idiomGhInline, "--comment")},
			"--comment": {fmt.Sprintf(idiomGhInline, "--comment")},
		}
		return matchFlagArgs("gh", full, args, si+2, specs)
	case "pr merge":
		specs := map[string]flagSpec{
			"-b":        {fmt.Sprintf(idiomGhBody, full)},
			"--body":    {fmt.Sprintf(idiomGhBody, full)},
			"-t":        {fmt.Sprintf(idiomGhInline, "--subject")},
			"--subject": {fmt.Sprintf(idiomGhInline, "--subject")},
		}
		return matchFlagArgs("gh", full, args, si+2, specs)
	case "release create", "release edit":
		specs := map[string]flagSpec{
			"-n":      {fmt.Sprintf(idiomGhReleaseNotes, full)},
			"--notes": {fmt.Sprintf(idiomGhReleaseNotes, full)},
			"-t":      {fmt.Sprintf(idiomGhInline, "--title")},
			"--title": {fmt.Sprintf(idiomGhInline, "--title")},
		}
		return matchFlagArgs("gh", full, args, si+2, specs)
	}
	return nil
}

var ghApiProseKeys = []string{"body=", "message=", "description=", "notes="}

func extractGhApiTargets(args []*syntax.Word, start int) []proseTarget {
	var out []proseTarget
	matchKeyVal := func(flag string, w *syntax.Word, prefix string) {
		// Check whether the word starts with prefix + one of ghApiProseKeys.
		// Handle both unquoted `body="..."` (Lit("body=") + DblQuoted) and
		// fully double-quoted `"body=..."` (DblQuoted starting with Lit("body=")).
		if len(w.Parts) == 0 {
			return
		}
		if fl, ok := w.Parts[0].(*syntax.Lit); ok {
			rest := strings.TrimPrefix(fl.Value, prefix)
			for _, k := range ghApiProseKeys {
				if strings.HasPrefix(rest, k) {
					out = append(out, proseTarget{
						tool: "gh", subcmd: "api", flag: flag + " " + strings.TrimSuffix(k, "="),
						word: w, literalPrefix: prefix + k, safeIdiom: idiomGhApiBody,
					})
					return
				}
			}
		}
		if prefix == "" {
			if dq, ok := w.Parts[0].(*syntax.DblQuoted); ok && len(dq.Parts) > 0 {
				if fl, ok := dq.Parts[0].(*syntax.Lit); ok {
					for _, k := range ghApiProseKeys {
						if strings.HasPrefix(fl.Value, k) {
							out = append(out, proseTarget{
								tool: "gh", subcmd: "api", flag: flag + " " + strings.TrimSuffix(k, "="),
								word: w, literalPrefix: k, safeIdiom: idiomGhApiBody,
							})
							return
						}
					}
				}
			}
		}
	}

	for i := start; i < len(args); i++ {
		w := args[i]
		lit, isLit := staticLit(w)
		if isLit && lit == "--" {
			break
		}
		if isLit && (lit == "-f" || lit == "-F" || lit == "--field" || lit == "--raw-field") {
			if i+1 < len(args) {
				matchKeyVal(lit, args[i+1], "")
				i++
			}
			continue
		}
		if len(w.Parts) > 0 {
			if fl, ok := w.Parts[0].(*syntax.Lit); ok {
				for _, pref := range []string{"--raw-field=", "--field=", "-f", "-F"} {
					if strings.HasPrefix(fl.Value, pref) && len(fl.Value) > len(pref) {
						flagName := strings.TrimSuffix(pref, "=")
						matchKeyVal(flagName, w, pref)
						break
					}
				}
			}
		}
	}
	return out
}

func extractGitTargets(args []*syntax.Word) []proseTarget {
	si := skipGlobalOpts(args, gitGlobalValued)
	if si >= len(args) {
		return nil
	}
	sub, ok := staticLit(args[si])
	if !ok {
		return nil
	}
	switch sub {
	case "commit", "tag", "notes":
		idiom := fmt.Sprintf(idiomGitFile, sub, sub)
		specs := map[string]flagSpec{
			"-m":        {idiom},
			"--message": {idiom},
		}
		return matchFlagArgs("git", sub, args, si+1, specs)
	}
	return nil
}

// isSafeCatQuotedHeredoc returns true iff cs is `$(cat <<'EOF' ... EOF)` (or
// `<<"EOF"`, `<<\EOF`, `<<-'EOF'`): a single statement calling bare `cat` with
// no args, no assignments, and exactly one quoted heredoc redirect.
func isSafeCatQuotedHeredoc(cs *syntax.CmdSubst) bool {
	if cs.Backquotes || len(cs.Stmts) != 1 {
		return false
	}
	st := cs.Stmts[0]
	if st.Negated || st.Background || st.Coprocess {
		return false
	}
	call, ok := st.Cmd.(*syntax.CallExpr)
	if !ok || len(call.Assigns) != 0 || len(call.Args) != 1 {
		return false
	}
	prog, ok := staticLit(call.Args[0])
	if !ok || prog != "cat" {
		return false
	}
	if len(st.Redirs) != 1 {
		return false
	}
	r := st.Redirs[0]
	if r.Hdoc == nil || (r.Op != syntax.Hdoc && r.Op != syntax.DashHdoc) {
		return false
	}
	return isQuotedHeredocWord(r.Word)
}

func isSpecialParam(pe *syntax.ParamExp) bool {
	if pe.Param == nil {
		return false
	}
	v := pe.Param.Value
	return len(v) == 1 && strings.ContainsAny(v, "@*#?-$!0")
}

// inspectProseTarget checks both double-quoted and unquoted parts of a prose
// argument value for command/arithmetic substitution and unsafe parameter expansion.
func inspectProseTarget(t proseTarget) []Violation {
	var out []Violation
	if t.word == nil {
		return nil
	}

	// Flatten effective value parts after stripping t.literalPrefix (e.g. "--body=", "body=", "-m").
	type valueAtom struct {
		isLit    bool
		litVal   string
		paramExp *syntax.ParamExp
		cmdSubst *syntax.CmdSubst
		arithExp *syntax.ArithmExp
	}
	var atoms []valueAtom
	prefixLeft := t.literalPrefix

	consumeLit := func(val string) {
		if prefixLeft != "" {
			if strings.HasPrefix(val, prefixLeft) {
				val = val[len(prefixLeft):]
				prefixLeft = ""
			} else if strings.HasPrefix(prefixLeft, val) {
				prefixLeft = prefixLeft[len(val):]
				val = ""
			}
		}
		if val != "" {
			atoms = append(atoms, valueAtom{isLit: true, litVal: val})
		}
	}

	for _, part := range t.word.Parts {
		switch p := part.(type) {
		case *syntax.Lit:
			consumeLit(p.Value)
		case *syntax.SglQuoted:
			// Single-quoted parts are completely inert; treat as literal for mixed-var detection.
			if p.Value != "" {
				atoms = append(atoms, valueAtom{isLit: true, litVal: p.Value})
			}
		case *syntax.DblQuoted:
			for _, dp := range p.Parts {
				switch d := dp.(type) {
				case *syntax.Lit:
					consumeLit(d.Value)
				case *syntax.CmdSubst:
					atoms = append(atoms, valueAtom{cmdSubst: d})
				case *syntax.ArithmExp:
					atoms = append(atoms, valueAtom{arithExp: d})
				case *syntax.ParamExp:
					atoms = append(atoms, valueAtom{paramExp: d})
				}
			}
		case *syntax.CmdSubst:
			atoms = append(atoms, valueAtom{cmdSubst: p})
		case *syntax.ArithmExp:
			atoms = append(atoms, valueAtom{arithExp: p})
		case *syntax.ParamExp:
			atoms = append(atoms, valueAtom{paramExp: p})
		}
	}

	// Check CmdSubst and ArithmExp.
	hasBadCmdSubst := false
	for _, a := range atoms {
		if a.cmdSubst != nil {
			if a.cmdSubst.Backquotes {
				continue // already reported by RuleBackticks
			}
			if isSafeCatQuotedHeredoc(a.cmdSubst) {
				continue
			}
			hasBadCmdSubst = true
			break
		}
		if a.arithExp != nil {
			hasBadCmdSubst = true
			break
		}
	}
	if hasBadCmdSubst {
		out = append(out, Violation{
			Rule:   RuleProseCmdSubst,
			Tool:   t.tool,
			Subcmd: t.subcmd,
			Flag:   t.flag,
			Detail: fmt.Sprintf("command/arithmetic substitution ($(...) / $((...))) in `%s %s` %s argument; failing or missing-file substitutions silently wipe fields and execute unintended commands.", t.tool, t.subcmd, t.flag),
			SafeIdiom: t.safeIdiom,
		})
	}

	// Check ParamExp:
	// - Special params ($0, $?, $$, $!, $@, $*, $#, $-) are ALWAYS refused.
	// - Pure single "$VAR" (or "$1" in a shell function) with no surrounding literal
	//   text and no other atoms is ALLOWED.
	// - Named or positional $VAR mixed with literal text or multiple expansions
	//   (e.g. "$100/yr", "uses $DD_PAT", "Fixed in $SHA") is REFUSED.
	isPureSingleParam := len(atoms) == 1 && atoms[0].paramExp != nil
	var badParam string
	for _, a := range atoms {
		if a.paramExp == nil {
			continue
		}
		if isSpecialParam(a.paramExp) {
			badParam = "$" + a.paramExp.Param.Value
			break
		}
		if !isPureSingleParam {
			name := ""
			if a.paramExp.Param != nil {
				name = a.paramExp.Param.Value
			}
			badParam = "$" + name
			break
		}
	}
	if badParam != "" {
		out = append(out, Violation{
			Rule:   RuleProseParamExp,
			Tool:   t.tool,
			Subcmd: t.subcmd,
			Flag:   t.flag,
			Detail: fmt.Sprintf("parameter expansion (%s) inside `%s %s` %s prose argument; unescaped $ in double quotes corrupts dollar amounts (e.g. $100 -> 00) and can leak exported secret env vars.", badParam, t.tool, t.subcmd, t.flag),
			SafeIdiom: t.safeIdiom + "\n  (If you intentionally want to pass a variable, assign it first and pass pure \"$VAR\", e.g. `" + t.tool + " ... \"$VAR\"`, or pipe an explicit heredoc.)",
		})
	}

	return out
}

// classifyParseError extracts privacy-safe metadata from a parser error without
// ever logging raw error text (mvdan.cc/sh/v3 embeds input tokens in ParseError.Text).
func classifyParseError(err error) (kind, pos string, incomplete bool, feature string) {
	var pe syntax.ParseError
	if errors.As(err, &pe) {
		return "parse_error", pe.Pos.String(), pe.Incomplete, ""
	}
	var le syntax.LangError
	if errors.As(err, &le) {
		return "lang_error", le.Pos.String(), false, le.Feature
	}
	return "error", "", false, fmt.Sprintf("%T", err)
}
