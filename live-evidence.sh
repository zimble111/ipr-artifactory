#!/usr/bin/env bash
# Прогоняем оба задания на отдельном экземпляре Artifactory.
set +x
set -euo pipefail
umask 077
cd -- "$(dirname -- "$0")"
[[ "${CI:-}" == true && "${GITHUB_ACTIONS:-}" == true ]] || {
  echo 'Этот сценарий предназначен для одноразового раннера GitHub Actions.'
  exit 2
}
export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
export ART_URL=http://127.0.0.1:8082/artifactory ART_ROUTER_URL=http://127.0.0.1:8082
export ART_USER=admin ART_NO_PROMPT=1 ART_LAB_DISPOSABLE=1
export LIVE_EVIDENCE="$PWD/evidence/live"
export BASIC_OUT="$LIVE_EVIDENCE/basic" ART_PRO_OUT="$LIVE_EVIDENCE/pro"
mkdir -p "$LIVE_EVIDENCE"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
[[ ! -e .env ]] || { echo 'Существующий .env не изменяю'; exit 2; }
printf 'POSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 24)" > .env
export ART_PASSWORD="LabA9!$(openssl rand -hex 24)"
printf '::add-mask::%s\n' "$ART_PASSWORD"
export LIVE_UI_BOOTSTRAP="$scratch/setup" LIVE_UI_FINAL="$scratch/artifacts"
cat > "$LIVE_UI_BOOTSTRAP" <<'HOOK'
#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
req=$(mktemp)
trap 'rm -f -- "$req"' EXIT
printf '%s' "$ART_PASSWORD" | jq -Rs '{password:.,email:"training-fixture@example.invalid",admin:true}' >"$req"
code=$(curl -q --noproxy 127.0.0.1 --max-time 25 -sS -u admin:password -H 'Content-Type: application/json' --data-binary "@$req" "$ART_URL/api/security/users/admin" -o /dev/null -w '%{http_code}') || code=error
printf 'Запрос смены пароля на одноразовом стенде: HTTP %s\n' "$code"
python3 live-ui.py basic-setup || echo 'Автоматический путь через UI не подтверждён; проверяем REST и сохраняем факты.'
HOOK
cat > "$LIVE_UI_FINAL" <<'HOOK'
#!/usr/bin/env bash
set +x
python3 live-ui.py basic-artifacts || echo 'Часть обязательных скриншотов не удалось подтвердить.'
HOOK
chmod 700 "$LIVE_UI_BOOTSTRAP" "$LIVE_UI_FINAL"
chmod +x basic.sh pro.sh live-basic.sh live-pro.sh
date -u '+Дата прогона: %Y-%m-%d %H:%M:%S UTC' >"$LIVE_EVIDENCE/run.txt"
printf 'Git commit: %s\n' "$GITHUB_SHA" >>"$LIVE_EVIDENCE/run.txt"
date -u +%T
rc=0
bash live-basic.sh || rc=$?
printf 'ДЗ-1: код завершения %s\n' "$rc" >>"$LIVE_EVIDENCE/run.txt"
if [[ -f "$BASIC_OUT/11-upload.json" ]]; then
  python3 live-ui.py pro-setup || echo 'Не все репозитории созданы через UI; пробуем доступные проверки.'
  pro_rc=0
  bash live-pro.sh || pro_rc=$?
  printf 'ДЗ-2: код завершения %s\n' "$pro_rc" >>"$LIVE_EVIDENCE/run.txt"
else
  printf 'ДЗ-2: стенд не дошёл до публикации 1.0.1, зависимый прогон не запущен.\n' >>"$LIVE_EVIDENCE/run.txt"
fi
cat "$LIVE_EVIDENCE/run.txt"
