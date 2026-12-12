package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/store"
)

type sentRecord struct {
	target types.JID
	text   string
}

type fakeTransport struct {
	paired          bool
	connected       bool
	ownJID          types.JID
	sent            []sentRecord
	marked          []types.MessageID
	sendErr         error
	onRequestSync   func(ctx context.Context, anchor *types.MessageInfo, count int) (string, error)
	onDownloadSync  func(ctx context.Context, notif *waE2E.HistorySyncNotification) (*waHistorySync.HistorySync, error)
	downloadCalls   int
	syncAnchorsSeen []*types.MessageInfo
}

func (f *fakeTransport) SendText(_ context.Context, target types.JID, text string) (string, time.Time, error) {
	if f.sendErr != nil {
		return "", time.Time{}, f.sendErr
	}
	f.sent = append(f.sent, sentRecord{target: target, text: text})
	return "sent-1", time.Date(2026, 12, 11, 19, 0, 0, 0, time.UTC), nil
}

func (f *fakeTransport) MarkRead(_ context.Context, ids []types.MessageID, _ time.Time, _, _ types.JID) error {
	f.marked = append(f.marked, ids...)
	return nil
}

func (f *fakeTransport) RequestHistorySync(ctx context.Context, anchor *types.MessageInfo, count int) (string, error) {
	f.syncAnchorsSeen = append(f.syncAnchorsSeen, anchor)
	if f.onRequestSync != nil {
		return f.onRequestSync(ctx, anchor, count)
	}
	return "req-default", nil
}

func (f *fakeTransport) DownloadOnDemandHistorySync(ctx context.Context, notif *waE2E.HistorySyncNotification) (*waHistorySync.HistorySync, error) {
	f.downloadCalls++
	if f.onDownloadSync != nil {
		return f.onDownloadSync(ctx, notif)
	}
	return &waHistorySync.HistorySync{SyncType: waHistorySync.HistorySync_ON_DEMAND.Enum()}, nil
}

func (f *fakeTransport) IsPaired() bool                                             { return f.paired }
func (f *fakeTransport) IsConnected() bool                                          { return f.connected }
func (f *fakeTransport) OwnJID() types.JID                                          { return f.ownJID }
func (f *fakeTransport) LIDs() allowlist.LIDResolver                                { return nil }
func (f *fakeTransport) StartPairing(_ context.Context) (<-chan PairEvent, error)   { return nil, nil }
func (f *fakeTransport) Close()                                                     {}

