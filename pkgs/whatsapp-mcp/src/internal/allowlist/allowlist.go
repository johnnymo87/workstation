package allowlist

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	waLog "go.mau.fi/whatsmeow/util/log"
)

var (
	ErrNotConfigured  = errors.New("allowlist not configured")
	ErrNotAllowlisted = errors.New("contact not in allowlist")
	ErrInvalidContact = errors.New("invalid contact phone number or JID")
)

// LIDResolver is the subset of store.LIDStore needed for PN<->LID resolution.
type LIDResolver interface {
	GetLIDForPN(ctx context.Context, pn types.JID) (types.JID, error)
	GetPNForLID(ctx context.Context, lid types.JID) (types.JID, error)
}

// NormalizePhoneToJID accepts an E.164-like phone number (e.g. "+1-555-010-9999")
// or a canonical "<digits>@s.whatsapp.net" JID and returns a normalized non-AD
// user JID. Rejects groups, LIDs, empty strings, and non-digit inputs.
func NormalizePhoneToJID(raw string) (types.JID, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return types.EmptyJID, ErrInvalidContact
	}
	if strings.Contains(s, "@") {
		jid, err := types.ParseJID(s)
		if err != nil {
			return types.EmptyJID, fmt.Errorf("%w: parse failed", ErrInvalidContact)
		}
		if jid.Server != types.DefaultUserServer || jid.RawAgent != 0 || jid.Device != 0 {
			return types.EmptyJID, fmt.Errorf("%w: must be a 1:1 s.whatsapp.net JID", ErrInvalidContact)
		}
		s = jid.User
	}

	var b strings.Builder
	for _, r := range s {
		switch {
		case r >= '0' && r <= '9':
			b.WriteRune(r)
		case r == '+' || r == '-' || r == ' ' || r == '(' || r == ')' || r == '.':
			// allowed formatting punctuation
		default:
			return types.EmptyJID, fmt.Errorf("%w: unexpected character", ErrInvalidContact)
		}
	}
	digits := b.String()
	if len(digits) < 7 || len(digits) > 15 {
		return types.EmptyJID, fmt.Errorf("%w: expected 7-15 digits", ErrInvalidContact)
	}
	return types.NewJID(digits, types.DefaultUserServer), nil
}

// LoadFromPaths loads the single allowlisted JID from sopsPath (if that path exists)
// or else from statePath. If sopsPath exists on disk but is unreadable or invalid,
// this fails closed and returns an error rather than falling back to statePath.
func LoadFromPaths(sopsPath, statePath string) (types.JID, bool, error) {
	if sopsPath != "" {
		_, err := os.Stat(sopsPath)
		if err == nil {
			data, rerr := os.ReadFile(sopsPath)
			if rerr != nil {
				return types.EmptyJID, false, fmt.Errorf("sops allowlist unreadable: %w", rerr)
			}
			jid, perr := NormalizePhoneToJID(string(data))
			if perr != nil {
				return types.EmptyJID, false, fmt.Errorf("sops allowlist invalid: %w", perr)
			}
			return jid, true, nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return types.EmptyJID, false, fmt.Errorf("sops allowlist stat error: %w", err)
		}
	}

	if statePath != "" {
		_, err := os.Stat(statePath)
		if err == nil {
			data, rerr := os.ReadFile(statePath)
			if rerr != nil {
				return types.EmptyJID, false, fmt.Errorf("state allowlist unreadable: %w", rerr)
			}
			jid, perr := NormalizePhoneToJID(string(data))
			if perr != nil {
				return types.EmptyJID, false, fmt.Errorf("state allowlist invalid: %w", perr)
			}
			return jid, true, nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return types.EmptyJID, false, fmt.Errorf("state allowlist stat error: %w", err)
		}
	}

	return types.EmptyJID, false, nil
}

// Allowlist enforces a single 1:1 WhatsApp contact allowlist.
// Zero value is unconfigured and fails closed.
type Allowlist struct {
	mu         sync.RWMutex
	allowedPN  types.JID
	configured bool
}

func New(jid types.JID) (*Allowlist, error) {
	a := &Allowlist{}
	if !jid.IsEmpty() {
		if err := a.Set(jid); err != nil {
			return nil, err
		}
	}
	return a, nil
}

func (a *Allowlist) Set(jid types.JID) error {
	norm, err := NormalizePhoneToJID(jid.String())
	if err != nil {
		return err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.allowedPN = norm
	a.configured = true
	return nil
}

func (a *Allowlist) Clear() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.allowedPN = types.EmptyJID
	a.configured = false
}

func (a *Allowlist) IsConfigured() bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return a.configured
}

