package allowlist

import (
	"bytes"
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	_ "modernc.org/sqlite"
)

type fakeLIDResolver struct {
	pnToLID map[string]types.JID
	lidToPN map[string]types.JID
}

func (f *fakeLIDResolver) GetLIDForPN(_ context.Context, pn types.JID) (types.JID, error) {
	return f.pnToLID[pn.ToNonAD().String()], nil
}

func (f *fakeLIDResolver) GetPNForLID(_ context.Context, lid types.JID) (types.JID, error) {
	return f.lidToPN[lid.ToNonAD().String()], nil
}

func TestNormalizePhoneToJID(t *testing.T) {
	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"+1 (555) 123-4567", "15551234567@s.whatsapp.net", false},
		{"15551234567@s.whatsapp.net", "15551234567@s.whatsapp.net", false},
		{"  +44 20 7946 0958 \n", "442079460958@s.whatsapp.net", false},
		{"", "", true},
		{"12345", "", true},
		{"1234567890123456", "", true},
		{"120363000000000000@g.us", "", true},
		{"9988776655@lid", "", true},
		{"15551234567:2@s.whatsapp.net", "", true},
		{"1555abc4567", "", true},
	}
	for _, tc := range cases {
		got, err := NormalizePhoneToJID(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("NormalizePhoneToJID(%q) expected error, got %v", tc.in, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("NormalizePhoneToJID(%q) unexpected error: %v", tc.in, err)
			continue
		}
		if got.String() != tc.want {
			t.Errorf("NormalizePhoneToJID(%q) = %q, want %q", tc.in, got.String(), tc.want)
		}
	}
}

func TestLoadFromPathsFailClosed(t *testing.T) {
	dir := t.TempDir()
	sopsFile := filepath.Join(dir, "sops")
	stateFile := filepath.Join(dir, "state")

	// Neither exists -> unconfigured, no error.
	_, ok, err := LoadFromPaths(sopsFile, stateFile)
	if err != nil || ok {
		t.Fatalf("expected unconfigured, got ok=%v err=%v", ok, err)
	}

	// Valid state file only -> loads state file.
	if err := os.WriteFile(stateFile, []byte("15551112222@s.whatsapp.net\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	jid, ok, err := LoadFromPaths(sopsFile, stateFile)
	if err != nil || !ok || jid.String() != "15551112222@s.whatsapp.net" {
		t.Fatalf("expected state jid, got %v ok=%v err=%v", jid, ok, err)
	}

	// Present-but-invalid sops file -> MUST fail closed, NOT fall back to stateFile.
	if err := os.WriteFile(sopsFile, []byte("invalid-jid@g.us"), 0o600); err != nil {
		t.Fatal(err)
	}
	_, ok, err = LoadFromPaths(sopsFile, stateFile)
	if err == nil || ok {
		t.Fatalf("expected fail-closed error when sops file is invalid, got ok=%v err=%v", ok, err)
	}
}

func TestMatchesMessageSourceAndTarget(t *testing.T) {
	ctx := context.Background()
	allowedPN := types.NewJID("15551112222", types.DefaultUserServer)
	otherPN := types.NewJID("15559998888", types.DefaultUserServer)
	allowedLID := types.NewJID("111122223333", types.HiddenUserServer)
	otherLID := types.NewJID("999988887777", types.HiddenUserServer)
	groupJID := types.NewJID("120363000000", types.GroupServer)

	al, err := New(allowedPN)
	if err != nil {
		t.Fatal(err)
	}
	lids := &fakeLIDResolver{
		pnToLID: map[string]types.JID{allowedPN.String(): allowedLID},
		lidToPN: map[string]types.JID{allowedLID.String(): allowedPN},
	}

	// Direct PN match
	if !al.MatchesMessageSource(ctx, types.MessageSource{Chat: allowedPN, Sender: allowedPN}, lids) {
		t.Error("expected allowedPN DM to match")
	}
	// Resolved LID match
	if !al.MatchesMessageSource(ctx, types.MessageSource{Chat: allowedLID, Sender: allowedLID}, lids) {
		t.Error("expected resolved allowedLID DM to match")
	}
	// Unresolved LID matched via SenderAlt (incoming)
	unknownLID := types.NewJID("444455556666", types.HiddenUserServer)
	if !al.MatchesMessageSource(ctx, types.MessageSource{Chat: unknownLID, Sender: unknownLID, SenderAlt: allowedPN}, nil) {
		t.Error("expected LID with SenderAlt=allowedPN to match")
	}
	// Unresolved LID matched via RecipientAlt (from_me echo)
	if !al.MatchesMessageSource(ctx, types.MessageSource{Chat: unknownLID, IsFromMe: true, RecipientAlt: allowedPN}, nil) {
		t.Error("expected from_me LID with RecipientAlt=allowedPN to match")
	}
	// Reject non-allowlisted PN
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: otherPN, Sender: otherPN}, lids) {
		t.Error("otherPN must NOT match")
	}
	// Reject non-allowlisted LID
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: otherLID, Sender: otherLID}, lids) {
		t.Error("otherLID must NOT match")
	}
	// Reject group even if sender is allowedPN
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: groupJID, Sender: allowedPN, IsGroup: true}, lids) {
		t.Error("group chat must NOT match")
	}
	// Reject newsletter / broadcast
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: types.NewJID("123", types.NewsletterServer)}, lids) {
		t.Error("newsletter must NOT match")
	}
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: types.NewJID("status", types.BroadcastServer)}, lids) {
		t.Error("status broadcast must NOT match")
	}

	// Target assertions
	if err := al.IsAllowedTarget(ctx, allowedPN, lids); err != nil {
		t.Errorf("allowedPN target should pass: %v", err)
	}
	if err := al.IsAllowedTarget(ctx, allowedLID, lids); err != nil {
		t.Errorf("allowedLID target should pass: %v", err)
	}
	if err := al.IsAllowedTarget(ctx, otherPN, lids); err == nil {
		t.Error("otherPN target must be refused")
	}
	if err := al.IsAllowedTarget(ctx, groupJID, lids); err == nil {
		t.Error("group target must be refused")
	}

	// Fail closed when cleared
	al.Clear()
	if al.MatchesMessageSource(ctx, types.MessageSource{Chat: allowedPN, Sender: allowedPN}, lids) {
		t.Error("cleared allowlist must fail closed")
	}
	if err := al.IsAllowedTarget(ctx, allowedPN, lids); err != ErrNotConfigured {
		t.Errorf("expected ErrNotConfigured, got %v", err)
	}
}

