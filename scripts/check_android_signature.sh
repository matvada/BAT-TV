#!/usr/bin/env bash
# Verifica crittografica APK e confronto con impronta del certificato registrato.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "Uso: bash scripts/check_android_signature.sh APK SHA1" >&2
  exit 2
fi
expected="$(printf '%s' "$2" | tr -d ':' | tr '[:upper:]' '[:lower:]')"
if [[ ! "$expected" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Impronta SHA-1 attesa mancante o non valida." >&2
  exit 2
fi
apksigner="${ANDROID_HOME:?ANDROID_HOME non configurato}/build-tools/35.0.0/apksigner"
report="$("$apksigner" verify --print-certs "$1")"
printf '%s\n' "$report"
actual="$(printf '%s\n' "$report" | awk -F': ' '/^Signer #[0-9]+ certificate SHA-1 digest:/ {print $2}' | tr -d ':' | tr '[:upper:]' '[:lower:]')"
if [[ "$actual" != "$expected" ]]; then
  echo "Certificato APK diverso da quello registrato: pubblicazione bloccata." >&2
  exit 1
fi
echo "Firma APK valida e corrispondente al certificato previsto."
