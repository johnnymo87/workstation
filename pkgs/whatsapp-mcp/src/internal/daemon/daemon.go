package daemon

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	wastore "go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/store"
)

const (
	DefaultMaxSends10m           = 5
	DefaultMaxSends24h           = 20
	DefaultMaxTextRunes          = 4000
	DefaultSignature             = ""
	DefaultBackfillDays          = 90
	MaxBackfillDays              = 90
	DefaultBackfillMaxPages      = 40
	MaxBackfillMaxPages          = 100
	DefaultBackfillPageSize      = 50
	DefaultBackfillPageTimeout   = 15 * time.Second
	MaxBackfillPageTimeoutSecs   = 60
	MaxBackfillDecompressedBytes = 64 << 20
)

var (
	ErrBackfillInProgress     = errors.New("history backfill already in progress")
	ErrNoAnchorMessage        = errors.New("no anchor message stored yet; send or receive at least one message with the allowlisted contact first")
	ErrInvalidBackfillRequest = errors.New("invalid backfill request")
)

type PairEvent struct {
	Event string `json:"event"` // "code", "success", "timeout", "error"
	Code  string `json:"code,omitempty"`
	Error string `json:"error,omitempty"`
}

type StatusResponse struct {
	Configured            bool `json:"configured"`
	Paired                bool `json:"paired"`
	Connected             bool `json:"connected"`
	LoggedOut             bool `json:"logged_out"`
	Outdated              bool `json:"outdated"`
	StoredMessages        int  `json:"stored_messages"`
	RateLimitRemaining10m int  `json:"rate_limit_remaining_10m"`
	RateLimitRemaining24h int  `json:"rate_limit_remaining_24h"`
}

type ReadRequest struct {
	Limit      int    `json:"limit"`
	Since      string `json:"since,omitempty"`
	UnreadOnly bool   `json:"unread_only"`
}

type MessageDTO struct {
	ID        string `json:"id"`
	Timestamp string `json:"timestamp"`
	Direction string `json:"direction"` // "from_contact" or "from_me"
	Origin    string `json:"origin"`    // "contact", "phone", "agent"
	Body      string `json:"body"`
	MediaType string `json:"media_type,omitempty"`
	ReadAt    string `json:"read_at,omitempty"`
}

type ReadResponse struct {
	Messages []MessageDTO `json:"messages"`
}

type IncomingMetaRequest struct {
	Since string `json:"since,omitempty"`
	Limit int    `json:"limit,omitempty"`
}

type IncomingMetaMessage struct {
	ID string `json:"id"`
	TS int64  `json:"ts"`
}

type IncomingMetaResponse struct {
	V          int                   `json:"v"`
	Configured bool                  `json:"configured"`
	Paired     bool                  `json:"paired"`
	Connected  bool                  `json:"connected"`
	LoggedOut  bool                  `json:"logged_out"`
	Outdated   bool                  `json:"outdated"`
	Truncated  bool                  `json:"truncated"`
	Messages   []IncomingMetaMessage `json:"messages"`
}

type SendRequest struct {
	Text string `json:"text"`
}

type SendResponse struct {
	MessageID string `json:"message_id"`
	Timestamp string `json:"timestamp"`
}

type MarkReadRequest struct {
	MessageIDs []string `json:"message_ids"`
}

type MarkReadResponse struct {
	Marked int `json:"marked"`
}

type BackfillRequest struct {
	Days               int `json:"days,omitempty"`
	MaxPages           int `json:"max_pages,omitempty"`
	PageTimeoutSeconds int `json:"page_timeout_seconds,omitempty"`
}

type BackfillResponse struct {
	PagesRequested    int    `json:"pages_requested"`
	PagesCompleted    int    `json:"pages_completed"`
	MessagesExamined  int    `json:"messages_examined"`
	MessagesInserted  int    `json:"messages_inserted"`
	DroppedOtherChats int    `json:"dropped_other_chats"`
	DroppedTooOld     int    `json:"dropped_too_old"`
	StopReason        string `json:"stop_reason"`
	OldestTimestamp   string `json:"oldest_timestamp,omitempty"`
	StoredMessages    int    `json:"stored_messages"`
}

type ErrorResponse struct {
	Error string `json:"error"`
}

// Transport abstracts the underlying WhatsApp client so Daemon logic can be
// thoroughly unit-tested without a live WhatsApp connection.
type Transport interface {
	SendText(ctx context.Context, target types.JID, text string) (id string, ts time.Time, err error)
	MarkRead(ctx context.Context, ids []types.MessageID, ts time.Time, chat, sender types.JID) error
	RequestHistorySync(ctx context.Context, anchor *types.MessageInfo, count int) (reqID string, err error)
	DownloadOnDemandHistorySync(ctx context.Context, notif *waE2E.HistorySyncNotification) (*waHistorySync.HistorySync, error)
	IsPaired() bool
	IsConnected() bool
	OwnJID() types.JID
	LIDs() allowlist.LIDResolver
	StartPairing(ctx context.Context) (<-chan PairEvent, error)
	Close()
}

type Config struct {
	StateDir    string
	SopsPath    string
	MaxSends10m int
	MaxSends24h int
	Signature   string
	NowFunc     func() time.Time
}

type Daemon struct {
	cfg       Config
	allow     *allowlist.Allowlist
	msgStore  *store.Store
	transport Transport
	log       waLog.Logger

	sendMu        sync.Mutex
	backfillMu    sync.Mutex
	historyWaitMu sync.Mutex
	historyWaitCh chan *waE2E.HistorySyncNotification
	loggedOut     atomic.Bool
	outdated      atomic.Bool
}

func NewDaemon(cfg Config, al *allowlist.Allowlist, msgStore *store.Store, transport Transport, logger waLog.Logger) *Daemon {
	if cfg.MaxSends10m <= 0 {
		cfg.MaxSends10m = DefaultMaxSends10m
	}
	if cfg.MaxSends24h <= 0 {
		cfg.MaxSends24h = DefaultMaxSends24h
	}
	if cfg.NowFunc == nil {
		cfg.NowFunc = func() time.Time { return time.Now().UTC() }
	}
	if logger == nil {
		logger = allowlist.NewRedactingLogger(io.Discard, "daemon", allowlist.LevelWarn)
	}
	return &Daemon{
		cfg:       cfg,
		allow:     al,
		msgStore:  msgStore,
		transport: transport,
		log:       logger,
	}
}

func (d *Daemon) now() time.Time {
	return d.cfg.NowFunc().UTC()
}

func (d *Daemon) ReloadAllowlist() error {
	statePath := filepath.Join(d.cfg.StateDir, "allowed_jid")
	jid, ok, err := allowlist.LoadFromPaths(d.cfg.SopsPath, statePath)
	if err != nil {
		d.allow.Clear()
		return err
	}
	if !ok {
		d.allow.Clear()
		return nil
	}
	if d.transport != nil {
		own := d.transport.OwnJID().ToNonAD()
		if !own.IsEmpty() && own == jid.ToNonAD() {
			d.allow.Clear()
			return errors.New("allowlisted contact cannot be your own account")
		}
	}
	return d.allow.Set(jid)
}

