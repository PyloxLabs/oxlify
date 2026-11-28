require "json"

module Oxlify
  module Servers
    class InstallSpec
      include JSON::Serializable

      property script : String
      property container : String
      property entrypoint : String

      def initialize(@script : String = "", @container : String = "", @entrypoint : String = "ash")
      end
    end

    class Installer
      def initialize(@config : Config, @manager : Manager)
      end

      def logs : ::Log
        Oxlify::Log.for("installer")
      end

      def run(instance : Instance, spec : InstallSpec, env : Array(String), &on_output : String ->) : String
        image = spec.container.empty? ? instance.image : spec.container
        @manager.ensure_image(image)

        name = "oxlify-install-#{instance.uuid}-#{Oxlify::Util.random_hex(4)}"
        body = install_config(instance, spec, env, image)

        created = @manager.docker.create_container(name, body)
        id = created["Id"]?.try(&.as_s)
        raise Internal.new("failed to create install container") unless id

        logs.info { "starting install container #{name} (#{image})" }
        response = @manager.docker.attach(id, stream: true, stdin: false, stdout: true, stderr: true, logs: false)
        @manager.docker.start_container(id)

        output = IO::Memory.new
        begin
          demux(response.body_io, output, &on_output)
        rescue
        ensure
          response.close
        end

        status_code = 0
        begin
          result = @manager.docker.wait(id, 3600.seconds)
          status_code = result["StatusCode"]?.try(&.as_i) || 0
        rescue
        ensure
          begin
            @manager.docker.remove_container(id, force: true, volumes: false)
          rescue
          end
        end

        if status_code != 0
          raise Internal.new("installation failed with exit code #{status_code}")
        end
        output.to_s
      end

      private def demux(io : IO, output : IO::Memory, &on_output : String ->) : Nil
        header = Bytes.new(8)
        loop do
          read = io.read(header)
          break if read < 8
          size = (header[4].to_u32 << 24) | (header[5].to_u32 << 16) | (header[6].to_u32 << 8) | header[7].to_u32
          break if size == 0
          payload = Bytes.new(size)
          io.read_fully(payload)
          output.write(payload)
          text = Oxlify::Util.utf8(payload)
          on_output.call(text) unless text.empty?
        end
        nil
      end

      private def install_config(instance : Instance, spec : InstallSpec, env : Array(String), image : String) : String
        entrypoint = spec.entrypoint.empty? ? "ash" : spec.entrypoint
        binds = ["#{@config.volume_path(instance.uuid)}:/mnt/server:rw"]

        host_config = {
          "Binds"         => JSON::Any.new(binds.map { |bind| JSON::Any.new(bind) }),
          "NetworkMode"   => JSON::Any.new(@config.docker_network_mode),
          "RestartPolicy" => JSON::Any.new({"Name" => JSON::Any.new("no")} of String => JSON::Any),
          "Tmpfs"         => JSON::Any.new({"/tmp" => JSON::Any.new("rw,noexec,nosuid,size=200m")} of String => JSON::Any),
          "LogConfig"     => JSON::Any.new({
            "Type"   => JSON::Any.new("json-file"),
            "Config" => JSON::Any.new({
              "max-size" => JSON::Any.new("5m"),
              "max-file" => JSON::Any.new("3"),
            } of String => JSON::Any),
          } of String => JSON::Any),
        } of String => JSON::Any

        config = {
          "AttachStdin"  => JSON::Any.new(false),
          "AttachStdout" => JSON::Any.new(true),
          "AttachStderr" => JSON::Any.new(true),
          "Tty"          => JSON::Any.new(false),
          "Env"          => JSON::Any.new(env.map { |value| JSON::Any.new(value) }),
          "Cmd"          => JSON::Any.new([JSON::Any.new("-c"), JSON::Any.new(spec.script.delete('\r'))]),
          "Entrypoint"   => JSON::Any.new([JSON::Any.new(entrypoint)]),
          "Image"        => JSON::Any.new(image),
          "WorkingDir"   => JSON::Any.new("/mnt/server"),
          "HostConfig"   => JSON::Any.new(host_config),
          "Labels"       => JSON::Any.new({"oxlify.install" => JSON::Any.new(instance.uuid)} of String => JSON::Any),
        } of String => JSON::Any

        config.to_json
      end
    end
  end
end
