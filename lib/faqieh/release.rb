require "openssl"
require "digest"
require "base64"
require "json"

module Faqieh
  module Release
    Invalid = Class.new(StandardError)
    BASE = "https://github.com/ieasybooks/faqieh-desktop/releases"
    LIMIT = 512 * 1024 * 1024
    VERSION = /\A(?!0\.0\.0\z)(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/

    def self.files(version)
      raise Invalid unless VERSION.match?(version)
      {
        "macos-arm64" => "Faqieh-#{version}-macos-arm64.dmg",
        "macos-x86_64" => "Faqieh-#{version}-macos-x86_64.dmg",
        "windows-x86_64" => "Faqieh-#{version}-windows-x86_64-setup.exe",
        "linux-amd64" => "faqieh_#{version}_amd64.deb",
        "linux-arm64" => "faqieh_#{version}_arm64.deb"
      }
    end

    def self.newer?(version, current)
      return false unless VERSION.match?(version) && VERSION.match?(current)

      (version.split(".").map(&:to_i) <=> current.split(".").map(&:to_i)).positive?
    end

    def self.read(envelope, key, platform)
      outer = JSON.parse(envelope)
      raise Invalid unless outer.is_a?(Hash) && outer["payload"].is_a?(String) && outer["signature"].is_a?(String)
      payload = Base64.strict_decode64(outer.fetch("payload"))
      raise Invalid unless key.verify(nil, Base64.strict_decode64(outer.fetch("signature")), payload)
      data = JSON.parse(payload)
      raise Invalid unless data.is_a?(Hash) && data["packages"].is_a?(Hash) && data["version"].is_a?(String)
      version = data.fetch("version")
      name = files(version).fetch(platform)
      entry = data.fetch("packages").fetch(platform)
      raise Invalid unless entry.is_a?(Hash) && entry["signature"].is_a?(String) && entry["sha256"].is_a?(String)
      raise Invalid unless entry.fetch("name") == name && entry.fetch("bytes").is_a?(Integer) && entry["bytes"].between?(1,LIMIT)
      entry.merge("version" => version)
    rescue JSON::ParserError, KeyError, TypeError, ArgumentError, OpenSSL::OpenSSLError
      raise Invalid
    end

    def self.verify!(path, entry, key)
      raise Invalid unless File.size(path) == entry.fetch("bytes") && Digest::SHA256.file(path).hexdigest == entry.fetch("sha256")
      signature = Base64.strict_decode64(entry.fetch("signature"))
      raise Invalid unless key.verify(nil, signature, File.binread(path))
    rescue KeyError, TypeError, ArgumentError, OpenSSL::OpenSSLError
      raise Invalid
    end
  end
end