func (d *Daemon) HandleEvent(ctx context.Context, evt any) {
	switch v := evt.(type) {
	case *events.Message:
		d.handleMessage(ctx, v)
	case *events.Receipt:
		d.handleReceipt(ctx, v)
	case *events.HistorySync:
		// Intentionally dropped: ManualHistorySyncDownload=true prevents
		// downloading history blobs, and any inline history sync payload is
		// discarded so non-allowlisted chats never reach storage.
		return
	case *events.PairSuccess:
		d.loggedOut.Store(false)
		// Re-check allowlist against newly paired OwnJID (refuses self-chat if set-contact ran pre-pair).
		if err := d.ReloadAllowlist(); err != nil {
			d.log.Warnf("allowlist rejected after pairing: %v", err)
		}
	case *events.LoggedOut:
		d.loggedOut.Store(true)
		d.log.Warnf("device logged out; entering standby until re-paired")
	case *events.ClientOutdated:
		d.outdated.Store(true)
		d.log.Errorf("WhatsApp client version outdated; restart daemon to refresh WA version")
	}
}

func (d *Daemon) handleMessage(ctx context.Context, evt *events.Message) {
	if evt == nil || evt.Message == nil {
		return
	}

	// Peer ProtocolMessages carrying HistorySyncNotification arrive from our
	// own phone (Chat == OwnJID, IsFromMe == true), so they do not match the
	// contact allowlist. Intercept them here BEFORE MatchesMessageSource:
	// NEVER download non-ON_DEMAND sync types (INITIAL_BOOTSTRAP, FULL, RECENT,
	// PUSH_NAME, etc.), and only forward ON_DEMAND notifications to an active
	// single-contact backfill waiter.
	if evt.Info.IsFromMe {
		if notif := extractHistorySyncNotification(evt.Message); notif != nil {
			if notif.GetSyncType() == waE2E.HistorySyncType_ON_DEMAND {
				d.deliverOnDemandHistoryNotification(notif)
			}
			return
		}
	}

	var lids allowlist.LIDResolver
	if d.transport != nil {
		lids = d.transport.LIDs()
	}
	// STRICT ALLOWLIST CHECK BEFORE ANY PROCESSING OR STORAGE.
	if !d.allow.MatchesMessageSource(ctx, evt.Info.MessageSource, lids) {
		return
	}

	raw := unwrapMessage(evt.Message)
	if raw == nil {
		return
	}

	// Handle protocol revokes (deletes) and edits (strictly enforcing sender ownership).
	if pm := raw.GetProtocolMessage(); pm != nil {
		switch pm.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			if key := pm.GetKey(); key != nil && key.GetID() != "" {
				_ = d.msgStore.DeleteMessage(ctx, key.GetID(), evt.Info.IsFromMe)
			}
			return
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			if key := pm.GetKey(); key != nil && key.GetID() != "" {
				body, _ := extractBody(unwrapMessage(pm.GetEditedMessage()))
				if body != "" {
					_ = d.msgStore.EditMessage(ctx, key.GetID(), evt.Info.IsFromMe, body)
				}
			}
			return
		default:
			return
		}
	}

	body, mediaType := extractBody(raw)
	if body == "" && mediaType == "" {
		return
	}

	origin := store.OriginContact
	if evt.Info.IsFromMe {
		origin = store.OriginPhone
	}

	var expiresAt *time.Time
	if expSec := extractExpirationSeconds(raw); expSec > 0 {
		t := evt.Info.Timestamp.UTC().Add(time.Duration(expSec) * time.Second)
		expiresAt = &t
	}

	_ = d.msgStore.InsertMessage(ctx, store.Message{
		ID:        evt.Info.ID,
		ChatJID:   evt.Info.Chat.ToNonAD(),
		Timestamp: evt.Info.Timestamp.UTC(),
		FromMe:    evt.Info.IsFromMe,
		Origin:    origin,
		Body:      body,
		MediaType: mediaType,
		ExpiresAt: expiresAt,
	}, lids)
}

func (d *Daemon) handleReceipt(ctx context.Context, evt *events.Receipt) {
	if evt == nil || evt.Type != types.ReceiptTypeReadSelf {
		return
	}
	var lids allowlist.LIDResolver
	if d.transport != nil {
		lids = d.transport.LIDs()
	}
	if !d.allow.MatchesChatJID(ctx, evt.Chat, lids) {
		return
	}
	ids := make([]string, len(evt.MessageIDs))
	for i, id := range evt.MessageIDs {
		ids[i] = string(id)
	}
	_ = d.msgStore.MarkReadLocal(ctx, ids, evt.Timestamp)
}

func unwrapMessage(m *waE2E.Message) *waE2E.Message {
	for i := 0; i < 6 && m != nil; i++ {
		switch {
		case m.GetEphemeralMessage() != nil && m.GetEphemeralMessage().GetMessage() != nil:
			m = m.GetEphemeralMessage().GetMessage()
		case m.GetViewOnceMessage() != nil && m.GetViewOnceMessage().GetMessage() != nil:
			m = m.GetViewOnceMessage().GetMessage()
		case m.GetViewOnceMessageV2() != nil && m.GetViewOnceMessageV2().GetMessage() != nil:
			m = m.GetViewOnceMessageV2().GetMessage()
		case m.GetViewOnceMessageV2Extension() != nil && m.GetViewOnceMessageV2Extension().GetMessage() != nil:
			m = m.GetViewOnceMessageV2Extension().GetMessage()
		case m.GetEditedMessage() != nil && m.GetEditedMessage().GetMessage() != nil:
			m = m.GetEditedMessage().GetMessage()
		case m.GetDocumentWithCaptionMessage() != nil && m.GetDocumentWithCaptionMessage().GetMessage() != nil:
			m = m.GetDocumentWithCaptionMessage().GetMessage()
		default:
			return m
		}
	}
	return m
}

func extractBody(m *waE2E.Message) (body string, mediaType string) {
	if m == nil {
		return "", ""
	}
	switch {
	case m.GetConversation() != "":
		return m.GetConversation(), ""
	case m.GetExtendedTextMessage() != nil:
		return m.GetExtendedTextMessage().GetText(), ""
	case m.GetImageMessage() != nil:
		cap := m.GetImageMessage().GetCaption()
		if cap == "" {
			cap = "[image]"
		}
		return cap, "image"
	case m.GetVideoMessage() != nil:
		cap := m.GetVideoMessage().GetCaption()
		if cap == "" {
			cap = "[video]"
		}
		return cap, "video"
	case m.GetDocumentMessage() != nil:
		cap := m.GetDocumentMessage().GetCaption()
		if cap == "" {
			cap = "[document]"
		}
		return cap, "document"
	case m.GetAudioMessage() != nil:
		return "[audio]", "audio"
	case m.GetStickerMessage() != nil:
		return "[sticker]", "sticker"
	default:
		return "", ""
	}
}