func (a *Allowlist) AllowedPN() (types.JID, bool) {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return a.allowedPN, a.configured
}

func isAllowedServer(server string) bool {
	return server == types.DefaultUserServer || server == types.HiddenUserServer
}

// MatchesChatJID checks whether chat is a 1:1 DM with the allowlisted contact,
// resolving PN<->LID mappings lazily through lids when available.
func (a *Allowlist) MatchesChatJID(ctx context.Context, chat types.JID, lids LIDResolver) bool {
	allowedPN, ok := a.AllowedPN()
	if !ok || chat.IsEmpty() {
		return false
	}
	if !isAllowedServer(chat.Server) {
		return false
	}
	chatBase := chat.ToNonAD()
	if chatBase.Server == types.DefaultUserServer {
		return chatBase == allowedPN
	}
	// HiddenUserServer (@lid)
	if lids != nil {
		if resolvedLID, err := lids.GetLIDForPN(ctx, allowedPN); err == nil && !resolvedLID.IsEmpty() {
			if resolvedLID.ToNonAD() == chatBase {
				return true
			}
		}
		if resolvedPN, err := lids.GetPNForLID(ctx, chatBase); err == nil && !resolvedPN.IsEmpty() {
			if resolvedPN.ToNonAD() == allowedPN {
				return true
			}
		}
	}
	return false
}

// MatchesMessageSource checks whether an incoming or echoed MessageSource belongs
// strictly to the allowlisted 1:1 DM.
func (a *Allowlist) MatchesMessageSource(ctx context.Context, src types.MessageSource, lids LIDResolver) bool {
	allowedPN, ok := a.AllowedPN()
	if !ok {
		return false
	}
	if src.IsGroup {
		return false
	}
	if !isAllowedServer(src.Chat.Server) {
		return false
	}
	if a.MatchesChatJID(ctx, src.Chat, lids) {
		return true
	}
	if src.Chat.Server == types.HiddenUserServer {
		if !src.IsFromMe && !src.SenderAlt.IsEmpty() && src.SenderAlt.ToNonAD() == allowedPN {
			return true
		}
		if src.IsFromMe && !src.RecipientAlt.IsEmpty() && src.RecipientAlt.ToNonAD() == allowedPN {
			return true
		}
	}
	return false
}

// IsAllowedTarget asserts that target is the allowlisted contact's PN or mapped LID.
func (a *Allowlist) IsAllowedTarget(ctx context.Context, target types.JID, lids LIDResolver) error {
	if !a.IsConfigured() {
		return ErrNotConfigured
	}
	if !a.MatchesChatJID(ctx, target, lids) {
		return ErrNotAllowlisted
	}
	return nil
}

// ---------------------------------------------------------------------------
// JID / phone redaction for logs and error boundaries
// ---------------------------------------------------------------------------

var (
	reJID   = regexp.MustCompile(`[A-Za-z0-9._:-]+@(?:s\.whatsapp\.net|lid|g\.us|broadcast|newsletter)`)
	rePhone = regexp.MustCompile(`\+?\b\d{10,15}\b`)
)

func RedactJIDs(s string) string {
	s = reJID.ReplaceAllString(s, "[REDACTED_JID]")
	s = rePhone.ReplaceAllString(s, "[REDACTED_NUM]")
	return s
}

// RedactingLogger implements waLog.Logger, filtering below minLevel and redacting JIDs/numbers.
type RedactingLogger struct {
	w      io.Writer
	module string
	level  int
	mu     *sync.Mutex
}

const (
	LevelDebug = 0
	LevelInfo  = 1
	LevelWarn  = 2
	LevelError = 3
)

func NewRedactingLogger(w io.Writer, module string, minLevel int) *RedactingLogger {
	return &RedactingLogger{
		w:      w,
		module: module,
		level:  minLevel,
		mu:     &sync.Mutex{},
	}
}

func (l *RedactingLogger) logf(lvl int, label, msg string, args ...any) {
	if lvl < l.level {
		return
	}
	formatted := fmt.Sprintf(msg, args...)
	safe := RedactJIDs(formatted)
	l.mu.Lock()
	defer l.mu.Unlock()
	fmt.Fprintf(l.w, "%s [%s] %s: %s\n", time.Now().UTC().Format(time.RFC3339), l.module, label, safe)
}

func (l *RedactingLogger) Errorf(msg string, args ...any) { l.logf(LevelError, "ERROR", msg, args...) }
func (l *RedactingLogger) Warnf(msg string, args ...any)  { l.logf(LevelWarn, "WARN", msg, args...) }
func (l *RedactingLogger) Infof(msg string, args ...any)  { l.logf(LevelInfo, "INFO", msg, args...) }
func (l *RedactingLogger) Debugf(msg string, args ...any) { l.logf(LevelDebug, "DEBUG", msg, args...) }

