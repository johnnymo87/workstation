package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"go.mau.fi/whatsmeow/types"
	_ "modernc.org/sqlite"

	"github.com/johnnymo87/workstation/pkgs/whatsapp-mcp/internal/allowlist"
)

const (
	OriginContact = "contact"
	OriginPhone   = "phone"
	OriginAgent   = "agent"

	DefaultRetentionTTL = 90 * 24 * time.Hour
)

var (
	ErrMessageNotFound = errors.New("message not found or not an incoming message")
)

type RateLimitError struct {
	Window     string
	Limit      int
	RetryAfter time.Duration
}

func (e *RateLimitError) Error() string {
	return fmt.Sprintf("rate limit exceeded (%d per %s); retry after %s", e.Limit, e.Window, e.RetryAfter.Round(time.Second))
}

type Message struct {
	ID        string
	ChatJID   types.JID
	Timestamp time.Time
	FromMe    bool
	Origin    string // "contact", "phone", "agent"
	Body      string
	MediaType string
	ReadAt    *time.Time
	ExpiresAt *time.Time
}

// IncomingMessageMeta holds only the non-content metadata of an incoming contact message.
type IncomingMessageMeta struct {
	ID        string
	Timestamp time.Time
}

type Store struct {
	db    *sql.DB
	allow *allowlist.Allowlist
}