func extractExpirationSeconds(m *waE2E.Message) uint32 {
	if m == nil {
		return 0
	}
	switch {
	case m.GetExtendedTextMessage() != nil && m.GetExtendedTextMessage().GetContextInfo() != nil:
		return m.GetExtendedTextMessage().GetContextInfo().GetExpiration()
	case m.GetImageMessage() != nil && m.GetImageMessage().GetContextInfo() != nil:
		return m.GetImageMessage().GetContextInfo().GetExpiration()
	case m.GetVideoMessage() != nil && m.GetVideoMessage().GetContextInfo() != nil:
		return m.GetVideoMessage().GetContextInfo().GetExpiration()
	case m.GetDocumentMessage() != nil && m.GetDocumentMessage().GetContextInfo() != nil:
		return m.GetDocumentMessage().GetContextInfo().GetExpiration()
	default:
		return 0
	}
}

func (d *Daemon) Status(ctx context.Context) (StatusResponse, error) {
	cnt, err := d.msgStore.Count(ctx)
	if err != nil {
		return StatusResponse{}, err
	}
	rem10m, rem24h, err := d.msgStore.RateLimitRemaining(ctx, d.now(), d.cfg.MaxSends10m, d.cfg.MaxSends24h)
	if err != nil {
		return StatusResponse{}, err
	}
	paired := false
	connected := false
	if d.transport != nil {
		paired = d.transport.IsPaired()
		connected = d.transport.IsConnected()
	}
	return StatusResponse{
		Configured:            d.allow.IsConfigured(),
		Paired:                paired,
		Connected:             connected,
		LoggedOut:             d.loggedOut.Load(),
		Outdated:              d.outdated.Load(),
		StoredMessages:        cnt,
		RateLimitRemaining10m: rem10m,
		RateLimitRemaining24h: rem24h,
	}, nil
}

func (d *Daemon) ReadMessages(ctx context.Context, req ReadRequest) (ReadResponse, error) {
	var since *time.Time
	if strings.TrimSpace(req.Since) != "" {
		t, err := time.Parse(time.RFC3339, req.Since)
		if err != nil {
			return ReadResponse{}, fmt.Errorf("invalid 'since' RFC3339 timestamp")
		}
		since = &t
	}
	var lids allowlist.LIDResolver
	if d.transport != nil {
		lids = d.transport.LIDs()
	}
	msgs, err := d.msgStore.ReadMessages(ctx, req.Limit, since, req.UnreadOnly, d.now(), lids)
	if err != nil {
		return ReadResponse{}, err
	}
	dtos := make([]MessageDTO, 0, len(msgs))
	for _, m := range msgs {
		dir := "from_contact"
		if m.FromMe {
			dir = "from_me"
		}
		dto := MessageDTO{
			ID:        m.ID,
			Timestamp: m.Timestamp.UTC().Format(time.RFC3339),
			Direction: dir,
			Origin:    m.Origin,
			Body:      m.Body,
			MediaType: m.MediaType,
		}
		if m.ReadAt != nil {
			dto.ReadAt = m.ReadAt.UTC().Format(time.RFC3339)
		}
		dtos = append(dtos, dto)
	}
	return ReadResponse{Messages: dtos}, nil
}

// ErrInvalidSince indicates a malformed or out-of-range 'since' timestamp parameter.
var ErrInvalidSince = errors.New("invalid 'since' timestamp (expected Unix seconds or RFC3339)")

// ParseSinceFlexible parses either a non-negative Unix seconds integer (rejecting
// millisecond-scale timestamps > 9999999999) or an RFC3339 timestamp.
func ParseSinceFlexible(raw string) (*time.Time, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, nil
	}
	if sec, err := strconv.ParseInt(s, 10, 64); err == nil {
		if sec < 0 || sec > 9999999999 {
			return nil, fmt.Errorf("%w: Unix seconds out of range", ErrInvalidSince)
		}
		t := time.Unix(sec, 0).UTC()
		return &t, nil
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return nil, ErrInvalidSince
	}
	u := t.UTC()
	return &u, nil
}

// IncomingMeta returns health status plus metadata-only (id, ts) records for incoming
// messages from the allowlisted contact. Never returns message bodies, JIDs, media, or read_at.
func (d *Daemon) IncomingMeta(ctx context.Context, req IncomingMetaRequest) (IncomingMetaResponse, error) {
	since, err := ParseSinceFlexible(req.Since)
	if err != nil {
		return IncomingMetaResponse{}, err
	}
	paired := false
	connected := false
	var lids allowlist.LIDResolver
	if d.transport != nil {
		paired = d.transport.IsPaired()
		connected = d.transport.IsConnected()
		lids = d.transport.LIDs()
	}
	resp := IncomingMetaResponse{
		V:          1,
		Configured: d.allow.IsConfigured(),
		Paired:     paired,
		Connected:  connected,
		LoggedOut:  d.loggedOut.Load(),
		Outdated:   d.outdated.Load(),
		Truncated:  false,
		Messages:   make([]IncomingMetaMessage, 0),
	}
	if !resp.Configured {
		return resp, nil
	}
	msgs, truncated, err := d.msgStore.IncomingMeta(ctx, since, req.Limit, d.now(), lids)
	if errors.Is(err, allowlist.ErrNotConfigured) {
		resp.Configured = false
		return resp, nil
	}
	if err != nil {
		return IncomingMetaResponse{}, err
	}
	resp.Truncated = truncated
	resp.Messages = make([]IncomingMetaMessage, 0, len(msgs))
	for _, m := range msgs {
		resp.Messages = append(resp.Messages, IncomingMetaMessage{
			ID: m.ID,
			TS: m.Timestamp.UTC().Unix(),
		})
	}
	return resp, nil
}

// SendMessage sends to the single allowlisted contact (no recipient parameter).
func (d *Daemon) SendMessage(ctx context.Context, text string) (SendResponse, error) {
	allowedPN, ok := d.allow.AllowedPN()
	if !ok {
		return SendResponse{}, allowlist.ErrNotConfigured
	}
	return d.SendToTarget(ctx, allowedPN, text)
}

