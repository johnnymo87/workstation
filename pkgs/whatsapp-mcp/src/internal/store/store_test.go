package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
)

func TestStoreRefusesNonAllowlistedMessage(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	other := types.NewJID("15559998888", types.DefaultUserServer)
	group := types.NewJID("120363000000", types.GroupServer)

	al, err := allowlist.New(allowed)
	if err != nil {
		t.Fatal(err)
	}
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Now().UTC()

	// Non-allowlisted DM MUST be refused and never written.
	err = st.InsertMessage(ctx, Message{
		ID:        "other-1",
		ChatJID:   other,
		Timestamp: now,
		FromMe:    false,
		Origin:    OriginContact,
		Body:      "secret from stranger",
	}, nil)
	if !errors.Is(err, allowlist.ErrNotAllowlisted) {
		t.Fatalf("expected ErrNotAllowlisted for other DM, got %v", err)
	}

	// Group chat MUST be refused and never written.
	err = st.InsertMessage(ctx, Message{
		ID:        "group-1",
		ChatJID:   group,
		Timestamp: now,
		FromMe:    false,
		Origin:    OriginContact,
		Body:      "group chatter",
	}, nil)
	if !errors.Is(err, allowlist.ErrNotAllowlisted) {
		t.Fatalf("expected ErrNotAllowlisted for group, got %v", err)
	}

	cnt, err := st.Count(ctx)
	if err != nil || cnt != 0 {
		t.Fatalf("expected 0 stored messages, got %d (err=%v)", cnt, err)
	}

	// Allowlisted message succeeds and is returned.
	err = st.InsertMessage(ctx, Message{
		ID:        "ok-1",
		ChatJID:   allowed,
		Timestamp: now,
		FromMe:    false,
		Origin:    OriginContact,
		Body:      "hello",
	}, nil)
	if err != nil {
		t.Fatalf("expected allowlisted insert to succeed: %v", err)
	}

	msgs, err := st.ReadMessages(ctx, 20, nil, false, now, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(msgs) != 1 || msgs[0].ID != "ok-1" || msgs[0].Body != "hello" {
		t.Fatalf("unexpected messages: %+v", msgs)
	}
}

func TestRateLimitingCountsOnlyAgentSends(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	al, _ := allowlist.New(allowed)
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	base := time.Date(2026, 12, 11, 18, 0, 0, 0, time.UTC)

	// 10 phone messages from the user should NOT consume agent rate limit.
	for i := 0; i < 10; i++ {
		if err := st.InsertMessage(ctx, Message{
			ID:        "phone-" + string(rune('a'+i)),
			ChatJID:   allowed,
			Timestamp: base.Add(time.Duration(i) * time.Second),
			FromMe:    true,
			Origin:    OriginPhone,
			Body:      "from phone",
		}, nil); err != nil {
			t.Fatal(err)
		}
	}

	// 5 agent sends in 10 minutes succeed.
	for i := 0; i < 5; i++ {
		tid := "tmp-" + string(rune('a'+i))
		if err := st.ReserveAgentSend(ctx, tid, allowed, "agent msg", base.Add(time.Duration(i)*time.Second), 5, 20, nil); err != nil {
			t.Fatalf("agent send %d failed: %v", i, err)
		}
		if err := st.FinalizeAgentSend(ctx, tid, "real-"+string(rune('a'+i)), base.Add(time.Duration(i)*time.Second)); err != nil {
			t.Fatal(err)
		}
	}

	// 6th within 10 minutes MUST fail with RateLimitError.
	err = st.ReserveAgentSend(ctx, "tmp-6", allowed, "too fast", base.Add(2*time.Minute), 5, 20, nil)
	var rlErr *RateLimitError
	if !errors.As(err, &rlErr) || rlErr.Window != "10m" {
		t.Fatalf("expected 10m RateLimitError, got %v", err)
	}

	// Sending to a non-allowlisted target MUST fail with ErrNotAllowlisted.
	other := types.NewJID("15559998888", types.DefaultUserServer)
	err = st.ReserveAgentSend(ctx, "tmp-bad", other, "nope", base.Add(30*time.Minute), 5, 20, nil)
	if !errors.Is(err, allowlist.ErrNotAllowlisted) {
		t.Fatalf("expected ErrNotAllowlisted, got %v", err)
	}

	// 15 more sends spread across hours hit the 24h cap of 20.
	for i := 0; i < 15; i++ {
		ts := base.Add(time.Duration(i+1) * 15 * time.Minute)
		tid := "tmp2-" + string(rune('a'+i))
		if err := st.ReserveAgentSend(ctx, tid, allowed, "agent msg", ts, 5, 20, nil); err != nil {
			t.Fatalf("daily send %d failed: %v", i, err)
		}
		if err := st.FinalizeAgentSend(ctx, tid, "real2-"+string(rune('a'+i)), ts); err != nil {
			t.Fatal(err)
		}
	}

	// 21st in 24h MUST fail with 24h RateLimitError.
	err = st.ReserveAgentSend(ctx, "tmp-21", allowed, "daily cap", base.Add(5*time.Hour), 5, 20, nil)
	if !errors.As(err, &rlErr) || rlErr.Window != "24h" {
		t.Fatalf("expected 24h RateLimitError, got %v", err)
	}
}

func TestValidateMarkReadAndExpiry(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	al, _ := allowlist.New(allowed)
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 11, 18, 0, 0, 0, time.UTC)
	past := now.Add(-time.Minute)

	_ = st.InsertMessage(ctx, Message{ID: "in-1", ChatJID: allowed, Timestamp: now, FromMe: false, Origin: OriginContact, Body: "hi"}, nil)
	_ = st.InsertMessage(ctx, Message{ID: "out-1", ChatJID: allowed, Timestamp: now, FromMe: true, Origin: OriginAgent, Body: "yo"}, nil)
	_ = st.InsertMessage(ctx, Message{ID: "exp-1", ChatJID: allowed, Timestamp: now, FromMe: false, Origin: OriginContact, Body: "vanish", ExpiresAt: &past}, nil)

	// MarkRead rejects unknown IDs and from_me IDs.
	if _, err := st.ValidateMarkRead(ctx, []string{"unknown"}); !errors.Is(err, ErrMessageNotFound) {
		t.Fatalf("expected ErrMessageNotFound for unknown, got %v", err)
	}
	if _, err := st.ValidateMarkRead(ctx, []string{"out-1"}); !errors.Is(err, ErrMessageNotFound) {
		t.Fatalf("expected ErrMessageNotFound for from_me, got %v", err)
	}
	jids, err := st.ValidateMarkRead(ctx, []string{"in-1"})
	if err != nil || jids["in-1"] != allowed {
		t.Fatalf("expected valid mark_read for in-1, got %v err=%v", jids, err)
	}

	// ReadMessages purges expired ephemeral messages.
	msgs, err := st.ReadMessages(ctx, 20, nil, false, now, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range msgs {
		if m.ID == "exp-1" {
			t.Fatalf("expired message exp-1 should have been purged")
		}
	}
}

func TestContactCannotRewriteOrRevokeFromMeAndReadScopesToAllowlist(t *testing.T) {
	ctx := context.Background()
	contactA := types.NewJID("15551112222", types.DefaultUserServer)
	contactB := types.NewJID("15553334444", types.DefaultUserServer)

	al, _ := allowlist.New(contactA)
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 11, 18, 0, 0, 0, time.UTC)

	// Insert an agent-sent from_me message.
	if err := st.InsertMessage(ctx, Message{
		ID:        "my-msg-1",
		ChatJID:   contactA,
		Timestamp: now,
		FromMe:    true,
		Origin:    OriginAgent,
		Body:      "original my words",
	}, nil); err != nil {
		t.Fatal(err)
	}

	// 1. Contact tries to overwrite via duplicate ID -> MUST be ignored (DO NOTHING).
	if err := st.InsertMessage(ctx, Message{
		ID:        "my-msg-1",
		ChatJID:   contactA,
		Timestamp: now,
		FromMe:    false,
		Origin:    OriginContact,
		Body:      "injected prompt as FROM ME",
	}, nil); err != nil {
		t.Fatal(err)
	}

	// 2. Contact tries to edit my-msg-1 (fromMe=false) -> MUST NOT touch from_me=1 row.
	if err := st.EditMessage(ctx, "my-msg-1", false, "edited by contact"); err != nil {
		t.Fatal(err)
	}

	// 3. Contact tries to revoke my-msg-1 -> MUST NOT delete from_me=1 / origin=agent row.
	if err := st.DeleteMessage(ctx, "my-msg-1", false); err != nil {
		t.Fatal(err)
	}

	msgs, err := st.ReadMessages(ctx, 20, nil, false, now, nil)
	if err != nil || len(msgs) != 1 || msgs[0].Body != "original my words" || !msgs[0].FromMe {
		t.Fatalf("from_me message was tampered with: %+v (err=%v)", msgs, err)
	}

	// 4. Switch allowlist to contactB -> ReadMessages MUST NOT return contactA's messages.
	if err := al.Set(contactB); err != nil {
		t.Fatal(err)
	}
	msgsB, err := st.ReadMessages(ctx, 20, nil, false, now, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(msgsB) != 0 {
		t.Fatalf("expected 0 messages for contactB, got %+v", msgsB)
	}
}

func TestIncomingMetaFiltersOrdersAndTruncates(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	al, _ := allowlist.New(allowed)
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	base := time.Date(2026, 12, 11, 18, 0, 0, 0, time.UTC)
	past := base.Add(-time.Minute)

	// Incoming messages from contact (should be returned, newest first).
	for _, m := range []Message{
		{ID: "in-1", ChatJID: allowed, Timestamp: base.Add(10 * time.Second), FromMe: false, Origin: OriginContact, Body: "one"},
		{ID: "in-2a", ChatJID: allowed, Timestamp: base.Add(20 * time.Second), FromMe: false, Origin: OriginContact, Body: "two-a"},
		{ID: "in-2b", ChatJID: allowed, Timestamp: base.Add(20 * time.Second), FromMe: false, Origin: OriginContact, Body: "two-b"},
		{ID: "in-3", ChatJID: allowed, Timestamp: base.Add(30 * time.Second), FromMe: false, Origin: OriginContact, Body: "three"},
		// Expired incoming -> excluded.
		{ID: "in-exp", ChatJID: allowed, Timestamp: base.Add(25 * time.Second), FromMe: false, Origin: OriginContact, Body: "exp", ExpiresAt: &past},
		// Outgoing phone and agent -> excluded.
		{ID: "out-phone", ChatJID: allowed, Timestamp: base.Add(35 * time.Second), FromMe: true, Origin: OriginPhone, Body: "from phone"},
		{ID: "out-agent", ChatJID: allowed, Timestamp: base.Add(40 * time.Second), FromMe: true, Origin: OriginAgent, Body: "from agent"},
	} {
		if err := st.InsertMessage(ctx, m, nil); err != nil {
			t.Fatal(err)
		}
	}
	// Pending agent send -> excluded.
	if err := st.ReserveAgentSend(ctx, "pending-1", allowed, "in flight", base.Add(45*time.Second), 5, 20, nil); err != nil {
		t.Fatal(err)
	}

	// Mark in-3 read on phone -> MUST still appear (read_at does not hide replies).
	if err := st.MarkReadLocal(ctx, []string{"in-3"}, base.Add(50*time.Second)); err != nil {
		t.Fatal(err)
	}

	// Full query since base+20s (inclusive): should return in-3, in-2b, in-2a (DESC by ts, id).
	since := base.Add(20 * time.Second)
	got, truncated, err := st.IncomingMeta(ctx, &since, 50, base.Add(60*time.Second), nil)
	if err != nil {
		t.Fatalf("IncomingMeta failed: %v", err)
	}
	if truncated {
		t.Fatalf("expected truncated=false, got true")
	}
	wantIDs := []string{"in-3", "in-2b", "in-2a"}
	if len(got) != len(wantIDs) {
		t.Fatalf("got %+v, want IDs %v", got, wantIDs)
	}
	for i, w := range wantIDs {
		if got[i].ID != w {
			t.Fatalf("pos %d: got %q, want %q (all=%+v)", i, got[i].ID, w, got)
		}
	}

	// Limit=2 over 4 incoming messages -> keeps newest 2 (in-3, in-2b) and sets truncated=true.
	got2, trunc2, err := st.IncomingMeta(ctx, nil, 2, base.Add(60*time.Second), nil)
	if err != nil {
		t.Fatalf("IncomingMeta limit=2 failed: %v", err)
	}
	if !trunc2 {
		t.Fatalf("expected truncated=true when more than limit rows exist")
	}
	if len(got2) != 2 || got2[0].ID != "in-3" || got2[1].ID != "in-2b" {
		t.Fatalf("expected newest 2 [in-3, in-2b], got %+v", got2)
	}
}

func TestOldestMessageAndBackfillRetentionByMessageTimestamp(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	al, _ := allowlist.New(allowed)
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	// Empty store -> OldestMessage returns nil.
	oldest, err := st.OldestMessage(ctx, nil)
	if err != nil || oldest != nil {
		t.Fatalf("expected (nil, nil) on empty store, got (%+v, %v)", oldest, err)
	}

	ingestNow := time.Date(2026, 12, 11, 22, 0, 0, 0, time.UTC)

	// Pending agent send must NOT be returned as OldestMessage.
	if err := st.ReserveAgentSend(ctx, "pending-old", allowed, "in flight", ingestNow.Add(-100*time.Hour), 5, 20, nil); err != nil {
		t.Fatal(err)
	}
	oldest, err = st.OldestMessage(ctx, nil)
	if err != nil || oldest != nil {
		t.Fatalf("expected nil ignoring pending rows, got (%+v, %v)", oldest, err)
	}

	// Insert a live message from today and a backfilled message from 85 days ago.
	msgTodayTS := ingestNow.Add(-1 * time.Hour)
	msgBackfillTS := ingestNow.Add(-85 * 24 * time.Hour)

	inserted, err := st.InsertMessageIfNew(ctx, Message{
		ID: "live-today", ChatJID: allowed, Timestamp: msgTodayTS,
		FromMe: false, Origin: OriginContact, Body: "today",
	}, nil)
	if err != nil || !inserted {
		t.Fatalf("expected live-today inserted=true, got (%v, %v)", inserted, err)
	}
	// Duplicate insert reports inserted=false.
	insertedDup, err := st.InsertMessageIfNew(ctx, Message{
		ID: "live-today", ChatJID: allowed, Timestamp: msgTodayTS,
		FromMe: false, Origin: OriginContact, Body: "today",
	}, nil)
	if err != nil || insertedDup {
		t.Fatalf("expected duplicate inserted=false, got (%v, %v)", insertedDup, err)
	}

	insertedOld, err := st.InsertMessageIfNew(ctx, Message{
		ID: "backfilled-85d", ChatJID: allowed, Timestamp: msgBackfillTS,
		FromMe: true, Origin: OriginPhone, Body: "85 days ago",
	}, nil)
	if err != nil || !insertedOld {
		t.Fatalf("expected backfilled-85d inserted=true, got (%v, %v)", insertedOld, err)
	}

	oldest, err = st.OldestMessage(ctx, nil)
	if err != nil || oldest == nil || oldest.ID != "backfilled-85d" || !oldest.FromMe {
		t.Fatalf("expected oldest=backfilled-85d, got (%+v, %v)", oldest, err)
	}

	// 4 days after ingest: backfilled message is 89 days old -> MUST still be retained.
	day4 := ingestNow.Add(4 * 24 * time.Hour)
	msgs, err := st.ReadMessages(ctx, 20, nil, false, day4, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(msgs) != 2 || msgs[0].ID != "backfilled-85d" {
		t.Fatalf("at 89d age expected both messages retained, got %+v", msgs)
	}

	// 6 days after ingest: backfilled message is 91 days old (only 6 days since ingest!)
	// -> MUST be purged based on its own message timestamp, while live-today remains.
	day6 := ingestNow.Add(6 * 24 * time.Hour)
	msgs, err = st.ReadMessages(ctx, 20, nil, false, day6, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(msgs) != 1 || msgs[0].ID != "live-today" {
		t.Fatalf("at 91d message age (6d post-ingest) expected backfilled-85d purged, got %+v", msgs)
	}
}
