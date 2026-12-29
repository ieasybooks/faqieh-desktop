module Faqieh
  module Reader
    TOOLS = %w[transcript notebook notes bookmarks audio-clip].freeze

    def reader
      data = JSON.parse(@item.fetch("metadata"))
      lists = @library.run(<<~SQL, @id, @params["list"])
        SELECT p.id,p.title FROM playlists p JOIN members b ON b.playlist_id=p.id
        WHERE b.media_id=? ORDER BY p.id=? DESC,p.total,p.id
      SQL
      list = lists.first
      tool = @params["panel"]
      tool = "transcript" unless TOOLS.include?(tool) || (list && tool == "playlist")
      mode = @params["panel"] || @params["t"] ? "study" : "watch"
      panel = mode == "watch" && list ? "playlist" : tool
      duration = data.fetch("duration").to_f
      start = @params["t"].to_f.clamp(0, duration.positive? ? duration : nil)
      component(list ? :reader_series : :reader, id: @id, title: @title, start:, tool:, mode:, panel:,
        duration:, end_time: format("%02d:%02d:%02d", duration / 3600, duration / 60 % 60, duration % 60),
        type: @item.fetch("type"), audio_version: data["audio_version"], single: lists.one?, requires: t(:requires), list: list&.fetch("id"),
        playlist: list&.fetch("title"), html: {cover: image(@id, data["image"]), author: byline(data),
          transcript:, switcher: playlist_switcher(lists), next: list && next_in_list(list["id"], @id)})
    end

    def playlist_switcher(lists)
      return "" unless lists.size > 1
      selected = lists.first
      options = lists.map do |list|
        component(:playlist_option, list: list["id"], playlist: list["title"], selected: list == selected)
      end
      component(:playlist_switcher, list: selected["id"], playlist: selected["title"], html: {options: options.join})
    end

    def next_in_list(list, id)
      following = @library.first(<<~SQL, list, id)
        SELECT b.media_id,b.position,m.title FROM members a JOIN members b ON b.playlist_id=a.playlist_id
          JOIN media m ON m.id=b.media_id WHERE a.playlist_id=? AND a.media_id=? AND (b.position,b.media_id)>(a.position,a.media_id)
          AND m.saved_at IS NOT NULL ORDER BY b.position,b.media_id LIMIT 1
      SQL
      return "" unless following
      component(:next, href: "/_desktop/media/#{following["media_id"]}?list=#{list}", title: following["title"],
        label: "#{t(:next_saved)} (#{format("%02d", following["position"])})")
    end

    def transcript
      languages = @library.run("SELECT language FROM transcripts WHERE media_id=? ORDER BY language", @id).map { it["language"] }
      return component(:no_transcript) if languages.empty?
      language = languages.include?(@params["language"]) ? @params["language"] : languages.first
      component(languages.one? ? :transcript_single : :transcript, id: @id, language:,
        audio_version: JSON.parse(@item.fetch("metadata"))["audio_version"],
        language_label: language == "ar" ? "العربية" : "English", ar_selected: language == "ar", en_selected: language == "en",
        html: {segments: segments(@id, language, "")})
    end

    def segments(id, language, query)
      revision, rows = @library.synchronize do
        [@library.transcript_revision(id, language),
         @library.run("SELECT * FROM passages WHERE media_id=? AND language=? ORDER BY start", id, language)]
      end
      terms = Library.normalize(query).scan(/[[:alnum:]]+/)
      parts = rows.filter_map do |row|
        body = row.fetch("body")
        next unless terms.all? { row.fetch("terms").include?(it) }
        component(:segment, segment: row["id"], start: row["start"], finish: row["finish"], time: time(row["start"]),
          html: {body: terms.empty? ? h(body) : highlight(body, terms)})
      end
      version = %(<template data-text-version="#{h(revision)}" data-language="#{h(language)}"></template>)
      version + (parts.empty? ? component(:empty_collection, message: t(:none)) : %(<div class="flex flex-col">#{parts.join}</div>))
    end

    def transcript_frame(id)
      language = @params.fetch("language", "ar")
      live = @request_url&.match?(%r{\A/(ar|en)/media/})
      version = @params["audio_version"]
      saved = @library.saved(id)
      # An empty version can only identify a legacy file in the local reader.
      version = nil if live && version == ""
      matches = saved && version && JSON.parse(saved["metadata"])["audio_version"].to_s == version
      content = if matches || (!live && !version)
        segments(id, language, @query)
      else
        component(:empty_collection, message: t(:none))
      end
      revision = @params["transcript_revision"].to_i
      <<~HTML
        <turbo-frame id="transcript-segments" data-transcript-query="#{h(@query)}" data-transcript-language="#{h(language)}" data-transcript-revision="#{revision}">
          #{'<template data-saved-transcript></template>' if live}
          #{content}
        </turbo-frame>
      HTML
    end

    def playlist_frame(list)
      id = @params["current_medium_id"].to_i
      rows = @library.run(<<~SQL, list)
        SELECT m.id,m.title,m.metadata,b.position FROM members b JOIN media m ON m.id=b.media_id
          WHERE b.playlist_id=? AND m.saved_at IS NOT NULL ORDER BY b.position,b.media_id
      SQL
      links = rows.map do |row|
        data = JSON.parse(row.fetch("metadata"))
        component(row["id"] == id ? :playlist_current : :playlist_item, title: row["title"],
          href: "/_desktop/media/#{row["id"]}?list=#{list}", position: format("%02d", row["position"]),
          time: time(data["duration"]), html: {cover: image(row["id"], data["image"])})
      end
      <<~HTML
        <turbo-frame id="playlist-items" data-playlist-result-id="#{list}">
          <template data-playlist-target="next">#{next_in_list(list, id)}</template>
          <div class="flex flex-col gap-1 pb-3">#{links.join}</div>
        </turbo-frame>
      HTML
    end
  end
end
