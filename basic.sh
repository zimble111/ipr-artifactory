#!/usr/bin/env bash
# Standalone runner for the teacher's basic Artifactory lab.
set +x
set -euo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
BASE="$HERE"
if [[ ! -f "$BASE/docker-compose.yml" && -f "$HERE/../docker-compose.yml" ]]; then
  BASE=$(cd -- "$HERE/.." && pwd)
fi
ART_URL="${ART_URL:-http://127.0.0.1:8082/artifactory}"
ART_URL="${ART_URL%/}"
ROUTER_URL="${ART_ROUTER_URL:-${ART_URL%/artifactory}}"
ROUTER_URL="${ROUTER_URL%/}"
ART_USER="${ART_USER:-admin}"
COMPOSE_FILE="${ART_COMPOSE_FILE:-$BASE/docker-compose.yml}"
OUT="${BASIC_OUT:-$BASE/evidence/basic}"
REPO=myapp-local
FILE0=myapp-1.0.0.tar.gz
FILE1=myapp-1.0.1.tar.gz
ITEM0="$REPO/myapp/1.0.0/$FILE0"
ITEM1="$REPO/myapp/1.0.1/$FILE1"
CHECKED="$REPO/myapp/1.0.1-checked/$FILE1"

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
announce() { printf '\n== %s ==\n' "$*"; }
need() { command -v "$1" >/dev/null || die "Не найдена команда $1."; }
require_code() {
  local got="$1" want="$2" body="$3"
  if [[ "$got" != "$want" ]]; then
    [[ ! -s "$body" ]] || cat "$body" >&2
    die "HTTP $got вместо $want ($body)"
  fi
}
usage() {
  cat <<'HELP'
Использование: bash basic.sh up|upload|finish|all|build
  up      Запустить стенд и проверить готовность (#1–2).
  upload  После ручных #3–4: проверить репозиторий, собрать и загрузить 1.0.0 (#5–7).
  finish  После скриншота #8: скачать, проверить, выпустить 1.0.1 и выполнить #9–15.
  all     После ручных #3–4: upload + finish; скриншоты #8 и #11 отдельно.
  build   Локально собрать 1.0.0 и показать содержимое архива (#6), сервер не нужен.
Настройки: ART_URL, ART_ROUTER_URL, ART_USER, ART_PASSWORD, ART_COMPOSE_FILE, BASIC_OUT.
HELP
}
get_secret() {
  SECRET="${ART_PASSWORD:-}"
  if [[ -z "$SECRET" ]]; then
    [[ -t 0 ]] || die 'Задайте ART_PASSWORD или запустите в терминале для скрытого ввода.'
    IFS= read -rs -p "Пароль Artifactory ($ART_USER): " SECRET
    printf '\n' >&2
    [[ -n "$SECRET" ]] || die 'Пароль пуст.'
  fi
  unset ART_PASSWORD
  AUTH="$ART_USER:$SECRET"
  unset SECRET
  [[ "$AUTH" != *$'\n'* && "$AUTH" != *$'\r'* ]] || die 'Переводы строки в учётных данных не поддерживаются.'
  AUTH="${AUTH//\/\\}"
  AUTH=${AUTH//\"/\\\"}
}
api() {
  # Pass credentials via stdin rather than curl's command-line arguments.
  # Disable curlrc to make this independent of local user-defined defaults.
  printf 'user = "%s"\n' "$AUTH" | curl -q --config - --silent --show-error --connect-timeout 8 --max-time 120 "$@"
}
request() {
  local expected="$1" body="$2" code
  shift 2
  code=$(api --output "$body" --write-out '%{http_code}' "$@") || die "Сбой запроса ($body)"
  require_code "$code" "$expected" "$body"
}
sha256() {
  if command -v sha256sum >/dev/null; then sha256sum -- "$1"
  elif command -v shasum >/dev/null; then shasum -a 256 -- "$1"
  else die 'Нужен sha256sum или shasum.'
  fi | cut -d ' ' -f 1
}
json_sha() { jq -er '.checksums.sha256 | select(test("^[a-fA-F0-9]{64}$"))' "$1"; }
up() {
  need docker
  need curl
  [[ -f "$COMPOSE_FILE" ]] || die "Не найден $COMPOSE_FILE (задайте ART_COMPOSE_FILE)."
  local -a compose=(docker compose -f "$COMPOSE_FILE")
  local count code ui
  announce '01. Запуск Artifactory и PostgreSQL'
  docker version >/dev/null
  "${compose[@]}" up -d
  "${compose[@]}" ps | tee "$OUT/01-compose-ps.txt"
  announce '02. Готовность Router и UI'
  for ((count=1; count<=43; count++)); do
    code=$(curl -q -s --connect-timeout 3 --max-time 5 -o "$OUT/02-health.json" \
      -w '%{http_code}' "$ROUTER_URL/router/api/v1/system/health") || code=000
    if [[ "$code" == 200 ]]; then
      ui=$(curl -q -s --connect-timeout 3 --max-time 5 -L -o /dev/null \
        -w '%{http_code}' "$ROUTER_URL/ui/") || ui=000
      [[ "$ui" != 200 ]] || break
    fi
    printf 'Router: %s, UI: %s (попытка %d/43)\n' "$code" "${ui:-ещё не проверен}" "$count"
    [[ "$count" == 43 ]] || sleep 15
  done
  [[ "$code" == 200 && "${ui:-000}" == 200 ]] || die "Стенд не готов; проверьте docker compose logs."
  { cat "$OUT/02-health.json"; printf '\nRouter HTTP: %s\nUI HTTP: %s\n' "$code" "$ui"; } | tee "$OUT/02-health.txt"
  printf '\nОткройте %s/ui/ для заданий 3 и 4.\n' "$ROUTER_URL"
}
build() {
  local version="$1" msg="$2" dest="$OUT/build/$1" filename="myapp-$1.tar.gz"
  mkdir -p "$dest/myapp"
  printf "print('%s')\n" "$msg" > "$dest/myapp/main.py"
  printf '%s\n' "$version" > "$dest/myapp/VERSION"
  tar -czf "$dest/$filename" -C "$dest/myapp" .
}
build0() {
  announce '06. Сборка приложения 1.0.0'
  build 1.0.0 'hello from myapp'
  (cd -- "$OUT/build/1.0.0" && ls -la "$FILE0" && tar -tzf "$FILE0") | tee "$OUT/06-tar.txt"
}
upload() {
  announce '05. Список репозиториев и проверка myapp-local'
  request 200 "$OUT/05-repositories.json" "$ART_URL/api/repositories"
  cat "$OUT/05-repositories.json"
  jq -e --arg key "$REPO" 'any(.[]; .key == $key and (.type|ascii_downcase) == "local" and (.packageType|ascii_downcase) == "generic")' \
    "$OUT/05-repositories.json" >/dev/null || die "Создайте Local/Generic $REPO в UI (задание 4)."
  build0
  announce '07. Загрузка 1.0.0'
  request 201 "$OUT/07-upload.json" --upload-file "$OUT/build/1.0.0/$FILE0" "$ART_URL/$ITEM0"
  cat "$OUT/07-upload.json"
  printf '\nТеперь можно сделать скриншот файла в UI (задание 8).\n'
}
finish() {
  local sum_local sum_api sum_upload sum_changed sum_new sum_checked sum_pipe code_good code_bad
  local checked_ok=1
  local archive1="$OUT/build/1.0.1/$FILE1"
  local q_all='items.find({"repo": "myapp-local", "name": {"$match": "myapp*"}})'
  local q_one='items.find({"repo": "myapp-local", "path": {"$match": "myapp/1.0.0*"}})'
  [[ -s "$OUT/07-upload.json" ]] || die 'Сначала запустите upload с тем же BASIC_OUT.'
  announce '09. Скачивание 1.0.0'
  mkdir -p "$OUT/download"
  request 200 "$OUT/download/$FILE0" "$ART_URL/$ITEM0"
  (cd -- "$OUT/download" && ls -la "$FILE0") | tee "$OUT/09-download.txt"

  announce '10. Сравнение SHA-256'
  request 200 "$OUT/10-storage.json" "$ART_URL/api/storage/$ITEM0"
  sum_local=$(sha256 "$OUT/download/$FILE0")
  sum_api=$(json_sha "$OUT/10-storage.json")
  sum_upload=$(json_sha "$OUT/07-upload.json")
  cp -- "$OUT/download/$FILE0" "$OUT/download/modified-$FILE0"
  printf 'test: modified local copy\n' >> "$OUT/download/modified-$FILE0"
  sum_changed=$(sha256 "$OUT/download/modified-$FILE0")
  printf 'Скачанный файл:    %s\nStorage API:       %s\nОтвет загрузки:    %s\nИзменённая копия:  %s\n' \
    "$sum_local" "$sum_api" "$sum_upload" "$sum_changed" | tee "$OUT/10-sha256.txt"
  [[ "$sum_local" == "$sum_api" && "$sum_local" == "$sum_upload" && "$sum_local" != "$sum_changed" ]] \
    || die 'Сравнение контрольных сумм не прошло.'

  announce '11. Сборка и загрузка 1.0.1'
  build 1.0.1 'hello from myapp v1.0.1'
  request 201 "$OUT/11-upload.json" --upload-file "$archive1" "$ART_URL/$ITEM1"
  sum_new=$(json_sha "$OUT/11-upload.json")
  [[ "$sum_new" != "$sum_local" ]] || die 'Контрольные суммы разных релизов совпали.'
  printf '1.0.0: %s\n1.0.1: %s\n' "$sum_local" "$sum_new" | tee "$OUT/11-sha256.txt"

  announce '12. Паспорт файла и информация о папке'
  request 200 "$OUT/12-file.json" "$ART_URL/api/storage/$ITEM0"
  request 200 "$OUT/12-folder.json" "$ART_URL/api/storage/$REPO/myapp/"
  cat "$OUT/12-file.json"
  jq -e '[.children[].uri] | (index("/1.0.0") != null and index("/1.0.1") != null)' "$OUT/12-folder.json" >/dev/null \
    || die 'В паспорте папки не найдены оба релиза.'

  announce '13. Конвейер grep | cut | sort'
  # Normalize formatting first so the required teaching pipeline works for compact JSON too.
  api --fail "$ART_URL/api/storage/$ITEM0" | jq . | grep '"sha256"' | cut -d'"' -f4 | sort -u \
    | tee "$OUT/13-sha256.txt"
  sum_pipe=$(cat "$OUT/13-sha256.txt")
  [[ "$sum_pipe" == "$sum_local" ]] || die 'Конвейер не вернул ожидаемую SHA-256.'

  announce '14. Приём правильной и отклонение неправильной суммы'
  sum_checked=$(sha256 "$archive1")
  code_good=$(api --header "X-Checksum-Sha256: $sum_checked" --upload-file "$archive1" \
    --output "$OUT/14-good.json" --write-out '%{http_code}' "$ART_URL/$CHECKED")
  printf 'Верная SHA-256: HTTP %s\n' "$code_good" | tee "$OUT/14-codes.txt"
  require_code "$code_good" 201 "$OUT/14-good.json"
  code_bad=$(api --header 'X-Checksum-Sha256: 0000' --upload-file "$archive1" \
    --output "$OUT/14-bad.json" --write-out '%{http_code}' "$ART_URL/$CHECKED")
  printf 'Неверная SHA-256 (0000): HTTP %s\n' "$code_bad" | tee -a "$OUT/14-codes.txt"
  request 200 "$OUT/14-storage.json" "$ART_URL/api/storage/$CHECKED"
  [[ "$(json_sha "$OUT/14-storage.json")" == "$sum_checked" ]] || die 'SHA-256 сохранённого файла изменилась.'
  if [[ "$code_bad" != 409 ]]; then
    checked_ok=0
    printf 'Задание 14: получен HTTP %s вместо 409; исходный ответ: %s\n' "$code_bad" "$OUT/14-bad.json" >&2
  fi

  announce '15. AQL: все версии и фильтр 1.0.0'
  printf '%s\n%s\n' "$q_all" "$q_one" > "$OUT/15-queries.aql"
  request 200 "$OUT/15-all.json" --header 'Content-Type: text/plain' --data-binary "$q_all" "$ART_URL/api/search/aql"
  request 200 "$OUT/15-1.0.0.json" --header 'Content-Type: text/plain' --data-binary "$q_one" "$ART_URL/api/search/aql"
  jq -e '[.results[].path] | (index("myapp/1.0.0") != null and index("myapp/1.0.1") != null and index("myapp/1.0.1-checked") != null)' \
    "$OUT/15-all.json" >/dev/null || die 'AQL не показал обе версии и проверочный артефакт.'
  jq -e --arg file "$FILE0" '.results | length == 1 and .[0].path == "myapp/1.0.0" and .[0].name == $file' \
    "$OUT/15-1.0.0.json" >/dev/null || die 'AQL не вернул единственный ожидаемый артефакт.'
  cat "$OUT/15-1.0.0.json"
  printf '\nОткройте дерево в UI и снимите обе версии (задание 11).\n'
  [[ "$checked_ok" == 1 ]] || die 'Задание 15 выполнено, но результат задания 14 отличается от методички.'
}

mode="${1:-}"
case "$mode" in
  -h|--help|help|'') usage; exit 0 ;;
  up|upload|finish|all|build) [[ $# == 1 ]] || die 'Допускается один аргумент: этап.' ;;
  *) usage >&2; exit 2 ;;
esac
mkdir -p "$OUT"
case "$mode" in
  up) up ;;
  build) need tar; build0 ;;
  upload|finish|all)
    for tool in curl jq tar; do need "$tool"; done
    get_secret
    case "$mode" in
      upload) upload ;;
      finish) finish ;;
      all) upload; finish ;;
    esac
    ;;
esac
printf '\nФайлы этапа: %s\n' "$OUT"