func Open(path string, al *allowlist.Allowlist) (*Store, error) {
	if al == nil {
		return nil, errors.New("allowlist is required")
	}
	// Pre-create with 0600 permissions if it doesn't exist.
	if path != ":memory:" {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
		if err != nil {
			return nil, fmt.Errorf("create messages db: %w", err)
		}
		_ = f.Close()
		_ = os.Chmod(path, 0o600)
	}

	dsn := path
	if path != ":memory:" {
		dsn = fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=secure_delete(ON)&_pragma=busy_timeout(5000)", path)
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	// SQLite single-writer stability.
	db.SetMaxOpenConns(1)

	if _, err := db.Exec(`
		PRAGMA secure_delete = ON;
		PRAGMA journal_mode = WAL;
		PRAGMA busy_timeout = 5000;
		CREATE TABLE IF NOT EXISTS messages (
			id TEXT PRIMARY KEY,
			chat_jid TEXT NOT NULL,
			timestamp INTEGER NOT NULL,
			from_me INTEGER NOT NULL,
			origin TEXT NOT NULL,
			body TEXT NOT NULL,
			media_type TEXT NOT NULL DEFAULT '',
			read_at INTEGER,
			expires_at INTEGER,
			pending INTEGER NOT NULL DEFAULT 0
		);
		CREATE INDEX IF NOT EXISTS idx_messages_timestamp ON messages(timestamp);
		CREATE INDEX IF NOT EXISTS idx_messages_origin_ts ON messages(origin, timestamp);
	`); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}

	return &Store{db: db, allow: al}, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

// InsertMessage enforces the allowlist BEFORE writing to SQLite.
func (s *Store) InsertMessage(ctx context.Context, msg Message, lids allowlist.LIDResolver) error {
	_, err := s.InsertMessageIfNew(ctx, msg, lids)
	return err
}

// InsertMessageIfNew enforces the allowlist BEFORE writing to SQLite and
// reports whether a new row was inserted (false when the message ID already existed).
func (s *Store) InsertMessageIfNew(ctx context.Context, msg Message, lids allowlist.LIDResolver) (bool, error) {
	if !s.allow.IsConfigured() {
		return false, allowlist.ErrNotConfigured
	}
	if !s.allow.MatchesChatJID(ctx, msg.ChatJID, lids) {
		return false, allowlist.ErrNotAllowlisted
	}
	if msg.ID == "" {
		return false, errors.New("message id required")
	}
	fromMe := 0
	if msg.FromMe {
		fromMe = 1
	}
	origin := msg.Origin
	if origin == "" {
		if msg.FromMe {
			origin = OriginPhone
		} else {
			origin = OriginContact
		}
	}
	var readAt, expiresAt any
	if msg.ReadAt != nil {
		readAt = msg.ReadAt.UTC().Unix()
	}
	if msg.ExpiresAt != nil {
		expiresAt = msg.ExpiresAt.UTC().Unix()
	}
	res, err := s.db.ExecContext(ctx, `
		INSERT INTO messages (id, chat_jid, timestamp, from_me, origin, body, media_type, read_at, expires_at, pending)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
		ON CONFLICT(id) DO NOTHING
	`, msg.ID, msg.ChatJID.ToNonAD().String(), msg.Timestamp.UTC().Unix(), fromMe, origin, msg.Body, msg.MediaType, readAt, expiresAt)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	return n > 0, nil
}

// ReserveAgentSend checks the allowlist and both sliding-window rate limits (10m and 24h)
// counting ONLY origin='agent' rows, then inserts a pending row before network send.
func (s *Store) ReserveAgentSend(
	ctx context.Context,
	tempID string,
	target types.JID,
	body string,
	now time.Time,
	max10m int,
	max24h int,
	lids allowlist.LIDResolver,
) error {
	if err := s.allow.IsAllowedTarget(ctx, target, lids); err != nil {
		return err
	}
	nowUnix := now.UTC().Unix()
	cutoff10m := now.UTC().Add(-10 * time.Minute).Unix()
	cutoff24h := now.UTC().Add(-24 * time.Hour).Unix()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if max10m > 0 {
		var count10m int
		var oldest10m sql.NullInt64
		if err := tx.QueryRowContext(ctx,
			`SELECT COUNT(*), MIN(timestamp) FROM messages WHERE origin = ? AND timestamp >= ?`,
			OriginAgent, cutoff10m,
		).Scan(&count10m, &oldest10m); err != nil {
			return err
		}
		if count10m >= max10m {
			retry := 10 * time.Minute
			if oldest10m.Valid {
				retry = time.Unix(oldest10m.Int64, 0).Add(10 * time.Minute).Sub(now.UTC())
				if retry < time.Second {
					retry = time.Second
				}
			}
			return &RateLimitError{Window: "10m", Limit: max10m, RetryAfter: retry}
		}
	}

	if max24h > 0 {
		var count24h int
		var oldest24h sql.NullInt64
		if err := tx.QueryRowContext(ctx,
			`SELECT COUNT(*), MIN(timestamp) FROM messages WHERE origin = ? AND timestamp >= ?`,
			OriginAgent, cutoff24h,
		).Scan(&count24h, &oldest24h); err != nil {
			return err
		}
		if count24h >= max24h {
			retry := 24 * time.Hour
			if oldest24h.Valid {
				retry = time.Unix(oldest24h.Int64, 0).Add(24 * time.Hour).Sub(now.UTC())
				if retry < time.Second {
					retry = time.Second
				}
			}
			return &RateLimitError{Window: "24h", Limit: max24h, RetryAfter: retry}
		}
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO messages (id, chat_jid, timestamp, from_me, origin, body, media_type, pending)
		VALUES (?, ?, ?, 1, ?, ?, '', 1)
	`, tempID, target.ToNonAD().String(), nowUnix, OriginAgent, body); err != nil {
		return err
	}

	return tx.Commit()
}

func (s *Store) FinalizeAgentSend(ctx context.Context, tempID, realID string, ts time.Time) error {
	_, err := s.db.ExecContext(ctx, `
		UPDATE messages SET id = ?, timestamp = ?, pending = 0 WHERE id = ?
	`, realID, ts.UTC().Unix(), tempID)
	return err
}

func (s *Store) CancelAgentSend(ctx context.Context, tempID string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM messages WHERE id = ? AND pending = 1`, tempID)
	return err
}

// EditMessage updates a message body ONLY when the editor matches the original
// message's from_me ownership (preventing a contact from rewriting "from_me" rows).
func (s *Store) EditMessage(ctx context.Context, id string, fromMe bool, newBody string) error {
	fm := 0
	if fromMe {
		fm = 1
	}
	_, err := s.db.ExecContext(ctx, `UPDATE messages SET body = ? WHERE id = ? AND from_me = ?`, newBody, id, fm)
	return err
}

// DeleteMessage deletes a message ONLY when the revoker matches from_me ownership
// and never deletes origin='agent' rows (preserving the agent rate-limit audit log).
func (s *Store) DeleteMessage(ctx context.Context, id string, fromMe bool) error {
	fm := 0
	if fromMe {
		fm = 1
	}
	_, err := s.db.ExecContext(ctx, `DELETE FROM messages WHERE id = ? AND from_me = ? AND origin != ?`, id, fm, OriginAgent)
	return err
}

func (s *Store) PurgeExpired(ctx context.Context, now time.Time, retentionTTL time.Duration) error {
	nowUnix := now.UTC().Unix()
	cutoff := now.UTC().Add(-retentionTTL).Unix()
	_, err := s.db.ExecContext(ctx, `
		DELETE FROM messages
		WHERE (expires_at IS NOT NULL AND expires_at <= ?)
		   OR (pending = 0 AND timestamp < ?)
	`, nowUnix, cutoff)
	return err
}

func (s *Store) allowedChatJIDStrings(ctx context.Context, lids allowlist.LIDResolver) ([]string, error) {
	allowedPN, ok := s.allow.AllowedPN()
	if !ok {
		return nil, allowlist.ErrNotConfigured
	}
	allowed := []string{allowedPN.ToNonAD().String()}
	if lids != nil {
		if resolvedLID, err := lids.GetLIDForPN(ctx, allowedPN); err == nil && !resolvedLID.IsEmpty() {
			allowed = append(allowed, resolvedLID.ToNonAD().String())
		}
	}
	return allowed, nil
}

func (s *Store) ReadMessages(ctx context.Context, limit int, since *time.Time, unreadOnly bool, now time.Time, lids allowlist.LIDResolver) ([]Message, error) {
	allowedJIDs, err := s.allowedChatJIDStrings(ctx, lids)
	if err != nil {
		return nil, err
	}
	_ = s.PurgeExpired(ctx, now, DefaultRetentionTTL)

	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	var conds []string
	var args []any
	conds = append(conds, "pending = 0")
	placeholders := make([]string, len(allowedJIDs))
	for i, j := range allowedJIDs {
		placeholders[i] = "?"
		args = append(args, j)
	}
	conds = append(conds, fmt.Sprintf("chat_jid IN (%s)", strings.Join(placeholders, ",")))
	if since != nil {
		conds = append(conds, "timestamp >= ?")
		args = append(args, since.UTC().Unix())
	}
	if unreadOnly {
		conds = append(conds, "from_me = 0 AND read_at IS NULL")
	}
	args = append(args, limit)

	query := fmt.Sprintf(`
		SELECT id, chat_jid, timestamp, from_me, origin, body, media_type, read_at, expires_at
		FROM (
			SELECT id, chat_jid, timestamp, from_me, origin, body, media_type, read_at, expires_at
			FROM messages
			WHERE %s
			ORDER BY timestamp DESC, id DESC
			LIMIT ?
		)
		ORDER BY timestamp ASC, id ASC
	`, strings.Join(conds, " AND "))

	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []Message
	for rows.Next() {
		var m Message
		var chatStr string
		var ts int64
		var fromMe int
		var readAt, expiresAt sql.NullInt64
		if err := rows.Scan(&m.ID, &chatStr, &ts, &fromMe, &m.Origin, &m.Body, &m.MediaType, &readAt, &expiresAt); err != nil {
			return nil, err
		}
		m.ChatJID, _ = types.ParseJID(chatStr)
		m.Timestamp = time.Unix(ts, 0).UTC()
		m.FromMe = fromMe != 0
		if readAt.Valid {
			t := time.Unix(readAt.Int64, 0).UTC()
			m.ReadAt = &t
		}
		if expiresAt.Valid {
			t := time.Unix(expiresAt.Int64, 0).UTC()
			m.ExpiresAt = &t
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// IncomingMeta returns metadata (ID and timestamp only — never body, JID, media, or read_at)
// for incoming messages from the single allowlisted contact, ordered newest-first
// (timestamp DESC, id DESC). Queries limit+1 rows so the caller learns whether older rows
// were truncated without ever dropping the newest messages. Strictly read-only (no DELETEs).
func (s *Store) IncomingMeta(
	ctx context.Context,
	since *time.Time,
	limit int,
	now time.Time,
	lids allowlist.LIDResolver,
) ([]IncomingMessageMeta, bool, error) {
	allowedJIDs, err := s.allowedChatJIDStrings(ctx, lids)
	if err != nil {
		return nil, false, err
	}

	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}

	var conds []string
	var args []any
	conds = append(conds, "pending = 0", "from_me = 0", "origin = ?")
	args = append(args, OriginContact)

	placeholders := make([]string, len(allowedJIDs))
	for i, j := range allowedJIDs {
		placeholders[i] = "?"
		args = append(args, j)
	}
	conds = append(conds, fmt.Sprintf("chat_jid IN (%s)", strings.Join(placeholders, ",")))
	conds = append(conds, "(expires_at IS NULL OR expires_at > ?)")
	args = append(args, now.UTC().Unix())
	retentionCutoff := now.UTC().Add(-DefaultRetentionTTL).Unix()
	effectiveSince := retentionCutoff
	if since != nil && since.UTC().Unix() > effectiveSince {
		effectiveSince = since.UTC().Unix()
	}
	conds = append(conds, "timestamp >= ?")
	args = append(args, effectiveSince)
	args = append(args, limit+1)

	query := fmt.Sprintf(`
		SELECT id, timestamp
		FROM messages
		WHERE %s
		ORDER BY timestamp DESC, id DESC
		LIMIT ?
	`, strings.Join(conds, " AND "))

	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()

	out := make([]IncomingMessageMeta, 0, min(limit, 50))
	truncated := false
	for rows.Next() {
		var id string
		var ts int64
		if err := rows.Scan(&id, &ts); err != nil {
			return nil, false, err
		}
		if len(out) >= limit {
			truncated = true
			break
		}
		out = append(out, IncomingMessageMeta{
			ID:        id,
			Timestamp: time.Unix(ts, 0).UTC(),
		})
	}
	return out, truncated, rows.Err()
}

// ValidateMarkRead ensures every requested ID exists as an incoming (from_me=0)
// allowlisted message and returns a map of id -> stored chat JID.
func (s *Store) ValidateMarkRead(ctx context.Context, ids []string) (map[string]types.JID, error) {
	if !s.allow.IsConfigured() {
		return nil, allowlist.ErrNotConfigured
	}
	if len(ids) == 0 {
		return nil, errors.New("at least one message_id is required")
	}
	result := make(map[string]types.JID, len(ids))
	for _, id := range ids {
		var chatStr string
		err := s.db.QueryRowContext(ctx,
			`SELECT chat_jid FROM messages WHERE id = ? AND from_me = 0 AND pending = 0`, id,
		).Scan(&chatStr)
		if errors.Is(err, sql.ErrNoRows) {
			return nil, fmt.Errorf("%w: %s", ErrMessageNotFound, id)
		}
		if err != nil {
			return nil, err
		}
		jid, err := types.ParseJID(chatStr)
		if err != nil {
			return nil, err
		}
		result[id] = jid
	}
	return result, nil
}

func (s *Store) MarkReadLocal(ctx context.Context, ids []string, now time.Time) error {
	nowUnix := now.UTC().Unix()
	for _, id := range ids {
		if _, err := s.db.ExecContext(ctx,
			`UPDATE messages SET read_at = COALESCE(read_at, ?) WHERE id = ? AND from_me = 0`,
			nowUnix, id,
		); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) Count(ctx context.Context) (int, error) {
	var n int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM messages WHERE pending = 0`).Scan(&n)
	return n, err
}

// OldestMessage returns the oldest non-pending allowlisted message, used as an
// anchor for single-chat on-demand history sync requests. Returns (nil, nil) if
// no allowlisted message is stored yet.
func (s *Store) OldestMessage(ctx context.Context, lids allowlist.LIDResolver) (*Message, error) {
	allowedJIDs, err := s.allowedChatJIDStrings(ctx, lids)
	if err != nil {
		return nil, err
	}
	placeholders := make([]string, len(allowedJIDs))
	args := make([]any, len(allowedJIDs))
	for i, j := range allowedJIDs {
		placeholders[i] = "?"
		args[i] = j
	}
	query := fmt.Sprintf(`
		SELECT id, chat_jid, timestamp, from_me, origin, body, media_type
		FROM messages
		WHERE pending = 0 AND chat_jid IN (%s)
		ORDER BY timestamp ASC, id ASC
		LIMIT 1
	`, strings.Join(placeholders, ","))

	var m Message
	var chatStr string
	var ts int64
	var fromMe int
	err = s.db.QueryRowContext(ctx, query, args...).Scan(&m.ID, &chatStr, &ts, &fromMe, &m.Origin, &m.Body, &m.MediaType)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	m.ChatJID, _ = types.ParseJID(chatStr)
	m.Timestamp = time.Unix(ts, 0).UTC()
	m.FromMe = fromMe != 0
	return &m, nil
}

func (s *Store) RateLimitRemaining(ctx context.Context, now time.Time, max10m, max24h int) (rem10m, rem24h int, err error) {
	cutoff10m := now.UTC().Add(-10 * time.Minute).Unix()
	cutoff24h := now.UTC().Add(-24 * time.Hour).Unix()
	var c10m, c24h int
	if err = s.db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM messages WHERE origin = ? AND timestamp >= ?`, OriginAgent, cutoff10m,
	).Scan(&c10m); err != nil {
		return 0, 0, err
	}
	if err = s.db.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM messages WHERE origin = ? AND timestamp >= ?`, OriginAgent, cutoff24h,
	).Scan(&c24h); err != nil {
		return 0, 0, err
	}
	rem10m = max(0, max10m-c10m)
	rem24h = max(0, max24h-c24h)
	return rem10m, rem24h, nil
}
