#!/usr/bin/env bash
# Test keychain discovery and noninteractive signing without a Developer ID.
set -euo pipefail
umask 077
source packaging/signing-keychain.sh

trial=$(mktemp -d "${RUNNER_TEMP:?}/faqieh-trial.XXXXXXXX")
trap 'rm -rf "$trial"' EXIT
security list-keychains -d user > "$trial/before"
printf 'int main(void) { return 0; }\n' | xcrun clang -x c - -o "$trial/probe"

ruby -ropenssl -rsecurerandom - "$trial" <<'RUBY'
dir = ARGV.fetch(0)
key = OpenSSL::PKey::RSA.new(2048)
cert = OpenSSL::X509::Certificate.new
cert.version = 2
cert.serial = 1
cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=Faqieh Signing Test")
cert.public_key = key.public_key
cert.not_before = Time.now - 60
cert.not_after = Time.now + 3600
extensions = OpenSSL::X509::ExtensionFactory.new
cert.add_extension(extensions.create_extension("keyUsage", "digitalSignature", true))
cert.add_extension(extensions.create_extension("extendedKeyUsage", "codeSigning", true))
cert.sign(key, OpenSSL::Digest.new("SHA256"))
password = SecureRandom.hex
File.write("#{dir}/password", password)
File.binwrite("#{dir}/test.p12", OpenSSL::PKCS12.create(password, "Trial", key, cert).to_der)
File.binwrite("#{dir}/test.der", cert.to_der)
RUBY

sign_trial() {
  local identity
  identity=$(shasum -a 1 "$trial/test.der" | awk '{print toupper($1)}')
  security find-identity -p codesigning | grep -F "$identity" >/dev/null
  codesign --force --timestamp=none --options runtime --sign "$identity" "$trial/probe"
  codesign --verify --strict "$trial/probe"
  (cd "$trial" && codesign --display --extract-certificates probe && cmp codesign0 test.der)
}

with_signing_keychain "$trial/test.p12" "$trial/password" sign_trial
security list-keychains -d user | cmp "$trial/before" -
