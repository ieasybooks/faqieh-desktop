module Faqieh
  module CatalogView
    CATALOG_SIZE = 48

    def load_catalog
      @group = Integer(@params["id"]) if @tab != "downloads" && @params["id"]
      @kind = @tab
      if @tab == "downloads"
        @kind = "media"
        order = @params["sort"] == "size" ? "total" : "saved_at"
        # Downloads completed while scrolling belong to the next fresh list.
        @params["before"] ||= @library.first("SELECT max(saved_at) cutoff FROM media")["cutoff"]
        @items = @library.run("SELECT * FROM media WHERE saved_at<=? ORDER BY #{order} DESC,id LIMIT ? OFFSET ?", @params["before"].to_f, CATALOG_SIZE + 1, @offset)
      else
        if @group && @tab == "playlists"
          @playlist = @library.playlist(@group) || raise(WEBrick::HTTPStatus::NotFound)
          @playlist["saved"] = @library.first("SELECT count(*) n FROM media m JOIN members b ON m.id=b.media_id WHERE b.playlist_id=? AND m.saved_at IS NOT NULL", @group)["n"]
          raise WEBrick::HTTPStatus::NotFound if @playlist["saved"].zero?
          @title = @playlist["title"]
          @kind = "media"
        elsif @group
          @author = @library.author_totals(@tab, [@group])[@group] || raise(WEBrick::HTTPStatus::NotFound)
          @title = @author["title"]
          tabs = %w[playlists media] + [@tab == "speakers" ? "channels" : "speakers"]
          default = @author["lists"].positive? ? "playlists" : "media"
          @kind = tabs.include?(@params["tab"]) ? @params["tab"] : default
        end
        @items = @library.collection(@tab, @group, tab: @kind, query: @query, offset: @offset, limit: CATALOG_SIZE + 1)
      end
      @more = @items.length > CATALOG_SIZE
      @items = @items.take(CATALOG_SIZE) if @more
      ids = @items.map { it["id"] }
      @series = @library.primary_playlists(ids) if @kind == "media" && !@playlist
      @authors = @library.playlist_authors(ids) if @kind == "playlists"
      @totals = @library.author_totals(@kind, ids) if %w[speakers channels].include?(@kind)
    end

    def catalog_page
      heading = if @playlist
        playlist_card(@playlist, header: true)
      elsif @group
        entity(@author, @tab, header: true) + component("#{@tab.chop}_#{@kind}_tabs", group: @group, query: @query)
      else
        component("#{@tab}_index", query: @query)
      end
      %(<section class="flex flex-col gap-3.5">#{heading}<turbo-frame id="catalog-results" target="_top">#{catalog_grid}</turbo-frame></section>)
    end

    def catalog_grid
      return component(:empty_collection, message: t(:none)) if @items.empty?
      classes = case @kind
      when "media" then "catalog-grid flex flex-col gap-3 md:grid md:gap-4"
      when "playlists" then "catalog-grid catalog-grid--rows"
      else "catalog-grid catalog-grid--compact"
      end
      %(<div id="#{@playlist ? "playlist-items" : @kind}" class="#{classes}">#{catalog_cards}</div>)
    end

    def catalog_chunk
      %(<turbo-frame id="batch-#{@page}" target="_top" class="catalog-grid">#{catalog_cards}</turbo-frame>)
    end

    def catalog_cards
      cards = @items.map do |row|
        case @kind
        when "media" then media_card(row)
        when "playlists" then playlist_card(row)
        else
          totals = @totals[row["id"]]
          entity(totals, @kind) if totals
        end
      end
      if @more
        page = @page + 1
        cards << %(<turbo-frame id="batch-#{page}" src="#{link(@tab, batch: 1, page:)}" class="catalog-grid" target="_top" loading="lazy"></turbo-frame>)
      end
      cards.join
    end

    def media_card(row)
      data = JSON.parse(row.fetch("metadata"))
      id = row.fetch("id")
      cover = image(id, data["image"])
      cover = %(<span data-cover-placeholder>#{icon("circle-play")}</span>) if cover.empty?
      list = @series[id] unless @playlist
      series = list ? component(:series_link, list: list["id"], playlist: list["title"], href: group_link(list, "playlists")) : ""
      selection = if @tab == "downloads"
        %(<label hidden class="select-row"><input type="checkbox" value="#{id}" aria-label="#{h(row["title"])}"></label>)
      end
      component(@playlist ? :series_card : :media_card, id:, title: row["title"], href: media_link(row),
        position: format("%02d", row["position"].to_i), time: time(data["duration"]),
        html: {cover:, series:, author: byline(data, context: @tab), selection:, status: partial("status", row:)})
    end

    def playlist_card(row, header: false)
      id = row.fetch("id")
      person = header ? @library.playlist_authors([id])[id] : @authors[id]
      author = person ? byline(person, context: @tab == "playlists" ? nil : @tab) : ""
      label = "#{coverage(row["saved"], row["total"])} #{t(:device)}"
      summary = if row["excluded"] == 1
        %(<span data-coverage>#{t(:list_excluded)}</span>)
      else
        %(<span data-coverage>#{label}</span><a data-online data-full-list href="/#{@lang}/playlists/#{id}">#{t(:full)}</a>)
      end
      remove = %(<button type="button" data-remove-list="#{id}" title="#{t(:remove)}" aria-label="#{t(:remove)}">#{icon("trash-2")}</button>)
      component(header ? :playlist_header : :playlist_card, list: id, playlist: row["title"], group: id, query: @query,
        count: row["saved"], label:, href: group_link(row, "playlists"),
        html: {cover: group_cover(row, "playlists"), author:, summary:, remove:})
    end

    def entity(row, kind, header: false)
      component("#{kind.chop}_#{header ? "header" : "card"}", id: row["id"], name: row["title"], href: group_link(row, kind),
        media: row["saved"], playlists: row["lists"], media_label: "#{row["saved"]} #{t(:media)}", playlists_label: "#{row["lists"]} #{t(:playlists)}",
        html: {cover: group_cover(row, kind), banner: (portrait(row["id"], "banner") if header && kind == "channels")})
    end

    def library_tabs
      actions = if @tab == "downloads" && @items.any?
        size = @params["sort"] == "size"
        menu = component(:sort, sort: t(:sort), newest: t(:newest), size: t(:size), selected: size ? "size" : "newest",
          label: t(size ? :size : :newest), newest_selected: !size, size_selected: size)
        <<~HTML
          <div data-file-actions>
            <button class="pill" data-remove-many hidden disabled>#{icon("trash-2")} #{t(:remove)} <bdi></bdi></button>
            <button class="pill" data-select aria-pressed="false">#{icon("square-check")} <span>#{t(:select)}</span></button>
            #{menu}
          </div>
        HTML
      end
      component("#{@tab}_tabs", downloads: t(:downloads), queue: t(:queue), device: t(:device), html: {actions:})
    end
  end
end
