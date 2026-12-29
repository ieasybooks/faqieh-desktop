#!/usr/bin/env bash
# Run the signer in an isolated subshell. Restore the runner's original search
# list even if the import, a signing command or notarization fails.
with_signing_keychain() (
  set -euo pipefail
  local archive=$1 passfile=$2
  shift 2
  local temp keychain password status
  temp=$(mktemp -d "${RUNNER_TEMP:?}/faqieh-apple.XXXXXXXX")
  keychain="$temp/signing.keychain-db"

  trap '
    status=$?
    if [[ -s "$temp/search-list" ]]; then
      xargs security list-keychains -d user -s < "$temp/search-list" || status=1
    fi
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$temp"
    exit "$status"
  ' EXIT

  security list-keychains -d user > "$temp/search-list"
  password=$(openssl rand -hex 32)
  # Keychain cannot directly import OpenSSL 3's default PKCS#12 format.
  # Rewrap it for the temporary keychain. Only a pipe carries the plaintext key.
  ruby -ropenssl -e '
    identity = OpenSSL::PKCS12.new(File.binread(ARGV[0]), File.binread(ARGV[1]).strip)
    STDOUT.write(identity.key.private_to_pem, identity.certificate.to_pem)
    Array(identity.ca_certs).each { STDOUT.write(it.to_pem) }
  ' "$archive" "$passfile" | /usr/bin/openssl pkcs12 -export -keypbe PBE-SHA1-3DES \
    -certpbe PBE-SHA1-3DES -macalg sha1 -passout fd:3 3<<<"$password" -out "$temp/import.p12"

  # Keep the random keychain password out of process arguments.
  printf 'create-keychain -p "%s" "%s"\n' "$password" "$keychain" | security -i
  security set-keychain-settings -lut 7200 "$keychain"
  printf 'unlock-keychain -p "%s" "%s"\n' "$password" "$keychain" | security -i
  printf 'import "%s" -k "%s" -P "%s" -T /usr/bin/codesign\n' "$temp/import.p12" "$keychain" "$password" | security -i
  printf 'set-key-partition-list -S apple-tool:,apple: -s -k "%s" "%s"\n' "$password" "$keychain" | security -i >/dev/null
  rm -f "$temp/import.p12"
  unset password

  # Both codesign and the system signing service must be able to resolve
  # the imported identity. A direct lookup in the keychain alone can pass.
  { printf '"%s"\n' "$keychain"; cat "$temp/search-list"; } | xargs security list-keychains -d user -s
  "$@" "$keychain"
)
