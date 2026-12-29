require "fileutils"
require_relative "../lib/faqieh/release"

module Sign
  def self.aliases(version)
    Faqieh::Release.files(version).to_h do |platform, name|
      [name, "Faqieh-#{platform}#{File.extname(name)}"]
    end
  end

  def self.envelope(dir, version, key)
    packages = Faqieh::Release.files(version).transform_values do |name|
      file = File.join(dir, name)
      signature = key.sign(nil, File.binread(file))
      {name:, bytes: File.size(file), sha256: Digest::SHA256.file(file).hexdigest, signature: Base64.strict_encode64(signature)}
    end
    payload = JSON.generate({version:, packages:})
    JSON.generate({payload: Base64.strict_encode64(payload), signature: Base64.strict_encode64(key.sign(nil, payload))})
  end
end

if $PROGRAM_NAME == __FILE__
  version = ENV.fetch("FAQIEH_VERSION")
  key = OpenSSL::PKey.read(File.binread(ENV.fetch("FAQIEH_DESKTOP_UPDATE_KEY_FILE")))
  public_key = OpenSSL::PKey.read(ENV.fetch("UPDATE_PUBLIC_PEM"))
  raise "Expected Ed25519" unless public_key.oid == "ED25519"
  manifest = Sign.envelope("dist", version, key)
  Faqieh::Release.files(version).each do |platform, name|
    package = Faqieh::Release.read(manifest, public_key, platform)
    Faqieh::Release.verify!(File.join("dist", name), package, public_key)
  end
  Sign.aliases(version).each { |name, stable| FileUtils.cp("dist/#{name}", "dist/#{stable}") }
  File.write("dist/updates.json", manifest)
end
