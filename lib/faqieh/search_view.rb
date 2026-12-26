module Faqieh
  module SearchView
    FILTER_SIZE = 50

    def search_workspace
      @search = Search.new(@library, @query, @params)
      filters = {selection: @search.filters.to_h { [it, @search.pinned(it)] }}
      duration = @params.slice("duration_min", "duration_max")
      if duration.any?
        filters[:duration] = {applied: duration.transform_values(&:to_i), inputs: %w[duration_min duration_max].map { duration[it] ? duration[it].to_i / 60 : "" }}
      end
      publication = @params.slice("published_from", "published_to")
      if publication.any?
        filters[:publication] = {period: "custom", applied: publication, inputs: %w[published_from published_to].map { publication.fetch(it, "") }}
      end
      state = {query: @query, tab: @search.tab, filters:, sort: @params["sort"]}
      component(:search_page, state: JSON.generate(state), html: {scope: search_scope})
    end

    def search_scope
      url = @search ? full_search : "/#{@lang}/search/page?from_downloads=1"
      %(<div data-download-scope><a data-online data-full-search href="#{url}" title="#{t(:all)}">#{t(:downloads)} #{icon("x")}</a></div>)
    end

    def search_results
      search = Search.new(@library, @query, @params)
      tab = search.tab
      progress = @library.rebuild_progress if tab == "transcript" && @page == 1
      if progress && progress[:done] < progress[:total]
        @params["through"] = @library.first("SELECT max(id) AS last FROM passages")["last"].to_i
      end
      # A background upgrade can finish before the next lazy page is fetched.
      # Keep that list on the index that produced page one until the next search.
      @params["_standard"] = "1" if tab == "transcript" && @page == 1 && !@library.arabic_index?
      rows = search.page((@page - 1) * Search::PAGE_SIZE)
      page_rows = rows.take(Search::PAGE_SIZE)
      @series = @library.primary_playlists(page_rows.map { it["media_id"] || it["id"] }) if %w[media transcript].include?(tab)
      @authors = @library.playlist_authors(page_rows.map { it["id"] }) if tab == "playlists"
      name = "global-search-panel-#{tab}"
      url = @request_url ? h(@request_url) : link("search/results")
      content = page_rows.map { search_result(tab, it) }.join
      content += more_results(name, "search/results") if rows.length > Search::PAGE_SIZE
      empty = @page == 1 && rows.empty?
      message = Components::TEMPLATES.fetch(@lang).fetch("search_empty").fetch(tab)
      content = %(<p role="status" class="rounded-2xl border border-dashed border-border bg-input px-6 py-10 text-center font-body text-sm text-subtle-foreground">#{h(message)}</p>) if empty
      standard = " data-standard-search" if @params["_standard"] == "1"
      frame(name, <<~HTML)
        #{search_status(progress, !empty) if @page == 1}
        <div data-search-response-url="#{url}"#{standard} class="global-search-results-list #{"global-search-results-list--empty" if empty}">#{content}</div>
      HTML
    rescue Search::Expired
      frame("global-search-panel-#{tab}", %(<button type="button" data-action="global-search#retry">#{t(:refresh)}</button>))
    end

    def search_status(progress, export)
      status = if progress && progress[:done] < progress[:total]
        %(<div data-indexed="#{progress[:done]}"><span role="status">#{t(:incomplete)} (<bdi data-progress>#{coverage(progress[:done], progress[:total])}</bdi>)</span> <button type="button" data-refresh-results data-action="global-search#retry" hidden>#{t(:refresh)}</button></div>)
      end
      button = %(<button type="button" data-search-export aria-disabled="true" title="#{t(:requires)}">#{icon("download")} #{component(:search_export)}</button>) if export
      origin = %(<span data-saved-results>#{t(:downloads)}</span>) if @params["from_live"] == "1" || @request_url&.match?(%r{\A/(ar|en)/search})
      %(<div data-search-tools>#{origin}#{status}#{button}</div>) if origin || status || button
    end

    def search_options(filter)
      search = Search.new(@library, @query, @params)
      @params["_standard"] = "1" if search.tab == "transcript" && @page == 1 && !@library.arabic_index?
      items = search.choices(filter, offset: (@page - 1) * FILTER_SIZE, limit: FILTER_SIZE + 1)
      body = items.take(FILTER_SIZE).map { component(:search_option, id: it["id"], name: it["title"]) }.join
      name = "search-filter-#{filter}"
      body += more_results(name, "search/filters/#{filter}") if items.size > FILTER_SIZE
      body = %(<p role="status" class="px-3 py-6 text-center text-sm text-subtle-foreground">#{component(:search_no_filter)}</p>) if items.empty?
      frame(name, body)
    end

    def frame(name, content)
      id = @page > 1 ? "#{name}-page-#{@page}" : name
      %(<turbo-frame id="#{id}" data-search-request="#{h(@params["_search_request"])}">#{content}</turbo-frame>)
    end

    def more_results(name, path)
      next_page = @page + 1
      params = @params.except("_search_request").merge("page" => next_page)
      Search::FILTERS.each_value { |key| params[key] = params[key].split(",") if params[key] }
      url = h("/_desktop/#{path}?#{URI.encode_www_form(params)}")
      %(<turbo-frame id="#{name}-page-#{next_page}" src="#{url}" target="_top" loading="lazy" class="block"><p class="py-3 text-center text-sm text-subtle-foreground">#{component(:search_more)}</p></turbo-frame>)
    end

    def search_result(tab, row)
      title = row.fetch("title")
      kind = "search_#{tab}"
      key = "#{tab}_#{row.fetch("id")}"
      if %w[media transcript].include?(tab)
        data = JSON.parse(row.fetch("metadata"))
        id = data.fetch("id")
        query = tab == "transcript" ? {t: row["start"], panel: "transcript", language: row["language"], v: data["audio_version"]} : {}
        list = @series[id]
        meta = list ? component(:search_series, playlist: list["title"], href: group_link(list, "playlists")) : ""
        meta += author_meta(data)
        body = tab == "transcript" ? highlight_passage(row) : highlight(title, tab:)
        component(kind, key:, title:, href: media_link(row, **query), time: time(row["start"] || data["duration"]),
          html: {body:, cover: image(id, data["image"]), meta:})
      else
        label = "#{number(row["saved"])} #{t(:device)}"
        cover = group_cover(row, tab, compact: true)
        meta = tab == "playlists" && @authors[row["id"]] ? author_meta(@authors[row["id"]]) : ""
        component(kind, key:, name: title, playlist: title, href: group_link(row, tab), count: row["saved"], label:,
          html: {body: highlight(title), stats: h(label), cover:, meta:})
      end
    end

    def author_meta(data)
      kind = data["speakers"].empty? ? "channels" : "speakers"
      author = data.fetch(kind).first
      return "" unless author
      component("search_#{kind.chop}", href: group_link(author, kind), name: author["name"])
    end

  end
end
