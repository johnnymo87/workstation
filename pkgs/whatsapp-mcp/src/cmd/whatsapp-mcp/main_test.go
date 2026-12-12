package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/daemon"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/store"
)

func TestRunIncomingMetaCLIValidationAndRoundTrip(t *testing.T) {
	dir := t.TempDir()
	sockPath := filepath.Join(dir, "daemon.sock")

	// Reject bad usage with usageError (maps to exit 2).
	var buf bytes.Buffer
	if err := runIncomingMeta([]string{"extra"}, sockPath, &buf); err == nil {
		t.Fatal("expected error for extra positional arg")
	} else {
		var ue usageError
		if !errors.As(err, &ue) {
			t.Fatalf("expected usageError, got %T: %v", err, err)
		}
	}
	if err := runIncomingMeta([]string{"--limit", "0"}, sockPath, &buf); err == nil {
		t.Fatal("expected error for --limit 0")
	}
	if err := runIncomingMeta([]string{"--limit", "201"}, sockPath, &buf); err == nil {
		t.Fatal("expected error for --limit 201")
	}
	if err := runIncomingMeta([]string{"--since", "not-a-timestamp"}, sockPath, &buf); err == nil {
		t.Fatal("expected error for invalid --since")
	} else {
		var ue usageError
		if !errors.As(err, &ue) {
			t.Fatalf("expected usageError for invalid --since, got %T: %v", err, err)
		}
	}
	if err := runIncomingMeta([]string{"--since", "1734000000000"}, sockPath, &buf); err == nil {
		t.Fatal("expected error for millisecond-scale --since")
	} else {
		var ue usageError
		if !errors.As(err, &ue) {
			t.Fatalf("expected usageError for ms --since, got %T: %v", err, err)
		}
	}

	// Start a real unix-socket daemon and exercise runIncomingMeta.
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	al, err := allowlist.New(allowed)
	if err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(filepath.Join(dir, "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	now := time.Date(2026, 12, 11, 21, 0, 0, 0, time.UTC)
	if err := st.InsertMessage(ctx, store.Message{
		ID: "msg-cli-1", ChatJID: allowed, Timestamp: now, FromMe: false, Origin: store.OriginContact, Body: "never-printed",
	}, nil); err != nil {
		t.Fatal(err)
	}
	d := daemon.NewDaemon(daemon.Config{StateDir: dir, NowFunc: func() time.Time { return now }}, al, st, nil, nil)
	go func() {
		_ = daemon.ServeUnix(ctx, sockPath, d.HTTPHandler())
	}()

	var runErr error
	for i := 0; i < 20; i++ {
		buf.Reset()
		runErr = runIncomingMeta([]string{"--since", "1797022800", "--limit", "10"}, sockPath, &buf)
		if runErr == nil {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if runErr != nil {
		t.Fatalf("runIncomingMeta failed: %v", runErr)
	}
	out := buf.String()
	if strings.Contains(out, "never-printed") || strings.Contains(out, "15551112222") {
		t.Fatalf("CLI output leaked body or JID: %s", out)
	}
	var parsed daemon.IncomingMetaResponse
	if err := json.Unmarshal(buf.Bytes(), &parsed); err != nil {
		t.Fatalf("invalid JSON output %q: %v", out, err)
	}
	if parsed.V != 1 || !parsed.Configured || len(parsed.Messages) != 1 || parsed.Messages[0].ID != "msg-cli-1" {
		t.Fatalf("unexpected parsed CLI output: %+v", parsed)
	}
}

func TestRunBackfillCLIValidation(t *testing.T) {
	sockPath := filepath.Join(t.TempDir(), "daemon.sock")
	var buf bytes.Buffer
	cases := [][]string{
		{"extra"},
		{"--days", "0"},
		{"--days", "91"},
		{"--max-pages", "0"},
		{"--max-pages", "101"},
		{"--page-timeout", "0"},
		{"--page-timeout", "61"},
	}
	for _, args := range cases {
		err := runBackfill(args, sockPath, &buf)
		if err == nil {
			t.Fatalf("expected error for args %v", args)
		}
		var ue usageError
		if !errors.As(err, &ue) {
			t.Fatalf("expected usageError for args %v, got %T: %v", args, err, err)
		}
	}
}