func (l *RedactingLogger) Sub(module string) waLog.Logger {
	return &RedactingLogger{
		w:      l.w,
		module: l.module + "/" + module,
		level:  l.level,
		mu:     l.mu,
	}
}

// ---------------------------------------------------------------------------
// Filtering whatsmeow store wrappers (drop non-allowlisted metadata pre-disk)
// ---------------------------------------------------------------------------

// InstallStoreFilters wraps device.Contacts, device.ChatSettings, and
// device.MsgSecrets with allowlist-filtering wrappers and wraps device.Container
// so that PutDevice (called during first-time pairing) re-applies the wrappers
// immediately after sqlstore's initializeDevice/SetAllStores replaces them.
func InstallStoreFilters(device *store.Device, al *Allowlist) {
	if device == nil {
		return
	}
	if device.Contacts != nil {
		if _, ok := device.Contacts.(*FilteringContactStore); !ok {
			device.Contacts = &FilteringContactStore{Inner: device.Contacts, Allow: al, LIDs: device.LIDs}
		}
	}
	if device.ChatSettings != nil {
		if _, ok := device.ChatSettings.(*FilteringChatSettingsStore); !ok {
			device.ChatSettings = &FilteringChatSettingsStore{Inner: device.ChatSettings, Allow: al, LIDs: device.LIDs}
		}
	}
	if device.MsgSecrets != nil {
		if _, ok := device.MsgSecrets.(*FilteringMsgSecretStore); !ok {
			device.MsgSecrets = &FilteringMsgSecretStore{Inner: device.MsgSecrets, Allow: al, LIDs: device.LIDs}
		}
	}
	if device.Container != nil {
		if _, ok := device.Container.(*FilteringDeviceContainer); !ok {
			device.Container = &FilteringDeviceContainer{Inner: device.Container, Allow: al}
		}
	}
}

// FilteringDeviceContainer wraps store.DeviceContainer so that when whatsmeow
// calls device.Save() -> Container.PutDevice() on first pairing (which runs
// initializeDevice and overwrites device.Contacts/ChatSettings/MsgSecrets with
// raw sqlstore instances), the filtering wrappers are synchronously re-installed
// before app-state sync runs.
type FilteringDeviceContainer struct {
	Inner store.DeviceContainer
	Allow *Allowlist
}

func (f *FilteringDeviceContainer) PutDevice(ctx context.Context, device *store.Device) error {
	if err := f.Inner.PutDevice(ctx, device); err != nil {
		return err
	}
	InstallStoreFilters(device, f.Allow)
	return nil
}

func (f *FilteringDeviceContainer) DeleteDevice(ctx context.Context, device *store.Device) error {
	return f.Inner.DeleteDevice(ctx, device)
}

// FilteringContactStore wraps a store.ContactStore and drops writes/reads for non-allowlisted JIDs.
type FilteringContactStore struct {
	Inner store.ContactStore
	Allow *Allowlist
	LIDs  LIDResolver
}

func (f *FilteringContactStore) allow(ctx context.Context, user types.JID) bool {
	return f.Allow.MatchesChatJID(ctx, user, f.LIDs)
}

func (f *FilteringContactStore) PutPushName(ctx context.Context, user types.JID, pushName string) (bool, string, error) {
	if !f.allow(ctx, user) {
		return false, "", nil
	}
	return f.Inner.PutPushName(ctx, user, pushName)
}

func (f *FilteringContactStore) PutBusinessName(ctx context.Context, user types.JID, businessName string) (bool, string, error) {
	if !f.allow(ctx, user) {
		return false, "", nil
	}
	return f.Inner.PutBusinessName(ctx, user, businessName)
}

func (f *FilteringContactStore) PutContactName(ctx context.Context, user types.JID, fullName, firstName string) error {
	if !f.allow(ctx, user) {
		return nil
	}
	return f.Inner.PutContactName(ctx, user, fullName, firstName)
}

func (f *FilteringContactStore) PutAllContactNames(ctx context.Context, contacts []store.ContactEntry) error {
	var filtered []store.ContactEntry
	for _, c := range contacts {
		if f.allow(ctx, c.JID) {
			filtered = append(filtered, c)
		}
	}
	if len(filtered) == 0 {
		return nil
	}
	return f.Inner.PutAllContactNames(ctx, filtered)
}

