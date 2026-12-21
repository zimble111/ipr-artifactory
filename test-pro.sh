#!/usr/bin/env bash
set -euo pipefail
script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/pro.sh"
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
cd "$box"
mkdir source
printf 'print("hello")\n' >source/main.py
if ART_APP_DIR="$box/source" bash "$script" pipeline 9.9.9 >negative.log 2>&1; then exit 1; fi
grep -q 'не подготовлена' negative.log
ART_APP_DIR="$box/source" bash "$script" prepare 1.3.0
ART_APP_DIR="$box/source" bash "$script" pack 1.3.0
test "$(tar -xOzf myapp-1.3.0.tar.gz ./VERSION)" = 1.3.0
test "$(tar -xOzf myapp-1.3.0.tar.gz ./main.py)" = 'print("hello")'
if ART_APP_DIR="$box/source" bash "$script" pack ../bad; then exit 1; fi
echo 'Local archive and version preflight tests passed.'
