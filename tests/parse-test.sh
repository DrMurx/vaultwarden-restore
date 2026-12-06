# The restore code parser (lib.sh) against valid and refused codes; no network, no tools
# besides bash and jq. Usage: bash parse-test.sh <lib.sh>
# The checks after accept are bash, evaluated after the parse, hence single-quoted.
# shellcheck disable=SC2016
set -euo pipefail
# shellcheck source=/dev/null
source "$1"

fails=0
HK='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExam'
SFTP="VWR_CODE=1
KIND=vaultwarden
NAME=vault
REPO=sftp://u1-sub1.example.net:23/.
ACCESS_ID=u1-sub1
ACCESS_PASS=p=ss word#1
HOST_KEY=$HK
RESTIC_PASSWORD=r\$1 'x'
FOLLOWUP=restore config (primary)
FOLLOWUP=restore files"
S3="VWR_CODE=1
KIND=files
NAME=docs
REPO=s3:https://s3.example.com/bucket/docs
ACCESS_ID_ITEM=reader key
ACCESS_PASS_ITEM=reader key
REGION=eu-1
RESTIC_PASSWORD_ITEM=restic passwords
RESTIC_PASSWORD_FIELD=docs"

# accept <name> <role> <code> [<check>]: the code parses; <check> (bash) then holds.
accept() {
  local err
  if err="$(parse_code "$2" < <(printf '%s' "$3") 2>&1)" && parse_code "$2" < <(printf '%s' "$3") 2>/dev/null && eval "${4:-true}"; then
    echo "ok      $1"
  else
    echo "FAILED  $1 (should parse): $err"
    fails=$((fails + 1))
  fi
}
# refuse <name> <role> <code> <message part>: refused, with a message containing it.
refuse() {
  local err
  if err="$(parse_code "$2" < <(printf '%s' "$3") 2>&1)"; then
    echo "FAILED  $1 (should be refused)"
    fails=$((fails + 1))
  elif [[ "$err" != *"$4"* ]]; then
    echo "FAILED  $1: '$err' lacks '$4'"
    fails=$((fails + 1))
  else
    echo "ok      $1"
  fi
}
# without <code> <key>: the code without the line of <key>.
without() { printf '%s\n' "$1" | grep -v "^$2="; }
plus() { printf '%s\n%s\n' "$1" "$2"; }

accept "sftp envelope" envelope "$SFTP" \
  '[ "$BACKEND" = sftp ] && [ "$REPO_HOST" = u1-sub1.example.net ] && [ "$REPO_PORT" = 23 ] && [ "$REPO_PATH" = /. ] && [ "${#FOLLOWUPS[@]}" = 2 ] && [ "${FOLLOWUPS[0]}" = "restore config (primary)" ]'
accept "values verbatim" envelope "$SFTP" '[ "${CODE[ACCESS_PASS]}" = "p=ss word#1" ] && [ "${CODE[RESTIC_PASSWORD]}" = "r\$1 '"'"'x'"'"'" ]'
accept "CRLF line ends" envelope "$(printf '%s\n' "$SFTP" | sed 's/$/\r/')" '[ "${CODE[NAME]}" = vault ]'
accept "comments and empty lines" envelope "$(printf '%s\n' "$SFTP" | sed '2i\
# a comment\
')" '[ "${CODE[KIND]}" = vaultwarden ]'
accept "port 22 by default" envelope "${SFTP/:23\/./\/srv\/repo}" '[ "$REPO_PORT" = 22 ] && [ "$REPO_PATH" = /srv/repo ]'
accept "s3 follow-up with references" followup "$S3" '[ "$BACKEND" = s3 ] && [ -z "${CODE[ACCESS_PASS]+x}" ]'
accept "git follow-up" followup "$(printf '%s\n' "$S3" | sed 's/^KIND=files/KIND=git/'; echo INCLUDE=/data/a.git)"

refuse "not a code" envelope "hello" "not a restore code"
refuse "newer format" envelope "${SFTP/VWR_CODE=1/VWR_CODE=2}" "newer"
refuse "older format" envelope "${SFTP/VWR_CODE=1/VWR_CODE=0}" "unknown to this"
refuse "first line elsewhere" envelope "# c
$SFTP" "not a restore code"
refuse "unknown key" envelope "$(plus "$SFTP" "COLOR=red")" "unknown key COLOR"
refuse "key twice" envelope "$(plus "$SFTP" "NAME=other")" "NAME given twice"
refuse "not ASCII" envelope "$(plus "$SFTP" "INCLUDE=/data/ä")" "not printable ASCII"
refuse "tab" envelope "$(plus "$SFTP" $'INCLUDE=/a\tb')" "not printable ASCII"
refuse "not KEY=value" envelope "$(plus "$SFTP" "name=x")" "not KEY=value"
refuse "empty value" envelope "$(plus "$SFTP" "INCLUDE=")" "INCLUDE is empty"
refuse "unknown kind" envelope "${SFTP/KIND=vaultwarden/KIND=tar}" "unknown KIND tar"
refuse "envelope not vaultwarden" envelope "${SFTP/KIND=vaultwarden/KIND=files}" "must be KIND=vaultwarden"
refuse "follow-up vaultwarden" followup "$(without "$SFTP" FOLLOWUP)" "can't be KIND=vaultwarden"
refuse "FOLLOWUP in a follow-up" followup "$(plus "$S3" "FOLLOWUP=x")" "envelope codes only"
refuse "references in an envelope" envelope "$(without "$SFTP" ACCESS_PASS; echo ACCESS_PASS_ITEM=x)" "can't hold references"
refuse "value and reference" followup "$(plus "$S3" "ACCESS_ID=k")" "both as a value"
refuse "field without item" followup "$(without "$S3" RESTIC_PASSWORD_ITEM; echo RESTIC_PASSWORD=x)" "_FIELD without"
refuse "secret missing" envelope "$(without "$SFTP" RESTIC_PASSWORD)" "RESTIC_PASSWORD missing"
refuse "NAME missing" envelope "$(without "$SFTP" NAME)" "NAME missing"
refuse "NAME as a path" envelope "${SFTP/NAME=vault/NAME=../x}" "NAME must be"
refuse "user in the sftp URL" envelope "${SFTP/sftp:\/\//sftp://u1@}" "without a user"
refuse "unknown scheme" envelope "${SFTP/sftp:\/\//rest:http://}" "neither sftp"
refuse "sftp without HOST_KEY" envelope "$(without "$SFTP" HOST_KEY)" "HOST_KEY missing"
refuse "sftp with REGION" envelope "$(plus "$SFTP" "REGION=x")" "REGION is for s3"
refuse "s3 without REGION" followup "$(without "$S3" REGION)" "REGION missing"
refuse "s3 with HOST_KEY" followup "$(plus "$S3" "HOST_KEY=$HK")" "HOST_KEY is for sftp"
refuse "bad HOST_KEY" envelope "${SFTP/HOST_KEY=ssh-ed25519 /HOST_KEY=}" "HOST_KEY: not"
refuse "sftp user with a slash" envelope "${SFTP/ACCESS_ID=u1-sub1/ACCESS_ID=u1/x}" "not an SFTP user"
refuse "git without INCLUDE" followup "${S3/KIND=files/KIND=git}" "needs INCLUDE"
refuse "relative INCLUDE" followup "$(plus "$S3" "INCLUDE=data")" "absolute path"

