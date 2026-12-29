require "json"
require "securerandom"
require "digest"

module Faqieh
  module Components
    TEMPLATES = JSON.parse(File.binread(File.expand_path("../../public/ui/components.json", __dir__)), freeze: true)
    PORTRAITS = JSON.parse(File.binread(File.expand_path("../../public/ui/portraits.json", __dir__)), freeze: true)
    SLOTS = /\{\{\{(\w+)\}\}\}|\{\{(\w+)\}\}/

    # Only complete, rendered children go into triple braces. Inserting text once
    # prevents a title or transcript containing braces from becoming another slot.
    def component(key, html: {}, **text)
      fill(TEMPLATES.fetch(@lang).fetch(key.to_s), text, html)
    end

    def fill(template, text, html)
      template.gsub(SLOTS) do
        $1 ? html.fetch($1.to_sym) : h(text.fetch($2.to_sym))
      end
    end

    def image(id, source, owner: "media", alt: "")
      digest = @library.picture(owner, id, source)
      return "" unless digest
      %(<img class="size-full object-cover" loading="lazy" alt="#{h(alt)}" src="/_desktop/images/#{h(digest)}">)
    end

    def portrait(seed, kind = "avatar")
      art = PORTRAITS.fetch(kind)
      styles = art.fetch("styles")
      index = Digest::MD5.digest(seed.to_s).unpack1("N") % styles.size
      values = styles.fetch(index)
      uid = SecureRandom.hex(6)
      art.fetch("svg").gsub(/\{\{(uid|\d+)\}\}/) { $1 == "uid" ? uid : values.fetch($1.to_i) }
    end

    def byline(data, context: nil)
      kind = case context
      when "playlists" then return ""
      when "speakers" then "channels"
      when "channels" then "speakers"
      else data["speakers"].empty? ? "channels" : "speakers"
      end
      people = data.fetch(kind)
      return "" if people.empty?
      person = people.first
      avatar = image(person["media_id"] || data.fetch("id"), person["image"])
      avatar = portrait(person["name"]) if avatar.empty?
      count = person.fetch("count", people.length)
      extra = count > 1 ? component(:extra, more: "+#{count - 1}") : ""
      component(:byline, key: "#{kind.chop}_#{person.fetch("id")}", name: person["name"], href: group_link(person, kind), html: {avatar:, extra:})
    end

    def time(value)
      minutes, seconds = value.to_i.divmod(60)
      return format("%d:%02d", minutes, seconds) if minutes < 60
      format("%d:%02d:%02d", minutes / 60, minutes % 60, seconds)
    end
  end
end
