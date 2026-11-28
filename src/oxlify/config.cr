require "json"

module Oxlify
  class Config
    DEFAULT_CONFIG_PATH = "/etc/oxlify/config.json"

    PLACEHOLDER_TOKENS = [
      "change-me-to-the-daemon-token",
      "change-me",
      "changeme",
      "change_me",
      "your-token-here",
      "your-token",
      "replace-me",
      "replace_me",
      "placeholder",
      "example-token",
      "token",
    ]

    property uuid : String
    property token : String
    property host : String
    property port : Int32
    property data_dir : String
    property log_dir : String
    property log_level : String
    property ssl_enabled : Bool
    property ssl_cert : String
    property ssl_key : String
    property docker_socket : String
    property docker_network : String
    property docker_network_mode : String
    property sftp_enabled : Bool
    property sftp_host : String
    property sftp_port : Int32
    property sftp_helper : String
    property disk_check_interval : Int32
    property stats_sample_interval : Int32
    property disk_usage_ttl : Int32
    property stop_timeout : Int32
    property startup_timeout : Int32
    property console_buffer : Int32
    property console_throttle_ms : Int32
    property config_path : String?

    def initialize(
      @uuid = "00000000-0000-0000-0000-000000000000",
      @token = "",
      @host = "0.0.0.0",
      @port = 8080,
      @data_dir = "/var/lib/oxlify",
      @log_dir = "/var/log/oxlify",
      @log_level = "info",
      @ssl_enabled = false,
      @ssl_cert = "/etc/oxlify/cert.pem",
      @ssl_key = "/etc/oxlify/key.pem",
      @docker_socket = "/var/run/docker.sock",
      @docker_network = "pylox-servers",
      @docker_network_mode = "pylox-servers",
      @sftp_enabled = true,
      @sftp_host = "0.0.0.0",
      @sftp_port = 2022,
      @sftp_helper = "oxlify-sftp",
      @disk_check_interval = 30,
      @stats_sample_interval = 2,
      @disk_usage_ttl = 30,
      @stop_timeout = 30,
      @startup_timeout = 300,
      @console_buffer = 4096,
      @console_throttle_ms = 50,
      @config_path = nil
    )
    end

    def volumes_dir : String
      File.join(@data_dir, "volumes")
    end

    def tmp_dir : String
      File.join(@data_dir, "tmp")
    end

    def servers_dir : String
      File.join(@data_dir, "servers")
    end

    def backups_dir : String
      File.join(@data_dir, "backups")
    end

    def archives_dir : String
      File.join(@data_dir, "archives")
    end

    def volume_path(uuid : String) : String
      File.join(volumes_dir, uuid)
    end

    def backup_dir(uuid : String) : String
      File.join(backups_dir, uuid)
    end

    def archive_dir(uuid : String) : String
      File.join(archives_dir, uuid)
    end

    def server_path(uuid : String) : String
      File.join(servers_dir, "#{uuid}.json")
    end

    def log_file : String
      File.join(@log_dir, "oxlify.log")
    end

    def ensure_dirs
      [@data_dir, volumes_dir, tmp_dir, servers_dir, backups_dir, archives_dir, @log_dir].each do |dir|
        Dir.mkdir_p(dir)
      end
    end

    def self.default_config_path : String?
      candidates = [] of String
      if env_path = ENV["OXLIFY_CONFIG"]?
        candidates << env_path
      end
      candidates << DEFAULT_CONFIG_PATH
      candidates << File.join(Dir.current, "config.json")
      candidates.find { |candidate| File.exists?(candidate) }
    end

    def self.load(argv : Array(String)) : Config
      path = nil
      explicit = false
      overrides = {} of String => String
      i = 0
      while i < argv.size
        arg = argv[i]
        case arg
        when "-c", "--config"
          i += 1
          path = argv[i]?
          explicit = true
        when "--token", "--host", "--port", "--data", "--log-dir", "--log-level"
          if value = argv[i + 1]?
            i += 1
            key = arg.lstrip('-')
            key = "data_dir" if key == "data"
            key = "log_dir" if key == "log-dir"
            key = "log_level" if key == "log-level"
            overrides[key] = value
          end
        when "-h", "--help"
          puts help_text
          exit 0
        when "-v", "--version"
          puts "oxlify #{Oxlify::VERSION}"
          exit 0
        else
          if arg.starts_with?("--config=")
            path = arg.split("=", 2)[1]
            explicit = true
          elsif arg.starts_with?("--token=")
            overrides["token"] = arg.split("=", 2)[1]
          elsif arg.starts_with?("--port=")
            overrides["port"] = arg.split("=", 2)[1]
          elsif arg.starts_with?("--host=")
            overrides["host"] = arg.split("=", 2)[1]
          elsif arg.starts_with?("--data=")
            overrides["data_dir"] = arg.split("=", 2)[1]
          elsif arg.starts_with?("--log-dir=")
            overrides["log_dir"] = arg.split("=", 2)[1]
          elsif arg.starts_with?("--log-level=")
            overrides["log_level"] = arg.split("=", 2)[1]
          end
        end
        i += 1
      end

      path = self.default_config_path if path.nil? && !explicit

      cfg = if path && File.exists?(path)
              from_json(File.read(path), path)
            elsif path
              raise Error.new("config file not found: #{path}", 1)
            else
              Config.new
            end

      cfg.apply_overrides(overrides)
      cfg.apply_env
      cfg
    end

    def self.from_json(raw : String, path : String? = nil) : Config
      json = JSON.parse(raw)
      cfg = Config.new
      cfg.config_path = path
      json.as_h.each do |key, value|
        case key
        when "uuid"         then cfg.uuid = value.as_s
        when "token"        then cfg.token = value.as_s
        when "host"         then cfg.host = value.as_s
        when "port"         then cfg.port = value.as_i
        when "data_dir"     then cfg.data_dir = value.as_s
        when "log_dir"      then cfg.log_dir = value.as_s
        when "log_level"    then cfg.log_level = value.as_s
        when "ssl"
          value.as_h.each do |k, v|
            case k
            when "enabled" then cfg.ssl_enabled = v.as_bool
            when "cert"    then cfg.ssl_cert = v.as_s
            when "key"     then cfg.ssl_key = v.as_s
            end
          end
        when "docker"
          socket = cfg.docker_socket
          network = cfg.docker_network
          mode = nil
          value.as_h.each do |k, v|
            case k
            when "socket"       then socket = v.as_s
            when "network"      then network = v.as_s
            when "network_mode" then mode = v.as_s
            end
          end
          cfg.docker_socket = socket
          cfg.docker_network = network
          cfg.docker_network_mode = mode || network
        when "sftp"
          value.as_h.each do |k, v|
            case k
            when "enabled" then cfg.sftp_enabled = v.as_bool
            when "host"    then cfg.sftp_host = v.as_s
            when "port"    then cfg.sftp_port = v.as_i
            when "helper"  then cfg.sftp_helper = v.as_s
            end
          end
        when "limits"
          value.as_h.each do |k, v|
            case k
            when "disk_check_interval" then cfg.disk_check_interval = v.as_i
            when "stats_sample_interval" then cfg.stats_sample_interval = v.as_i
            when "disk_usage_ttl"      then cfg.disk_usage_ttl = v.as_i
            when "stop_timeout"        then cfg.stop_timeout = v.as_i
            when "startup_timeout"     then cfg.startup_timeout = v.as_i
            when "console_buffer"      then cfg.console_buffer = v.as_i
            when "console_throttle_ms" then cfg.console_throttle_ms = v.as_i
            end
          end
        end
      end
      cfg
    end

    def apply_overrides(overrides : Hash(String, String))
      overrides.each do |key, value|
        case key
        when "token"     then @token = value
        when "host"      then @host = value
        when "port"      then @port = value.to_i
        when "data_dir"  then @data_dir = value
        when "log_dir"   then @log_dir = value
        when "log_level" then @log_level = value
        end
      end
    end

    def apply_env
      @token = ENV["OXLIFY_TOKEN"] if ENV.has_key?("OXLIFY_TOKEN")
      @host = ENV["OXLIFY_HOST"] if ENV.has_key?("OXLIFY_HOST")
      @port = ENV["OXLIFY_PORT"].to_i if ENV.has_key?("OXLIFY_PORT")
      @data_dir = ENV["OXLIFY_DATA"] if ENV.has_key?("OXLIFY_DATA")
      @log_level = ENV["OXLIFY_LOG_LEVEL"] if ENV.has_key?("OXLIFY_LOG_LEVEL")
      @docker_socket = ENV["DOCKER_SOCKET"] if ENV.has_key?("DOCKER_SOCKET")
      if ENV.has_key?("DOCKER_NETWORK")
        @docker_network = ENV["DOCKER_NETWORK"]
        @docker_network_mode = ENV["DOCKER_NETWORK"]
      end
      @docker_network_mode = ENV["DOCKER_NETWORK_MODE"] if ENV.has_key?("DOCKER_NETWORK_MODE")
      @sftp_port = ENV["OXLIFY_SFTP_PORT"].to_i if ENV.has_key?("OXLIFY_SFTP_PORT")
      self
    end

    def validate!
      location = @config_path || DEFAULT_CONFIG_PATH
      value = @token.strip
      if value.empty?
        raise Error.new("token must be configured in #{location}", 1)
      end
      if PLACEHOLDER_TOKENS.includes?(value.downcase)
        raise Error.new("token in #{location} is still a placeholder (#{value.inspect}); set it to this node's daemon token from the panel", 1)
      end
      self
    end

    def self.help_text : String
      <<-TEXT
      oxlify #{Oxlify::VERSION} - game server daemon

      Usage: oxlify [options]

        -c, --config <path>      path to the JSON configuration file (default: #{DEFAULT_CONFIG_PATH})
            --token <token>      daemon authentication token
            --host <host>        listen address (default 0.0.0.0)
            --port <port>        listen port (default 8080)
            --data <dir>         data directory
            --log-level <level>  debug | info | warn | error
        -v, --version            print version
        -h, --help               print this help
      TEXT
    end
  end
end
