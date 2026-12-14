require "webrick"

host, port = ARGV
abort "Expected a loopback address and port from Werb" unless host == "127.0.0.1" && port

server = WEBrick::HTTPServer.new(BindAddress: host, Port: Integer(port), AccessLog: [])

# Hand navigation and sign-in over to Faqieh on its own HTTPS origin.
server.mount_proc "/" do |_request, response|
  response.status = 302
  response["Location"] = "https://faqieh.com/ar"
  response["Cache-Control"] = "no-store"
  response["Referrer-Policy"] = "no-referrer"
  response.body = ""
end

%w[TERM INT].each { |signal| trap(signal) { server.shutdown } }
server.start
