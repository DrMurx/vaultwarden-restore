# vaultwarden-restore: the restore code parser and helpers (README.md, "Restore code").
# Sourced by the main script and by tests/parse-test.sh; defines functions only.
# Messages never contain a secret: line numbers, keys and non-secret names only.

# The parsed code: CODE[<key>]=<value>, FOLLOWUPS=(<item name>...), BACKEND, REPO_HOST,
# REPO_PORT, REPO_PATH (sftp).
declare -gA CODE=()
declare -ga FOLLOWUPS=()
BACKEND="" REPO_HOST="" REPO_PORT="" REPO_PATH=""

VWR_FORMAT=1
VWR_SECRETS=(ACCESS_ID ACCESS_PASS RESTIC_PASSWORD)

code_error() {
  echo "restore code: $*" >&2
  return 1
}

# parse_code <role>: reads a code on stdin; <role> is `envelope` or `followup`.
# Returns non-zero, with a message, on anything the format doesn't allow.
parse_code() {
  local role="$1" line key value n=0 k
  # Byte-wise classes: [:print:] is then printable ASCII.
  local LC_ALL=C
  CODE=()
  FOLLOWUPS=()
  BACKEND="" REPO_HOST="" REPO_PORT="" REPO_PATH=""
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    if [ "$n" -eq 1 ]; then
      if [ "$line" = "VWR_CODE=$VWR_FORMAT" ]; then continue; fi
      if [[ "$line" =~ ^VWR_CODE=([0-9]+)$ ]]; then
        if [ "${BASH_REMATCH[1]}" -gt "$VWR_FORMAT" ]; then
          code_error "format ${BASH_REMATCH[1]} is newer than this vaultwarden-restore (format $VWR_FORMAT): use a newer one"
        else
          code_error "format ${BASH_REMATCH[1]} is unknown to this vaultwarden-restore (format $VWR_FORMAT)"
        fi
        return 1
      fi
      code_error "the first line isn't VWR_CODE=<format>: not a restore code"
      return 1
    fi
    [[ "$line" != *[![:print:]]* ]] || { code_error "line $n: not printable ASCII"; return 1; }
    [ -z "$line" ] && continue
    [[ "$line" == \#* ]] && continue
    if ! [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      code_error "line $n: not KEY=value"
      return 1
    fi
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    [ -n "$value" ] || { code_error "line $n: $key is empty"; return 1; }
    [[ "$value" != *$'\r'* ]] || { code_error "line $n: $key holds a CR"; return 1; }
    if [ "$key" = FOLLOWUP ]; then
      FOLLOWUPS+=("$value")
      continue
    fi
    case "$key" in
      VWR_CODE) code_error "line $n: VWR_CODE again"; return 1 ;;
      KIND | NAME | REPO | HOST_KEY | REGION | INCLUDE) ;;
      ACCESS_ID | ACCESS_PASS | RESTIC_PASSWORD) ;;
      ACCESS_ID_ITEM | ACCESS_PASS_ITEM | RESTIC_PASSWORD_ITEM) ;;
      ACCESS_ID_FIELD | ACCESS_PASS_FIELD | RESTIC_PASSWORD_FIELD) ;;
      *) code_error "line $n: unknown key $key"; return 1 ;;
    esac
    [ -z "${CODE[$key]+x}" ] || { code_error "line $n: $key given twice"; return 1; }
    CODE[$key]="$value"
  done
  [ "$n" -ge 1 ] || { code_error "empty"; return 1; }

  for k in KIND NAME REPO; do
    [ -n "${CODE[$k]+x}" ] || { code_error "$k missing"; return 1; }
  done
  case "${CODE[KIND]}" in
    vaultwarden | files | git) ;;
    *) code_error "unknown KIND ${CODE[KIND]} (a newer code needs a newer vaultwarden-restore)"; return 1 ;;
  esac
  case "$role" in
    envelope)
      [ "${CODE[KIND]}" = vaultwarden ] || { code_error "an envelope code must be KIND=vaultwarden"; return 1; }
      ;;
    followup)
      [ "${CODE[KIND]}" != vaultwarden ] || { code_error "a follow-up code can't be KIND=vaultwarden"; return 1; }
      [ "${#FOLLOWUPS[@]}" -eq 0 ] || { code_error "FOLLOWUP is for envelope codes only"; return 1; }
      ;;
    *) code_error "internal: unknown role $role"; return 1 ;;
  esac
  [[ "${CODE[NAME]}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { code_error "NAME must be [a-z0-9-]+"; return 1; }
  [ "${CODE[KIND]}" != git ] || [ -n "${CODE[INCLUDE]+x}" ] || { code_error "KIND=git needs INCLUDE"; return 1; }
  if [ -n "${CODE[INCLUDE]+x}" ]; then
    [[ "${CODE[INCLUDE]}" == /* ]] || { code_error "INCLUDE must be an absolute path in the snapshot"; return 1; }
  fi

  # The backend from the repository's scheme.
  if [[ "${CODE[REPO]}" =~ ^sftp://([^/@:]+)(:([0-9]+))?(/.*)$ ]]; then
    BACKEND=sftp
    REPO_HOST="${BASH_REMATCH[1]}"
    REPO_PORT="${BASH_REMATCH[3]:-22}"
    REPO_PATH="${BASH_REMATCH[4]}"
    [[ "$REPO_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { code_error "REPO: not a host name"; return 1; }
    [ -n "${CODE[HOST_KEY]+x}" ] || { code_error "HOST_KEY missing (sftp)"; return 1; }
    [[ "${CODE[HOST_KEY]}" =~ ^[a-z0-9@.-]+\ [A-Za-z0-9+/]+=*$ ]] || { code_error "HOST_KEY: not '<type> <base64>'"; return 1; }
    [ -z "${CODE[REGION]+x}" ] || { code_error "REGION is for s3 only"; return 1; }
  elif [[ "${CODE[REPO]}" == sftp://* ]]; then
    code_error "REPO: sftp://<host>[:<port>]/<path>, without a user (that is ACCESS_ID)"
    return 1
  elif [[ "${CODE[REPO]}" =~ ^s3:https://[^/]+/.+ ]]; then
    BACKEND=s3
    [ -n "${CODE[REGION]+x}" ] || { code_error "REGION missing (s3)"; return 1; }
    [ -z "${CODE[HOST_KEY]+x}" ] || { code_error "HOST_KEY is for sftp only"; return 1; }
  else
    code_error "REPO: neither sftp://… nor s3:https://…"
    return 1
  fi

  # Each secret once: a value, or (follow-ups only) a reference.
  for k in "${VWR_SECRETS[@]}"; do
    if [ -n "${CODE[$k]+x}" ]; then
      [ -z "${CODE[${k}_ITEM]+x}" ] || { code_error "$k given both as a value and as ${k}_ITEM"; return 1; }
      [ -z "${CODE[${k}_FIELD]+x}" ] || { code_error "${k}_FIELD without ${k}_ITEM"; return 1; }
    elif [ -n "${CODE[${k}_ITEM]+x}" ]; then
      [ "$role" = followup ] || { code_error "${k}_ITEM: an envelope code can't hold references"; return 1; }
    else
      code_error "$k missing"
      return 1
    fi
    [ -n "${CODE[${k}_ITEM]+x}" ] || [ -z "${CODE[${k}_FIELD]+x}" ] || { code_error "${k}_FIELD without ${k}_ITEM"; return 1; }
  done
  if [ "$BACKEND" = sftp ] && [ -n "${CODE[ACCESS_ID]+x}" ]; then
    [[ "${CODE[ACCESS_ID]}" =~ ^[A-Za-z0-9._-]+$ ]] || { code_error "ACCESS_ID: not an SFTP user name"; return 1; }
  fi
  return 0
}

# bw_item_exact <name>: the one item of exactly this name, as JSON. `bw get item <name>`
# searches, so "x" would also match "x y" and fail with "More than one result".
bw_item_exact() {
  bw list items --search "$1" |
    jq -ce --arg n "$1" '[.[] | select(.name == $n)] | if length == 1 then .[0] else error("\(length) items") end'
}

# resolve_secrets: turns the references of a parsed follow-up code into values
# (CODE[<secret>]), through the logged-in `bw`. Item JSON stays in variables and reaches
# jq through a pipe (a here-string may be a temporary file).
resolve_secrets() {
  local k item field json value
  for k in "${VWR_SECRETS[@]}"; do
    [ -z "${CODE[$k]+x}" ] || continue
    item="${CODE[${k}_ITEM]}"
    field="${CODE[${k}_FIELD]:-}"
    json="$(bw_item_exact "$item")" || { echo "${k}_ITEM: not exactly one item named '$item' (or bw failed)" >&2; return 1; }
    if [ -n "$field" ]; then
      value="$(jq -re --arg f "$field" '[.fields[]? | select(.name == $f) | .value] | if length == 1 and .[0] != null then .[0] else error end' 2>/dev/null < <(printf '%s' "$json"))" ||
        { echo "${k}_FIELD: no single field '$field' in '$item'" >&2; return 1; }
    elif [ "$k" = ACCESS_ID ]; then
      value="$(jq -re '.login.username // error' 2>/dev/null < <(printf '%s' "$json"))" || { echo "${k}_ITEM: '$item' has no username" >&2; return 1; }
    else
      value="$(jq -re '.login.password // error' 2>/dev/null < <(printf '%s' "$json"))" || { echo "${k}_ITEM: '$item' has no password" >&2; return 1; }
    fi
    # The same rules as for a value written in a code.
    [ -n "$value" ] || { echo "$k from '$item' is empty" >&2; return 1; }
    [[ "$value" != *[$'\r\n']* ]] || { echo "$k from '$item' holds a line break" >&2; return 1; }
    if [ "$k" = ACCESS_ID ] && [ "$BACKEND" = sftp ] && ! [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "ACCESS_ID from '$item': not an SFTP user name" >&2
      return 1
    fi
    CODE[$k]="$value"
  done
}
