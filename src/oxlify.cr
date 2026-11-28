require "http"
require "openssl"
require "mutex"

require "./oxlify/version"
require "./oxlify/banner"
require "./oxlify/log"
require "./oxlify/errors"
require "./oxlify/util"
require "./oxlify/config"
require "./oxlify/docker/transport"
require "./oxlify/docker/client"
require "./oxlify/system/host"
require "./oxlify/files/safe_path"
require "./oxlify/archive/zip"
require "./oxlify/files/service"
require "./oxlify/instance"
require "./oxlify/servers/manager"
require "./oxlify/servers/installer"
require "./oxlify/servers/monitor"
require "./oxlify/console/hub"
require "./oxlify/sftp/manager"
require "./oxlify/context"
require "./oxlify/api/router"

module Oxlify
  def self.run(argv : Array(String)) : Nil
    Banner.show
    config = Config.load(argv)
    Log.setup(config.log_level, config.log_file)
    config.validate!
    config.ensure_dirs

    log = Log.for("main")
    log.info { "oxlify #{VERSION} starting on #{config.host}:#{config.port}" }

    context = Context.new(config)

    socket = config.docker_socket
    if File.exists?(socket)
      begin
        if context.docker.ping
          log.info { "connected to docker at #{socket}" }
        else
          log.error { "docker at #{socket} is reachable but returned a non-200 ping" }
        end
      rescue error
        log.error { "docker socket #{socket} exists but the daemon did not respond: #{error.message}" }
        log.error { "start Docker Engine (sudo systemctl start docker) and restart oxlify" }
      end
    else
      log.error { "missing dependency: docker socket #{socket} does not exist (Docker Engine is not installed or not running)" }
      log.error { "install and start Docker Engine (see the README section \"Installing Docker\"); servers cannot be provisioned until the socket is available" }
    end

    Servers::Monitor.new(config, context.manager, context.hub).start
    context.manager.start_sampler
    context.sftp.start

    handler = Api::Router.new(context)
    server = HTTP::Server.new([HTTP::LogHandler.new, handler])

    if config.ssl_enabled
      ssl = OpenSSL::SSL::Context::Server.new
      ssl.certificate_chain = config.ssl_cert
      ssl.private_key = config.ssl_key
      server.bind_tls(config.host, config.port, ssl)
      log.info { "listening on https://#{config.host}:#{config.port}" }
    else
      server.bind_tcp(config.host, config.port)
      log.info { "listening on http://#{config.host}:#{config.port}" }
    end

    server.listen
    nil
  rescue error : Error
    STDERR.puts error.message
    exit 1
    nil
  end
end

Oxlify.run(ARGV)