// SendToTarget enforces the allowlist, rate limit, and transport send under a single mutex.
func (d *Daemon) SendToTarget(ctx context.Context, target types.JID, text string) (SendResponse, error) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return SendResponse{}, errors.New("message text must not be empty")
	}
	if len([]rune(trimmed)) > DefaultMaxTextRunes {
		return SendResponse{}, fmt.Errorf("message text exceeds %d characters", DefaultMaxTextRunes)
	}

	d.sendMu.Lock()
	defer d.sendMu.Unlock()

	var lids allowlist.LIDResolver
	if d.transport != nil {
		lids = d.transport.LIDs()
	}
	if err := d.allow.IsAllowedTarget(ctx, target, lids); err != nil {
		return SendResponse{}, err
	}
	if d.transport == nil || !d.transport.IsPaired() {
		return SendResponse{}, errors.New("WhatsApp account is not paired; run 'whatsapp-mcp pair'")
	}
	if !d.transport.IsConnected() {
		return SendResponse{}, errors.New("WhatsApp daemon is not connected")
	}

	fullText := trimmed
	if d.cfg.Signature != "" && !strings.HasSuffix(fullText, d.cfg.Signature) {
		fullText += d.cfg.Signature
	}

	tempID := "pending-" + uuid.NewString()
	now := d.now()
	if err := d.msgStore.ReserveAgentSend(ctx, tempID, target, fullText, now, d.cfg.MaxSends10m, d.cfg.MaxSends24h, lids); err != nil {
		return SendResponse{}, err
	}

	msgID, ts, err := d.transport.SendText(ctx, target, fullText)
	if err != nil {
		// On context deadline/cancel the message may already have hit the wire;
		// keep the pending row counted against rate limits so we never undercount.
		if !errors.Is(err, context.DeadlineExceeded) && !errors.Is(err, context.Canceled) {
			_ = d.msgStore.CancelAgentSend(ctx, tempID)
		}
		return SendResponse{}, errors.New(allowlist.RedactJIDs(err.Error()))
	}
	if ts.IsZero() {
		ts = d.now()
	}
	_ = d.msgStore.FinalizeAgentSend(ctx, tempID, msgID, ts)

	return SendResponse{
		MessageID: msgID,
		Timestamp: ts.UTC().Format(time.RFC3339),
	}, nil
}

func (d *Daemon) MarkRead(ctx context.Context, ids []string) (MarkReadResponse, error) {
	if len(ids) == 0 || len(ids) > 50 {
		return MarkReadResponse{}, errors.New("message_ids must contain between 1 and 50 IDs")
	}
	if d.transport == nil || !d.transport.IsPaired() || !d.transport.IsConnected() {
		return MarkReadResponse{}, errors.New("WhatsApp daemon is not connected")
	}
	byID, err := d.msgStore.ValidateMarkRead(ctx, ids)
	if err != nil {
		return MarkReadResponse{}, err
	}
	lids := d.transport.LIDs()
	// Group by stored chat_jid and assert each against allowlist.
	byChat := make(map[types.JID][]types.MessageID)
	for _, id := range ids {
		chat := byID[id]
		if err := d.allow.IsAllowedTarget(ctx, chat, lids); err != nil {
			return MarkReadResponse{}, err
		}
		byChat[chat] = append(byChat[chat], types.MessageID(id))
	}
	now := d.now()
	for chat, msgIDs := range byChat {
		if err := d.transport.MarkRead(ctx, msgIDs, now, chat, chat); err != nil {
			return MarkReadResponse{}, errors.New(allowlist.RedactJIDs(err.Error()))
		}
	}
	if err := d.msgStore.MarkReadLocal(ctx, ids, now); err != nil {
		return MarkReadResponse{}, err
	}
	return MarkReadResponse{Marked: len(ids)}, nil
}

func extractHistorySyncNotification(m *waE2E.Message) *waE2E.HistorySyncNotification {
	if m == nil {
		return nil
	}
	if pm := m.GetProtocolMessage(); pm != nil && pm.GetHistorySyncNotification() != nil {
		return pm.GetHistorySyncNotification()
	}
	if dsm := m.GetDeviceSentMessage().GetMessage(); dsm != nil {
		if pm := dsm.GetProtocolMessage(); pm != nil && pm.GetHistorySyncNotification() != nil {
			return pm.GetHistorySyncNotification()
		}
	}
	return nil
}

func (d *Daemon) deliverOnDemandHistoryNotification(notif *waE2E.HistorySyncNotification) {
	d.historyWaitMu.Lock()
	ch := d.historyWaitCh
	d.historyWaitMu.Unlock()
	if ch == nil {
		return
	}
	select {
	case ch <- notif:
	default:
	}
}

type backfillPageResult struct {
	examined          int
	inserted          int
	droppedOtherChats int
	droppedTooOld     int
	reachedCutoff     bool
	endOfHistory      bool
	oldestAnchor      *store.Message
}

func (d *Daemon) ingestOnDemandHistorySync(
	ctx context.Context,
	hs *waHistorySync.HistorySync,
	now time.Time,
	cutoff time.Time,
	lids allowlist.LIDResolver,
) (backfillPageResult, error) {
	var res backfillPageResult
	if hs == nil {
		return res, nil
	}
	if hs.GetSyncType() != waHistorySync.HistorySync_ON_DEMAND {
		return res, fmt.Errorf("unexpected history sync type %s (expected ON_DEMAND)", hs.GetSyncType())
	}

	for _, conv := range hs.GetConversations() {
		if conv == nil {
			continue
		}
		convJID, err := types.ParseJID(conv.GetID())
		if err != nil {
			res.droppedOtherChats++
			continue
		}
		convJID = convJID.ToNonAD()
		// Strictly 1:1 DM with the single allowlisted contact (PN or LID);
		// drop all other chats, groups, broadcasts, and newsletters before storage.
		if (convJID.Server != types.DefaultUserServer && convJID.Server != types.HiddenUserServer) ||
			!d.allow.MatchesChatJID(ctx, convJID, lids) {
			res.droppedOtherChats++
			continue
		}

		if conv.EndOfHistoryTransferType != nil {
			switch conv.GetEndOfHistoryTransferType() {
			case waHistorySync.Conversation_COMPLETE_AND_NO_MORE_MESSAGE_REMAIN_ON_PRIMARY,
				waHistorySync.Conversation_COMPLETE_ON_DEMAND_SYNC_WITH_MORE_MSG_ON_PRIMARY_BUT_NO_ACCESS:
				res.endOfHistory = true
			}
		}

		for _, hsMsg := range conv.GetMessages() {
			webMsg := hsMsg.GetMessage()
			if webMsg == nil || webMsg.GetKey() == nil {
				continue
			}
			id := webMsg.GetKey().GetID()
			tsSec := webMsg.GetMessageTimestamp()
			if id == "" || tsSec == 0 {
				continue
			}
			res.examined++
			ts := time.Unix(int64(tsSec), 0).UTC()
			fromMe := webMsg.GetKey().GetFromMe()

			// Track oldest valid message in the allowlisted conversation so pagination
			// can advance even past non-text stubs or already-stored rows.
			if res.oldestAnchor == nil || ts.Before(res.oldestAnchor.Timestamp) ||
				(ts.Equal(res.oldestAnchor.Timestamp) && id < res.oldestAnchor.ID) {
				res.oldestAnchor = &store.Message{
					ID:        id,
					ChatJID:   convJID,
					Timestamp: ts,
					FromMe:    fromMe,
				}
			}

			// Belt-and-suspenders: if the message key carries a remoteJID, assert it also matches.
			if remoteStr := webMsg.GetKey().GetRemoteJID(); remoteStr != "" {
				remoteJID, parseErr := types.ParseJID(remoteStr)
				if parseErr != nil || !d.allow.MatchesChatJID(ctx, remoteJID.ToNonAD(), lids) {
					res.droppedOtherChats++
					continue
				}
			}

			if ts.Before(cutoff) {
				res.droppedTooOld++
				res.reachedCutoff = true
				continue
			}

			raw := unwrapMessage(webMsg.GetMessage())
			if raw == nil || raw.GetProtocolMessage() != nil {
				continue
			}
			body, mediaType := extractBody(raw)
			if body == "" && mediaType == "" {
				continue
			}

			var expiresAt *time.Time
			if expTS := webMsg.GetEphemeralExpirationTimestamp(); expTS > 0 {
				t := time.Unix(int64(expTS), 0).UTC()
				expiresAt = &t
			} else if expSec := extractExpirationSeconds(raw); expSec > 0 {
				t := ts.Add(time.Duration(expSec) * time.Second)
				expiresAt = &t
			} else if dur := webMsg.GetEphemeralDuration(); dur > 0 {
				start := ts
				if stTS := webMsg.GetEphemeralStartTimestamp(); stTS > 0 {
					start = time.Unix(int64(stTS), 0).UTC()
				}
				t := start.Add(time.Duration(dur) * time.Second)
				expiresAt = &t
			} else if convExp := conv.GetEphemeralExpiration(); convExp > 0 {
				t := ts.Add(time.Duration(convExp) * time.Second)
				expiresAt = &t
			}
			if expiresAt != nil && !expiresAt.After(now) {
				continue
			}

			origin := store.OriginContact
			var readAt *time.Time
			if fromMe {
				origin = store.OriginPhone // Never OriginAgent: backfill must not consume send rate limits.
			} else {
				// Mark backfilled historical contact messages as read so unread_only
				// queries are not flooded with up to 90 days of prior history.
				rt := ts
				readAt = &rt
			}

			inserted, err := d.msgStore.InsertMessageIfNew(ctx, store.Message{
				ID:        id,
				ChatJID:   convJID,
				Timestamp: ts,
				FromMe:    fromMe,
				Origin:    origin,
				Body:      body,
				MediaType: mediaType,
				ReadAt:    readAt,
				ExpiresAt: expiresAt,
			}, lids)
			if err != nil {
				return res, err
			}
			if inserted {
				res.inserted++
			}
		}
	}
	return res, nil
}