# No value of a code in any message.
msgs="$( (
  parse_code envelope < <(printf '%s\n' "$SFTP" | sed 's/^NAME=vault/NAME=Bad/') || true
  parse_code envelope < <(plus "$SFTP" "ACCESS_PASS=again") || true
) 2>&1)"
if [[ "$msgs" == *"p=ss"* || "$msgs" == *"again"* || "$msgs" == *"Bad"* ]]; then
  echo "FAILED  a message shows a value: $msgs"
  fails=$((fails + 1))
else
  echo "ok      no values in messages"
fi

# resolve_secrets against a stub bw: `list items --search <name>` returns ITEMS (bw's
# search matches substrings, so the stub returns every item and bw_item_exact must pick).
ITEMS=""
bw() {
  [ "$1 $2 $3" = "list items --search" ] || { echo "stub bw: unexpected call" >&2; return 1; }
  printf '%s' "$ITEMS"
}
item() { jq -nc --arg n "$1" --arg u "$2" --arg p "$3" '{name: $n, login: {username: $u, password: $p}, fields: [{name: "docs", value: "rp-docs"}, {name: "empty", value: ""}]}'; }
SFTPF="VWR_CODE=1
KIND=files
NAME=docs
REPO=sftp://h.example.net:23/.
HOST_KEY=$HK
ACCESS_ID_ITEM=reader key
ACCESS_PASS_ITEM=reader key
RESTIC_PASSWORD_ITEM=restic passwords
RESTIC_PASSWORD_FIELD=docs"
# resolves <name> <items> <code> <check>: parses and resolves; <check> then holds.
resolves() {
  local err
  ITEMS="$2"
  if parse_code followup < <(printf '%s' "$3") && err="$(resolve_secrets 2>&1)" && resolve_secrets 2>/dev/null && eval "$4"; then
    echo "ok      $1"
  else
    echo "FAILED  $1 (should resolve): $err"
    fails=$((fails + 1))
  fi
}
# unresolved <name> <items> <code> <message part>
unresolved() {
  local err
  ITEMS="$2"
  parse_code followup < <(printf '%s' "$3") || { echo "FAILED  $1: doesn't parse"; fails=$((fails + 1)); return; }
  if err="$(resolve_secrets 2>&1)"; then
    echo "FAILED  $1 (should fail)"
    fails=$((fails + 1))
  elif [[ "$err" != *"$4"* ]]; then
    echo "FAILED  $1: '$err' lacks '$4'"
    fails=$((fails + 1))
  else
    echo "ok      $1"
  fi
}
good="[$(item "reader key" u1-sub2 pw1),$(item "reader key old" old oldpw),$(item "restic passwords" - -)]"
resolves "references" "$good" "$SFTPF" '[ "${CODE[ACCESS_ID]}" = u1-sub2 ] && [ "${CODE[ACCESS_PASS]}" = pw1 ] && [ "${CODE[RESTIC_PASSWORD]}" = rp-docs ]'
unresolved "two items of one name" "[$(item "reader key" a b),$(item "reader key" c d),$(item "restic passwords" - -)]" "$SFTPF" "not exactly one item named 'reader key'"
unresolved "no such item" "[$(item "restic passwords" - -)]" "$SFTPF" "not exactly one item"
unresolved "no such field" "$good" "${SFTPF/FIELD=docs/FIELD=nope}" "no single field 'nope'"
unresolved "empty field" "$good" "${SFTPF/FIELD=docs/FIELD=empty}" "RESTIC_PASSWORD from 'restic passwords' is empty"
unresolved "empty password" "[$(item "reader key" u1 ""),$(item "restic passwords" - -)]" "$SFTPF" "ACCESS_PASS from 'reader key' is empty"
unresolved "sftp user with @" "[$(item "reader key" "u@x" pw),$(item "restic passwords" - -)]" "$SFTPF" "not an SFTP user name"
unresolved "line break in a value" "[$(item "reader key" u1 $'pw\nx'),$(item "restic passwords" - -)]" "$SFTPF" "holds a line break"

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
