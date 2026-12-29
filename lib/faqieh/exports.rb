require "tempfile"
require "digest"
require_relative "dialog"

module Faqieh
  class Exports
    MIME = {"pdf" => "application/pdf", "srt" => "text/plain", "txt" => "text/plain"}.freeze
    Pending = Class.new(StandardError)

    def initialize(library, catalog, id:, dialog: Dialog, ffmpeg: nil)
      @id, @row = id, id && library.saved(id)
      @library, @catalog, @dialog = library, catalog, dialog
      name = Gem.win_platform? ? "ffmpeg.exe" : "ffmpeg"
      bundled = File.expand_path("../../runtime/#{name}", __dir__)
      @ffmpeg = ffmpeg || (File.executable?(bundled) ? bundled : name)
    end

    def search(path)
      uri = URI(path)
      raise ArgumentError unless uri.relative? && !uri.host && !uri.fragment && uri.path.match?(%r{\A/(ar|en)/search/export\.xlsx\z})
      uri = @catalog.site + uri
      # Verify the live response before asking for a destination. The
      # connection can drop while the search results are still visible.
      Tempfile.create(["faqieh-search-", ".xlsx"], binmode: true) do |file|
        @catalog.request(uri, Net::HTTP::Get.new(uri)) do |res|
          raise Catalog::Failure unless res.code == "200" && res.content_type == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
          copy_response(res, file)
        end
        file.rewind
        write("Faqieh.xlsx") { |destination| IO.copy_stream(file, destination) }
      end
    end

    def save(data)
      id, row = @id, @row
      version = data["audio_version"]
      row = nil if row && version && JSON.parse(row["metadata"])["audio_version"].to_s != version
      meta = row ? JSON.parse(row["metadata"]) : @catalog.manifest("media", id)
      raise Catalog::VersionChanged if version && meta["audio_version"].to_s != version
      basename = meta.fetch("title").to_s.gsub(/[[:cntrl:]<>:"\/\\|?*]+/, " ").squeeze(" ").strip
        .gsub(/\A\.+|\.+\z/, "").strip[0, 150].strip
      basename = "transcript-#{id}" if basename.empty?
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
          local = @library.transcript_revision(id, lang) if row
          revision = data["text_version"] || local
          raise Catalog::VersionChanged if revision.to_s.empty?
          if kind == "pdf" || local != revision
            remote_transcript(file, id, kind, lang, version || meta["audio_version"], revision)
          else
            # Export the same committed passages as the reader, even on a
            # read-only library with older, unversioned recovery files.
            rows = @library.run(<<~SQL, id, lang, revision)
              SELECT p.start AS start_time,p.finish AS end_time,p.body AS content
              FROM passages p JOIN transcripts t USING(media_id,language)
              WHERE p.media_id=? AND p.language=? AND t.revision=? ORDER BY p.start,p.id
            SQL
            raise Catalog::VersionChanged if rows.empty?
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
      if row
        # A removal and re-download can reuse the filename during Save As or
        # encoding. Give FFmpeg a private copy matching the selected recording.
        return Tempfile.create(["faqieh", File.extname(@library.audio(row))], binmode: true) do |file|
          IO.copy_stream(@library.audio(row), file)
          file.close
          raise Catalog::VersionChanged unless Digest::SHA256.file(file.path).hexdigest == row["digest"]
          yield file.path
        end
      end
      source = meta.fetch("audio") || raise(ArgumentError)
      type = Library.audio_type(source)
      uri = URI(source.fetch("url"))
      Tempfile.create(["faqieh", ".webm"], binmode: true) do |file|
        @catalog.request(uri, Net::HTTP::Get.new(uri)) do |response|
          raise Catalog::Failure unless response.code == "200" && Library.media_type(response.content_type) == type
          copy_response(response, file)
        end
        file.close
        raise Catalog::Failure unless File.size(file.path) == source["bytes"]
        if source["checksum"] && Digest::MD5.file(file.path).base64digest != source["checksum"]
          raise Catalog::VersionChanged
        end
        yield file.path
      end
    end

    def remote_transcript(file, id, kind, lang, version, revision)
      uri = @catalog.site + "/#{lang}/media/#{id}/transcript_download"
      uri.query = URI.encode_www_form(format_type: kind, language: lang, audio_version: version.to_s, text_version: revision)
      @catalog.request(uri, Net::HTTP::Get.new(uri, "Accept"=>"text/html")) do |res|
        raise Catalog::VersionChanged if res.code == "409"
        raise Pending if kind == "pdf" && res.is_a?(Net::HTTPRedirection)
        raise Catalog::Failure unless res.code == "200" && res.content_type == MIME.fetch(kind)
        expected = version.to_s.empty? ? "none" : version
        raise Catalog::VersionChanged unless res["X-Faqieh-Audio-Version"] == expected && res["X-Faqieh-Text-Version"] == revision
        copy_response(res, file)
      end
    end

    def copy_response(response, file)
      # Net::HTTP can return successfully after an early EOF on a fixed-length body.
      length = response.content_length
      response.read_body do |chunk|
        raise Catalog::Offline if @catalog.offline?
        file.write(chunk)
      end
      raise EOFError if file.pos.zero? || (length && file.pos != length)
    end

    def clip(input, output, start, finish)
      ok = system(Device::HOST_ENV, @ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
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