func (f *FilteringContactStore) PutManyRedactedPhones(ctx context.Context, entries []store.RedactedPhoneEntry) error {
	var filtered []store.RedactedPhoneEntry
	for _, e := range entries {
		if f.allow(ctx, e.JID) {
			filtered = append(filtered, e)
		}
	}
	if len(filtered) == 0 {
		return nil
	}
	return f.Inner.PutManyRedactedPhones(ctx, filtered)
}

func (f *FilteringContactStore) GetContact(ctx context.Context, user types.JID) (types.ContactInfo, error) {
	if !f.allow(ctx, user) {
		return types.ContactInfo{}, nil
	}
	return f.Inner.GetContact(ctx, user)
}

func (f *FilteringContactStore) GetAllContacts(ctx context.Context) (map[types.JID]types.ContactInfo, error) {
	all, err := f.Inner.GetAllContacts(ctx)
	if err != nil {
		return nil, err
	}
	out := make(map[types.JID]types.ContactInfo)
	for jid, info := range all {
		if f.allow(ctx, jid) {
			out[jid] = info
		}
	}
	return out, nil
}

// FilteringChatSettingsStore wraps store.ChatSettingsStore and drops non-allowlisted chats.
type FilteringChatSettingsStore struct {
	Inner store.ChatSettingsStore
	Allow *Allowlist
	LIDs  LIDResolver
}

func (f *FilteringChatSettingsStore) allow(ctx context.Context, chat types.JID) bool {
	return f.Allow.MatchesChatJID(ctx, chat, f.LIDs)
}

func (f *FilteringChatSettingsStore) PutMutedUntil(ctx context.Context, chat types.JID, mutedUntil time.Time) error {
	if !f.allow(ctx, chat) {
		return nil
	}
	return f.Inner.PutMutedUntil(ctx, chat, mutedUntil)
}

func (f *FilteringChatSettingsStore) PutPinned(ctx context.Context, chat types.JID, pinned bool) error {
	if !f.allow(ctx, chat) {
		return nil
	}
	return f.Inner.PutPinned(ctx, chat, pinned)
}

func (f *FilteringChatSettingsStore) PutArchived(ctx context.Context, chat types.JID, archived bool) error {
	if !f.allow(ctx, chat) {
		return nil
	}
	return f.Inner.PutArchived(ctx, chat, archived)
}

func (f *FilteringChatSettingsStore) PutWASARootSecretID(ctx context.Context, chat types.JID, id types.MessageID) error {
	if !f.allow(ctx, chat) {
		return nil
	}
	return f.Inner.PutWASARootSecretID(ctx, chat, id)
}

func (f *FilteringChatSettingsStore) GetWASARootSecretID(ctx context.Context, chat types.JID) (types.MessageID, error) {
	if !f.allow(ctx, chat) {
		return "", nil
	}
	return f.Inner.GetWASARootSecretID(ctx, chat)
}

func (f *FilteringChatSettingsStore) GetChatSettings(ctx context.Context, chat types.JID) (types.LocalChatSettings, error) {
	if !f.allow(ctx, chat) {
		return types.LocalChatSettings{}, nil
	}
	return f.Inner.GetChatSettings(ctx, chat)
}

// FilteringMsgSecretStore wraps store.MsgSecretStore and drops secrets for non-allowlisted chats.
type FilteringMsgSecretStore struct {
	Inner store.MsgSecretStore
	Allow *Allowlist
	LIDs  LIDResolver
}

func (f *FilteringMsgSecretStore) PutMessageSecrets(ctx context.Context, inserts []store.MessageSecretInsert) error {
	var filtered []store.MessageSecretInsert
	for _, ins := range inserts {
		if f.Allow.MatchesChatJID(ctx, ins.Chat, f.LIDs) {
			filtered = append(filtered, ins)
		}
	}
	if len(filtered) == 0 {
		return nil
	}
	return f.Inner.PutMessageSecrets(ctx, filtered)
}

func (f *FilteringMsgSecretStore) PutMessageSecret(ctx context.Context, chat, sender types.JID, id types.MessageID, secret []byte) error {
	if !f.Allow.MatchesChatJID(ctx, chat, f.LIDs) {
		return nil
	}
	return f.Inner.PutMessageSecret(ctx, chat, sender, id, secret)
}

func (f *FilteringMsgSecretStore) GetMessageSecret(ctx context.Context, chat, sender types.JID, id types.MessageID) ([]byte, types.JID, error) {
	if !f.Allow.MatchesChatJID(ctx, chat, f.LIDs) {
		return nil, types.EmptyJID, nil
	}
	return f.Inner.GetMessageSecret(ctx, chat, sender, id)
}
