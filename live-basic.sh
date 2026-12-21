#!/usr/bin/env bash
# Runs only against a fresh, isolated Compose training lab.
set +x
set -euo pipefail
umask 077

here=$(cd -- "$(dirname -- "$0")" && pwd)
if [[ -f "$here/basic.sh" ]]; then basic="$here/basic.sh"; else basic="$here/../basic.sh"; fi
[[ -z "${LIVE_BASIC_SCRIPT:-}" ]] || basic="$LIVE_BASIC_SCRIPT"
root=$(cd -- "$(dirname -- "$basic")" && pwd)
export ART_COMPOSE_FILE="${ART_COMPOSE_FILE:-$root/docker-compose.yml}"
export ART_URL="${ART_URL:-http://127.0.0.1:8082/artifactory}"
export ART_ROUTER_URL="${ART_ROUTER_URL:-${ART_URL%/artifactory}}"
export BASIC_OUT="${BASIC_OUT:-$root/evidence/basic}"
export ART_USER=admin

die() { printf '%s\n' "$*" >&2; exit 1; }
if [[ "${1:-}" == --help ]]; then
  cat <<'HELP'
live-basic.sh: run an isolated local Artifactory OSS lab via Compose.
Set ART_PASSWORD to a strong disposable lab password, or let the script generate one.
Optional executable hooks (same environment): LIVE_UI_BOOTSTRAP (login, change
password and create myapp-local; shots #03–04), LIVE_UI_AFTER_UPLOAD (shot #08),
LIVE_UI_FINAL (shot #11). The setup hook starts with Artifactory's stock credential
and changes it to ART_PASSWORD. Without the setup hook, documented Access file
bootstrap sets the password before service startup, and the public Create Repository
endpoint is attempted; on OSS it may be unavailable and the failure is recorded.
See LIVE-BASIC.md; do not use this script on a previously used stack.
HELP
  exit 0
fi
[[ $# == 0 ]] || die 'No arguments expected (see --help).'
[[ "$ART_URL" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/artifactory/?$ &&
   "$ART_ROUTER_URL" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/?$ ]] || die 'A loopback-only lab is required.'
[[ -f "$ART_COMPOSE_FILE" && -r "$basic" ]] || die 'Missing original Compose or basic.sh.'
for cmd in docker curl jq od; do command -v "$cmd" >/dev/null || die "Missing $cmd."; done

refuse_existing() {
  local name
  for name in artifactory artifactory-postgres; do
    if docker container inspect "$name" >/dev/null 2>&1; then
      die "Container $name already exists. Run only on a fresh isolated runner."
    fi
  done
}
refuse_existing
compose=(docker compose -f "$ART_COMPOSE_FILE")
compose_status=$("${compose[@]}" ps -aq)
[[ -z "$compose_status" ]] || die 'Compose project already has containers.'
mkdir -p "$BASIC_OUT"
BASIC_OUT=$(cd -- "$BASIC_OUT" && pwd)
if [[ -z "${ART_PASSWORD:-}" ]]; then
  hex=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  ART_PASSWORD="LabA9!$hex"
fi
[[ "$ART_PASSWORD" =~ ^[A-Za-z0-9._!@+=-]{16,128}$ && "$ART_PASSWORD" != password ]] ||
  die 'Use a disposable 16–128 character password using letters, digits or ._!@+=-.'
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then printf '::add-mask::%s\n' "$ART_PASSWORD"; fi
export ART_PASSWORD
hook() {
  [[ -z "$1" ]] && return 0
  [[ -x "$1" ]] || die "The hook is not executable: $1"
  "$1"
}

# Official Access bootstrapping (without UI): file must be owned by 1030 and
# mode 0600. Write to the named volume, not a bind-mounted file (Access consumes it).
if [[ -z "${LIVE_UI_BOOTSTRAP:-}" || ${LIVE_FORCE_FILE_BOOTSTRAP:-0} == 1 ]]; then
  printf 'admin@*=%s\n' "$ART_PASSWORD" | "${compose[@]}" run --rm --no-deps -T --user 0:0 \
    --entrypoint /bin/sh artifactory -ec \
    'dir=/var/opt/jfrog/artifactory/etc/access; install -d -o 1030 -g 1030 "$dir"; umask 077;
     cat > "$dir/bootstrap.creds"; chown 1030:1030 "$dir/bootstrap.creds"; chmod 0600 "$dir/bootstrap.creds"'
fi

bash "$basic" up
hook "${LIVE_UI_BOOTSTRAP:-}"

# No secrets in command arguments, response artifacts, or output. The allowed
# password alphabet above excludes quotes/backslashes/newlines in curl config.
get_or_put() {
  local pw="$1"
  shift
  printf 'user = "admin:%s"\n' "$pw" | curl -q --config - --silent --show-error --noproxy '*' \
    --connect-timeout 8 --max-time 40 --write-out '%{http_code}' "$@"
}
ART_URL="${ART_URL%/}"
# The OSS repository list is a connectivity check, not proof of identity.
# Only a successful write and storage metadata createdBy=admin prove it.
auth_probe="$ART_URL/api/repositories"
storage="$ART_URL/api/storage/myapp-local/myapp/1.0.0/myapp-1.0.0.tar.gz"
auth_body=$(mktemp)
trap 'rm -f -- "$auth_body"' EXIT
auth_reason() {
  local data
  data=$(LC_ALL=C tr '[:upper:]' '[:lower:]' < "$auth_body")
  case "$data" in
    *suspend*|*temporar*block*|*too*many*attempt*) printf '%s' 'temporary authentication suspension' ;;
    *basic*authentication*disabled*|*basic*auth*not*allowed*) printf '%s' 'basic authentication disabled or unavailable' ;;
    *password*expir*|*password*chang*required*|*must*change*password*) printf '%s' 'password change or expiration policy' ;;
    *pro*subscription*|*enterprise*subscription*|*available*only*in*artifactory*pro*|*licens*required*) printf '%s' 'edition or license restriction' ;;
    *permission*|*forbidden*|*not*authorized*) printf '%s' 'permission denied (details omitted)' ;;
    *) printf '%s' 'unclassified (response body withheld)' ;;
  esac
}
list_code=$(get_or_put "$ART_PASSWORD" --output "$BASIC_OUT/04-existing-repositories.json" "$auth_probe")
printf 'Configured credentials, repository listing GET: HTTP %s\n' "$list_code" | tee "$BASIC_OUT/03-auth-http.txt"
if [[ "$list_code" != 200 ]]; then
  cp -- "$BASIC_OUT/04-existing-repositories.json" "$auth_body"
  printf 'Configured API check did not pass: %s\n' "$(auth_reason)" | tee -a "$BASIC_OUT/03-auth-http.txt"
  die 'No verified configured API response; uploads not attempted.'
