require "json"
require "set"
require "file_utils"

module Oxlify
  module Servers
    class Manager
      getter config : Config
      getter docker : Docker::Client
      getter store : InstanceStore

      def initialize(@config : Config, @docker : Docker::Client, @store : InstanceStore)
        @pull_mutex = Mutex.new
        @pulled = Set(String).new
        @stats_mutex = Mutex.new
        @stats_cache = {} of String => Hash(String, Float64)
        @disk_cache = {} of String => Tuple(Int64, Time::Instant)
        @sampler_started = false
        @state_mutex = Mutex.new
        @starting = Set(String).new
      end

      def logs : ::Log
        Oxlify::Log.for("servers")
      end

      def starting?(uuid : String) : Bool
        @state_mutex.synchronize { @starting.includes?(uuid) }
      end

      private def mark_starting(instance : Instance) : Nil
        return if instance.startup_done.empty?
        @state_mutex.synchronize { @starting << instance.uuid }
        spawn { watch_startup(instance) }
        nil
      end

      private def startup_complete(uuid : String) : Nil
        @state_mutex.synchronize { @starting.delete(uuid) }
        nil
      end

      private def watch_startup(instance : Instance) : Nil
        pattern = StartupPattern.new(instance.startup_done)
        deadline = Time.instant + @config.startup_timeout.seconds
        response : Docker::Response? = nil
        window = ""
        begin
          resp = @docker.attach(instance.uuid, stream: true, stdin: false, stdout: true, stderr: true, logs: false)
          response = resp
          return if resp.status != 101
          resp.socket.read_timeout = 2.seconds
          buffer = Bytes.new(8192)
          loop do
            break if Time.instant > deadline
            read = begin
              resp.body_io.read(buffer)
            rescue IO::TimeoutError
              -1
            end
            next if read < 0
            break if read == 0
            text = Oxlify::Util.utf8(buffer[0, read])
            next if text.empty?
            window += text
            break if pattern.matches?(window)
            window = window[window.size - 2048, 2048] if window.size > 4096
          end
        rescue error
          logs.debug { "startup watch #{instance.uuid} failed: #{error.message}" }
        ensure
          response.try(&.close)
          startup_complete(instance.uuid)
        end
        nil
      end

      def start_sampler : Nil
        started = @stats_mutex.synchronize do
          if @sampler_started
            false
          else
            @sampler_started = true
            true
          end
        end
        return unless started
        spawn do
          loop do
            cycle_start = Time.instant
            begin
              sample_all
            rescue error
              logs.debug { "stats sampler error: #{error.message}" }
            end
            remaining = @config.stats_sample_interval.seconds - (Time.instant - cycle_start)
            sleep remaining if remaining > Time::Span.zero
          end
        end
        nil
      end

      private def sample_all : Nil
        instances = @store.all
        return if instances.empty?
        done = Channel(Nil).new
        instances.each do |instance|
          spawn do
            begin
              refresh_disk(instance)
              if running?(instance)
                sample_instance(instance)
              else
                @stats_mutex.synchronize { @stats_cache.delete(instance.uuid) }
              end
            rescue error
              logs.debug { "stats sample error: #{error.message}" }
            ensure
              done.send(nil)
            end
          end
        end
        instances.size.times { done.receive }
        nil
      end

      private def sample_instance(instance : Instance) : Nil
        data = @docker.stats(instance.uuid)
        sample = parse_stats(instance, data)
        @stats_mutex.synchronize { @stats_cache[instance.uuid] = sample }
        nil
      rescue DockerError
        @stats_mutex.synchronize { @stats_cache.delete(instance.uuid) }
        nil
      end

      private def refresh_disk(instance : Instance) : Nil
        now = Time.instant
        if cached = @stats_mutex.synchronize { @disk_cache[instance.uuid]? }
          return if (now - cached[1]) < @config.disk_usage_ttl.seconds
        end
        value = Host.usage(@config.volume_path(instance.uuid))
        @stats_mutex.synchronize { @disk_cache[instance.uuid] = {value, now} }
        nil
      end

      def ensure(instance : Instance) : Instance
        @store.save(instance)
        if container_exists?(instance.uuid)
          existing = inspect(instance.uuid)
          if needs_recreate?(existing, instance)
            logs.info { "recreating container #{instance.uuid} (configuration changed)" }
            recreate(instance)
          else
            sync_limits(instance)
          end
        else
          create(instance)
        end
        instance
      end

      def create(instance : Instance) : Instance
        @store.save(instance)
        @docker.ensure_network(@config.docker_network)
        ensure_image(instance.image)
        if container_exists?(instance.uuid)
          @docker.remove_container(instance.uuid, force: true, volumes: false)
        end
        body = container_config(instance)
        result = @docker.create_container(instance.uuid, body)
        logs.info { "created container #{instance.uuid} (#{result["Id"]?.try(&.as_s)})" }
        instance
      end

      def recreate(instance : Instance) : Instance
        stop(instance, ignore_errors: true)
        @docker.remove_container(instance.uuid, force: true, volumes: false)
        create(instance)
      end

      def start(instance : Instance) : Nil
        check_disk!(instance)
        ensure(instance)
        @docker.start_container(instance.uuid)
        mark_starting(instance)
        spawn { sample_instance(instance) }
        logs.info { "started container #{instance.uuid}" }
        nil
      end

      def stop(instance : Instance, ignore_errors : Bool = false) : Nil
        startup_complete(instance.uuid)
        graceful = send_stop(instance)
        if graceful
          wait_for_exit(instance, @config.stop_timeout)
          @docker.stop_container(instance.uuid, 10)
        else
          @docker.stop_container(instance.uuid, 30)
        end
        logs.info { "stopped container #{instance.uuid}" }
        nil
      rescue error : DockerError
        raise error unless ignore_errors
      end

      def restart(instance : Instance) : Nil
        stop(instance, ignore_errors: true)
        start(instance)
        logs.info { "restarted container #{instance.uuid}" }
        nil
      end

      private def send_stop(instance : Instance) : Bool
        return false unless running?(instance)
        command = instance.stop_command
        return false if command.empty?
        begin
          if command.starts_with?('^')
            signal = signal_for(command)
            return false unless signal
            @docker.kill_container(instance.uuid, signal)
          else
            send_command(instance, command)
          end
          true
        rescue error
          logs.debug { "failed to send stop command: #{error.message}" }
          false
        end
      end

      private def wait_for_exit(instance : Instance, timeout : Int32) : Nil
        deadline = Time.instant + timeout.seconds
        while Time.instant < deadline
          return unless running?(instance)
          sleep 250.milliseconds
        end
        nil
      end

      private def signal_for(command : String) : String?
        case command
        when "^C"  then "SIGINT"
        when "^\\" then "SIGQUIT"
        else            nil
        end
      end

      def kill(instance : Instance) : Nil
        startup_complete(instance.uuid)
        @docker.kill_container(instance.uuid, "SIGKILL")
        logs.info { "killed container #{instance.uuid}" }
        nil
      rescue error : DockerError
        raise error if error.docker_code == 404
      end

      def delete(uuid : String, wipe : Bool = false) : Nil
        @docker.remove_container(uuid, force: true, volumes: false)
        nil
      rescue error : DockerError
        raise error if error.docker_code == 404
      ensure
        @store.delete(uuid)
        startup_complete(uuid)
        @stats_mutex.synchronize do
          @stats_cache.delete(uuid)
          @disk_cache.delete(uuid)
        end
        if wipe
          FileUtils.rm_rf(@config.volume_path(uuid))
        end
      end

      def status(instance : Instance?) : Hash(String, String)
        return {"status" => "not_created", "startedAt" => "", "containerId" => ""} if instance.nil?
        data = inspect(instance.uuid)
        state = data["State"]?
        if state.nil?
          return {"status" => "not_created", "startedAt" => "", "containerId" => ""}
        end
        raw_status = state["Status"]?.try(&.as_s) || "unknown"
        started = state["StartedAt"]?.try(&.as_s) || ""
        started_at = Oxlify::Util.parse_docker_time(started)
        mapped = map_status(raw_status)
        mapped = "starting" if mapped == "running" && starting?(instance.uuid)
        {
          "status"      => mapped,
          "startedAt"   => started_at ? Oxlify::Util.iso(started_at) : "",
          "containerId" => data["Id"]?.try(&.as_s) || instance.uuid,
        }
      rescue DockerError
        {"status" => "not_created", "startedAt" => "", "containerId" => ""}
      end

      def status_string(instance : Instance?) : String
        status(instance)["status"]
      end

      def running?(instance : Instance) : Bool
        data = inspect(instance.uuid)
        data["State"]?.try(&.["Status"]?).try(&.as_s) == "running"
      rescue DockerError
        false
      end

      def stats(instance : Instance) : Hash(String, Float64)
        result = {
          "cpu"          => 0.0,
          "memory"       => 0.0,
          "memory_limit" => instance.memory_bytes.to_f64,
          "disk"         => disk_usage(instance),
          "network_rx"   => 0.0,
          "network_tx"   => 0.0,
        }
        if cached = @stats_mutex.synchronize { @stats_cache[instance.uuid]? }
          cached.each { |key, value| result[key] = value }
        end
        result
      end

      private def disk_usage(instance : Instance) : Float64
        if cached = @stats_mutex.synchronize { @disk_cache[instance.uuid]? }
          return cached[0].to_f64
        end
        0.0
      end

      private def parse_stats(instance : Instance, data : JSON::Any) : Hash(String, Float64)
        result = {
          "cpu"          => 0.0,
          "memory"       => 0.0,
          "memory_limit" => instance.memory_bytes.to_f64,
          "network_rx"   => 0.0,
          "network_tx"   => 0.0,
        }

        cpu_stats = data["cpu_stats"]?
        precpu_stats = data["precpu_stats"]?
        if cpu_stats && precpu_stats
          total = cpu_stats["cpu_usage"]?.try(&.["total_usage"]?).try(&.as_i64) || 0_i64
          pre_total = precpu_stats["cpu_usage"]?.try(&.["total_usage"]?).try(&.as_i64) || 0_i64
          system = cpu_stats["system_cpu_usage"]?.try(&.as_i64) || 0_i64
          pre_system = precpu_stats["system_cpu_usage"]?.try(&.as_i64) || 0_i64
          online = cpu_stats["online_cpus"]?.try(&.as_i) || Host.cpus(@docker)
          cpu_delta = (total - pre_total).to_f64
          system_delta = (system - pre_system).to_f64
          if system_delta > 0 && cpu_delta > 0
            result["cpu"] = ((cpu_delta / system_delta) * online.to_f64 * 100.0).round(2)
          end
        end

        if memory = data["memory_stats"]?
          usage = memory["usage"]?.try(&.as_i64) || 0_i64
          cache = memory["stats"]?.try(&.["cache"]?).try(&.as_i64) || 0_i64
          adjusted = usage - cache
          adjusted = usage if adjusted < 0
          result["memory"] = adjusted.to_f64
          result["memory_limit"] = (memory["limit"]?.try(&.as_i64) || instance.memory_bytes).to_f64
        end

        if networks = data["networks"]?
          rx = 0_i64
          tx = 0_i64
          networks.as_h.each_value do |entry|
            rx += entry["rx_bytes"]?.try(&.as_i64) || 0_i64
            tx += entry["tx_bytes"]?.try(&.as_i64) || 0_i64
          end
          result["network_rx"] = rx.to_f64
          result["network_tx"] = tx.to_f64
        end

        result
      end

      def apply_limits(instance : Instance, memory : Int64, cpu : Int32, disk : Int64) : Instance
        instance.memory = memory
        instance.cpu = cpu
        instance.disk = disk
        @store.save(instance)
        sync_limits(instance)
        instance
      end

      def sync_limits(instance : Instance) : Nil
        return unless container_exists?(instance.uuid)
        swap = instance.swap < 0 ? -1_i64 : instance.memory_bytes + instance.swap_bytes
        body = {
          "Memory"     => instance.memory_bytes,
          "MemorySwap" => swap,
          "NanoCpus"   => instance.nano_cpus,
          "BlkioWeight" => instance.io,
        }.to_json
        @docker.update_container(instance.uuid, body)
        nil
      rescue DockerError
        nil
      end

      def exec(instance : Instance, command : String) : String
        raise Conflict.new("server is not running") unless running?(instance)
        created = @docker.create_exec(instance.uuid, ["/bin/sh", "-lc", command], tty: false)
        exec_id = created["Id"]?.try(&.as_s)
        raise Internal.new("failed to create exec instance") unless exec_id
        response = @docker.start_exec(exec_id, tty: false)
        output = IO::Memory.new
        header = Bytes.new(8)
        begin
          loop do
            read = response.body_io.read(header)
            break if read < 8
            size = (header[4].to_u32 << 24) | (header[5].to_u32 << 16) | (header[6].to_u32 << 8) | header[7].to_u32
            break if size == 0
            payload = Bytes.new(size)
            response.body_io.read_fully(payload)
            output.write(payload)
          end
        rescue IO::Error
        ensure
          response.close
        end
        output.to_s
      end

      def send_command(instance : Instance, command : String) : Nil
        response = attach(instance)
        begin
          response.write_raw(command + "\n")
        ensure
          response.close
        end
        nil
      end

      def attach(instance : Instance, logs : Bool = false) : Docker::Response
        @docker.attach(instance.uuid, stream: true, stdin: true, stdout: true, stderr: true, logs: logs)
      end

      def console_logs(instance : Instance, tail : String = "100") : Docker::Response
        @docker.logs(instance.uuid, tail: tail, follow: false)
      end

      def container_exists?(uuid : String) : Bool
        @docker.container_exists?(uuid)
      end

      def inspect(uuid : String) : JSON::Any
        @docker.inspect_container(uuid)
      end

      def ensure_image(image : String) : Nil
        return if image.empty?
        @pull_mutex.synchronize do
          return if @pulled.includes?(image)
          unless @docker.image_exists?(image)
            logs.info { "pulling image #{image}" }
            @docker.pull_image(image) do |line|
              message = extract_pull_message(line)
              logs.debug { "pull #{image}: #{message}" } if message
            end
          end
          @pulled << image
        end
        nil
      end

      def check_disk!(instance : Instance) : Nil
        return unless instance.disk_limited?
        used = Host.usage(@config.volume_path(instance.uuid))
        limit = instance.disk_bytes
        if used > limit
          raise DiskLimitError.new(used // (1024 * 1024), instance.disk)
        end
        nil
      end

      private def extract_pull_message(line : String) : String?
        parsed = JSON.parse(line)
        parsed["status"]?.try(&.as_s) || parsed["error"]?.try(&.as_s)
      rescue
        nil
      end

      private def needs_recreate?(existing : JSON::Any, instance : Instance) : Bool
        config = existing["Config"]?
        return true if config.nil?
        current_image = config["Image"]?.try(&.as_s)
        return true if current_image != instance.image
        host_config = existing["HostConfig"]?
        if host_config
          memory = host_config["Memory"]?.try(&.as_i64) || 0_i64
          return true if memory != instance.memory_bytes
          nano = host_config["NanoCpus"]?.try(&.as_i64) || 0_i64
          return true if nano != instance.nano_cpus
        end
        entrypoint = config["Entrypoint"]?
        return true if entrypoint.nil?
        return true if string_list(config["Cmd"]?) != [instance.render_startup]
        current_env = string_pairs(config["Env"]?)
        instance.env_map.each do |name, value|
          return true if current_env[name]? != value
        end
        false
      rescue
        true
      end

      private def string_list(value : JSON::Any?) : Array(String)
        array = value.try(&.as_a?)
        return [] of String if array.nil?
        array.compact_map(&.as_s?)
      end

      private def string_pairs(value : JSON::Any?) : Hash(String, String)
        result = {} of String => String
        array = value.try(&.as_a?)
        return result if array.nil?
        array.each do |entry|
          next unless pair = entry.as_s?
          name, _, val = pair.partition('=')
          result[name] = val unless name.empty?
        end
        result
      end

      private def map_status(raw : String) : String
        case raw
        when "running"                  then "running"
        when "restarting", "paused"     then "starting"
        else                                 "offline"
        end
      end

      class StartupPattern
        @regex : Regex?

        def initialize(@pattern : String)
          @regex = begin
            Regex.new(@pattern)
          rescue
            nil
          end
        end

        def matches?(text : String) : Bool
          return false if @pattern.empty?
          if regex = @regex
            regex.matches?(text)
          else
            text.includes?(@pattern)
          end
        end
      end

      private def container_config(instance : Instance) : String
        exposed = {} of String => JSON::Any
        bindings = {} of String => JSON::Any
        instance.ports.each do |port|
          key = "#{port.container}/tcp"
          exposed[key] = JSON::Any.new({} of String => JSON::Any)
          bindings[key] = JSON::Any.new([
            JSON::Any.new({
              "HostIp"   => JSON::Any.new("0.0.0.0"),
              "HostPort" => JSON::Any.new(port.host.to_s),
            } of String => JSON::Any),
          ])
        end

        swap = instance.swap < 0 ? -1_i64 : instance.memory_bytes + instance.swap_bytes
        binds = ["#{@config.volume_path(instance.uuid)}:/home/container:rw"]

        host_config = {
          "Memory"        => JSON::Any.new(instance.memory_bytes),
          "MemorySwap"    => JSON::Any.new(swap),
          "NanoCpus"      => JSON::Any.new(instance.nano_cpus),
          "BlkioWeight"   => JSON::Any.new(instance.io.to_i64),
          "Binds"         => JSON::Any.new(binds.map { |b| JSON::Any.new(b) }),
          "PortBindings"  => JSON::Any.new(bindings),
          "RestartPolicy" => JSON::Any.new({"Name" => JSON::Any.new("no")} of String => JSON::Any),
          "NetworkMode"   => JSON::Any.new(@config.docker_network_mode),
          "OomKillDisable" => JSON::Any.new(false),
          "PidsLimit"     => JSON::Any.new(512_i64),
          "Tmpfs"         => JSON::Any.new({"/tmp" => JSON::Any.new("rw,noexec,nosuid,size=100m")} of String => JSON::Any),
          "SecurityOpt"   => JSON::Any.new([JSON::Any.new("no-new-privileges")]),
          "LogConfig"     => JSON::Any.new({
            "Type"   => JSON::Any.new("json-file"),
            "Config" => JSON::Any.new({
              "max-size" => JSON::Any.new("5m"),
              "max-file" => JSON::Any.new("3"),
            } of String => JSON::Any),
          } of String => JSON::Any),
        } of String => JSON::Any

        config = {
          "Hostname"     => JSON::Any.new(instance.uuid),
          "AttachStdin"  => JSON::Any.new(true),
          "AttachStdout" => JSON::Any.new(true),
          "AttachStderr" => JSON::Any.new(true),
          "Tty"          => JSON::Any.new(true),
          "OpenStdin"    => JSON::Any.new(true),
          "StdinOnce"    => JSON::Any.new(false),
          "Env"          => JSON::Any.new(instance.env.map { |e| JSON::Any.new(e) }),
          "Cmd"          => JSON::Any.new([JSON::Any.new(instance.render_startup)]),
          "Entrypoint"   => JSON::Any.new([JSON::Any.new("/bin/sh"), JSON::Any.new("-lc")]),
          "Image"        => JSON::Any.new(instance.image),
          "WorkingDir"   => JSON::Any.new("/home/container"),
          "ExposedPorts" => JSON::Any.new(exposed),
          "HostConfig"   => JSON::Any.new(host_config),
          "Labels"       => JSON::Any.new({"oxlify.server" => JSON::Any.new(instance.uuid)} of String => JSON::Any),
        } of String => JSON::Any

        config.to_json
      end
    end
  end
end
