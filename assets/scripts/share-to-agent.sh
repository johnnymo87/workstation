#!/usr/bin/env bash
# Copy a single 1Password item into a dedicated vault (default: "Agent") using
# the 1Password CLI (`op`). Designed for interactive approval (Touch ID or
# account password via desktop-app integration) and never prints secret values.
#
# Note on session lifetime: 1Password CLI app integration establishes a ~10-min
# sliding session scoped to the calling tty. This helper runs `op signout` in
# an EXIT trap immediately after the copy (success or failure) to end the CLI
# session right away; locking the 1Password desktop app also revokes it.
set -euo pipefail

DEST_VAULT="Agent"
SRC_VAULT=""
ACCOUNT="my.1password.com"
DRY_RUN=0
ITEM=""

usage() {
  cat >&2 <<'EOF'
Usage: share-to-agent [--vault <source-vault>] [--dest <dest-vault>] [--account <account>] [--dry-run] <item>

Copies a single 1Password item (by title or ID) into the destination vault
(default: Agent, account: my.1password.com) without modifying the original item
or printing secret values.
EOF
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --vault)
      [ "$#" -ge 2 ] || usage
      SRC_VAULT="$2"
      shift 2
      ;;
    --dest)
      [ "$#" -ge 2 ] || usage
      DEST_VAULT="$2"
      shift 2
      ;;
    --account)
      [ "$#" -ge 2 ] || usage
      ACCOUNT="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "share-to-agent: unknown option: $1" >&2
      usage
      ;;
    *)
      if [ -n "$ITEM" ]; then
        echo "share-to-agent: unexpected extra argument: $1" >&2
        usage
      fi
      ITEM="$1"
      shift
      ;;
  esac
done

if [ -z "$ITEM" ] && [ "$#" -eq 1 ]; then
  ITEM="$1"
elif [ "$#" -gt 0 ]; then
  usage
fi

[ -n "$ITEM" ] || usage

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"

ACCOUNT_ARGS=()
if [ -n "$ACCOUNT" ]; then
  ACCOUNT_ARGS+=(--account "$ACCOUNT")
fi

cleanup() {
  rm -rf "$TMP_DIR"
  if [ "${#ACCOUNT_ARGS[@]}" -gt 0 ]; then
    op signout "${ACCOUNT_ARGS[@]}" >/dev/null 2>&1 || true
  else
    op signout >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

RAW_JSON="$TMP_DIR/raw.json"
CLEAN_JSON="$TMP_DIR/clean.json"
CREATED_JSON="$TMP_DIR/created.json"
(
  umask 077
  : >"$RAW_JSON"
  : >"$CLEAN_JSON"
  : >"$CREATED_JSON"
)

GET_ARGS=("${ACCOUNT_ARGS[@]}" --format json --reveal)
if [ -n "$SRC_VAULT" ]; then
  GET_ARGS+=(--vault "$SRC_VAULT")
fi

op item get "$ITEM" "${GET_ARGS[@]}" >"$RAW_JSON"

TITLE="$(jq -r '.title // ""' "$RAW_JSON")"
CATEGORY="$(jq -r '.category // ""' "$RAW_JSON")"
ACTUAL_SRC_VAULT="$(jq -r '.vault.name // ""' "$RAW_JSON")"
ACTUAL_SRC_VAULT_ID="$(jq -r '.vault.id // ""' "$RAW_JSON")"
FILE_COUNT="$(jq -r '(.files // []) | length' "$RAW_JSON")"

if [ "${ACTUAL_SRC_VAULT,,}" = "${DEST_VAULT,,}" ] || [ "$ACTUAL_SRC_VAULT_ID" = "$DEST_VAULT" ]; then
  echo "share-to-agent: item '$TITLE' is already in vault '$ACTUAL_SRC_VAULT'; refusing to duplicate." >&2
  exit 1
fi

if [ "$FILE_COUNT" -gt 0 ]; then
  echo "share-to-agent: warning: item '$TITLE' has $FILE_COUNT file attachment(s); JSON template copy does not copy attachments." >&2
fi

if [ "$DRY_RUN" = "1" ]; then
  FIELD_LABELS="$(jq -r '[.fields[]? | .label // .id // empty] | join(", ")' "$RAW_JSON")"
  echo "share-to-agent (dry-run): would copy '$TITLE' ($CATEGORY) from '$ACTUAL_SRC_VAULT' -> '$DEST_VAULT'"
  echo "  fields: ${FIELD_LABELS:-<none>}"
  exit 0
fi

if jq -e 'any(.fields[]?; (.value | type == "string") and (.value | test("^\\[use '\''op item get ")))' "$RAW_JSON" >/dev/null; then
  echo "share-to-agent: refusing to copy item with concealed placeholder field values." >&2
  exit 1
fi

jq '
  del(
    .id,
    .vault,
    .created_at,
    .updated_at,
    .last_edited_by,
    .version,
    .additional_information,
    .files
  )
  | if .fields then
      .fields |= map(del(.totp, .reference, .password_details))
    else
      .
    end
' "$RAW_JSON" >"$CLEAN_JSON"

op item create "${ACCOUNT_ARGS[@]}" --vault "$DEST_VAULT" --format json --template "$CLEAN_JSON" >"$CREATED_JSON"

NEW_ID="$(jq -r '.id // "<unknown>"' "$CREATED_JSON")"
NEW_VAULT="$(jq -r --arg d "$DEST_VAULT" '.vault.name // $d' "$CREATED_JSON")"
echo "share-to-agent: copied '$TITLE' ($CATEGORY) from '$ACTUAL_SRC_VAULT' -> '$NEW_VAULT' (id: $NEW_ID)"
