require "base64"
require "process"

module Oxlify
  module Sftp
    class Manager
      @process : Process?

      def initialize(@config : Config, @store : InstanceStore)
        @dir = File.join(@config.data_dir, "sftp")
        @users_path = File.join(@dir, "users.db")
        @host_key = File.join(@dir, "ssh_host_key")
        @mutex = Mutex.new
      end

      def logs : ::Log
        Oxlify::Log.for("sftp")
      end

      def start : Nil
        return unless @config.sftp_enabled
        Dir.mkdir_p(@dir)
        sync
        launch
        nil
      end

      def sync : Nil
        return unless @config.sftp_enabled
        lines = @store.all.reject(&.sftp_password.empty?).map do |instance|
          "#{encode(instance.uuid)} #{encode(instance.sftp_password)} #{encode(@config.volume_path(instance.uuid))}"
        end
        @mutex.synchronize do
          Dir.mkdir_p(@dir)
          tmp = "#{@users_path}.tmp"
          File.write(tmp, lines.empty? ? "" : lines.join("\n") + "\n")
          File.chmod(tmp, 0o600)
          File.rename(tmp, @users_path)
        end
        nil
      rescue error
        logs.warn { "failed to sync sftp users: #{error.message}" }
        nil
      end

      def set_password(uuid : String, password : String) : Nil
        instance = @store.load(uuid)
        return unless instance
        instance.sftp_password = password
        @store.save(instance)
        sync
        nil
      end

      def stop : Nil
        @process.try(&.terminate)
        @process = nil
        nil
      end

      private def encode(value : String) : String
        Base64.strict_encode(value)
      end

      private def launch : Nil
        return if @process
        helper = @config.sftp_helper
        args = [
          "--host", @config.sftp_host,
          "--port", @config.sftp_port.to_s,
          "--users", @users_path,
          "--host-key", @host_key,
        ]
        @process = Process.new(helper, args, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
        logs.info { "started sftp helper on #{@config.sftp_host}:#{@config.sftp_port}" }
        nil
      rescue error
        missing = error.is_a?(File::NotFoundError) || (error.message || "").includes?("No such file")
        if missing
          logs.error { "missing dependency: sftp helper #{@config.sftp_helper} was not found - build it with 'make sftp' (requires libssh-dev) or disable sftp in the configuration" }
        else
          logs.warn { "failed to start sftp helper: #{error.message}" }
        end
        nil
      end
    end
  end
end