func TestDaemonAllowlistIngestionAndSendRefusal(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	stranger := types.NewJID("15559998888", types.DefaultUserServer)
	group := types.NewJID("120363000000", types.GroupServer)
	own := types.NewJID("15550001111", types.DefaultUserServer)

	dir := t.TempDir()
	al, err := allowlist.New(allowed)
	if err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(filepath.Join(dir, "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	tr := &fakeTransport{paired: true, connected: true, ownJID: own}
	now := time.Date(2026, 12, 11, 18, 30, 0, 0, time.UTC)
	d := NewDaemon(Config{
		StateDir:  dir,
		Signature: DefaultSignature,
		NowFunc:   func() time.Time { return now },
	}, al, st, tr, nil)

	// 1. Non-allowlisted DM arrives -> MUST be dropped before storage.
	d.HandleEvent(ctx, &events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: stranger, Sender: stranger},
			ID:            "stranger-1",
			Timestamp:     now,
		},
		Message: &waE2E.Message{Conversation: proto.String("stranger secret")},
	})

	// 2. Group chat message (even from allowed sender) -> MUST be dropped.
	d.HandleEvent(ctx, &events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: group, Sender: allowed, IsGroup: true},
			ID:            "group-1",
			Timestamp:     now,
		},
		Message: &waE2E.Message{Conversation: proto.String("group secret")},
	})

	// 3. HistorySync event -> MUST be dropped.
	d.HandleEvent(ctx, &events.HistorySync{
		Data: &waHistorySync.HistorySync{},
	})

	// 4. Allowlisted DM (wrapped in ephemeralMessage) -> MUST be stored and returned.
	d.HandleEvent(ctx, &events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: allowed, Sender: allowed},
			ID:            "allowed-1",
			Timestamp:     now,
		},
		Message: &waE2E.Message{
			EphemeralMessage: &waE2E.FutureProofMessage{
				Message: &waE2E.Message{Conversation: proto.String("hello from allowed contact")},
			},
		},
	})

	// Verify ONLY allowed-1 is in messages.db and returned by ReadMessages.
	cnt, err := st.Count(ctx)
	if err != nil || cnt != 1 {
		t.Fatalf("expected exactly 1 stored message, got %d (err=%v)", cnt, err)
	}
	readResp, err := d.ReadMessages(ctx, ReadRequest{Limit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if len(readResp.Messages) != 1 || readResp.Messages[0].ID != "allowed-1" || readResp.Messages[0].Body != "hello from allowed contact" {
		t.Fatalf("unexpected read response: %+v", readResp.Messages)
	}

	// 5. Attempt to send to non-allowlisted JID -> MUST be refused with ZERO outbound transport calls.
	if _, err := d.SendToTarget(ctx, stranger, "should not send"); !errors.Is(err, allowlist.ErrNotAllowlisted) {
		t.Fatalf("expected ErrNotAllowlisted for stranger send, got %v", err)
	}
	if _, err := d.SendToTarget(ctx, group, "should not send"); !errors.Is(err, allowlist.ErrNotAllowlisted) {
		t.Fatalf("expected ErrNotAllowlisted for group send, got %v", err)
	}
	if len(tr.sent) != 0 {
		t.Fatalf("expected 0 transport sends after refused attempts, got %d", len(tr.sent))
	}

	// 6. Edit and revoke handling on allowlisted chat.
	d.HandleEvent(ctx, &events.Message{
		Info: types.MessageInfo{
			MessageSource: types.MessageSource{Chat: allowed, Sender: allowed},
			ID:            "edit-evt",
			Timestamp:     now.Add(time.Second),
		},
		Message: &waE2E.Message{
			ProtocolMessage: &waE2E.ProtocolMessage{
				Type: waE2E.ProtocolMessage_MESSAGE_EDIT.Enum(),
				Key:  &waCommon.MessageKey{ID: proto.String("allowed-1")},
				EditedMessage: &waE2E.Message{
					Conversation: proto.String("edited body"),
				},
			},
		},
	})
	readResp, _ = d.ReadMessages(ctx, ReadRequest{Limit: 20})
	if len(readResp.Messages) != 1 || readResp.Messages[0].Body != "edited body" {
		t.Fatalf("expected edited body, got %+v", readResp.Messages)
	}

	// 7. ReadSelf receipt from phone marks message read.
	d.HandleEvent(ctx, &events.Receipt{
		MessageSource: types.MessageSource{Chat: allowed},
		MessageIDs:    []types.MessageID{"allowed-1"},
		Timestamp:     now.Add(2 * time.Second),
		Type:          types.ReceiptTypeReadSelf,
	})
	unreadResp, _ := d.ReadMessages(ctx, ReadRequest{Limit: 20, UnreadOnly: true})
	if len(unreadResp.Messages) != 0 {
		t.Fatalf("expected 0 unread messages after ReadSelf receipt, got %+v", unreadResp.Messages)
	}

	// 8. Allowed send uses empty DefaultSignature by default (no suffix appended).
	if DefaultSignature != "" {
		t.Fatalf("expected DefaultSignature to be empty, got %q", DefaultSignature)
	}
	sendResp, err := d.SendMessage(ctx, "hi there")
	if err != nil {
		t.Fatalf("allowed SendMessage failed: %v", err)
	}
	if sendResp.MessageID != "sent-1" || len(tr.sent) != 1 || tr.sent[0].text != "hi there" {
		t.Fatalf("unexpected send result (expected verbatim text with no suffix): resp=%+v sent=%+v", sendResp, tr.sent)
	}

	// 9. Explicit non-empty Signature override still appends when configured.
	dSig := NewDaemon(Config{
		StateDir:  dir,
		Signature: "\n[custom]",
		NowFunc:   func() time.Time { return now },
	}, al, st, tr, nil)
	if _, err := dSig.SendMessage(ctx, "hello"); err != nil {
		t.Fatalf("SendMessage with explicit signature failed: %v", err)
	}
	if len(tr.sent) != 2 || tr.sent[1].text != "hello\n[custom]" {
		t.Fatalf("expected explicit signature appended, got %+v", tr.sent)
	}
}

func TestUnixSocketRoundTripAndErrorSanitization(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	dir := t.TempDir()
	sockPath := filepath.Join(dir, "daemon.sock")

	al, _ := allowlist.New(allowed)
	st, err := store.Open(filepath.Join(dir, "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	tr := &fakeTransport{
		paired:    true,
		connected: true,
		sendErr:   errors.New("failed to send to 15551112222@s.whatsapp.net: timeout"),
	}
	d := NewDaemon(Config{StateDir: dir}, al, st, tr, nil)

	go func() {
		_ = ServeUnix(ctx, sockPath, d.HTTPHandler())
	}()
	// Wait briefly for socket.
	client := NewClient(sockPath)
	var status StatusResponse
	for i := 0; i < 20; i++ {
		status, err = client.Status(ctx)
		if err == nil {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("client.Status failed: %v", err)
	}
	if !status.Configured || !status.Paired || !status.Connected {
		t.Fatalf("unexpected status: %+v", status)
	}

	// Transport error containing JID MUST be redacted at socket boundary.
	_, err = client.SendMessage(ctx, "hello")
	if err == nil {
		t.Fatal("expected send error")
	}
	if strings.Contains(err.Error(), "15551112222") {
		t.Fatalf("socket error leaked JID: %q", err.Error())
	}
}

func TestIncomingMetaEndpointExactJSONKeysAndUnconfigured(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	dir := t.TempDir()
	now := time.Date(2026, 12, 11, 20, 0, 0, 0, time.UTC)

	// 1. Unconfigured daemon: POST /incoming-meta returns HTTP 200 with configured=false and empty list.
	emptyAL, err := allowlist.New(types.EmptyJID)
	if err != nil {
		t.Fatal(err)
	}
	stUnconf, err := store.Open(filepath.Join(dir, "unconf.db"), emptyAL)
	if err != nil {
		t.Fatal(err)
	}
	defer stUnconf.Close()

	dUnconf := NewDaemon(Config{StateDir: dir, NowFunc: func() time.Time { return now }}, emptyAL, stUnconf, &fakeTransport{paired: false, connected: false}, nil)
	req := httptest.NewRequest(http.MethodPost, "/incoming-meta", strings.NewReader(`{}`))
	rec := httptest.NewRecorder()
	dUnconf.HTTPHandler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("unconfigured /incoming-meta status = %d, want 200 (body=%s)", rec.Code, rec.Body.String())
	}
	var unconfRaw map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &unconfRaw); err != nil {
		t.Fatalf("decode unconfigured JSON: %v", err)
	}
	if unconfRaw["configured"] != false {
		t.Fatalf("expected configured=false, got %v", unconfRaw["configured"])
	}
	msgsAny, ok := unconfRaw["messages"].([]any)
	if !ok || len(msgsAny) != 0 {
		t.Fatalf("expected messages=[], got %#v", unconfRaw["messages"])
	}

	// 2. Configured daemon with incoming + outgoing messages: pin exact JSON key set (no body/jid/read_at).
	al, _ := allowlist.New(allowed)
	st, err := store.Open(filepath.Join(dir, "conf.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_ = st.InsertMessage(ctx, store.Message{
		ID: "secret-in-1", ChatJID: allowed, Timestamp: now.Add(-10 * time.Second),
		FromMe: false, Origin: store.OriginContact, Body: "TOP_SECRET_BODY_DO_NOT_LEAK", MediaType: "image",
	}, nil)
	_ = st.InsertMessage(ctx, store.Message{
		ID: "out-1", ChatJID: allowed, Timestamp: now.Add(-5 * time.Second),
		FromMe: true, Origin: store.OriginAgent, Body: "my outbound",
	}, nil)

	d := NewDaemon(Config{StateDir: dir, NowFunc: func() time.Time { return now }}, al, st, &fakeTransport{paired: true, connected: true}, nil)

	// Test Unix-seconds since AND exact JSON schema over HTTP handler.
	sinceBody := fmt.Sprintf(`{"since":"%d","limit":50}`, now.Add(-20*time.Second).Unix())
	req2 := httptest.NewRequest(http.MethodPost, "/incoming-meta", strings.NewReader(sinceBody))
	rec2 := httptest.NewRecorder()
	d.HTTPHandler().ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("configured /incoming-meta status = %d, want 200 (body=%s)", rec2.Code, rec2.Body.String())
	}
	rawStr := rec2.Body.String()
	if strings.Contains(rawStr, "TOP_SECRET_BODY_DO_NOT_LEAK") || strings.Contains(rawStr, "15551112222") {
		t.Fatalf("response leaked body or JID: %s", rawStr)
	}

	var top map[string]any
	if err := json.Unmarshal(rec2.Body.Bytes(), &top); err != nil {
		t.Fatal(err)
	}
	wantTopKeys := map[string]bool{
		"v": true, "configured": true, "paired": true, "connected": true,
		"logged_out": true, "outdated": true, "truncated": true, "messages": true,
	}
	if len(top) != len(wantTopKeys) {
		t.Fatalf("top-level keys = %v, want exact set %v", top, wantTopKeys)
	}
	for k := range wantTopKeys {
		if _, ok := top[k]; !ok {
			t.Fatalf("missing top-level key %q", k)
		}
	}
	items := top["messages"].([]any)
	if len(items) != 1 {
		t.Fatalf("expected 1 incoming message, got %d (%v)", len(items), items)
	}
	m0 := items[0].(map[string]any)
	if len(m0) != 2 || m0["id"] != "secret-in-1" || int64(m0["ts"].(float64)) != now.Add(-10*time.Second).Unix() {
		t.Fatalf("expected exact keys {id, ts}, got %#v", m0)
	}

	// RFC3339 since also works, and invalid since returns HTTP 400.
	rfcBody := fmt.Sprintf(`{"since":%q}`, now.Add(-10*time.Second).Format(time.RFC3339))
	req3 := httptest.NewRequest(http.MethodPost, "/incoming-meta", strings.NewReader(rfcBody))
	rec3 := httptest.NewRecorder()
	d.HTTPHandler().ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusOK {
		t.Fatalf("RFC3339 since status = %d, want 200", rec3.Code)
	}

	reqBad := httptest.NewRequest(http.MethodPost, "/incoming-meta", strings.NewReader(`{"since":"not-a-ts"}`))
	recBad := httptest.NewRecorder()
	d.HTTPHandler().ServeHTTP(recBad, reqBad)
	if recBad.Code != http.StatusBadRequest {
		t.Fatalf("bad since status = %d, want 400", recBad.Code)
	}

	// Client round-trip over Unix socket.
	sockCtx, sockCancel := context.WithCancel(context.Background())
	defer sockCancel()
	sockPath := filepath.Join(dir, "meta.sock")
	go func() {
		_ = ServeUnix(sockCtx, sockPath, d.HTTPHandler())
	}()
	cli := NewClient(sockPath)
	var resp IncomingMetaResponse
	for i := 0; i < 20; i++ {
		resp, err = cli.IncomingMeta(ctx, IncomingMetaRequest{Limit: 50})
		if err == nil {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("client.IncomingMeta failed: %v", err)
	}
	if resp.V != 1 || !resp.Configured || !resp.Paired || !resp.Connected || len(resp.Messages) != 1 || resp.Messages[0].ID != "secret-in-1" {
		t.Fatalf("unexpected client IncomingMeta response: %+v", resp)
	}
}

func makeHistoryWebMsg(chat types.JID, id string, ts time.Time, fromMe bool, text string) *waHistorySync.HistorySyncMsg {
	return &waHistorySync.HistorySyncMsg{
		Message: &waWeb.WebMessageInfo{
			Key: &waCommon.MessageKey{
				RemoteJID: proto.String(chat.String()),
				FromMe:    proto.Bool(fromMe),
				ID:        proto.String(id),
			},
			MessageTimestamp: proto.Uint64(uint64(ts.UTC().Unix())),
			Message: &waE2E.Message{
				Conversation: proto.String(text),
			},
		},
	}
}

func TestBackfillPaginationAllowlistRetentionAndRateLimit(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	stranger := types.NewJID("15559998888", types.DefaultUserServer)
	group := types.NewJID("120363000000", types.GroupServer)
	own := types.NewJID("15550001111", types.DefaultUserServer)

	dir := t.TempDir()
	al, err := allowlist.New(allowed)
	if err != nil {
		t.Fatal(err)
	}
	st, err := store.Open(filepath.Join(dir, "messages.db"), al)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 11, 22, 0, 0, 0, time.UTC)
	currentNow := now

	// Seed one live anchor message from today.
	if err := st.InsertMessage(ctx, store.Message{
		ID: "live-anchor", ChatJID: allowed, Timestamp: now.Add(-10 * time.Minute),
		FromMe: true, Origin: store.OriginPhone, Body: "live ping",
	}, nil); err != nil {
		t.Fatal(err)
	}

	page1 := &waHistorySync.HistorySync{
		SyncType: waHistorySync.HistorySync_ON_DEMAND.Enum(),
		Conversations: []*waHistorySync.Conversation{
			// Non-allowlisted DM and group MUST be dropped before storage.
			{
				ID: proto.String(stranger.String()),
				Messages: []*waHistorySync.HistorySyncMsg{
					makeHistoryWebMsg(stranger, "stranger-hist-1", now.Add(-2*time.Hour), false, "stranger secret"),
				},
			},
			{
				ID: proto.String(group.String()),
				Messages: []*waHistorySync.HistorySyncMsg{
					makeHistoryWebMsg(group, "group-hist-1", now.Add(-2*time.Hour), false, "group secret"),
				},
			},
			// Allowlisted chat: 2 messages from earlier today (both directions).
			// Set EndOfHistoryTransfer=true with COMPLETE_ON_DEMAND_SYNC_BUT_MORE_MSG_REMAIN_ON_PRIMARY
			// to verify pagination does NOT stop early when more messages remain on primary.
			{
				ID:                       proto.String(allowed.String()),
				EndOfHistoryTransfer:     proto.Bool(true),
				EndOfHistoryTransferType: waHistorySync.Conversation_COMPLETE_ON_DEMAND_SYNC_BUT_MORE_MSG_REMAIN_ON_PRIMARY.Enum(),
				Messages: []*waHistorySync.HistorySyncMsg{
					makeHistoryWebMsg(allowed, "hist-today-me", now.Add(-3*time.Hour), true, "done"),
					makeHistoryWebMsg(allowed, "hist-today-her", now.Add(-4*time.Hour), false, "here is the sheet"),
				},
			},
		},
	}

	msg85dTS := now.Add(-85 * 24 * time.Hour)
	msg95dTS := now.Add(-95 * 24 * time.Hour)
	page2 := &waHistorySync.HistorySync{
		SyncType: waHistorySync.HistorySync_ON_DEMAND.Enum(),
		Conversations: []*waHistorySync.Conversation{
			{
				ID: proto.String(allowed.String()),
				Messages: []*waHistorySync.HistorySyncMsg{
					makeHistoryWebMsg(allowed, "hist-85d", msg85dTS, false, "within 90d"),
					makeHistoryWebMsg(allowed, "hist-95d-too-old", msg95dTS, false, "older than 90d"),
				},
			},
		},
	}

	var d *Daemon
	pageIdx := 0
	tr := &fakeTransport{
		paired:    true,
		connected: true,
		ownJID:    own,
	}
	tr.onRequestSync = func(_ context.Context, anchor *types.MessageInfo, _ int) (string, error) {
		pageIdx++
		reqID := fmt.Sprintf("req-%d", pageIdx)
		go func(id string) {
			// Also inject a non-ON_DEMAND notification that MUST be ignored.
			d.HandleEvent(context.Background(), &events.Message{
				Info: types.MessageInfo{
					MessageSource: types.MessageSource{Chat: own, Sender: own, IsFromMe: true},
					ID:            "proto-full-" + id,
					Timestamp:     now,
				},
				Message: &waE2E.Message{
					ProtocolMessage: &waE2E.ProtocolMessage{
						Type: waE2E.ProtocolMessage_HISTORY_SYNC_NOTIFICATION.Enum(),
						HistorySyncNotification: &waE2E.HistorySyncNotification{
							SyncType:                 waE2E.HistorySyncType_FULL.Enum(),
							PeerDataRequestSessionID: proto.String(id),
						},
					},
				},
			})
			// Deliver the matching ON_DEMAND notification.
			d.HandleEvent(context.Background(), &events.Message{
				Info: types.MessageInfo{
					MessageSource: types.MessageSource{Chat: own, Sender: own, IsFromMe: true},
					ID:            "proto-ondemand-" + id,
					Timestamp:     now,
				},
				Message: &waE2E.Message{
					ProtocolMessage: &waE2E.ProtocolMessage{
						Type: waE2E.ProtocolMessage_HISTORY_SYNC_NOTIFICATION.Enum(),
						HistorySyncNotification: &waE2E.HistorySyncNotification{
							SyncType:                 waE2E.HistorySyncType_ON_DEMAND.Enum(),
							PeerDataRequestSessionID: proto.String(id),
						},
					},
				},
			})
		}(reqID)
		return reqID, nil
	}
	tr.onDownloadSync = func(_ context.Context, notif *waE2E.HistorySyncNotification) (*waHistorySync.HistorySync, error) {
		if notif.GetSyncType() != waE2E.HistorySyncType_ON_DEMAND {
			t.Errorf("DownloadOnDemandHistorySync called for non-ON_DEMAND sync type %s", notif.GetSyncType())
		}
		switch notif.GetPeerDataRequestSessionID() {
		case "req-1":
			return page1, nil
		case "req-2":
			return page2, nil
		default:
			return nil, fmt.Errorf("unexpected reqID %q", notif.GetPeerDataRequestSessionID())
		}
	}

	d = NewDaemon(Config{
		StateDir: dir,
		NowFunc:  func() time.Time { return currentNow },
	}, al, st, tr, nil)

	resp, err := d.Backfill(ctx, BackfillRequest{Days: 90, MaxPages: 10, PageTimeoutSeconds: 5})
	if err != nil {
		t.Fatalf("Backfill failed: %v", err)
	}
	if resp.PagesRequested != 2 || resp.PagesCompleted != 2 {
		t.Fatalf("expected 2 pages requested/completed, got %+v", resp)
	}
	if resp.StopReason != "reached_cutoff" {
		t.Fatalf("expected stop_reason=reached_cutoff, got %+v", resp)
	}
	if resp.MessagesInserted != 3 {
		t.Fatalf("expected 3 messages inserted, got %+v", resp)
	}
	if resp.DroppedOtherChats != 2 {
		t.Fatalf("expected 2 other-chat conversations dropped, got %+v", resp)
	}
	if resp.DroppedTooOld != 1 {
		t.Fatalf("expected 1 too-old message dropped, got %+v", resp)
	}
	if tr.downloadCalls != 2 {
		t.Fatalf("expected exactly 2 ON_DEMAND downloads (FULL ignored), got %d", tr.downloadCalls)
	}
	// Verify second request was anchored on the oldest message from page 1.
	if len(tr.syncAnchorsSeen) != 2 || tr.syncAnchorsSeen[0].ID != "live-anchor" || tr.syncAnchorsSeen[1].ID != "hist-today-her" {
		t.Fatalf("unexpected pagination anchors: %+v", tr.syncAnchorsSeen)
	}

	// Verify stored messages: 4 total (live-anchor + 3 backfilled), NO stranger/group/95d.
	readResp, err := d.ReadMessages(ctx, ReadRequest{Limit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if len(readResp.Messages) != 4 {
		t.Fatalf("expected 4 stored messages, got %+v", readResp.Messages)
	}
	for _, m := range readResp.Messages {
		if m.Origin == store.OriginAgent {
			t.Fatalf("backfilled message %s must never have origin=agent", m.ID)
		}
	}
	// Backfilled historical contact messages MUST NOT flood unread_only queries.
	unreadResp, err := d.ReadMessages(ctx, ReadRequest{Limit: 20, UnreadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	if len(unreadResp.Messages) != 0 {
		t.Fatalf("expected 0 unread messages from backfill, got %+v", unreadResp.Messages)
	}
	// Rate limit must remain 100% untouched by backfilled from_me messages.
	stResp, err := d.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if stResp.RateLimitRemaining10m != DefaultMaxSends10m || stResp.RateLimitRemaining24h != DefaultMaxSends24h {
		t.Fatalf("backfill consumed send rate limit: %+v", stResp)
	}

	// Retention check: 6 days after backfill, hist-85d is 91 days old -> MUST purge,
	// while newer messages remain!
	currentNow = now.Add(6 * 24 * time.Hour)
	readAfter, err := d.ReadMessages(ctx, ReadRequest{Limit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if len(readAfter.Messages) != 3 {
		t.Fatalf("expected hist-85d purged at 91d message age (6d post-backfill), got %+v", readAfter.Messages)
	}
	for _, m := range readAfter.Messages {
		if m.ID == "hist-85d" {
			t.Fatalf("hist-85d should have been purged")
		}
	}

	// HTTP /backfill validation check: days > 90 returns 400.
	reqBad := httptest.NewRequest(http.MethodPost, "/backfill", strings.NewReader(`{"days":91}`))
	recBad := httptest.NewRecorder()
	d.HTTPHandler().ServeHTTP(recBad, reqBad)
	if recBad.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for days=91, got %d (%s)", recBad.Code, recBad.Body.String())
	}
}
