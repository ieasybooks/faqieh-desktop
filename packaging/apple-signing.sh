#!/usr/bin/env bash
set -euo pipefail

test -n "$DEVELOPER_ID"
keychain="$RUNNER_TEMP/faqieh.keychain-db"
password=$(openssl rand -hex 32)
umask 077
cert="$RUNNER_TEMP/developer.p12"
api="$RUNNER_TEMP/AuthKey.p8"
trap 'rm -f "$cert" "$api"' EXIT
printf '%s' "$CERTIFICATE_BASE64" | base64 -D > "$cert"
printf '%s' "$NOTARY_KEY" > "$api"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$cert" -k "$keychain" -P "$CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
security find-identity -v -p codesigning "$keychain" | grep -F "Developer ID Application:" | grep -F "$DEVELOPER_ID"
xcrun notarytool store-credentials faqieh-notary --key "$api" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"
