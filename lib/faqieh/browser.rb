require "uri"
require "base64"
require "digest"
require "securerandom"
require_relative "device"

module Faqieh
  module Browser
    def self.allowed?(uri)
      return true if uri.to_s == "mailto:easybooksdev@gmail.com"
      # The share sheet opens a draft. Only the user chooses recipients.
      if uri.is_a?(URI::MailTo)
        return uri.to.empty? && !uri.fragment && uri.headers.map(&:first) == %w[subject body] &&
          !uri.headers.first.last.match?(/%0[ad]/i)
      end
      uri.is_a?(URI::HTTP) && uri.hostname && !uri.userinfo
    end

    def self.open(url)
      raise ArgumentError unless allowed?(URI(url))
      command = if Gem.win_platform?
        [{"FAQIEH_URL" => url}, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Process -FilePath $env:FAQIEH_URL"]
      elsif RUBY_PLATFORM.include?("darwin")
        ["/usr/bin/open", url]
      else
        [Device::HOST_ENV, "xdg-open", url]
      end
      Process.detach(Process.spawn(*command, out: File::NULL, err: File::NULL))
    end
  end

  class BrowserLogin
    TOKEN = /\A[A-Za-z0-9_-]{43}\z/
    def initialize(origin, port)
      @origin, @port = origin, port
      @lock = Mutex.new
    end

    def start(provider, language)
      raise ArgumentError unless %w[google apple].include?(provider)
      @lock.synchronize do
        @path = "/#{language}/native/oauth/#{provider}"
        @state, @verifier = Array.new(2) { SecureRandom.urlsafe_base64(32) }
        @expires = Time.now + 600
        @result = nil
        challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(@verifier), padding: false)
        query = URI.encode_www_form(platform: "desktop", port: @port, state: @state, code_challenge: challenge)
        ["#{@origin}#{@path}?#{query}", @state]
      end
    end

    def receive(params)
      @lock.synchronize do
        return false unless @state && @state == params["state"] && @expires > Time.now && !@result
        code = params["code"].to_s
        @result = TOKEN.match?(code) ? {code: code, code_verifier: @verifier} : :failed
        true
      end
    end

    def cancel(attempt = nil)
      @lock.synchronize { @state = @verifier = @result = nil if !attempt || @state == attempt }
    end

    def status(attempt)
      @lock.synchronize do
        return :failed unless @state && @state == attempt && @expires > Time.now && @result != :failed
        @result ? :ready : :waiting
      end
    end

    def take(attempt)
      @lock.synchronize do
        return unless @state && @state == attempt && @expires > Time.now && @result.is_a?(Hash)
        grant = [@path, @result]
        @state = @verifier = @result = nil
        grant
      end
    end
  end
end
