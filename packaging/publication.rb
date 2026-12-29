require "open3"
require_relative "sign"

# Release Please owns the tag and draft. Only publish that same draft, once
# GitHub has stored every byte that passed the build and signature checks.
class Publication
  def initialize(version:, sha:, id:)
    @aliases = Sign.aliases(version)
    @version = version
    @tag = "v#{version}"
    @sha = sha
    @id = Integer(id, 10)
    raise "Invalid release" unless @id.positive? && /\A[0-9a-f]{40}\z/.match?(sha)
  end

  def publish
    files = assets
    expected = files.map do |path|
      [File.basename(path), File.size(path), "sha256:#{Digest::SHA256.file(path).hexdigest}", "uploaded"]
    end
    check_draft
    gh("release", "upload", @tag, *files, "--clobber")
    stored = check_draft.fetch("assets").map { it.values_at("name", "size", "digest", "state") }
    raise "Draft assets do not match this build" unless stored.sort_by(&:first) == expected.sort_by(&:first)
    gh("api", "repos/{owner}/{repo}/releases/#{@id}", "--method", "PATCH", "-F", "draft=false", "-f", "make_latest=true")
    expected.map { |name, _, digest| "#{digest.delete_prefix("sha256:")}  #{name}\n" }.join
  end

  private

  def assets
    names = @aliases.keys + @aliases.values + %w[updates.json codec-sources.tar]
    files = names.map { "dist/#{it}" } + %w[InRelease Release Release.gpg Packages Packages.gz].map { "apt/#{it}" }
    files.each do |path|
      raise "Invalid release asset #{path}" unless !File.symlink?(path) && File.file?(path) && File.size?(path)
    end
    @aliases.each do |name, stable|
      raise "Stale installer #{stable}" unless FileUtils.compare_file("dist/#{name}", "dist/#{stable}")
    end
    files
  end

  def check_draft
    draft = JSON.parse(gh("api", "repos/{owner}/{repo}/releases/#{@id}"))
    unless draft.values_at("id", "draft", "prerelease", "tag_name", "target_commitish") == [@id, true, false, @tag, @sha]
      raise "Expected the Release Please draft for #{@tag} at #{@sha}"
    end
    ref = JSON.parse(gh("api", "repos/{owner}/{repo}/git/ref/tags/#{@tag}"))
    raise "Release tag changed" unless ref.dig("object", "sha") == @sha
    published = gh("api", "--paginate", "repos/{owner}/{repo}/releases", "--jq", ".[] | select(.draft == false and .prerelease == false) | .tag_name")
    published.each_line(chomp: true) do |tag|
      raise "Cannot replace #{tag} with #{@tag}" unless Faqieh::Release.newer?(@version, tag.delete_prefix("v"))
    end
    draft
  end

  def gh(*args)
    output, status = Open3.capture2("gh", *args)
    raise "GitHub command failed" unless status.success?
    output
  end
end

if $PROGRAM_NAME == __FILE__
  release = Publication.new(version: ENV.fetch("FAQIEH_VERSION"), sha: ENV.fetch("RELEASE_SHA"), id: ENV.fetch("RELEASE_ID"))
  sums = release.publish
  File.open(ENV.fetch("GITHUB_OUTPUT"), "a") { it.puts "checksums=#{Base64.strict_encode64(sums)}" }
end
