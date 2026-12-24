require "tmpdir"
require "webrick"
require "werb"

# Exercise the compiled shell on a display where WebKit cannot composite.
# Faqieh uses the browser's motion preference to skip animated transitions.
Dir.mktmpdir do |profile|
  server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [])
  port = server.config.fetch(:Port)
  url = "http://127.0.0.1:#{port}/"
  motion = nil
  server.mount_proc("/") do |request, response|
    motion = request.query["reduce"] if request.path == "/"
    response.body = "Done"
  end
  Dir.mkdir("#{profile}/tmp")
  File.write("#{profile}/tmp/launch-#{port}.html", <<~HTML)
    <script>
      const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches
      location.replace('#{url}?reduce=' + reduce)
    </script>
  HTML
  env = {"FAQIEH_DATA" => profile, "WERB_QUIT_AFTER" => "5", "WEBKIT_DISABLE_COMPOSITING_MODE" => "1"}
  shell = File.expand_path("../build/#{Werb.platform}/faqieh/faqieh", __dir__)
  thread = Thread.new { server.start }
  begin
    system(env, shell, url, exception: true)
    raise "Expected reduced motion without compositing, got #{motion.inspect}" unless motion == "true"
  ensure
    server.shutdown
    thread.join
  end
end