// Backfill requests older messages for the single allowlisted 1:1 chat via
// WhatsApp's on-demand per-chat history sync (PEER_DATA_OPERATION_REQUEST_MESSAGE
// / HISTORY_SYNC_ON_DEMAND), paginating backwards up to req.Days (default & max 90).
func (d *Daemon) Backfill(ctx context.Context, req BackfillRequest) (BackfillResponse, error) {
	days := req.Days
	if days == 0 {
		days = DefaultBackfillDays
	}
	if days < 1 || days > MaxBackfillDays {
		return BackfillResponse{}, fmt.Errorf("%w: days must be between 1 and %d", ErrInvalidBackfillRequest, MaxBackfillDays)
	}
	maxPages := req.MaxPages
	if maxPages == 0 {
		maxPages = DefaultBackfillMaxPages
	}
	if maxPages < 1 || maxPages > MaxBackfillMaxPages {
		return BackfillResponse{}, fmt.Errorf("%w: max_pages must be between 1 and %d", ErrInvalidBackfillRequest, MaxBackfillMaxPages)
	}
	pageTimeout := DefaultBackfillPageTimeout
	if req.PageTimeoutSeconds < 0 || req.PageTimeoutSeconds > MaxBackfillPageTimeoutSecs {
		return BackfillResponse{}, fmt.Errorf("%w: page_timeout_seconds must be between 1 and %d", ErrInvalidBackfillRequest, MaxBackfillPageTimeoutSecs)
	}
	if req.PageTimeoutSeconds > 0 {
		pageTimeout = time.Duration(req.PageTimeoutSeconds) * time.Second
	}

	if !d.allow.IsConfigured() {
		return BackfillResponse{}, allowlist.ErrNotConfigured
	}
	if d.transport == nil || !d.transport.IsPaired() {
		return BackfillResponse{}, errors.New("WhatsApp account is not paired; run 'whatsapp-mcp pair'")
	}
	if !d.transport.IsConnected() {
		return BackfillResponse{}, errors.New("WhatsApp daemon is not connected")
	}

	if !d.backfillMu.TryLock() {
		return BackfillResponse{}, ErrBackfillInProgress
	}
	defer d.backfillMu.Unlock()

	lids := d.transport.LIDs()
	now := d.now()
	cutoff := now.Add(-time.Duration(days) * 24 * time.Hour)

	anchor, err := d.msgStore.OldestMessage(ctx, lids)
	if err != nil {
		return BackfillResponse{}, err
	}
	if anchor == nil {
		return BackfillResponse{}, ErrNoAnchorMessage
	}

	var resp BackfillResponse
	if anchor.Timestamp.Before(cutoff) {
		resp.StopReason = "already_at_cutoff"
		resp.OldestTimestamp = anchor.Timestamp.UTC().Format(time.RFC3339)
		resp.StoredMessages, _ = d.msgStore.Count(ctx)
		return resp, nil
	}

	waitCh := make(chan *waE2E.HistorySyncNotification, 8)
	d.historyWaitMu.Lock()
	d.historyWaitCh = waitCh
	d.historyWaitMu.Unlock()
	defer func() {
		d.historyWaitMu.Lock()
		if d.historyWaitCh == waitCh {
			d.historyWaitCh = nil
		}
		d.historyWaitMu.Unlock()
	}()

	resp.StopReason = "max_pages"
	for page := 0; page < maxPages; page++ {
		if err := d.allow.IsAllowedTarget(ctx, anchor.ChatJID, lids); err != nil {
			return resp, err
		}
		anchorInfo := &types.MessageInfo{
			MessageSource: types.MessageSource{
				Chat:     anchor.ChatJID.ToNonAD(),
				IsFromMe: anchor.FromMe,
			},
			ID:        anchor.ID,
			Timestamp: anchor.Timestamp,
		}
		reqID, err := d.transport.RequestHistorySync(ctx, anchorInfo, DefaultBackfillPageSize)
		if err != nil {
			return resp, errors.New(allowlist.RedactJIDs(err.Error()))
		}
		resp.PagesRequested++

		// Wait for the matching ON_DEMAND HistorySyncNotification from the phone.
		var notif *waE2E.HistorySyncNotification
		timer := time.NewTimer(pageTimeout)
	waitLoop:
		for {
			select {
			case <-ctx.Done():
				timer.Stop()
				return resp, ctx.Err()
			case <-timer.C:
				resp.StopReason = "timeout"
				break waitLoop
			case n := <-waitCh:
				if n == nil || n.GetSyncType() != waE2E.HistorySyncType_ON_DEMAND {
					continue
				}
				if reqID != "" && n.GetPeerDataRequestSessionID() != "" && n.GetPeerDataRequestSessionID() != reqID {
					d.log.Debugf("on-demand history sync session id mismatch (got=%s want=%s); accepting serialized ON_DEMAND response", n.GetPeerDataRequestSessionID(), reqID)
				}
				notif = n
				timer.Stop()
				break waitLoop
			}
		}
		if notif == nil {
			break
		}

		hs, err := d.transport.DownloadOnDemandHistorySync(ctx, notif)
		if err != nil {
			return resp, errors.New(allowlist.RedactJIDs(err.Error()))
		}
		pageRes, err := d.ingestOnDemandHistorySync(ctx, hs, now, cutoff, lids)
		if err != nil {
			return resp, err
		}

		resp.PagesCompleted++
		resp.MessagesExamined += pageRes.examined
		resp.MessagesInserted += pageRes.inserted
		resp.DroppedOtherChats += pageRes.droppedOtherChats
		resp.DroppedTooOld += pageRes.droppedTooOld

		if pageRes.reachedCutoff {
			resp.StopReason = "reached_cutoff"
			break
		}
		if pageRes.endOfHistory {
			resp.StopReason = "end_of_history"
			break
		}
		if pageRes.oldestAnchor == nil {
			resp.StopReason = "empty_page"
			break
		}
		if pageRes.oldestAnchor.ID == anchor.ID || pageRes.oldestAnchor.Timestamp.After(anchor.Timestamp) {
			resp.StopReason = "no_progress"
			break
		}
		anchor = pageRes.oldestAnchor
	}

	_ = d.msgStore.PurgeExpired(ctx, now, store.DefaultRetentionTTL)
	if oldest, err := d.msgStore.OldestMessage(ctx, lids); err == nil && oldest != nil {
		resp.OldestTimestamp = oldest.Timestamp.UTC().Format(time.RFC3339)
	}
	resp.StoredMessages, _ = d.msgStore.Count(ctx)
	return resp, nil
}

