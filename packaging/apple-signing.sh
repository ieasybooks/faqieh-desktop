#!/usr/bin/env bash
set -euo pipefail
umask 077

cert=${FAQIEH_DESKTOP_CERTIFICATE_FILE:?}
password_file=${FAQIEH_DESKTOP_CERTIFICATE_PASSWORD_FILE:?}
api_json=${APPLE_API_KEY_FILE:?}
temp=$(mktemp -d "${RUNNER_TEMP:?}/faqieh-apple.XXXXXXXX")
keychain="$temp/signing.keychain-db"
api="$temp/AuthKey.p8"

cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -f "$cert" "$password_file" "$api_json"
  rm -rf "$temp"
}
trap cleanup EXIT

password=$(openssl rand -hex 32)
# Keychain cannot directly import OpenSSL 3's default PKCS#12 format.
# Rewrap it for the temporary keychain. Only a pipe carries the plaintext key.
ruby -ropenssl -e '
  identity = OpenSSL::PKCS12.new(File.binread(ARGV[0]), File.binread(ARGV[1]).strip)
  STDOUT.write(identity.key.private_to_pem, identity.certificate.to_pem)
  Array(identity.ca_certs).each { STDOUT.write(it.to_pem) }
' "$cert" "$password_file" | /usr/bin/openssl pkcs12 -export -keypbe PBE-SHA1-3DES \
  -certpbe PBE-SHA1-3DES -macalg sha1 -passout fd:3 3<<<"$password" -out "$temp/import.p12"

# Keep the random keychain password out of process arguments.
printf 'create-keychain -p "%s" "%s"\n' "$password" "$keychain" | security -i
security set-keychain-settings -lut 7200 "$keychain"
printf 'unlock-keychain -p "%s" "%s"\n' "$password" "$keychain" | security -i
printf 'import "%s" -k "%s" -P "%s" -T /usr/bin/codesign\n' "$temp/import.p12" "$keychain" "$password" | security -i
printf 'set-key-partition-list -S apple-tool:,apple: -s -k "%s" "%s"\n' "$password" "$keychain" | security -i >/dev/null
rm -f "$temp/import.p12"
unset password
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

# Accept the same App Store Connect JSON used by fastlane on the mobile apps.
jq -er 'if .is_key_content_base64 then .key | @base64d else .key end' "$api_json" > "$api"
xcrun notarytool store-credentials faqieh-notary --keychain "$keychain" --key "$api" \
  --key-id "$(jq -er .key_id "$api_json")" --issuer "$(jq -er .issuer_id "$api_json")"
rm -f "$cert" "$password_file" "$api_json" "$api"
ruby packaging/macos.rb "$identity" "$keychain" "$@"
