#!/usr/bin/env bash
# Real integration evidence: fresh, single-tenant disposable localhost Artifactory ONLY.
set +x
set -euo pipefail
umask 077
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PRO="$HERE/pro.sh"
ART_URL=${ART_URL:-http://127.0.0.1:8082/artifactory}
ART_URL=${ART_URL%/}
export ART_URL ART_NO_PROMPT=1
export ART_USER=${ART_USER:-admin}
[[ ${ART_LAB_DISPOSABLE:-0} == 1 && "$ART_USER" == admin &&
   "$ART_URL" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?/artifactory$ ]] ||
  { echo 'Refused: require ART_LAB_DISPOSABLE=1, admin, and dedicated HTTP loopback fixture.' >&2; exit 2; }
: "${ART_PASSWORD:?Set a private ephemeral lab password}"
OUT=${ART_PRO_OUT:-"$PWD/evidence/pro"}
mkdir -p -- "$OUT"
OUT=$(cd -- "$OUT" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
cd -- "$WORK"
export ART_APP_DIR="$WORK/source" ART_STATE_DIR="$WORK/state" ART_DEPLOY_DIR="$WORK/deploy"
mkdir "$ART_APP_DIR"
printf '%s\n' "print('hello from myapp')" >"$ART_APP_DIR/main.py"
HOST=${ART_URL#http://}; HOST=${HOST%%[:/]*}
BASE=${ART_URL%/artifactory}
REPO=myapp-local
JUNIT=junit/junit/4.13.2/junit-4.13.2.jar
BODY="$WORK/body"
NETRC="$WORK/admin.netrc"
SUMMARY="$OUT/00-status.tsv"

netrc() {
  local user=$1 pass=$2 file=$3
  [[ "$pass" != *$'\n'* && "$pass" != *$'\r'* ]]
  pass=${pass//\\/\\\\}; pass=${pass//\"/\\\"}
  printf 'machine %s login "%s" password "%s"\n' "$HOST" "$user" "$pass" >"$file"
  chmod 600 "$file"
}
netrc "$ART_USER" "$ART_PASSWORD" "$NETRC"
http() {
  curl -q --noproxy "$HOST" --netrc-file "$NETRC" -sS --connect-timeout 8 --max-time 60 \
    -o "$BODY" -w '%{http_code}' "$@"
}
api() { http "$BASE$1" "${@:2}"; }
require_code() {
  local got=$1 want=$2 label=$3
  printf '%s: HTTP %s\n' "$label" "$got"
  [[ "$got" == "$want" ]]
}
skip() { printf 'MANUAL/NOT VERIFIED: %s\n' "$*"; exit 75; }
prepare() {
  "$PRO" prepare "$1"
  printf "print('hello from myapp v%s')\n" "$1" >"$ART_STATE_DIR/$1/myapp/main.py"
}
repo_config() {
  local repo=$1 class=$2 type=$3 payload=$4 code
  code=$(api "/artifactory/api/repositories/$repo")
  if [[ "$code" == 404 ]]; then
    code=$(api "/artifactory/api/repositories/$repo" -X PUT -H 'Content-Type: application/json' --data-binary "$payload")
    printf 'Create %s (%s/%s): HTTP %s\n' "$repo" "$class" "$type" "$code"
    [[ "$code" == 200 || "$code" == 201 ]] ||
      skip "Cannot create $repo on this edition/environment; use Administration on a supported teaching instance."
    code=$(api "/artifactory/api/repositories/$repo")
  fi
  require_code "$code" 200 "Verify $repo configuration" ||
    skip "Repository configuration unavailable; inspect the supported instance."
  jq -e --arg c "$class" --arg t "$type" '.rclass == $c and (.packageType | ascii_downcase) == $t' "$BODY" >/dev/null ||
    skip "Existing $repo is not the expected $class/$type; no changes made."
}
pro01() {
  local code version expected list
  code=$(api "/artifactory/api/storage/$REPO/myapp/")
  require_code "$code" 200 'Read initial inventory'
  list=$(jq -er '[.children[] | select(.folder == true) | .uri |
      select(test("^/[0-9]+\\.[0-9]+\\.[0-9]+$"))] | sort | join(" ")' "$BODY")
  [[ "$list" == '/1.0.0 /1.0.1' ]] ||
    skip "This must follow a fresh basic run with exactly versions 1.0.0 and 1.0.1; not deleting from other inventory."
  for version in 1.0.2 1.0.3 1.0.4; do
    prepare "$version"
    "$PRO" publish "$version"
  done
  "$PRO" retention
  # The runner requires an interactive tty and typed confirmation. Both are scoped
  # to the declared ephemeral fixture and the exact checked basic inventory above.
  export LIVE_PRO_SCRIPT="$PRO"
  printf '%s\n' 'DELETE myapp-local' | script -q -e -c 'exec "$LIVE_PRO_SCRIPT" retention --apply' /dev/null
  code=$(api "/artifactory/api/storage/$REPO/myapp/")
  require_code "$code" 200 'Verify actual inventory after retention'
  jq -er '[.children[] | select(.folder == true) | .uri] | sort' "$BODY"
  jq -e '[.children[] | select(.folder == true) | .uri |
      select(test("^/[0-9]+\\.[0-9]+\\.[0-9]+$"))] | sort == ["/1.0.3","/1.0.4"]' "$BODY" >/dev/null
}
pro02() {
  prepare 1.1.0
  "$PRO" publish 1.1.0
  local rc diagnostic
  if diagnostic=$(ART_PASSWORD=deliberately-invalid-local-test-password "$PRO" publish 1.1.0 2>&1); then
    echo 'Unexpected success with an invalid password.'; return 1
  else
    rc=$?
    printf '%s\nInvalid-password run: exit=%s\n' "$diagnostic" "$rc"
    [[ "$rc" == 1 && "$diagnostic" == *'HTTP 401'* ]]
  fi
}
pro03() {
  "$PRO" deploy
  [[ "$(<"$ART_DEPLOY_DIR/VERSION")" == 1.1.0 ]]
  prepare 1.1.1
  "$PRO" publish 1.1.1
  "$PRO" deploy
  [[ "$(<"$ART_DEPLOY_DIR/VERSION")" == 1.1.1 ]]
}
pro04() {
  local dev_password code
  dev_password="Aa1!$(python3 -c 'import secrets; print(secrets.token_hex(18))')"
  # Write request data to a private fixture directory rather than argv/logs.
  printf '%s' "$dev_password" |
    jq -Rs '{username:"developer",password:.,email:"dev@example.com",admin:false,groups:[]}' >"$WORK/user.json"
  code=$(api /access/api/v2/users -X POST -H 'Content-Type: application/json' --data-binary "@$WORK/user.json")
  printf 'Create developer (Access API): HTTP %s\n' "$code"
  if [[ "$code" != 201 ]]; then
    if [[ "$code" == 409 ]]; then skip 'Developer already exists; refusing to mutate that account.'; fi
    if [[ "$code" == 401 ]]; then skip 'Access API rejected basic authentication; create developer in the UI.'; fi
    jq '. + {name:.username} | del(.username)' "$WORK/user.json" >"$WORK/legacy-user.json"
    code=$(api /artifactory/api/security/users/developer -X PUT -H 'Content-Type: application/json' --data-binary "@$WORK/legacy-user.json")
    printf 'Create developer (legacy JFrog API): HTTP %s\n' "$code"
    [[ "$code" == 201 || "$code" == 200 ]] ||
      skip 'User-management API unavailable on this instance; create developer and permission in the supported lab UI.'
  fi
  code=$(api /artifactory/api/security/permissions/myapp-dev -X PUT -H 'Content-Type: application/json' \
    --data-binary '{"name":"myapp-dev","repositories":["myapp-local"],"includesPattern":"**","excludesPattern":"","principals":{"users":{"developer":["r","w"]},"groups":{}}}')
  printf 'Create myapp-dev (Read + Deploy/Cache only): HTTP %s\n' "$code"
  [[ "$code" == 200 || "$code" == 201 || "$code" == 204 ]] ||
    skip 'Permission-target API unavailable on this instance; finish with a supported local instance/UI.'
  ART_USER=developer ART_PASSWORD="$dev_password" "$PRO" permission-test
  echo 'Developer test file deliberately left for disposable-fixture teardown; no admin deletion.'
}
pro05() {
  local rc home
  if env -u ART_PASSWORD "$PRO" list-repos; then
    echo 'Unexpected success without ART_PASSWORD.'; return 1
  else
    rc=$?
    printf 'No-secret run: exit=%s\n' "$rc"
    [[ "$rc" == 1 ]]
  fi
  echo 'With secret in environment (value omitted):'
  "$PRO" list-repos
  home="$WORK/netrc-home"
  mkdir -- "$home"
  cp -- "$NETRC" "$home/.netrc"
  chmod 600 "$home/.netrc"
  echo 'curl -n using isolated .netrc:'
  env -u ART_PASSWORD HOME="$home" curl -q --noproxy "$HOST" -n -fsS --max-time 60 \
    "$ART_URL/api/repositories" | jq -r '.[].key'
}
require_maven_repo() {
  local key=$1 class=$2 code
  code=$(api "/artifactory/api/repositories")
  require_code "$code" 200 "Verify $key via repository inventory"
  jq -e 'type == "array"' "$BODY" >/dev/null ||
    { echo 'Repository inventory did not return a JSON array.'; return 1; }
  jq -e --arg key "$key" --arg class "$class" 'any(.[]; .key == $key and
    ((.type // "") | ascii_downcase) == $class and
    ((.packageType // "") | ascii_downcase) == "maven")' "$BODY" >/dev/null ||
    skip "Missing exact Maven $class repository $key in inventory; set it up in the Artifactory UI."
}
pro06() {
  local code
  require_maven_repo maven-central remote
  "$PRO" remote-test
  code=$(api "/artifactory/api/storage/maven-central-cache/$JUNIT")
  require_code "$code" 200 'Read cached item via Artifactory storage API' ||
    skip 'Two timings were observed but cache presence is not verified by API; inspect the tree.'
  jq -e '{repo,path,size,checksums}' "$BODY"
  echo 'Cache presence verified via API. The teacher requests a screenshot; this text is not a screenshot.'
}
pro07() {
  local code
  code=$(api /artifactory/api/repositories/maven-central)
  require_code "$code" 200 'Check Maven member repo' || skip 'Pro06 repository prerequisite is unavailable.'
  repo_config myapp-all virtual maven '{"key":"myapp-all","rclass":"virtual","packageType":"maven","repositories":["maven-central"]}'
  "$PRO" virtual-test ||
    skip 'The virtual repository did not return JUnit; verify outbound Maven Central and edition support.'
}
pro08() {
  local code key
  code=$(api "/artifactory/api/repositories")
  require_code "$code" 200 'Read promotion repository inventory'
  jq -e 'type == "array"' "$BODY" >/dev/null ||
    { echo 'Repository inventory did not return a JSON array.'; return 1; }
  # The native UI bootstraps the two repos. Check the same public inventory
  # as Basic instead of requiring a per-repository configuration response.
  for key in myapp-dev-local myapp-prod-local; do
    jq -e --arg key "$key" 'any(.[]; .key == $key and
      ((.type // "") | ascii_downcase) == "local" and
      ((.packageType // "") | ascii_downcase) == "generic")' "$BODY" >/dev/null ||
      skip "Missing exact Local/Generic repository $key in inventory; create it in the Artifactory UI."
    printf 'Confirmed Local/Generic repository: %s\n' "$key"
  done
  prepare 1.2.0
  "$PRO" publish-dev 1.2.0
  "$PRO" promote 1.2.0
}
pro09() {
  local rc diagnostic
  prepare 1.3.0
  "$PRO" pipeline 1.3.0
  if diagnostic=$("$PRO" pipeline 9.9.9 2>&1); then echo 'Unexpected success for unprepared version'; return 1
  else
    rc=$?
    printf '%s\nUnprepared 9.9.9 run: exit=%s\n' "$diagnostic" "$rc"
    [[ "$rc" == 1 && "$diagnostic" == *'не подготовлена'* ]]
  fi
}

printf 'case\tstatus\texit\n' >"$SUMMARY"
for case_number in 01 02 03 04 05 06 07 08 09; do
  name="pro$case_number"
  # Child is isolated per case; wait handles failures outside the child so Bash
  # errexit remains active inside each case. Work/Artifactory state is shared.
  (printf '%s UTC | real isolated Artifactory check: %s\n' "$(date -u +%FT%TZ)" "$name"; "$name") >"$OUT/$name.log" 2>&1 &
  pid=$!
  status=0
  wait "$pid" || status=$?
  if [[ "$status" == 0 ]]; then state=verified
  elif [[ "$status" == 75 ]]; then state=manual
  else state=failed
  fi
  printf '%s\t%s\t%s\n' "$name" "$state" "$status" >>"$SUMMARY"
  printf '%s: %s (exit %s); %s\n' "$name" "$state" "$status" "$OUT/$name.log"
  if [[ "$name" == pro06 ]]; then
    # Export only the fixed artifact path, HTTP status, and timing for text evidence.
    grep -E '^(maven-central/junit/junit/4[.]13[.]2/junit-4[.]13[.]2[.]jar: HTTP [0-9]{3}; [0-9.]+ s|Read cached item via Artifactory storage API: HTTP [0-9]{3})done
printf 'pro10\tworkflow file only; no publishing trigger launched by this script\t-\n' >>"$SUMMARY"
 "$OUT/$name.log" || true
  fi
done
printf 'pro10\tworkflow file only; no publishing trigger launched by this script\t-\n' >>"$SUMMARY"
