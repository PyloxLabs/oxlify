require "json"

module Oxlify
  class Port
    include JSON::Serializable

    property container : Int32
    property host : Int32

    def initialize(@container : Int32, @host : Int32)
    end
  end

  class Instance
    include JSON::Serializable

    property uuid : String
    property name : String
    property image : String
    property env : Array(String)
    property memory : Int64
    property swap : Int64
    property cpu : Int32
    property io : Int32
    property disk : Int64
    property ports : Array(Port)
    property startup : String
    property stop_command : String
    property startup_done : String
    property sftp_password : String
    property created_at : Time

    def initialize(
      @uuid : String,
      @name : String = "",
      @image : String = "",
      @env : Array(String) = [] of String,
      @memory : Int64 = 512,
      @swap : Int64 = 0,
      @cpu : Int32 = 100,
      @io : Int32 = 500,
      @disk : Int64 = 0,
      @ports : Array(Port) = [] of Port,
      @startup : String = "",
      @stop_command : String = "",
      @startup_done : String = "",
      @sftp_password : String = "",
      @created_at : Time = Time.utc
    )
    end

    def env_map : Hash(String, String)
      result = {} of String => String
      @env.each do |pair|
        name, separator, value = pair.partition('=')
        next if name.empty?
        result[name] = value
      end
      result
    end

    def merged_env(overrides : Hash(String, String) = {} of String => String) : Hash(String, String)
      env_map.merge(overrides)
    end

    def render_startup(context : Hash(String, String)? = nil) : String
      render(@startup, context)
    end

    def render(text : String, context : Hash(String, String)? = nil) : String
      map = context || env_map
      text.gsub(/\{\{\s*\.?([A-Za-z0-9_]+)\s*\}\}/) do |_match, group|
        key = group[1]
        key ? (map[key]? || "") : ""
      end
    end

    def memory_bytes : Int64
      @memory * 1024 * 1024
    end

    def swap_bytes : Int64
      @swap * 1024 * 1024
    end

    def nano_cpus : Int64
      (@cpu.to_i64) * 10_000_000_i64
    end

    def disk_bytes : Int64
      @disk * 1024 * 1024
    end

    def disk_limited? : Bool
      @disk > 0
    end

    def sanitized_name : String
      cleaned = @name.gsub(/[^A-Za-z0-9_.-]/, "_")
      cleaned.empty? ? @uuid : cleaned
    end
  end

  class InstanceStore
    def initialize(@config : Config)
      @mutex = Mutex.new
    end

    def load(uuid : String) : Instance?
      path = @config.server_path(uuid)
      return nil unless File.exists?(path)
      Instance.from_json(File.read(path))
    rescue
      nil
    end

    def load!(uuid : String) : Instance
      load(uuid) || raise NotFound.new("server #{uuid} is not configured")
    end

    def exists?(uuid : String) : Bool
      File.exists?(@config.server_path(uuid))
    end

    def save(instance : Instance) : Instance
      @mutex.synchronize do
        path = @config.server_path(instance.uuid)
        Dir.mkdir_p(File.dirname(path))
        tmp = "#{path}.tmp"
        File.write(tmp, instance.to_json)
        File.rename(tmp, path)
      end
      instance
    end

    def delete(uuid : String) : Nil
      @mutex.synchronize do
        path = @config.server_path(uuid)
        File.delete?(path)
      end
      nil
    end

    def all : Array(Instance)
      result = [] of Instance
      Dir.glob(File.join(@config.servers_dir, "*.json")).each do |path|
        begin
          result << Instance.from_json(File.read(path))
        rescue
        end
      end
      result
    end

    def uuids : Array(String)
      all.map(&.uuid)
    end
  end
end
