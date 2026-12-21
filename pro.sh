#!/usr/bin/env bash
# Учебный Artifactory: команды pro01–pro09 и загрузка для pro10.
set +x
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ART_URL=${ART_URL:-http://127.0.0.1:8082/artifactory}
ART_URL=${ART_URL%/}
ART_USER=${ART_USER:-admin}
APP_DIR=${ART_APP_DIR:-"$HERE"}
STATE_DIR=${ART_STATE_DIR:-"$PWD/.pro-state"}
DEPLOY_DIR=${ART_DEPLOY_DIR:-"$PWD/deploy"}
MAIN_REPO=myapp-local
DEV_REPO=myapp-dev-local
PROD_REPO=myapp-prod-local
JUNIT=junit/junit/4.13.2/junit-4.13.2.jar
BODY=
TMP=
NETRC=

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*" >&2; }
require() { command -v "$1" >/dev/null || die "нужна команда $1"; }
validate_version() {
  [[ ${1:-} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die 'версия должна быть A.B.C (например, 1.3.0)'
}
validate_run_number() {
  [[ ${1:-} =~ ^[1-9][0-9]*$ ]] || die 'нужен целочисленный номер запуска GitHub Actions'
}
cleanup_local() { if [[ -n "$TMP" ]]; then rm -rf -- "$TMP"; fi; }
trap cleanup_local EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
make_tmp() {
  if [[ -z "$TMP" ]]; then
    TMP=$(umask 077; mktemp -d)
    BODY="$TMP/body"
    NETRC="$TMP/netrc"
  fi
}
netrc_quote() {
  local value=$1
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || die 'переводы строки в учётных данных не поддерживаются'
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}
loopback_only() {
  [[ "$ART_URL" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]+)?/artifactory$ ]] ||
    die 'эта команда с DELETE разрешена только на выделенном локальном учебном стенде (loopback)'
}
auth() {
  require curl
  local pass=${ART_PASSWORD:-} host
  [[ "$ART_URL" =~ ^(http|https)://([A-Za-z0-9.-]+)(:[0-9]+)?/artifactory$ ]] ||
    die 'ART_URL должен иметь вид https://host[:port]/artifactory'
  host=${BASH_REMATCH[2]}
  if [[ "$ART_URL" == http:* && "$host" != 127.0.0.1 && "$host" != localhost ]]; then
    die 'для нелокального Artifactory требуется HTTPS'
  fi
  if [[ -z "$pass" && ${ART_NO_PROMPT:-0} != 1 && -t 0 ]]; then
    read -r -s -p "Пароль Artifactory ($ART_USER): " pass
    printf '\n' >&2
  fi
  [[ -n "$pass" ]] || die 'задайте ART_PASSWORD или запустите в терминале для скрытого ввода'
  [[ "$ART_USER$pass" != *$'\n'* && "$ART_USER$pass" != *$'\r'* ]] ||
    die 'переводы строки в учётных данных не поддерживаются'
  make_tmp
  (umask 077; printf 'machine %s login %s password %s\n' "$host" "$(netrc_quote "$ART_USER")" "$(netrc_quote "$pass")" >"$NETRC")
  unset ART_PASSWORD
}
request() {
  local method=$1 suffix=$2 code
  shift 2
  code=$(curl -q --noproxy localhost,127.0.0.1 --netrc-file "$NETRC" --proto '=http,https' --connect-timeout 10 --max-time 120 \
    -sS -X "$method" -o "$BODY" -w '%{http_code}' "$@" "$ART_URL/$suffix") ||
    die "запрос $method не завершился"
  printf '%s\n' "$code"
}
expect() {
  local actual=$1 expected=$2 step=$3
  [[ "$actual" == "$expected" ]] || die "$step: HTTP $actual (ожидался $expected)"
}
get_json() {
  local path=$1 code
  require jq
  code=$(request GET "$path") || exit 1
  expect "$code" 200 "$path"
}
sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}
path_for() { printf 'myapp/%s/myapp-%s.tar.gz' "$1" "$1"; }
prepare() {
  local version=$1 target="$STATE_DIR/$1/myapp"
  validate_version "$version"
  [[ -f "$APP_DIR/main.py" && ! -L "$APP_DIR/main.py" ]] || die "нет исходного $APP_DIR/main.py (сначала задание 6 или укажите ART_APP_DIR)"
  [[ ! -e "$target" ]] || die "версия $version уже подготовлена: $target"
  mkdir -p -- "$target"
  cp -- "$APP_DIR/main.py" "$target/main.py"
  printf '%s\n' "$version" >"$target/VERSION"
  log "Подготовлена версия $version: $target"
}
has_source() {
  local target="$STATE_DIR/$1/myapp"
  [[ -f "$target/main.py" && ! -L "$target/main.py" && -f "$target/VERSION" && ! -L "$target/VERSION" &&
    "$(<"$target/VERSION")" == "$1" ]] || die "версия $1 не подготовлена: сначала ./pro.sh prepare $1"
}
pack() {
  local version=$1 archive=$2
  has_source "$version"
  tar -czf "$archive" -C "$STATE_DIR/$version/myapp" ./VERSION ./main.py
}
verified_download() {
  local repo=$1 path=$2 output=$3 remote_sum code
  get_json "api/storage/$repo/$path"
  remote_sum=$(jq -er '.checksums.sha256 | select(test("^[a-fA-F0-9]{64}$"))' "$BODY") || die "Artifactory не вернул SHA-256 для $repo/$path"
  code=$(request GET "$repo/$path") || exit 1
  expect "$code" 200 "Скачивание $repo/$path"
  cp -- "$BODY" "$output"
  [[ "$(sha256 "$output")" == "$remote_sum" ]] || die "SHA-256 скачанного файла не совпал: $repo/$path"
}
upload() {
  local archive=$1 repo=$2 path=$3 code sum
  sum=$(sha256 "$archive")
  code=$(request PUT "$repo/$path" --upload-file "$archive" -H "X-Checksum-Sha256: $sum") || exit 1
  expect "$code" 201 "Публикация $repo/$path"
  log "Опубликовано: $repo/$path (HTTP $code)"
}
publish() {
  local version=$1 repo=$2 path archive roundtrip
  has_source "$version"
  auth
  path=$(path_for "$version")
  archive="$TMP/package.tar.gz"
  roundtrip="$TMP/roundtrip.tar.gz"
  pack "$version" "$archive"
  upload "$archive" "$repo" "$path"
  verified_download "$repo" "$path" "$roundtrip"
  cmp -s -- "$archive" "$roundtrip" || die 'загруженный и скачанный архивы различаются'
  log "SHA-256 после скачивания: $(sha256 "$roundtrip")"
}
versions() {
  get_json "api/storage/$MAIN_REPO/myapp/"
  jq -r '.children[] | select(.folder == true) | .uri |
    select(type == "string" and test("^/(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$")) | ltrimstr("/")' "$BODY" |
    LC_ALL=C sort -t '.' -k1,1n -k2,2n -k3,3n -u
}
retention() {
  local mode=$1 list count candidates version code answer expected
  if [[ "$mode" == --apply ]]; then
    loopback_only
    [[ -t 0 ]] || die 'для удаления нужен локальный интерактивный терминал'
  fi
  auth
  list=$(versions)
  count=$(printf '%s\n' "$list" | awk 'NF { n++ } END { print n+0 }')
  printf 'Версий A.B.C: %s; сохраняем две последние.\n' "$count"
  if (( count <= 2 )); then printf 'Удалять нечего.\n%s\n' "$list"; return; fi
  candidates=$(printf '%s\n' "$list" | head -n "$((count-2))")
  printf 'К удалению:\n%s\nОстанутся:\n%s\n' "$candidates" "$(printf '%s\n' "$list" | tail -n 2)"
  [[ "$mode" == --apply ]] || { printf 'Dry run: удаление не выполнялось.\n'; return; }
  while IFS= read -r version; do
    get_json "api/storage/$MAIN_REPO/myapp/$version/"
    expected="/myapp-$version.tar.gz"
    jq -e --arg file "$expected" '(.children | length) == 1 and
      .children[0].folder == false and .children[0].uri == $file' "$BODY" >/dev/null ||
      die "в каталоге $version есть неизвестные объекты или отсутствует ожидаемый архив"
  done <<<"$candidates"
  printf 'Удалять только на своём выделенном стенде. Введите DELETE myapp-local: ' >&2
  read -r answer
  [[ "$answer" == 'DELETE myapp-local' ]] || die 'удаление отменено'
  [[ "$(versions)" == "$list" ]] || die 'список версий изменился; сначала повторите предварительный просмотр'
  while IFS= read -r version; do
    code=$(request DELETE "$MAIN_REPO/myapp/$version/") || exit 1
    expect "$code" 204 "Удаление $version"
    printf 'Удалено: %s (HTTP %s)\n' "$version" "$code"
  done <<<"$candidates"
  printf 'Проверка оставшихся версий:\n'
  versions
}
deploy() {
  local list latest package stage
  list=$(versions)
  latest=$(printf '%s\n' "$list" | tail -n 1)
  [[ -n "$latest" ]] || die 'в репозитории нет версий A.B.C'
  printf 'Последняя версия: %s\n' "$latest"
  package="$TMP/deploy.tar.gz"
  stage="$TMP/deploy-stage"
  mkdir -- "$stage"
  verified_download "$MAIN_REPO" "$(path_for "$latest")" "$package"
  # Получаем только два известных файла в новый staging, не распаковываем произвольные пути и ссылки.
  tar -xOzf "$package" ./VERSION >"$stage/VERSION"
  tar -xOzf "$package" ./main.py >"$stage/main.py"
  [[ "$(<"$stage/VERSION")" == "$latest" ]] || die 'содержимое VERSION в архиве не совпадает с версией пути'
  mkdir -p -- "$DEPLOY_DIR"
  require python3
  python3 - "$stage" "$DEPLOY_DIR" <<'PY'
import os
import pathlib
import shutil
import sys
import tempfile

source, dest = map(pathlib.Path, sys.argv[1:])
if dest.is_symlink() or not dest.is_dir():
    raise SystemExit("Нужен обычный локальный каталог deploy")
for name in ("main.py", "VERSION"):
    if (dest / name).is_symlink() or (dest / name).is_dir():
        raise SystemExit(f"Недопустимый путь deploy/{name}")
with tempfile.TemporaryDirectory(dir=dest) as tmp:
    for name in ("main.py", "VERSION"):
        shutil.copyfile(source / name, pathlib.Path(tmp) / name)
    for name in ("main.py", "VERSION"):
        os.replace(pathlib.Path(tmp) / name, dest / name)
PY
  printf 'Развёрнута учебная версия: %s\n' "$(<"$DEPLOY_DIR/VERSION")"
}
permission_test() {
  local path="$MAIN_REPO/developer-test/test.txt" code payload
  loopback_only
  [[ "$ART_USER" == developer ]] || die 'запустите как ART_USER=developer, не admin'
  auth
  code=$(request GET "$path") || exit 1
  expect "$code" 404 'Предварительная проверка: тестовый файл уже существует или недоступен'
  payload="$TMP/test.txt"
  printf 'test\n' >"$payload"
  code=$(request PUT "$path" --upload-file "$payload") || exit 1
  printf 'Загрузка developer: HTTP %s\n' "$code"
  expect "$code" 201 'Загрузка developer'
  code=$(request DELETE "$path") || exit 1
  printf 'Удаление developer: HTTP %s\n' "$code"
  expect "$code" 403 'Проверка ожидаемого запрета'
}
permission_cleanup() {
  loopback_only
  [[ "$ART_USER" == admin && -t 0 ]] || die 'очистка тестового файла требует admin и локальный интерактивный терминал'
  auth
  local confirm code
  printf 'Введите DELETE test.txt, чтобы убрать только тестовый файл: ' >&2
  read -r confirm
  [[ "$confirm" == 'DELETE test.txt' ]] || die 'удаление отменено'
  code=$(request DELETE "$MAIN_REPO/developer-test/test.txt") || exit 1
  expect "$code" 204 'Очистка тестового файла'
  printf 'Удалён только developer-test/test.txt (HTTP 204).\n'
}
timed_get() {
  local target=$1 result code class=unclassified response="$TMP/maven-response"
  result=$(curl -q --noproxy localhost,127.0.0.1 --netrc-file "$NETRC" --proto '=http,https' --connect-timeout 10 --max-time 120 \
    -sS -o "$response" -w '%{http_code} %{time_total}' "$ART_URL/$target") || die "запрос не завершился: $target"
  code=${result%% *}
  printf '%s: HTTP %s; %s s\n' "$target" "$code" "${result#* }"
  if [[ "$code" != 200 ]]; then
    # Fixed classes only; never print the response body or auth headers.
    if LC_ALL=C grep -aiEq 'SSLHandshake|certificate|PKIX|TLS handshake' "$response"; then class=tls-mentioned
    elif LC_ALL=C grep -aiEq 'timed out|connection refused|unknown host|could not connect' "$response"; then class=upstream-transport-mentioned
    elif LC_ALL=C grep -aiEq 'artifactory pro|license required|requires a license' "$response"; then class=license-mentioned
    elif LC_ALL=C grep -aiEq 'not found|could not find|does not exist|not exist' "$response"; then class=not-found-message
    fi
    printf 'Maven HTTP response class: %s\n' "$class"
  fi
  expect "$code" 200 "Скачивание $target"
}
promote() {
  local version=$1 path payload roundtrip
  loopback_only
  auth
  path=$(path_for "$version")
  payload="$TMP/promo.tar.gz"
  roundtrip="$TMP/promo-prod.tar.gz"
  verified_download "$DEV_REPO" "$path" "$payload"
  upload "$payload" "$PROD_REPO" "$path"
  verified_download "$PROD_REPO" "$path" "$roundtrip"
  cmp -s -- "$payload" "$roundtrip" || die 'dev и учебный prod не совпадают'
  printf 'dev  SHA-256: %s\nprod SHA-256: %s\n' "$(sha256 "$payload")" "$(sha256 "$roundtrip")"
}
help() {
  cat <<'HELP'
Использование: ./pro.sh КОМАНДА [ВЕРСИЯ]
  prepare VERSION         подготовить рабочую копию приложения
  pack VERSION            локально собрать архив из prepared-версии
  retention [--apply]     оставить две последние версии; dry run без флага
  publish VERSION         опубликовать в myapp-local + сверить скачивание
  deploy                  найти и распаковать последнюю версию в deploy/
  permission-test         проверить права учебной учётной записи developer
  permission-cleanup      убрать строго тестовый файл под admin
  list-repos              проверить доступ к API
  remote-test             дважды скачать JUnit через maven-central
  virtual-test            скачать JUnit через myapp-all
  publish-dev VERSION     опубликовать в myapp-dev-local
  promote VERSION         скопировать dev → учебный prod без пересборки
  pipeline VERSION        publish + deploy + сверка с VERSION
  ci-upload RUN_NUMBER    загрузить заранее собранный архив из Actions
HELP
}
case "${1:-}" in
  -h|--help|help|'') help ;;
  prepare) [[ $# == 2 ]] || die 'нужна одна версия'; prepare "$2" ;;
  pack) [[ $# == 2 ]] || die 'нужна одна версия'; validate_version "$2"; pack "$2" "myapp-$2.tar.gz" ;;
  retention)
    [[ $# == 1 || ( $# == 2 && ${2:-} == --apply ) ]] || die 'только retention [--apply]'
    retention "${2:-}" ;;
  publish|publish-dev|pipeline|promote)
    [[ $# == 2 ]] || die 'нужна одна версия'
    validate_version "$2"
    case "$1" in
      publish) publish "$2" "$MAIN_REPO" ;;
      publish-dev) loopback_only; publish "$2" "$DEV_REPO" ;;
      promote) promote "$2" ;;
      pipeline)
        log "Этап 1: публикация $2"
        publish "$2" "$MAIN_REPO"
        log 'Этап 2: локальный учебный деплой'
        deploy
        log 'Этап 3: проверка deploy/VERSION'
        [[ "$(<"$DEPLOY_DIR/VERSION")" == "$2" ]] || die "просили $2, но текущая последняя версия $(<"$DEPLOY_DIR/VERSION")"
        printf 'OK: в учебном продуктиве версия %s\n' "$2" ;;
    esac ;;
  deploy) [[ $# == 1 ]] || die 'deploy не принимает аргументы'; auth; deploy ;;
  permission-test) [[ $# == 1 ]] || die 'без аргументов'; permission_test ;;
  permission-cleanup) [[ $# == 1 ]] || die 'без аргументов'; permission_cleanup ;;
  list-repos)
    [[ $# == 1 ]] || die 'без аргументов'
    auth; get_json api/repositories; jq -r '.[] | [.key,.type] | @tsv' "$BODY" ;;
  remote-test)
    [[ $# == 1 ]] || die 'без аргументов'
    auth
    printf 'Первый запрос:\n'; timed_get "maven-central/$JUNIT"
    printf 'Повторный запрос:\n'; timed_get "maven-central/$JUNIT" ;;
  virtual-test)
    [[ $# == 1 ]] || die 'без аргументов'
    auth; timed_get "myapp-all/$JUNIT" ;;
  ci-upload)
    [[ $# == 2 ]] || die 'нужен номер GitHub Actions'
    validate_run_number "$2"
    [[ -f "myapp-$2.tar.gz" ]] || die 'архив CI не собран'
    auth; upload "myapp-$2.tar.gz" "$MAIN_REPO" "$(path_for "$2")" ;;
  *) help >&2; die 'неизвестная команда' ;;
esac
