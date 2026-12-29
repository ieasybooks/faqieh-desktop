#!/usr/bin/env bash
set -euo pipefail
umask 077

cert=${FAQIEH_DESKTOP_CERTIFICATE_FILE:?}
password_file=${FAQIEH_DESKTOP_CERTIFICATE_PASSWORD_FILE:?}
api_json=${APPLE_API_KEY_FILE:?}
trap 'rm -f "$cert" "$password_file" "$api_json"' EXIT
source packaging/signing-keychain.sh

sign_release() {
  local keychain=$1 identity
  local temp=${keychain%/*} intermediate
  local api="$temp/AuthKey.p8"
  # Some clean runners lack the Developer ID G2 intermediate.
  intermediate=f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a
  if ! security find-certificate -a -c "Developer ID Certification Authority" -Z | grep -Fi "$intermediate" >/dev/null; then
    curl --fail --silent --show-error --retry 3 --proto '=https' \
      https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$temp/issuer.cer"
    printf '%s  %s\n' "$intermediate" "$temp/issuer.cer" | shasum -a 256 -c -
    security import "$temp/issuer.cer" -k "$keychain"
  fi
  identity=$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/{print $2}')
  [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "Expected one Developer ID Application identity" >&2; exit 1; }

  security find-identity -v -p codesigning | grep -F "$identity" >/dev/null

  # Accept the same App Store Connect JSON used by fastlane on the mobile apps.
  jq -er 'if .is_key_content_base64 then .key | @base64d else .key end' "$api_json" > "$api"
  xcrun notarytool store-credentials faqieh-notary --keychain "$keychain" --key "$api" \
    --key-id "$(jq -er .key_id "$api_json")" --issuer "$(jq -er .issuer_id "$api_json")"
  rm -f "$cert" "$password_file" "$api_json" "$api"
  ruby packaging/macos.rb "$identity" "$keychain"
}

with_signing_keychain "$cert" "$password_file" sign_release
