module Faqieh
  module Collections
    SAVED_PLAYLIST = <<~SQL.freeze
      EXISTS (SELECT 1 FROM members b JOIN media m ON m.id=b.media_id
              WHERE b.playlist_id=playlists.id AND m.saved_at IS NOT NULL)
    SQL
    SAVED_AUTHOR = "EXISTS (SELECT 1 FROM media m WHERE m.id=authors.media_id AND m.saved_at IS NOT NULL)".freeze

    def associate(record)
      id = record.fetch("id")
      run("INSERT OR REPLACE INTO media_titles(rowid,terms) VALUES (?,?)", id, Library.normalize(record.fetch("title")))
      run("DELETE FROM authors WHERE media_id=?", id)
      %w[speakers channels].each do |kind|
        record.fetch(kind).each do |author|
          run("INSERT OR REPLACE INTO authors VALUES(?,?,?,?)", id, kind, author.fetch("id"), author.fetch("name"))
        end
      end
    end

    def available(kind, ids)
      if kind == "playlists"
        rows = run("SELECT id FROM playlists WHERE id IN (SELECT value FROM json_each(?)) AND #{SAVED_PLAYLIST}", JSON.generate(ids))
      else
        rows = run("SELECT DISTINCT author_id AS id FROM authors WHERE kind=? AND author_id IN (SELECT value FROM json_each(?)) AND #{SAVED_AUTHOR}", kind, JSON.generate(ids))
      end
      rows.map { it["id"] }
    end

    def collection(kind, id = nil, offset: 0, query: "", tab: nil, limit: 50)
      target = id ? tab || "media" : kind
      clauses = ["m.saved_at IS NOT NULL"]
      args = []
      if id && kind != "playlists"
        if target == "playlists"
          clauses << <<~SQL
            p.id IN (SELECT b.playlist_id FROM authors a JOIN members b ON b.media_id=a.media_id
              JOIN media source ON source.id=a.media_id WHERE a.kind=? AND a.author_id=? AND source.saved_at IS NOT NULL)
          SQL
        else
          clauses << "EXISTS (SELECT 1 FROM authors WHERE media_id=m.id AND kind=? AND author_id=?)"
        end
        args.push(kind, id)
      end
      case target
      when "media"
        name, fields, order = "m.title", "m.*", "m.saved_at DESC,m.id"
        from = "media m"
        if kind == "playlists"
          fields += ", b.position"
          from = "members b JOIN media m ON b.media_id=m.id"
          clauses << "b.playlist_id=?"
          args << id
          order = "b.position,m.id"
        end
      when "playlists"
        from = "playlists p JOIN members b ON b.playlist_id=p.id JOIN media m ON b.media_id=m.id"
        fields = "p.*,count(*) AS saved"
        name, group, order = "p.title", "GROUP BY p.id", "p.queued_at DESC,p.id"
      when "speakers", "channels"
        from = "authors a JOIN media m ON a.media_id=m.id"
        fields = "a.author_id AS id,min(a.name) AS title,count(*) AS saved"
        name, group, order = "a.name", "GROUP BY a.author_id", "title,a.author_id"
        clauses << "a.kind=?"
        args << target
      else
        raise ArgumentError
      end
      terms = Library.normalize(query).scan(/[[:alnum:]]+/)
      unless terms.empty?
        clauses << "normalized(#{name}) LIKE ?"
        args << "%#{terms.join('%')}%"
      end
      run(<<~SQL, *args, limit, offset)
        SELECT #{fields} FROM #{from} WHERE #{clauses.join(" AND ")} #{group}
        ORDER BY #{order} LIMIT ? OFFSET ?
      SQL
    end

    def primary_playlists(ids)
      run(<<~SQL, JSON.generate(ids)).to_h { |row| [row["media_id"], row] }
        SELECT * FROM (
          SELECT b.media_id,p.id,p.title,p.excluded,
            row_number() OVER (PARTITION BY b.media_id ORDER BY p.total,p.id) preference
          FROM members b JOIN playlists p ON p.id=b.playlist_id
          WHERE b.media_id IN (SELECT value FROM json_each(?))
        ) WHERE preference=1
      SQL
    end

    def author_totals(kind, ids)
      run(<<~SQL, kind, JSON.generate(ids)).to_h { |row| [row["id"], row] }
        SELECT a.author_id AS id,min(a.name) AS title,count(DISTINCT a.media_id) AS saved,
          count(DISTINCT b.playlist_id) AS lists
        FROM authors a JOIN media m ON m.id=a.media_id LEFT JOIN members b ON b.media_id=m.id
        WHERE a.kind=? AND a.author_id IN (SELECT value FROM json_each(?)) AND m.saved_at IS NOT NULL
        GROUP BY a.author_id
      SQL
    end

    def playlist_authors(ids)
      rows = run(<<~SQL, JSON.generate(ids))
        WITH contributors AS (
          SELECT b.playlist_id,a.kind,a.author_id,m.metadata,min(b.position) AS position
          FROM members b JOIN media m ON b.media_id=m.id JOIN authors a ON a.media_id=m.id
          WHERE b.playlist_id IN (SELECT value FROM json_each(?)) AND m.saved_at IS NOT NULL
          GROUP BY b.playlist_id,a.kind,a.author_id
        )
        SELECT * FROM (
          SELECT *,row_number() OVER series AS ordinal,count(*) OVER (PARTITION BY playlist_id,kind) AS n
          FROM contributors WINDOW series AS (PARTITION BY playlist_id,kind ORDER BY position,author_id)
        ) WHERE ordinal=1
      SQL
      rows.each_with_object({}) do |row, lists|
        data = JSON.parse(row["metadata"])
        kind = row["kind"]
        person = data.fetch(kind).find { it["id"] == row["author_id"] }
        list = lists[row["playlist_id"]] ||= {"speakers"=>[], "channels"=>[]}
        list[kind] = [person.merge("media_id"=>data.fetch("id"), "count"=>row["n"])]
      end
    end

    def playlist(id) = first("SELECT * FROM playlists WHERE id=?", id)

    def additions
      run(<<~SQL)
        SELECT playlists.id,playlists.title,count(*) AS n FROM members b JOIN playlists ON playlists.id=b.playlist_id
        LEFT JOIN media m ON m.id=b.media_id WHERE playlists.excluded=0 AND b.added=1 AND b.eligible=1 AND m.id IS NULL
          AND #{SAVED_PLAYLIST}
        GROUP BY playlists.id
      SQL
    end

    def describe_batch(record)
      rows = record.fetch("media")
      existing = rows.map { it["id"] }.each_slice(500).flat_map { cards(it).values }.to_h { [it["id"], it] }
      eligible = rows.select { it["audio"] }
      missing = eligible.reject { existing.dig(it["id"], "saved_at") }
      { count: missing.size, total: rows.size, skipped: rows.size - eligible.size,
        bytes: missing.sum do |row|
          pending = existing[row["id"]]
          pending && pending["state"] == "queued" ? 0 : [row.dig("audio", "bytes") - pending&.fetch("bytes").to_i, 0].max
        end }
    end

    def store_playlist(record, confirm:)
      id = record.fetch("id")
      rows = record.fetch("media")
      previous = run("SELECT * FROM members WHERE playlist_id=?", id).to_h { [it["media_id"], it] }
      transaction do
        begin_tracking("playlist", record)
        track_artwork("playlist", record) if confirm
        run(<<~SQL, id, record["title"], record["image"], rows.size, Time.now.to_f)
          INSERT INTO playlists(id,title,image,total,queued_at) VALUES(?,?,?,?,?)
          ON CONFLICT(id) DO UPDATE SET title=excluded.title,image=excluded.image,total=excluded.total,excluded=0
        SQL
        rows.each do |medium|
          key = medium.fetch("id")
          old = previous.delete(key)
          eligible = medium["audio"] ? 1 : 0
          newly_available = eligible == 1 && old&.fetch("eligible") != 1 && !saved(key)
          owned = confirm && eligible == 1 ? 1 : old&.fetch("owned") || 0
          added = confirm ? 0 : (newly_available ? 1 : old&.fetch("added") || 0)
          paused = confirm ? 0 : old&.fetch("paused") || 0
          run("INSERT OR REPLACE INTO members VALUES (?,?,?,?,?,?,?)", id, key, medium["position"], eligible, owned, added, paused)
          enqueue(medium, individual: false) if confirm && eligible == 1
        end
        previous.each_key do |key|
          run("UPDATE media SET individual=1 WHERE id=? AND saved_at IS NOT NULL", key)
          run("DELETE FROM members WHERE playlist_id=? AND media_id=?", id, key)
        end
      end
      (previous.keys + rows.map { it["id"] }).each { reconcile(it) }
    end

    def queued_bytes
      first("SELECT coalesce(sum(total-bytes),0) n FROM media WHERE saved_at IS NULL AND state='queued'")["n"]
    end

    def remaining_bytes(id, list:)
      target = list ? "id IN (SELECT media_id FROM members WHERE playlist_id=? AND owned=1)" : "id=?"
      rows = run("SELECT id,total,bytes FROM media WHERE #{target} AND saved_at IS NULL AND state<>'queued'", id)
      rows.sum do |row|
        # Pauses can land between the worker's progress checkpoints.
        bytes = [File.size?(partial(row["id"])).to_i, row["total"]].min
        run("UPDATE media SET bytes=? WHERE id=?", bytes, row["id"]) if bytes != row["bytes"]
        row["total"] - bytes
      end
    end

    def queue
      lists = run(<<~SQL)
        SELECT p.id,p.title,p.queued_at, count(*) AS count, count(m.saved_at) AS done,
               max(b.paused OR m.state='space') AS paused, max(m.state='space') AS space
        FROM playlists p JOIN members b ON b.playlist_id=p.id JOIN media m ON m.id=b.media_id
        WHERE b.owned=1 GROUP BY p.id HAVING count(m.saved_at)<count(*)
      SQL
      lists.each do |list|
        list["children"] = run(<<~SQL, list["id"])
          SELECT m.*,b.position,b.paused AS owner_paused FROM members b JOIN media m ON m.id=b.media_id
          WHERE b.playlist_id=? AND b.owned=1 AND m.saved_at IS NULL ORDER BY b.position,b.media_id
        SQL
      end
      (lists + run("SELECT *, EXISTS(SELECT 1 FROM individual_pauses WHERE media_id=media.id) AS owner_paused FROM media WHERE individual=1 AND saved_at IS NULL")).sort_by { it["queued_at"] }
    end

    def pending_text_count
      first("SELECT count(*) AS n FROM media WHERE transcript_failed=2")["n"]
    end

    def catalog_pending? = !first("SELECT 1 FROM changes WHERE pending=1 LIMIT 1").nil?

    def queue_count
      first(<<~SQL)["n"]
        SELECT (SELECT count(*) FROM media WHERE saved_at IS NULL AND individual=1) +
          (SELECT count(DISTINCT b.playlist_id) FROM media m JOIN members b ON b.media_id=m.id
           WHERE m.saved_at IS NULL AND b.owned=1) AS n
      SQL
    end

    def change_request(id, action, owner: nil)
      row = item(id)
      return unless row && !row["saved_at"]
      raise ArgumentError unless %w[pause resume cancel].include?(action)
      if owner
        return unless first("SELECT 1 FROM members WHERE playlist_id=? AND media_id=? AND owned=1", owner, id)
        run("UPDATE members SET owned=?, paused=? WHERE playlist_id=? AND media_id=?",
            action == "cancel" ? 0 : 1, action == "pause" ? 1 : 0, owner, id)
      elsif row["individual"] == 1
        run("UPDATE media SET individual=0 WHERE id=?", id) if action == "cancel"
        run("DELETE FROM individual_pauses WHERE media_id=?", id)
        run("INSERT INTO individual_pauses VALUES(?)", id) if action == "pause"
      else
        return
      end
      run("UPDATE media SET state='queued', attempts=0,retry_at=0 WHERE id=?", id) if action == "resume"
      reconcile(id)
    end

    def reconcile(id)
      row = item(id)
      return if !row || row["saved_at"]
      owners = run("SELECT paused FROM members WHERE media_id=? AND owned=1", id)
      return remove([id]) if owners.empty? && row["individual"] == 0
      active = owners.any? { it["paused"] == 0 } ||
        (row["individual"] == 1 && !first("SELECT 1 FROM individual_pauses WHERE media_id=?", id))
      run("UPDATE media SET state=? WHERE id=? AND state IN ('queued','paused')", active ? "queued" : "paused", id)
    end

    def control_list(id, action)
      rows = run("SELECT media_id FROM members WHERE playlist_id=? AND owned=1", id)
      rows.each { change_request(it["media_id"], action, owner: id) }
    end

    def removable(list_id)
      run(<<~SQL, list_id).map { it["id"] }
        SELECT m.id FROM members b JOIN media m ON m.id=b.media_id
        WHERE b.playlist_id=? AND b.owned=1 AND m.individual=0 AND NOT EXISTS
          (SELECT 1 FROM members c WHERE c.media_id=m.id AND c.owned=1 AND c.playlist_id<>b.playlist_id)
      SQL
    end

    def removal(ids, list_id = nil)
      rows = ids.filter_map { item(it) }
      lists = ids.flat_map do |id|
        run("SELECT p.title FROM playlists p JOIN members b ON p.id=b.playlist_id WHERE b.media_id=?", id).map { it["title"] }
      end.uniq
      bytes = rows.sum do |row|
        [audio(row), partial(row["id"]), *%w[ar en].flat_map { transcript_files(row["id"], it) }].sum { File.size?(it).to_i }
      end
      {count: rows.size, playlists: list_id ? [] : lists, bytes: bytes + unused_pictures(ids, list_id).sum { it["bytes"] }}
    end

    def unused_pictures(ids, list_id)
      keys = ids.map { "media:#{it}" }
      keys << "playlist:#{list_id}" if list_id
      return [] if keys.empty?
      run(<<~SQL, *keys)
        SELECT digest,max(bytes) AS bytes FROM pictures GROUP BY digest
        HAVING min((owner||':'||owner_id) IN (#{(["?"] * keys.size).join(",")}))=1
      SQL
    end

    def remove(ids, list_id = nil)
      @lock.synchronize { remove_locked(ids, list_id) }
    end

    private def remove_locked(ids, list_id)
      linked = list_id ? run("SELECT media_id FROM members WHERE playlist_id=?", list_id).map { it["media_id"] } : []
      files = unused_pictures(ids, list_id).map { picture_file(it["digest"]) }
      transaction do
        ids.each do |id|
          row = item(id)
          next unless row
          files.concat([audio(row), partial(id)])
          %w[ar en].each { files.concat(transcript_files(id, it)) }
          run("DELETE FROM changes WHERE kind='media' AND resource_id=?", id)
          run("DELETE FROM media WHERE id=?", id)
          run("DELETE FROM pictures WHERE owner='media' AND owner_id=?", id)
          run("UPDATE members SET owned=0 WHERE media_id=?", id)
        end
        if list_id
          run("DELETE FROM changes WHERE kind='playlist' AND resource_id=?", list_id)
          run("DELETE FROM playlists WHERE id=?", list_id)
          run("DELETE FROM pictures WHERE owner='playlist' AND owner_id=?", list_id)
        end
      end
      files.each { FileUtils.rm_f(it) }
      (linked - ids).each { reconcile(it) }
    end

    def picture_file(digest)
      raise ArgumentError unless digest.match?(/\A[a-f0-9]{64}\z/)
      File.join(directory, "images", digest[0, 2], digest)
    end

    def picture(owner, id, source)
      return if source.to_s.empty?
      first("SELECT digest FROM pictures WHERE owner=? AND owner_id=? AND source=?", owner, id, source)&.fetch("digest")
    end

    def artwork_items(record)
      [record, *record.fetch("speakers", []), *record.fetch("channels", [])]
    end

    # Reserve a retry when committing a download, before the optional
    # picture requests. A crash or disconnect must not strand the cover.
    def track_artwork(owner, record)
      return unless artwork_items(record).any? { it["image"] || it["image_pending"] }
      run(<<~SQL, owner, record.fetch("id"), record["revision"].to_s)
        INSERT INTO changes(kind,resource_id,revision,pending) VALUES (?,?,?,2)
        ON CONFLICT(kind,resource_id) DO UPDATE SET pending=2 WHERE changes.pending=0
      SQL
    end

    def artwork(owner, record, catalog)
      id = record.fetch("id")
      items = artwork_items(record)
      missing = items.any? { it["image_pending"] }
      items.filter_map { it["image"] }.uniq.each do |source|
        data = nil
        shared = first("SELECT * FROM pictures WHERE source=?", source)
        if shared && File.file?(picture_file(shared["digest"]))
          digest, mime, bytes = shared.values_at("digest", "mime", "bytes")
        else
          data, mime = catalog.picture(source)
          bytes = data.bytesize
          digest = Digest::SHA256.hexdigest(data)
        end
        @lock.synchronize do
          next unless owner == "playlist" ? playlist(id) : saved(id)
          path = picture_file(digest)
          unless File.exist?(path)
            unless data
              missing = true
              next
            end
            FileUtils.mkdir_p(File.dirname(path))
            temp = "#{path}.#{SecureRandom.hex(6)}.part"
            File.binwrite(temp, data)
            File.rename(temp, path)
          end
          run("INSERT OR REPLACE INTO pictures VALUES(?,?,?,?,?,?)", owner, id, source, digest, mime, bytes)
        end
      rescue *DownloadSpace::FULL
        raise
      rescue *Catalog::TRANSPORT, Catalog::Failure, URI::InvalidURIError, ArgumentError
        missing = true
      end
      return :retry_artwork if missing
      run("UPDATE changes SET pending=0 WHERE kind=? AND resource_id=? AND pending=2", owner, id)
    end
  end
end
