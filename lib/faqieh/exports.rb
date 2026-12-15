require "tempfile"
require_relative "dialog"

module Faqieh
  class Exports
    MIME = {"pdf" => "application/pdf", "srt" => "text/plain", "txt" => "text/plain"}.freeze
    Pending = Class.new(StandardError)

    def initialize(library, catalog, id:, dialog: Dialog, ffmpeg: nil)
      @id, @row = id, library.saved(id)
      @library, @catalog, @dialog = library, catalog, dialog
      name = Gem.win_platform? ? "ffmpeg.exe" : "ffmpeg"
      bundled = File.expand_path("../../runtime/#{name}", __dir__)
      @ffmpeg = ffmpeg || (File.executable?(bundled) ? bundled : name)
    end

    def save(data)
      id, row = @id, @row
      meta = row ? JSON.parse(row["metadata"]) : @catalog.manifest("media", id)
      basename = meta.fetch("filename").gsub(/[[:cntrl:]<>:"\/\\|?*]+/, " ").squeeze(" ").strip[0, 150]
      kind = data.fetch("format")
      if kind == "mp3"
        start = Float(data.fetch("start"))
        finish = Float(data.fetch("end"))
        duration = Float(data["duration"] || meta["duration"] || 0)
        raise ArgumentError if duration.positive? && finish > duration.ceil
        raise ArgumentError unless start >= 0 && finish-start >= 0.1 && finish.round-start.round <= 1800
        name = filename(basename, "-#{stamp(start)}-#{stamp(finish)}.mp3")
        write(name) do |file|
          file.close
          audio(row, meta) { |source| clip(source, file.path, start, finish) }
        end
      else
        lang = data.fetch("language")
        raise ArgumentError unless MIME.key?(kind) && %w[ar en].include?(lang)
        write(filename(basename, ".#{kind}")) do |file|
          if kind == "pdf" || !row || !File.file?(@library.transcript(id, lang))
            remote_transcript(file, id, kind, lang)
          else
            rows = JSON.parse(File.read(@library.transcript(id, lang)))
            file.write("\uFEFF")
            rows.each_with_index do |item, i|
              file.write("\n") unless i.zero?
              if kind == "srt"
                file.write("#{i + 1}\n#{timestamp(item.fetch('start_time'))} --> #{timestamp(item.fetch('end_time'))}\n")
              end
              file.write(item.fetch("content"))
              file.write("\n") if kind == "srt"
            end
          end
        end
      end
    end

    private

    def filename(basename, suffix)
      basename.byteslice(0, 250 - suffix.bytesize).scrub("").strip + suffix
    end

    def write(name)
      destination = @dialog.save(name)
      return {canceled: true} unless destination
      folder = File.dirname(destination)
      Tempfile.create([".faqieh-", File.extname(name)], folder, binmode: true) do |temp|
        yield temp
        temp.close
        raise IOError if File.size(temp.path).zero?
        File.rename(temp.path, destination)
      end
      {saved: true}
    end

    def audio(row, meta)
      return yield @library.audio(row) if row
      source = meta.fetch("audio") || raise(ArgumentError)
      uri = URI(source.fetch("url"))
      Tempfile.create(["faqieh", ".webm"], binmode: true) do |file|
        @catalog.request(uri, Net::HTTP::Get.new(uri)) do |response|
          raise Catalog::Failure unless response.code == "200" && response.content_type.start_with?("audio/")
          response.read_body do |chunk|
            raise Catalog::Offline if @catalog.offline?
            file.write(chunk)
          end
        end
        file.close
        raise Catalog::Failure unless File.size(file.path) == source["bytes"]
        yield file.path
      end
    end

    def remote_transcript(file, id, kind, lang)
      uri = @catalog.site + "/#{lang}/media/#{id}/transcript_download?format_type=#{kind}&language=#{lang}"
      @catalog.request(uri, Net::HTTP::Get.new(uri, "Accept"=>"text/html")) do |res|
        raise Pending if kind == "pdf" && res.is_a?(Net::HTTPRedirection)
        raise Catalog::Failure unless res.code == "200" && res.content_type == MIME.fetch(kind)
        res.read_body do |chunk|
          raise Catalog::Offline if @catalog.offline?
          file.write(chunk)
        end
      end
    end

    def clip(input, output, start, finish)
      ok = system(@ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-protocol_whitelist", "file", "-ss", start.to_s, "-i", input, "-t", (finish-start).to_s,
        "-vn", "-map_metadata", "-1", "-c:a", "libmp3lame", "-b:a", "128k", "-f", "mp3", output)
      raise IOError unless ok
    end

    def stamp(value)
      h, seconds = value.round.divmod(3600)
      m, s = seconds.divmod(60)
      h.positive? ? format("%d-%02d-%02d", h,m,s) : format("%d-%02d", m,s)
    end

    def timestamp(value)
      sec, fraction = (value * 1000).round.divmod(1000)
      format("%02d:%02d:%02d,%03d", sec / 3600, sec / 60 % 60, sec % 60, fraction)
    end
  end
end