// ---------------------------------------------------------------------------
// HTTP-over-Unix-domain-socket server
// ---------------------------------------------------------------------------

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, err error) {
	writeJSON(w, code, ErrorResponse{Error: allowlist.RedactJIDs(err.Error())})
}

func (d *Daemon) HTTPHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		st, err := d.Status(r.Context())
		if err != nil {
			writeErr(w, http.StatusInternalServerError, err)
			return
		}
		writeJSON(w, http.StatusOK, st)
	})
	mux.HandleFunc("POST /read", func(w http.ResponseWriter, r *http.Request) {
		var req ReadRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, errors.New("invalid JSON request"))
			return
		}
		resp, err := d.ReadMessages(r.Context(), req)
		if err != nil {
			writeErr(w, http.StatusBadRequest, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
	})
	mux.HandleFunc("POST /incoming-meta", func(w http.ResponseWriter, r *http.Request) {
		var req IncomingMetaRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, errors.New("invalid JSON request"))
			return
		}
		resp, err := d.IncomingMeta(r.Context(), req)
		if err != nil {
			status := http.StatusInternalServerError
			if errors.Is(err, ErrInvalidSince) {
				status = http.StatusBadRequest
			}
			writeErr(w, status, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
	})
	mux.HandleFunc("POST /send", func(w http.ResponseWriter, r *http.Request) {
		var req SendRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, errors.New("invalid JSON request"))
			return
		}
		resp, err := d.SendMessage(r.Context(), req.Text)
		if err != nil {
			status := http.StatusBadRequest
			var rl *store.RateLimitError
			if errors.As(err, &rl) {
				status = http.StatusTooManyRequests
			}
			writeErr(w, status, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
	})
	mux.HandleFunc("POST /mark-read", func(w http.ResponseWriter, r *http.Request) {
		var req MarkReadRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeErr(w, http.StatusBadRequest, errors.New("invalid JSON request"))
			return
		}
		resp, err := d.MarkRead(r.Context(), req.MessageIDs)
		if err != nil {
			writeErr(w, http.StatusBadRequest, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
	})
	mux.HandleFunc("POST /backfill", func(w http.ResponseWriter, r *http.Request) {
		var req BackfillRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeErr(w, http.StatusBadRequest, errors.New("invalid JSON request"))
			return
		}
		resp, err := d.Backfill(r.Context(), req)
		if err != nil {
			status := http.StatusInternalServerError
			switch {
			case errors.Is(err, ErrBackfillInProgress):
				status = http.StatusConflict
			case errors.Is(err, ErrInvalidBackfillRequest),
				errors.Is(err, ErrNoAnchorMessage),
				errors.Is(err, allowlist.ErrNotConfigured),
				errors.Is(err, allowlist.ErrNotAllowlisted):
				status = http.StatusBadRequest
			}
			writeErr(w, status, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
	})
	mux.HandleFunc("POST /reload-allowlist", func(w http.ResponseWriter, r *http.Request) {
		if err := d.ReloadAllowlist(); err != nil {
			writeErr(w, http.StatusBadRequest, err)
			return
		}
		st, _ := d.Status(r.Context())
		writeJSON(w, http.StatusOK, st)
	})
	mux.HandleFunc("POST /pair", func(w http.ResponseWriter, r *http.Request) {
		if d.transport == nil {
			writeErr(w, http.StatusServiceUnavailable, errors.New("transport unavailable"))
			return
		}
		ch, err := d.transport.StartPairing(r.Context())
		if err != nil {
			writeErr(w, http.StatusConflict, err)
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		enc := json.NewEncoder(w)
		for ev := range ch {
			ev.Error = allowlist.RedactJIDs(ev.Error)
			if err := enc.Encode(ev); err != nil {
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
	})
	return mux
}

func ServeUnix(ctx context.Context, sockPath string, handler http.Handler) error {
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return fmt.Errorf("listen unix %s: %w", sockPath, err)
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = ln.Close()
		return err
	}
	srv := &http.Server{Handler: handler}
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}()
	err = srv.Serve(ln)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// ---------------------------------------------------------------------------
// Unix-socket Client (used by mcp, pair, set-contact, status subcommands)
// ---------------------------------------------------------------------------

type Client struct {
	sockPath string
	http     *http.Client
}

func NewClient(sockPath string) *Client {
	return &Client{
		sockPath: sockPath,
		http: &http.Client{
			Transport: &http.Transport{
				DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
					return (&net.Dialer{}).DialContext(ctx, "unix", sockPath)
				},
			},
			Timeout: 30 * time.Second,
		},
	}
}

func (c *Client) doJSON(ctx context.Context, method, path string, reqBody, respBody any) error {
	var body io.Reader
	if reqBody != nil {
		b, err := json.Marshal(reqBody)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://daemon"+path, body)
	if err != nil {
		return err
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("daemon unreachable (%s): %w", c.sockPath, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		var er ErrorResponse
		if decErr := json.NewDecoder(resp.Body).Decode(&er); decErr == nil && er.Error != "" {
			return errors.New(er.Error)
		}
		return fmt.Errorf("daemon returned HTTP %d", resp.StatusCode)
	}
	if respBody != nil {
		return json.NewDecoder(resp.Body).Decode(respBody)
	}
	return nil
}

func (c *Client) Status(ctx context.Context) (StatusResponse, error) {
	var out StatusResponse
	err := c.doJSON(ctx, http.MethodGet, "/status", nil, &out)
	return out, err
}

func (c *Client) ReadMessages(ctx context.Context, req ReadRequest) (ReadResponse, error) {
	var out ReadResponse
	err := c.doJSON(ctx, http.MethodPost, "/read", req, &out)
	return out, err
}

func (c *Client) IncomingMeta(ctx context.Context, req IncomingMetaRequest) (IncomingMetaResponse, error) {
	var out IncomingMetaResponse
	err := c.doJSON(ctx, http.MethodPost, "/incoming-meta", req, &out)
	return out, err
}

func (c *Client) SendMessage(ctx context.Context, text string) (SendResponse, error) {
	var out SendResponse
	err := c.doJSON(ctx, http.MethodPost, "/send", SendRequest{Text: text}, &out)
	return out, err
}

func (c *Client) MarkRead(ctx context.Context, ids []string) (MarkReadResponse, error) {
	var out MarkReadResponse
	err := c.doJSON(ctx, http.MethodPost, "/mark-read", MarkReadRequest{MessageIDs: ids}, &out)
	return out, err
}

func (c *Client) ReloadAllowlist(ctx context.Context) error {
	return c.doJSON(ctx, http.MethodPost, "/reload-allowlist", nil, nil)
}

func (c *Client) Backfill(ctx context.Context, req BackfillRequest) (BackfillResponse, error) {
	// Multi-page history backfill can exceed the default 30s client timeout;
	// rely on ctx cancellation/deadline instead.
	longClient := &http.Client{
		Transport: c.http.Transport,
		Timeout:   0,
	}
	b, err := json.Marshal(req)
	if err != nil {
		return BackfillResponse{}, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://daemon/backfill", bytes.NewReader(b))
	if err != nil {
		return BackfillResponse{}, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	resp, err := longClient.Do(httpReq)
	if err != nil {
		return BackfillResponse{}, fmt.Errorf("daemon unreachable (%s): %w", c.sockPath, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		var er ErrorResponse
		if decErr := json.NewDecoder(resp.Body).Decode(&er); decErr == nil && er.Error != "" {
			return BackfillResponse{}, errors.New(er.Error)
		}
		return BackfillResponse{}, fmt.Errorf("daemon returned HTTP %d", resp.StatusCode)
	}
	var out BackfillResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return BackfillResponse{}, err
	}
	return out, nil
}

func (c *Client) PairStream(ctx context.Context, onEvent func(PairEvent)) error {
	// Long timeout for QR scanning (up to 3 minutes).
	pairHTTP := &http.Client{
		Transport: c.http.Transport,
		Timeout:   0,
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://daemon/pair", nil)
	if err != nil {
		return err
	}
	resp, err := pairHTTP.Do(req)
	if err != nil {
		return fmt.Errorf("daemon unreachable (%s): %w", c.sockPath, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		var er ErrorResponse
		if decErr := json.NewDecoder(resp.Body).Decode(&er); decErr == nil && er.Error != "" {
			return errors.New(er.Error)
		}
		return fmt.Errorf("pair request failed (HTTP %d)", resp.StatusCode)
	}
	scanner := bufio.NewScanner(resp.Body)
	for scanner.Scan() {
		var ev PairEvent
		if err := json.Unmarshal(scanner.Bytes(), &ev); err != nil {
			continue
		}
		onEvent(ev)
	}
	return scanner.Err()
}

// ---------------------------------------------------------------------------
// Live whatsmeow Transport
// ---------------------------------------------------------------------------

type WhatsMeowTransport struct {
	mu        sync.Mutex
	container *sqlstore.Container
	db        *sql.DB
	device    *wastore.Device
	cli       *whatsmeow.Client
	allow     *allowlist.Allowlist
	log       waLog.Logger
	onEvent   func(any)
	pairing   bool
}

func NewWhatsMeowTransport(ctx context.Context, dbPath string, al *allowlist.Allowlist, logger waLog.Logger, onEvent func(any)) (*WhatsMeowTransport, error) {
	// Configure device properties BEFORE pairing/registration.
	wastore.SetOSInfo("devbox-whatsapp-mcp", [3]uint32{1, 0, 0})
	wastore.DeviceProps.RequireFullSync = proto.Bool(false)
	if wastore.DeviceProps.HistorySyncConfig != nil {
		wastore.DeviceProps.HistorySyncConfig.SupportCallLogHistory = proto.Bool(false)
		wastore.DeviceProps.HistorySyncConfig.SupportBotUserAgentChatHistory = proto.Bool(false)
		wastore.DeviceProps.HistorySyncConfig.ThumbnailSyncDaysLimit = proto.Uint32(0)
	}

	// Best-effort refresh of WhatsApp Web client version to prevent 405 ClientOutdated rot.
	verCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	if latest, err := whatsmeow.GetLatestVersion(verCtx, nil); err == nil && latest != nil {
		wastore.SetWAVersion(*latest)
	}
	cancel()

	f, err := os.OpenFile(dbPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("create whatsmeow db: %w", err)
	}
	_ = f.Close()
	_ = os.Chmod(dbPath, 0o600)

	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(ON)&_pragma=secure_delete(ON)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)", dbPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open whatsmeow sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	if _, err := db.ExecContext(ctx, `PRAGMA foreign_keys = ON; PRAGMA secure_delete = ON; PRAGMA journal_mode = WAL;`); err != nil {
		_ = db.Close()
		return nil, err
	}

	container := sqlstore.NewWithDB(db, "sqlite3", logger.Sub("sqlstore"))
	if err := container.Upgrade(ctx); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("upgrade whatsmeow schema: %w", err)
	}

	t := &WhatsMeowTransport{
		container: container,
		db:        db,
		allow:     al,
		log:       logger,
		onEvent:   onEvent,
	}
	if err := t.initClient(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return t, nil
}

func (t *WhatsMeowTransport) initClient(ctx context.Context) error {
	device, err := t.container.GetFirstDevice(ctx)
	if err != nil {
		return err
	}
	// Wrap contact, chat settings, msg secret stores, AND device.Container so
	// filters survive PutDevice() during first-time pairing.
	allowlist.InstallStoreFilters(device, t.allow)

	cli := whatsmeow.NewClient(device, t.log.Sub("client"))
	// Retry initial connection automatically if network is not ready at boot.
	cli.InitialAutoReconnect = true
	// Never download or decompress history sync blobs from other chats.
	cli.ManualHistorySyncDownload = true
	// Never write decrypted messages to whatsmeow_event_buffer.
	cli.EnableDecryptedEventBuffer = false
	cli.AddEventHandler(func(evt any) {
		switch evt.(type) {
		case *events.PairSuccess:
			// Belt-and-suspenders: ensure filtering wrappers are in place after pairing.
			allowlist.InstallStoreFilters(device, t.allow)
		case *events.LoggedOut:
			// Wipe logged-out device so standby is clean and ready for re-pair.
			_ = device.Delete(context.Background())
		}
		if t.onEvent != nil {
			t.onEvent(evt)
		}
	})

	t.device = device
	t.cli = cli
	return nil
}

// ConnectIfPaired initiates the WhatsApp connection once the daemon and allowlist
// are fully initialized (avoiding startup ordering races).
func (t *WhatsMeowTransport) ConnectIfPaired() {
	t.mu.Lock()
	device := t.device
	cli := t.cli
	t.mu.Unlock()
	if device != nil && device.ID != nil && cli != nil {
		// Never send PresenceAvailable (suppresses phone notifications).
		if err := cli.Connect(); err != nil {
			t.log.Warnf("initial connect failed (InitialAutoReconnect will retry): %v", err)
		}
	}
}

func (t *WhatsMeowTransport) SendText(ctx context.Context, target types.JID, text string) (string, time.Time, error) {
	t.mu.Lock()
	cli := t.cli
	t.mu.Unlock()
	if cli == nil {
		return "", time.Time{}, errors.New("client not initialized")
	}
	resp, err := cli.SendMessage(ctx, target, &waE2E.Message{
		Conversation: proto.String(text),
	})
	if err != nil {
		return "", time.Time{}, err
	}
	return string(resp.ID), resp.Timestamp.UTC(), nil
}

func (t *WhatsMeowTransport) MarkRead(ctx context.Context, ids []types.MessageID, ts time.Time, chat, sender types.JID) error {
	t.mu.Lock()
	cli := t.cli
	t.mu.Unlock()
	if cli == nil {
		return errors.New("client not initialized")
	}
	return cli.MarkRead(ctx, ids, ts, chat, sender)
}

func (t *WhatsMeowTransport) RequestHistorySync(ctx context.Context, anchor *types.MessageInfo, count int) (string, error) {
	t.mu.Lock()
	cli := t.cli
	t.mu.Unlock()
	if cli == nil {
		return "", errors.New("client not initialized")
	}
	if anchor == nil {
		return "", errors.New("anchor message required")
	}
	req := cli.BuildHistorySyncRequest(anchor, count)
	resp, err := cli.SendPeerMessage(ctx, req)
	if err != nil {
		return "", err
	}
	return string(resp.ID), nil
}

// DownloadOnDemandHistorySync downloads, zlib-decompresses, and unmarshals an
// ON_DEMAND HistorySyncNotification directly without calling whatsmeow's
// DownloadHistorySync storage hooks (so whatsmeow_lid_map, contacts, pushnames,
// and message secrets are never mutated by history blobs).
func (t *WhatsMeowTransport) DownloadOnDemandHistorySync(ctx context.Context, notif *waE2E.HistorySyncNotification) (*waHistorySync.HistorySync, error) {
	if notif == nil {
		return nil, errors.New("history sync notification is nil")
	}
	if notif.GetSyncType() != waE2E.HistorySyncType_ON_DEMAND {
		return nil, fmt.Errorf("refusing to download non-ON_DEMAND history sync type %s", notif.GetSyncType())
	}
	t.mu.Lock()
	cli := t.cli
	t.mu.Unlock()
	if cli == nil {
		return nil, errors.New("client not initialized")
	}

	var data []byte
	var err error
	if notif.InitialHistBootstrapInlinePayload != nil {
		data = notif.InitialHistBootstrapInlinePayload
	} else if data, err = cli.Download(ctx, notif); err != nil {
		return nil, fmt.Errorf("failed to download on-demand history sync: %w", err)
	}

	zr, err := zlib.NewReader(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("failed to prepare history sync decompression: %w", err)
	}
	defer zr.Close()

	rawData, err := io.ReadAll(io.LimitReader(zr, MaxBackfillDecompressedBytes+1))
	if err != nil {
		return nil, fmt.Errorf("failed to decompress history sync: %w", err)
	}
	if len(rawData) > MaxBackfillDecompressedBytes {
		return nil, fmt.Errorf("decompressed history sync exceeds %d bytes", MaxBackfillDecompressedBytes)
	}

	var hs waHistorySync.HistorySync
	if err := proto.Unmarshal(rawData, &hs); err != nil {
		return nil, fmt.Errorf("failed to unmarshal history sync: %w", err)
	}
	if hs.GetSyncType() != waHistorySync.HistorySync_ON_DEMAND {
		return nil, fmt.Errorf("downloaded history sync had unexpected type %s", hs.GetSyncType())
	}
	return &hs, nil
}

func (t *WhatsMeowTransport) IsPaired() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.device != nil && t.device.ID != nil
}

func (t *WhatsMeowTransport) IsConnected() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.cli != nil && t.cli.IsConnected()
}

func (t *WhatsMeowTransport) OwnJID() types.JID {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.device == nil {
		return types.EmptyJID
	}
	return t.device.GetJID()
}

func (t *WhatsMeowTransport) LIDs() allowlist.LIDResolver {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.device == nil {
		return nil
	}
	return t.device.LIDs
}

func (t *WhatsMeowTransport) StartPairing(ctx context.Context) (<-chan PairEvent, error) {
	t.mu.Lock()
	if t.pairing {
		t.mu.Unlock()
		return nil, errors.New("pairing already in progress")
	}
	if t.device != nil && t.device.ID != nil {
		t.mu.Unlock()
		return nil, errors.New("already paired; unlink from WhatsApp > Linked devices first if you want to re-pair")
	}
	t.pairing = true
	// Re-init fresh device/client if needed.
	if err := t.initClient(ctx); err != nil {
		t.pairing = false
		t.mu.Unlock()
		return nil, err
	}
	cli := t.cli
	t.mu.Unlock()

	qrChan, err := cli.GetQRChannel(ctx)
	if err != nil {
		t.mu.Lock()
		t.pairing = false
		t.mu.Unlock()
		return nil, err
	}
	if err := cli.Connect(); err != nil {
		t.mu.Lock()
		t.pairing = false
		t.mu.Unlock()
		return nil, err
	}

	out := make(chan PairEvent, 8)
	go func() {
		defer close(out)
		defer func() {
			t.mu.Lock()
			t.pairing = false
			t.mu.Unlock()
		}()
		for item := range qrChan {
			switch item.Event {
			case "code":
				out <- PairEvent{Event: "code", Code: item.Code}
			case "success":
				out <- PairEvent{Event: "success"}
				return
			case "timeout":
				out <- PairEvent{Event: "timeout", Error: "QR code timed out before scanning"}
				cli.Disconnect()
				return
			default:
				out <- PairEvent{Event: "error", Error: fmt.Sprintf("pairing ended: %s", item.Event)}
				return
			}
		}
	}()
	return out, nil
}

func (t *WhatsMeowTransport) Close() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.cli != nil {
		t.cli.Disconnect()
	}
	if t.db != nil {
		_ = t.db.Close()
	}
}
