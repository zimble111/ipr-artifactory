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
export LIVE_FORCE_FILE_BOOTSTRAP=1
export LIVE_UI_BOOTSTRAP="$scratch/setup" LIVE_UI_FINAL="$scratch/artifacts"
cat > "$LIVE_UI_BOOTSTRAP" <<'HOOK'
#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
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
# Read-only diagnostic: same URL, current admin, two normal curl credential transports.
report_repo_auth() {
  local phase=$1 config_code netrc_code netrc_file="$scratch/probe.netrc"
  local endpoint="$ART_URL/api/repositories"
  printf 'machine 127.0.0.1 login "%s" password "%s"\n' "$ART_USER" "$ART_PASSWORD" >"$netrc_file"
  chmod 600 "$netrc_file"
  config_code=$(printf 'user = "%s:%s"\n' "$ART_USER" "$ART_PASSWORD" |
    curl -q --config - --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 8 "$endpoint") || config_code=000
  netrc_code=$(curl -q --netrc-file "$netrc_file" --noproxy 'localhost,127.0.0.1' \
    -s -o /dev/null -w '%{http_code}' --max-time 8 "$endpoint") || netrc_code=000
  rm -f -- "$netrc_file"
  printf 'Auth probe %s: Basic-config HTTP %s; Pro-netrc HTTP %s\n' \
    "$phase" "$config_code" "$netrc_code" | tee -a "$LIVE_EVIDENCE/run.txt"
}
if [[ -f "$BASIC_OUT/11-upload.json" ]]; then
  report_repo_auth before-pro-setup
  python3 live-ui.py pro-setup || echo 'Не все репозитории созданы через UI; пробуем доступные проверки.'
  report_repo_auth after-pro-setup
  pro_rc=0
  bash live-pro.sh || pro_rc=$?
  printf 'ДЗ-2: код завершения %s\n' "$pro_rc" >>"$LIVE_EVIDENCE/run.txt"
else
  printf 'ДЗ-2: стенд не дошёл до публикации 1.0.1, зависимый прогон не запущен.\n' >>"$LIVE_EVIDENCE/run.txt"
fi
cat "$LIVE_EVIDENCE/run.txt"
# Пользователь сначала проверяет снимки; этот CI не публикует изображения.
if [[ -d "$LIVE_EVIDENCE/ui" ]]; then
  printf 'Снимков сохранено на раннере (не загружены): %s\n' "$(find "$LIVE_EVIDENCE/ui" -maxdepth 1 -name '*.png' | wc -l)"
fi
exit "$rc"
