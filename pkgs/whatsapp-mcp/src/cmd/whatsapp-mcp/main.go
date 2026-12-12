package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/mdp/qrterminal/v3"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"go.mau.fi/whatsmeow/types"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/daemon"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/mcpserver"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/store"
)

func defaultStateDir() string {
	if v := os.Getenv("WHATSAPP_MCP_STATE_DIR"); v != "" {
		return v
	}
	if xdg := os.Getenv("XDG_STATE_HOME"); xdg != "" {
		return filepath.Join(xdg, "whatsapp-mcp")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "state", "whatsapp-mcp")
}

func defaultSopsPath() string {
	if v := os.Getenv("WHATSAPP_MCP_SOPS_PATH"); v != "" {
		return v
	}
	return "/run/secrets/whatsapp_allowed_jid"
}

func ensureStateDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return os.Chmod(dir, 0o700)
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
	}
	return def
}

func signatureFromEnv() string {
	if v, ok := os.LookupEnv("WHATSAPP_MCP_SIGNATURE"); ok {
		return v
	}
	return daemon.DefaultSignature
}

func usage() {
	fmt.Fprintf(os.Stderr, `whatsapp-mcp — single-contact scoped WhatsApp MCP server

Usage:
  whatsapp-mcp daemon                  Run long-lived WhatsApp daemon (systemd user service)
  whatsapp-mcp mcp                     Run stdio MCP server (proxying to daemon.sock)
  whatsapp-mcp pair                    Show QR code in terminal to link WhatsApp account
  whatsapp-mcp set-contact <number>    Configure the single allowlisted E.164 phone number
  whatsapp-mcp status                  Show daemon & pairing status (no PII)
  whatsapp-mcp incoming-meta [--since <unix|RFC3339>] [--limit N]
                                       Show health + incoming message metadata only (id, ts; no bodies/PII)
  whatsapp-mcp backfill [--days 90] [--max-pages 40] [--page-timeout 15]
                                       Backfill up to 90 days of 1:1 history for the allowlisted contact
`)
}

type usageError struct{ err error }

func (e usageError) Error() string { return e.err.Error() }

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "daemon":
		err = runDaemon()
	case "mcp":
		err = runMCP()
	case "pair":
		err = runPair()
	case "set-contact":
		err = runSetContact(os.Args[2:])
	case "status":
		err = runStatus()
	case "incoming-meta":
		err = runIncomingMeta(os.Args[2:], filepath.Join(defaultStateDir(), "daemon.sock"), os.Stdout)
	case "backfill":
		err = runBackfill(os.Args[2:], filepath.Join(defaultStateDir(), "daemon.sock"), os.Stdout)
	case "-h", "--help", "help":
		usage()
		return
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", os.Args[1])
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "whatsapp-mcp %s: %s\n", os.Args[1], allowlist.RedactJIDs(err.Error()))
		var ue usageError
		if errors.As(err, &ue) {
			os.Exit(2)
		}
		os.Exit(1)
	}
}

func runDaemon() error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	stateDir := defaultStateDir()
	if err := ensureStateDir(stateDir); err != nil {
		return err
	}
	sopsPath := defaultSopsPath()
	logger := allowlist.NewRedactingLogger(os.Stderr, "whatsapp-mcp", allowlist.LevelWarn)

	al, err := allowlist.New(types.EmptyJID)
	if err != nil {
		return err
	}
	msgStore, err := store.Open(filepath.Join(stateDir, "messages.db"), al)
	if err != nil {
		return err
	}
	defer msgStore.Close()

	var d *daemon.Daemon
	transport, err := daemon.NewWhatsMeowTransport(ctx, filepath.Join(stateDir, "whatsmeow.db"), al, logger, func(evt any) {
		if d != nil {
			d.HandleEvent(context.Background(), evt)
		}
	})
	if err != nil {
		return err
	}
	defer transport.Close()

	d = daemon.NewDaemon(daemon.Config{
		StateDir:    stateDir,
		SopsPath:    sopsPath,
		MaxSends10m: envInt("WHATSAPP_MCP_MAX_SENDS_10M", daemon.DefaultMaxSends10m),
		MaxSends24h: envInt("WHATSAPP_MCP_MAX_SENDS_24H", daemon.DefaultMaxSends24h),
		Signature:   signatureFromEnv(),
	}, al, msgStore, transport, logger)

	if err := d.ReloadAllowlist(); err != nil {
		logger.Warnf("allowlist load error (staying fail-closed): %v", err)
	}

	// Connect only AFTER daemon + allowlist are initialized.
	transport.ConnectIfPaired()

	sockPath := filepath.Join(stateDir, "daemon.sock")
	return daemon.ServeUnix(ctx, sockPath, d.HTTPHandler())
}

func runMCP() error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	sockPath := filepath.Join(defaultStateDir(), "daemon.sock")
	client := daemon.NewClient(sockPath)
	srv := mcpserver.NewServer(client)
	return srv.Run(ctx, &mcp.StdioTransport{})
}

