require "webrick"

host, port = ARGV
abort unless host == "127.0.0.1"
server = WEBrick::HTTPServer.new(BindAddress: host, Port: Integer(port), AccessLog: [])
server.mount_proc "/" do |request, response|
  response.status = 302
  response["Location"] = "https://faqieh.com/ar"
  response["Cache-Control"] = "no-store"
  response["Referrer-Policy"] = "no-referrer"
  response.body = ""
end
%w[TERM INT].each { |signal| trap(signal) { server.shutdown } }
server.start