fi
jq -e --arg key myapp-local 'any(.[]; .key == $key and (.type|ascii_downcase) == "local" and (.packageType|ascii_downcase) == "generic")' \
  "$BASIC_OUT/04-existing-repositories.json" >/dev/null ||
  die 'The required Local/Generic repository is absent; create it in the Artifactory UI.'

bash "$basic" upload
metadata="$BASIC_OUT/07-admin-write.json"
write_code=$(get_or_put "$ART_PASSWORD" --output "$metadata" "$storage")
printf 'Uploaded artifact storage metadata: HTTP %s\n' "$write_code" | tee -a "$BASIC_OUT/03-auth-http.txt"
[[ "$write_code" == 200 ]] || die 'The authenticated write could not be verified using stored metadata.'
jq -e '.repo == "myapp-local" and .path == "/myapp/1.0.0/myapp-1.0.0.tar.gz" and .createdBy == "admin"' \
  "$metadata" >/dev/null || die 'The storage record does not confirm the intended artifact was created by admin.'
printf 'Persisted write confirmed: createdBy=admin\n' | tee -a "$BASIC_OUT/03-auth-http.txt"
hook "${LIVE_UI_AFTER_UPLOAD:-}"

# One stock-credential check, after proving the intended identity.
bad_default=$(get_or_put password --output "$auth_body" "$auth_probe")
printf 'Initial credentials, repository listing GET: HTTP %s\n' "$bad_default" | tee -a "$BASIC_OUT/03-auth-http.txt"
[[ "$bad_default" == 401 ]] || die 'Initial credentials were not demonstrably rejected.'
for ((try=0; try<=13; try++)); do
  new_admin=$(get_or_put "$ART_PASSWORD" --output "$auth_body" "$storage")
  [[ "$new_admin" != 200 ]] || break
  reason=$(auth_reason)
  if [[ "$new_admin" != 403 || "$reason" != 'temporary authentication suspension' || "$try" == 13 ]]; then
    printf 'Configured credentials after stock probe: HTTP %s (%s)\n' "$new_admin" "$reason" | tee -a "$BASIC_OUT/03-auth-http.txt"
    die 'Configured authentication was not verified after the stock probe.'
  fi
  sleep 5
done
printf 'Configured credentials after stock probe: HTTP %s\n' "$new_admin" | tee -a "$BASIC_OUT/03-auth-http.txt"
status=0
bash "$basic" finish || status=$?
hook "${LIVE_UI_FINAL:-}"
exit "$status"