func runPair() error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	sockPath := filepath.Join(defaultStateDir(), "daemon.sock")
	client := daemon.NewClient(sockPath)

	fmt.Println("Scan the QR code below with WhatsApp on your phone:")
	fmt.Println("  WhatsApp > Settings > Linked devices > Link a device")
	fmt.Println()

	var pairErr error
	err := client.PairStream(ctx, func(ev daemon.PairEvent) {
		switch ev.Event {
		case "code":
			fmt.Println("\n--- New QR Code (valid ~20s) ---")
			qrterminal.GenerateHalfBlock(ev.Code, qrterminal.L, os.Stdout)
		case "success":
			fmt.Println("\nPaired successfully! Device is listed as 'devbox-whatsapp-mcp' in Linked devices.")
		case "timeout":
			pairErr = errors.New("QR code timed out before scanning; run 'whatsapp-mcp pair' again")
		case "error":
			pairErr = errors.New(ev.Error)
		}
	})
	if err != nil {
		return err
	}
	return pairErr
}

func runSetContact(args []string) error {
	if len(args) != 1 {
		return errors.New("usage: whatsapp-mcp set-contact <E164-phone-number>")
	}
	jid, err := allowlist.NormalizePhoneToJID(args[0])
	if err != nil {
		return err
	}

	stateDir := defaultStateDir()
	if err := ensureStateDir(stateDir); err != nil {
		return err
	}
	targetPath := filepath.Join(stateDir, "allowed_jid")
	tmpPath := targetPath + ".tmp"
	if err := os.WriteFile(tmpPath, []byte(jid.String()+"\n"), 0o600); err != nil {
		return err
	}
	if err := os.Chmod(tmpPath, 0o600); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}

	// Notify running daemon if reachable.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	client := daemon.NewClient(filepath.Join(stateDir, "daemon.sock"))
	if err := client.ReloadAllowlist(ctx); err != nil {
		if strings.Contains(err.Error(), "daemon unreachable") {
			fmt.Println("Contact saved (mode 0600). Daemon is not running yet; it will load the contact on start.")
			return nil
		}
		return err
	}
	fmt.Println("Contact saved (mode 0600) and reloaded by daemon.")
	return nil
}

func runStatus() error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	client := daemon.NewClient(filepath.Join(defaultStateDir(), "daemon.sock"))
	st, err := client.Status(ctx)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(st)
}

func runIncomingMeta(args []string, sockPath string, out io.Writer) error {
	fs := flag.NewFlagSet("incoming-meta", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	since := fs.String("since", "", "optional Unix seconds or RFC3339 lower bound (inclusive)")
	limit := fs.Int("limit", 50, "maximum number of incoming messages to return (1-200)")
	if err := fs.Parse(args); err != nil {
		return usageError{err: err}
	}
	if fs.NArg() != 0 {
		return usageError{err: errors.New("unexpected positional arguments; usage: whatsapp-mcp incoming-meta [--since <unix|RFC3339>] [--limit N]")}
	}
	if *limit < 1 || *limit > 200 {
		return usageError{err: errors.New("--limit must be between 1 and 200")}
	}
	if _, err := daemon.ParseSinceFlexible(*since); err != nil {
		return usageError{err: err}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	client := daemon.NewClient(sockPath)
	resp, err := client.IncomingMeta(ctx, daemon.IncomingMetaRequest{
		Since: *since,
		Limit: *limit,
	})
	if err != nil {
		return err
	}
	return json.NewEncoder(out).Encode(resp)
}

func runBackfill(args []string, sockPath string, out io.Writer) error {
	fs := flag.NewFlagSet("backfill", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	days := fs.Int("days", daemon.DefaultBackfillDays, "number of days of history to backfill (1-90)")
	maxPages := fs.Int("max-pages", daemon.DefaultBackfillMaxPages, "maximum on-demand history pages to request (1-100)")
	pageTimeout := fs.Int("page-timeout", int(daemon.DefaultBackfillPageTimeout/time.Second), "per-page wait timeout in seconds (1-60)")
	if err := fs.Parse(args); err != nil {
		return usageError{err: err}
	}
	if fs.NArg() != 0 {
		return usageError{err: errors.New("unexpected positional arguments; usage: whatsapp-mcp backfill [--days 90] [--max-pages 40] [--page-timeout 15]")}
	}
	if *days < 1 || *days > daemon.MaxBackfillDays {
		return usageError{err: fmt.Errorf("--days must be between 1 and %d", daemon.MaxBackfillDays)}
	}
	if *maxPages < 1 || *maxPages > daemon.MaxBackfillMaxPages {
		return usageError{err: fmt.Errorf("--max-pages must be between 1 and %d", daemon.MaxBackfillMaxPages)}
	}
	if *pageTimeout < 1 || *pageTimeout > daemon.MaxBackfillPageTimeoutSecs {
		return usageError{err: fmt.Errorf("--page-timeout must be between 1 and %d", daemon.MaxBackfillPageTimeoutSecs)}
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	totalTimeout := time.Duration(*maxPages)*time.Duration(*pageTimeout)*time.Second + 30*time.Second
	if totalTimeout < 60*time.Second {
		totalTimeout = 60 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx, totalTimeout)
	defer cancel()

	client := daemon.NewClient(sockPath)
	resp, err := client.Backfill(ctx, daemon.BackfillRequest{
		Days:               *days,
		MaxPages:           *maxPages,
		PageTimeoutSeconds: *pageTimeout,
	})
	if err != nil {
		return err
	}
	enc := json.NewEncoder(out)
	enc.SetIndent("", "  ")
	return enc.Encode(resp)
}