func TestRedactJIDsAndLogger(t *testing.T) {
	in := "failed sending to 15551234567@s.whatsapp.net and 99887766@lid from +15559998888"
	out := RedactJIDs(in)
	if strings.Contains(out, "15551234567") || strings.Contains(out, "99887766") || strings.Contains(out, "15559998888") {
		t.Fatalf("RedactJIDs leaked sensitive data: %q", out)
	}

	var buf bytes.Buffer
	log := NewRedactingLogger(&buf, "test", LevelWarn)
	log.Infof("should not appear 15551234567@s.whatsapp.net")
	log.Warnf("warn for 15551234567@s.whatsapp.net")
	logged := buf.String()
	if strings.Contains(logged, "should not appear") {
		t.Fatalf("INFO message logged despite LevelWarn: %q", logged)
	}
	if strings.Contains(logged, "15551234567") {
		t.Fatalf("logger leaked JID: %q", logged)
	}
	if !strings.Contains(logged, "[REDACTED_JID]") {
		t.Fatalf("expected redacted placeholder in %q", logged)
	}
}

type stubContactStore struct {
	written []types.JID
}

func (s *stubContactStore) PutPushName(_ context.Context, user types.JID, _ string) (bool, string, error) {
	s.written = append(s.written, user)
	return true, "", nil
}
func (s *stubContactStore) PutBusinessName(_ context.Context, user types.JID, _ string) (bool, string, error) {
	s.written = append(s.written, user)
	return true, "", nil
}
func (s *stubContactStore) PutContactName(_ context.Context, user types.JID, _, _ string) error {
	s.written = append(s.written, user)
	return nil
}
func (s *stubContactStore) PutAllContactNames(_ context.Context, contacts []store.ContactEntry) error {
	for _, c := range contacts {
		s.written = append(s.written, c.JID)
	}
	return nil
}
func (s *stubContactStore) PutManyRedactedPhones(_ context.Context, entries []store.RedactedPhoneEntry) error {
	for _, e := range entries {
		s.written = append(s.written, e.JID)
	}
	return nil
}
func (s *stubContactStore) GetContact(_ context.Context, _ types.JID) (types.ContactInfo, error) {
	return types.ContactInfo{Found: true}, nil
}
func (s *stubContactStore) GetAllContacts(_ context.Context) (map[types.JID]types.ContactInfo, error) {
	return map[types.JID]types.ContactInfo{}, nil
}

