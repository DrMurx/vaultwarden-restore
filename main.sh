# vaultwarden-restore: the main flow (README.md). Prepended by flake.nix with
# VWR_VERSION, VWR_WEBVAULT and VWR_ASKPASS, then lib.sh.

usage() {
  cat <<EOF
vaultwarden-restore $VWR_VERSION: restore a Vaultwarden vault from a restic backup into
a throwaway local copy, then the follow-up restores the vault names.

Usage: vaultwarden-restore [options]
  --code-file <file>   read the encrypted restore code from <file> instead of a paste
  --workdir <dir>      where to restore (default: /restore; must be empty or absent)
  --port <port>        HTTPS port of the copy (default: 8443); publish the same port
                       (docker run -p 127.0.0.1:<port>:<port>)
  -h, --help           this help

Run it in a throwaway container (README.md). It asks for the restore code (paste the
armored text, ending with the END line) and the master password, once.
EOF
}

die() {
  echo "vaultwarden-restore: $*" >&2
  exit 1
}
# After Vaultwarden is up, a failure only warns: exiting would stop the copy and, with
# `docker run --rm`, delete the restore.
warn() { echo "vaultwarden-restore: $*" >&2; }
step() { printf '\n=== %s\n' "$*"; }

code_file="" workdir=/restore port=8443
while [ $# -gt 0 ]; do
  case "$1" in
    --code-file | --workdir | --port)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      case "$1" in
        --code-file) code_file="$2" ;;
        --workdir) workdir="$2" ;;
        --port) port="$2" ;;
      esac
      shift 2
      ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if ! [[ "$port" =~ ^[0-9]{4,5}$ ]] || [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then die "invalid port: $port"; fi
if [ -e "$workdir" ]; then
  if ! [ -d "$workdir" ] || [ -n "$(ls -A "$workdir")" ]; then die "$workdir exists and isn't empty"; fi
fi
mkdir -p "$workdir"
chmod 700 "$workdir"
workdir="$(cd "$workdir" && pwd)"
# The tool's own files (certificate, bw's data, logs): a NAME can't start with a dot.
own="$workdir/.vaultwarden-restore"
mkdir -m 700 "$own"
tmp="$(mktemp -d)"
vw_pid=""
cleanup() {
  [ -z "$vw_pid" ] || kill "$vw_pid" 2>/dev/null || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT

echo "vaultwarden-restore $VWR_VERSION; restic $(restic version | cut -d' ' -f2), Vaultwarden $(vaultwarden --version | awk '{print $2}')"

# --- the envelope code -------------------------------------------------------------------

step "restore code"
if [ -n "$code_file" ]; then
  armored="$(cat -- "$code_file")"
else
  echo "Paste the restore code (the armored text, from -----BEGIN to -----END)."
  echo "Nothing happens until the END line; Ctrl-D ends the input."
  armored="" seen=""
  while IFS= read -r line; do
    # Pastes and terminals add CRs and spaces around lines; armor has none.
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$seen" ] || [[ "$line" == "-----BEGIN AGE ENCRYPTED FILE-----" ]] || continue
    seen=1
    armored+="$line"$'\n'
    [[ "$line" != "-----END AGE ENCRYPTED FILE-----" ]] || break
  done
  # Lines pasted after END would become the password: drop what is already waiting.
  if [ -t 0 ]; then
    while IFS= read -r -t 0.5 _; do :; done || true
  fi
fi
[[ "$armored" == *"-----END AGE ENCRYPTED FILE-----"* ]] || die "no complete armored text"

# The master password: read once, for the code (age) and the vault (bw). It reaches them
# through a pipe and an environment variable of one command, never an argument.
code="" password=""
for try in 1 2 3; do
  # IFS=: keep leading and trailing spaces, which a password may have.
  IFS= read -r -s -p "Master password: " password || die "no password"
  echo
  # batchpass reads the passphrase from AGE_PASSPHRASE_FD (age-plugin-batchpass(1)). Its
  # default cap on the scrypt work factor, 22 (about 4 GiB of memory), is kept: README.md,
  # "Restore code".
  if code="$(printf '%s' "$armored" | AGE_PASSPHRASE_FD=3 \
    age -d -j batchpass 3< <(printf '%s' "$password") 2>"$tmp/age.err")"; then
    break
  fi
  sed 's/^/  /' "$tmp/age.err" >&2
  [ "$try" -lt 3 ] || die "could not decrypt the restore code"
done
unset armored

parse_code envelope < <(printf '%s\n' "$code") || die "the restore code was refused"
unset code

# --- restic, one repository per subshell -------------------------------------------------

# The backend's environment for the parsed code (call in a subshell). sftp: the password
# through the askpass helper (ssh runs it without a shell or a tty; SSH_ASKPASS_REQUIRE=force),
# the host key pinned, nothing else tried. s3: restic's AWS variables.
backend_env() {
  if [ "$BACKEND" = sftp ]; then
    local kh="$tmp/known_hosts.${CODE[NAME]}"
    if [ "$REPO_PORT" = 22 ]; then
      printf '%s %s\n' "$REPO_HOST" "${CODE[HOST_KEY]}" >"$kh"
    else
      printf '[%s]:%s %s\n' "$REPO_HOST" "$REPO_PORT" "${CODE[HOST_KEY]}" >"$kh"
    fi
    export SSH_ASKPASS="$VWR_ASKPASS" SSH_ASKPASS_REQUIRE=force VWR_SFTP_PASS="${CODE[ACCESS_PASS]}"
    RESTIC_REPO="sftp://${CODE[ACCESS_ID]}@$REPO_HOST:$REPO_PORT$REPO_PATH"
    RESTIC_OPTS=(-o "sftp.args=-o UserKnownHostsFile=$kh -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1")
  else
    export AWS_ACCESS_KEY_ID="${CODE[ACCESS_ID]}" AWS_SECRET_ACCESS_KEY="${CODE[ACCESS_PASS]}" AWS_DEFAULT_REGION="${CODE[REGION]}"
    RESTIC_REPO="${CODE[REPO]}"
    RESTIC_OPTS=()
  fi
  export RESTIC_PASSWORD="${CODE[RESTIC_PASSWORD]}"
}

# --no-lock on every command: a read-only login refuses the lock file, and restic retries
# a refused write for 15 minutes before it fails. --no-cache: nothing left behind.
rr() { restic -r "$RESTIC_REPO" "${RESTIC_OPTS[@]}" --no-lock --no-cache "$@"; }

# restore_repo <dir>: lists the snapshots, asks which one, restores it into <dir>.
restore_repo() (
  backend_env
  rr snapshots --compact || exit 1
  local snap
  read -r -p "Snapshot to restore [latest]: " snap
  snap="${snap:-latest}"
  [[ "$snap" =~ ^(latest|[0-9a-f]{8,64})$ ]] || { echo "not a snapshot ID: $snap" >&2; exit 1; }
  local inc=()
  [ -z "${CODE[INCLUDE]+x}" ] || inc=(--include "${CODE[INCLUDE]}")
  rr restore "$snap" --target "$1" --verify "${inc[@]}"
)

# --- the vault ---------------------------------------------------------------------------

vault="$workdir/${CODE[NAME]}"
followups=("${FOLLOWUPS[@]}")
step "restore ${CODE[NAME]} from $BACKEND"
restore_repo "$vault" || die "the restore of ${CODE[NAME]} failed"

step "database"
db="$(find "$vault" -maxdepth 8 -type f -name db.sqlite3)"
[ -n "$db" ] || die "no db.sqlite3 in the snapshot"
[ "$(printf '%s\n' "$db" | wc -l)" -eq 1 ] || die "more than one db.sqlite3"
data="$(dirname "$db")"
echo "$data"
sql() { sqlite3 -batch -bail "$@"; }
# On a copy, so the restored files stay as the snapshot had them until the check passes.
# The WAL first, in the first connection: closing the last one merges and deletes it.
check="$tmp/check"
mkdir "$check"
cp -p "$data"/db.sqlite3* "$check"/
echo "WAL (busy|frames|checkpointed): $(sql "$check/db.sqlite3" 'PRAGMA wal_checkpoint;' 2>&1 || true)"
result="$(sql "$check/db.sqlite3" 'PRAGMA integrity_check;' 2>&1 || true)"
echo "integrity_check: $result"
[ "$result" = ok ] || die "the database is not consistent; nothing modified, nothing started"
sql -header -column "$check/db.sqlite3" "
  SELECT (SELECT COUNT(*) FROM users) AS users,
         (SELECT COUNT(*) FROM ciphers) AS items,
         (SELECT COUNT(*) FROM ciphers WHERE deleted_at IS NOT NULL) AS in_trash,
         (SELECT COUNT(*) FROM attachments) AS attachments,
         (SELECT COUNT(*) FROM twofactor) AS twofactor_rows,
         (SELECT COUNT(*) FROM org_policies WHERE atype = 0 AND enabled) AS org_2fa_policies,
         (SELECT MAX(updated_at) FROM ciphers) AS newest_item_change;" ||
  echo "(counts: the query failed; the schema differs from the expected one)"
echo "A newest item change much older than the snapshot means recent changes are missing."
rm -rf -- "$check"

step "modify the copy"
# Without rows in twofactor, Vaultwarden asks no second factor; the vault's encryption
# depends on the master password alone (README.md, "2FA").
sql "$db" "DELETE FROM twofactor; SELECT 'two-factor rows deleted: ' || changes();"
# Settings saved in the admin panel override the environment (mail, domain).
if [ -f "$data/config.json" ]; then
  mv "$data/config.json" "$data/config.json.off"
  echo "config.json renamed to config.json.off"
fi

step "Vaultwarden"
tls="$own/tls"
mkdir -m 700 "$tls"
# RSA: Rocket can't use an ECC key (Vaultwarden wiki, Enabling HTTPS).
openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj /CN=localhost \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -addext extendedKeyUsage=serverAuth \
  -keyout "$tls/key.pem" -out "$tls/cert.pem" 2>/dev/null
fingerprint="$(openssl x509 -in "$tls/cert.pem" -noout -fingerprint -sha256)"
# 0.0.0.0: reachable through the container's published port; publish it on 127.0.0.1 only.
# No mail, push, admin token or scheduled jobs: the copy sends nothing and changes nothing
# on its own.
env DATA_FOLDER="$data" WEB_VAULT_FOLDER="$VWR_WEBVAULT" WEB_VAULT_ENABLED=true \
  ROCKET_ADDRESS=0.0.0.0 ROCKET_PORT="$port" \
  ROCKET_TLS="{certs=\"$tls/cert.pem\",key=\"$tls/key.pem\"}" \
  DOMAIN="https://localhost:$port" SIGNUPS_ALLOWED=false INVITATIONS_ALLOWED=false \
  JOB_POLL_INTERVAL_MS=0 DISABLE_ICON_DOWNLOAD=true \
  vaultwarden >"$own/vaultwarden.log" 2>&1 &
vw_pid=$!
# From here on, Ctrl-C ends only the command it hits (a slow follow-up restore), not the
# run: a handler, unlike an ignored signal, isn't inherited by restic or git.
trap 'warn "interrupted; Vaultwarden keeps running"' INT
up=""
# A first start on a large database may take a while (migrations).
for _ in $(seq 180); do
  # -k: our own copy on this machine, sending nothing secret.
  if curl -fsSk "https://127.0.0.1:$port/alive" >/dev/null 2>&1; then up=1; break; fi
  kill -0 "$vw_pid" 2>/dev/null || break
  sleep 1
done
tail -n 20 "$own/vaultwarden.log"
if [ -n "$up" ]; then
  echo "Up: https://localhost:$port ($fingerprint)"
else
  # No exit: the restore stays for a look in the shell at the end.
  warn "Vaultwarden doesn't answer on port $port; see $own/vaultwarden.log"
fi

# --- bw ----------------------------------------------------------------------------------

# Logs bw in to the copy. Every step is checked by hand: set -e doesn't apply in a
# function called from `if`.
bw_setup() {
  local emails i email
  export BITWARDENCLI_APPDATA_DIR="$own/bw" NODE_EXTRA_CA_CERTS="$tls/cert.pem"
  mkdir -m 700 "$BITWARDENCLI_APPDATA_DIR" || return 1
  bw config server "https://localhost:$port" >/dev/null || return 1
  mapfile -t emails < <(sql "$db" 'SELECT email FROM users ORDER BY email;')
  [ "${#emails[@]}" -ge 1 ] || { warn "no accounts in the vault"; return 1; }
  if [ "${#emails[@]}" -eq 1 ]; then
    email="${emails[0]}"
  else
    for i in "${!emails[@]}"; do echo "  $((i + 1)) ${emails[$i]}"; done
    while :; do
      read -r -p "Account to log in with [1-${#emails[@]}]: " i || return 1
      if [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le "${#emails[@]}" ]; then break; fi
      echo "  a number from 1 to ${#emails[@]}"
    done
    email="${emails[$((i - 1))]}"
  fi
  BW_SESSION="$(BW_PASSWORD="$password" bw login "$email" --passwordenv BW_PASSWORD --raw)" || return 1
  export BW_SESSION
  bw sync >/dev/null || return 1
  echo "bw: $(bw status | jq -r '"\(.userEmail) \(.status) at \(.serverUrl)"')"
}

step "bw"
bw_ok=""
if [ -z "$up" ]; then
  warn "bw skipped: Vaultwarden isn't up"
elif bw_setup; then
  bw_ok=1
else
  warn "bw isn't logged in to the copy; the follow-ups are skipped. The vault runs: log in in the"
  warn "browser, or in the shell below with: bw login"
fi
unset password

# --- follow-ups --------------------------------------------------------------------------

declare -a report=()
for item in "${followups[@]}"; do
  if [ -z "$bw_ok" ]; then
    report+=("skipped $item")
    continue
  fi
  step "follow-up: $item"
  # Each in a subshell: a failed follow-up stops neither the others nor the vault. set -e
  # doesn't apply inside `if ( … )`, so every step is checked by hand.
  if (
    json="$(bw_item_exact "$item")" || { echo "not exactly one item named '$item' (or bw failed)" >&2; exit 1; }
    parse_code followup < <(jq -r '.notes // ""' < <(printf '%s' "$json")) || exit 1
    resolve_secrets || exit 1
    dir="$workdir/${CODE[NAME]}"
    [ ! -e "$dir" ] || { echo "$dir exists (NAME used twice?)" >&2; exit 1; }
    restore_repo "$dir" || exit 1
    if [ -n "${CODE[INCLUDE]+x}" ] && ! [ -e "$dir${CODE[INCLUDE]}" ]; then
      echo "INCLUDE not in the snapshot: ${CODE[INCLUDE]}" >&2
      exit 1
    fi
    case "${CODE[KIND]}" in
      files) echo "restored: $dir" ;;
      git)
        src="$dir${CODE[INCLUDE]}"
        # restic restores the original owner; git refuses a repository of another owner.
        git -c safe.directory='*' clone -q "$src" "$dir.git-clone" || exit 1
        git -C "$dir.git-clone" fsck || exit 1
        newest="$(git -C "$dir.git-clone" log -1 --format='%h %cI %s')" || exit 1
        echo "clone: $dir.git-clone, newest commit: $newest"
        ;;
    esac
  ); then
    report+=("ok      $item")
  else
    report+=("FAILED  $item")
  fi
done

# --- hand over ---------------------------------------------------------------------------

step "done"
echo "Vault: https://localhost:$port in a private browser window ($fingerprint)."
# A web vault cached from an earlier run on this address breaks the login.
echo "A browser that showed this address before: new private window, or a full reload (Ctrl/Cmd-Shift-R)."
echo "Never point a Bitwarden app at it: switching an app's server logs it out of the real vault."
for r in "${report[@]}"; do echo "  $r"; done
if [ -n "$bw_ok" ]; then
  echo "Restored under $workdir. This shell has bw logged in to the copy; exit stops Vaultwarden."
else
  echo "Restored under $workdir; exit stops Vaultwarden."
fi
PS1='restore$ ' bash --norc -i || true
