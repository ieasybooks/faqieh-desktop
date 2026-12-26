require_relative "library"

module Faqieh
  # Keep the on-disk metadata readable across catalog API changes.
  class CatalogDownload
    PlaylistChanged = Class.new(StandardError)

    def initialize(catalog, refresh:)
      @catalog = catalog
      @refresh = refresh
    end

    def fetch(kind, id)
      case kind
      when "media"
        record = detail("media", id, "speakers,channels,download")
        if record["download"]
          url = record.fetch("audio_url")
          raise Catalog::Failure unless url.is_a?(String) && @catalog.allowed?(URI(url))
          raise Catalog::Failure unless record["audio_version"].is_a?(String) && !record["audio_version"].empty?
        end
        duration = record["duration"]
        raise Catalog::Failure unless duration.nil? || (duration.is_a?(Integer) && duration >= 0)
        item(record).merge(
          "audio_version" => record["audio_version"], "duration" => duration, "published_at" => optional_text(record["published_at"]),
          "speakers" => authors(records(record, "speakers"), "image_urls"),
          "channels" => authors(records(record, "channels"), "profile_urls"),
          "transcripts" => transcripts(record)
        )
      when "playlist"
        2.times do
          record = detail("playlists", id, "download")
          return summary(record).merge(record.slice("image", "image_pending", "checkpoint"), members(id))
        rescue PlaylistChanged
          next
        end
        raise Catalog::Failure, "Playlist changed during download"
      else
        raise ArgumentError
      end
    rescue KeyError, TypeError, URI::InvalidURIError
      raise Catalog::Failure, "Incomplete download data"
    end

    private

    def get(path)
      @catalog.json(@refresh ? "#{path}&refresh=1" : path)
    end

    def records(body, key)
      rows = body.fetch(key)
      raise Catalog::Failure unless rows.is_a?(Array) && rows.all?(Hash)
      rows
    end

    def optional_text(value)
      raise Catalog::Failure unless value.nil? || value.is_a?(String)
      value
    end

    def summary(row)
      raise Catalog::Failure unless row["id"].is_a?(Integer) && row["title"].is_a?(String)
      {"id" => row["id"], "title" => row["title"], "revision" => optional_text(row.fetch("revision"))}
    end

    def transcripts(record)
      records(record, "transcripts").to_h do |entry|
        language, version = entry.values_at("language", "updated_at")
        raise Catalog::Failure unless %w[ar en].include?(language) && version.is_a?(String) && !version.empty?
        [language, version]
      end
    end

    def detail(collection, id, embed)
      response = get("/api/v1/#{collection}/#{id}?embed=#{embed}")
      record = response.fetch("data")
      checkpoint = response.dig("meta", "checkpoint")
      raise Catalog::Failure unless record.is_a?(Hash) && record["id"] == id && checkpoint.is_a?(Integer) && checkpoint >= 0
      record.merge(image(record["thumbnail_urls"]), "checkpoint" => checkpoint)
    end

    def image(variants)
      # Rails sends null for no attachment and a hash with null URLs while
      # an attached image is still being processed.
      raise Catalog::Failure unless variants.nil? || variants.is_a?(Hash)
      url = optional_text(variants && (variants["card"] || variants["thumb"]))
      variants && !url ? {"image" => nil, "image_pending" => true} : {"image" => url}
    end

    def authors(rows, images)
      rows.map do |row|
        raise Catalog::Failure unless row["id"].is_a?(Integer) && row["name"].is_a?(String)
        row.slice("id", "name").merge(image(row[images]))
      end
    end

    def item(row, playlist: false)
      file = row.fetch("download")
      raise Catalog::Failure unless file.nil? || file.is_a?(Hash)
      if file && !Library.supported_audio_type(file["content_type"], file["bytes"])
        raise Catalog::Failure unless playlist
        file = nil
      end
      audio = file && {"bytes" => file.fetch("bytes"), "checksum" => optional_text(file.fetch("checksum")),
                       "type" => file.fetch("content_type"), "url" => row["audio_url"]}
      summary(row).merge(row.slice("image", "image_pending", "checkpoint"), "audio" => audio)
    end

    def members(id)
      path = "/api/v1/media?playlist_id=#{id}&sort=position&embed=download&fields=title,playlist_position,download,revision&per_page=100"
      rows = []
      page = 1
      version = total = nil
      loop do
        response = get("#{path}&page=#{page}")
        pagination = response.fetch("pagination")
        current = response.dig("meta", "playlist_version")
        raise Catalog::Failure unless pagination.is_a?(Hash) && page == pagination["current_page"] &&
          current.is_a?(String) && !current.empty? && pagination["total_count"].is_a?(Integer)
        version ||= current
        total ||= pagination["total_count"]
        raise PlaylistChanged unless version == current && total == pagination["total_count"]
        batch = records(response, "data")
        rows.concat(batch)
        following = pagination.fetch("next_page")
        break if following.nil?
        raise Catalog::Failure unless following == page + 1 && rows.length < total && !batch.empty?
        page = following
      end
      raise Catalog::Failure unless rows.size == total && rows.map { it.fetch("id") }.uniq.size == total

      positions = rows.map { it.fetch("playlist_position") }.compact
      raise Catalog::Failure unless positions.all?(Integer)
      last = positions.max || 0
      media = rows.map do |row|
        item(row, playlist: true).merge("position" => row["playlist_position"] || (last += 1))
      end
      {"media" => media, "playlist_version" => version}
    end
  end
end