func TestFilteringContactStoreDropsNonAllowlisted(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	other := types.NewJID("15559998888", types.DefaultUserServer)
	al, _ := New(allowed)
	inner := &stubContactStore{}
	f := &FilteringContactStore{Inner: inner, Allow: al}

	_, _, _ = f.PutPushName(ctx, other, "Stranger")
	_ = f.PutContactName(ctx, other, "Stranger Full", "Stranger")
	_ = f.PutAllContactNames(ctx, []store.ContactEntry{
		{JID: other, FullName: "Stranger"},
		{JID: allowed, FullName: "Allowed"},
	})
	if len(inner.written) != 1 || inner.written[0] != allowed {
		t.Fatalf("expected only allowed JID written, got %v", inner.written)
	}
	// Suppress unused time import if needed
	_ = time.Now()
}

// TestStoreFiltersSurviveFirstPairingPutDevice exercises a real sqlstore
// through PutDevice (first-time pairing initialization) and verifies that
// FilteringContactStore, FilteringChatSettingsStore, and FilteringMsgSecretStore
// remain installed and drop non-allowlisted contacts before SQLite.
func TestStoreFiltersSurviveFirstPairingPutDevice(t *testing.T) {
	ctx := context.Background()
	allowed := types.NewJID("15551112222", types.DefaultUserServer)
	stranger := types.NewJID("15559998888", types.DefaultUserServer)
	own := types.NewJID("15550001111", types.DefaultUserServer)

	al, err := New(allowed)
	if err != nil {
		t.Fatal(err)
	}

	db, err := sql.Open("sqlite", "file::memory:?_pragma=foreign_keys(ON)")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	container := sqlstore.NewWithDB(db, "sqlite3", nil)
	if err := container.Upgrade(ctx); err != nil {
		t.Fatal(err)
	}

	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		t.Fatal(err)
	}
	InstallStoreFilters(device, al)

	// Simulate first-time pairing assigning device.ID + Account and calling device.Save(ctx) -> PutDevice().
	device.ID = &own
	device.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte{1},
		AccountSignature:    make([]byte, 64),
		AccountSignatureKey: make([]byte, 32),
		DeviceSignature:     make([]byte, 64),
	}
	if err := device.Save(ctx); err != nil {
		t.Fatalf("device.Save failed: %v", err)
	}

	if _, ok := device.Contacts.(*FilteringContactStore); !ok {
		t.Fatalf("device.Contacts wrapper was overwritten by PutDevice: %T", device.Contacts)
	}
	if _, ok := device.ChatSettings.(*FilteringChatSettingsStore); !ok {
		t.Fatalf("device.ChatSettings wrapper was overwritten by PutDevice: %T", device.ChatSettings)
	}
	if _, ok := device.MsgSecrets.(*FilteringMsgSecretStore); !ok {
		t.Fatalf("device.MsgSecrets wrapper was overwritten by PutDevice: %T", device.MsgSecrets)
	}

	// Simulate post-pair app-state contact sync with both stranger and allowlisted contact.
	if err := device.Contacts.PutAllContactNames(ctx, []store.ContactEntry{
		{JID: stranger, FullName: "Stranger Name"},
		{JID: allowed, FullName: "Allowed Contact"},
	}); err != nil {
		t.Fatal(err)
	}

	var count int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM whatsmeow_contacts WHERE their_jid = ?`, stranger.String()).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("stranger contact leaked into whatsmeow_contacts (count=%d)", count)
	}
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM whatsmeow_contacts WHERE their_jid = ?`, allowed.String()).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("expected allowlisted contact in whatsmeow_contacts, got count=%d", count)
	}
}
