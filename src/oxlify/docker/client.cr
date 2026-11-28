require "json"

module Oxlify
  module Docker
    class Client
      getter transport : Transport

      def initialize(socket_path : String)
        @transport = Transport.new(socket_path)
      end

      def ping : Bool
        response = @transport.get("/_ping", timeout: 5.seconds)
        response.status == 200
      end

      def info : JSON::Any
        @transport.get_json("/info")
      end

      def version : JSON::Any
        @transport.get_json("/version")
      end

      def ensure_network(name : String) : Nil
        return if name.empty? || name == "host" || name == "bridge" || name == "none"
        begin
          @transport.get_json("/networks/#{encode(name)}")
        rescue DockerError
          payload = {"Name" => name, "Driver" => "bridge", "CheckDuplicate" => true}
          @transport.post_json("/networks/create", payload)
        end
        nil
      end

      def networks : JSON::Any
        @transport.get_json("/networks")
      end

      def image_exists?(image : String) : Bool
        response = @transport.get("/images/#{encode_name(image)}/json", timeout: 15.seconds)
        return true if response.success?
        response.body
        response.close
        false
      rescue DockerError
        false
      end

      def pull_image(image : String, &on_line : String ->) : Nil
        repo, tag = split_image(image)
        path = "/images/create?fromImage=#{encode_name(repo)}"
        path += "&tag=#{tag}" if tag
        response : Response? = nil
        response = @transport.request("POST", path, read_timeout: nil)
        unless response.success?
          message = response.body
          response.close
          raise DockerError.new("failed to pull image #{image}: #{message}", 500)
        end
        reader = IO::Memory.new
        buffer = Bytes.new(4096)
        loop do
          count = response.body_io.read(buffer)
          break if count == 0
          reader.write(buffer[0, count])
          while (line = read_json_line(reader))
            on_line.call(line)
          end
        end
        remaining = reader.to_s
        on_line.call(remaining) unless remaining.empty?
        nil
      ensure
        response.try(&.close)
      end

      def create_container(name : String, body : String) : JSON::Any
        @transport.post_json("/containers/create?name=#{encode(name)}", body)
      end

      def update_container(id : String, body : String) : JSON::Any
        @transport.post_json("/containers/#{encode(id)}/update", body)
      end

      def inspect_container(id : String) : JSON::Any
        @transport.get_json("/containers/#{encode(id)}/json")
      end

      def container_exists?(id : String) : Bool
        inspect_container(id)
        true
      rescue DockerError
        false
      end

      def start_container(id : String) : Nil
        response = @transport.post("/containers/#{encode(id)}/start", nil, timeout: 60.seconds)
        body = response.body
        response.close
        if response.status == 304
          return
        end
        unless response.success?
          raise DockerError.new(parse_error(body), response.status)
        end
        nil
      end

      def stop_container(id : String, timeout_seconds : Int32 = 30) : Nil
        response = @transport.post("/containers/#{encode(id)}/stop?t=#{timeout_seconds}", nil, timeout: (timeout_seconds + 30).seconds)
        body = response.body
        response.close
        return if response.status == 304 || response.status == 404
        raise DockerError.new(parse_error(body), response.status) unless response.success?
      end

      def restart_container(id : String, timeout_seconds : Int32 = 30) : Nil
        response = @transport.post("/containers/#{encode(id)}/restart?t=#{timeout_seconds}", nil, timeout: (timeout_seconds + 30).seconds)
        body = response.body
        response.close
        raise DockerError.new(parse_error(body), response.status) unless response.success?
      end

      def kill_container(id : String, signal : String = "SIGKILL") : Nil
        response = @transport.post("/containers/#{encode(id)}/kill?signal=#{signal}", nil, timeout: 30.seconds)
        body = response.body
        response.close
        return if response.status == 409 || response.status == 404
        raise DockerError.new(parse_error(body), response.status) unless response.success?
      end

      def remove_container(id : String, force : Bool = true, volumes : Bool = true) : Nil
        response = @transport.delete("/containers/#{encode(id)}?force=#{force}&v=#{volumes}", timeout: 60.seconds)
        body = response.body
        response.close
        return if response.status == 404
        raise DockerError.new(parse_error(body), response.status) unless response.success?
      end

      def containers(all : Bool = true, filters : String? = nil) : JSON::Any
        path = "/containers/json?all=#{all}"
        path += "&filters=#{encode(filters)}" if filters
        @transport.get_json(path)
      end

      def attach(id : String, stream : Bool = true, stdin : Bool = true, stdout : Bool = true, stderr : Bool = true, logs : Bool = false) : Response
        path = "/containers/#{encode(id)}/attach?stream=#{stream}&stdin=#{stdin}&stdout=#{stdout}&stderr=#{stderr}&logs=#{logs}"
        headers = HTTP::Headers{
          "Connection" => "Upgrade",
          "Upgrade"    => "tcp",
        }
        @transport.request("POST", path, headers: headers, hijack: true)
      end

      def logs(id : String, tail : String = "all", follow : Bool = false, timestamps : Bool = false, since : Int64? = nil) : Response
        path = "/containers/#{encode(id)}/logs?stdout=1&stderr=1&tail=#{tail}&follow=#{follow}&timestamps=#{timestamps}"
        path += "&since=#{since}" if since
        @transport.request("GET", path, read_timeout: nil)
      end

      def stats(id : String) : JSON::Any
        @transport.get_json("/containers/#{encode(id)}/stats?stream=false&one-shot=false", timeout: 30.seconds)
      end

      def create_exec(id : String, cmd : Array(String), tty : Bool = false, env : Array(String) = [] of String) : JSON::Any
        payload = {
          "AttachStdin"  => false,
          "AttachStdout" => true,
          "AttachStderr" => true,
          "Tty"          => tty,
          "Cmd"          => cmd,
          "Env"          => env,
        }
        @transport.post_json("/containers/#{encode(id)}/exec", payload)
      end

      def start_exec(exec_id : String, tty : Bool = false) : Response
        payload = {"Detach" => false, "Tty" => tty}
        headers = HTTP::Headers{
          "Connection"    => "Upgrade",
          "Upgrade"       => "tcp",
          "Content-Type"  => "application/json",
        }
        @transport.request("POST", "/exec/#{encode(exec_id)}/start", headers: headers, body: payload.to_json, hijack: true)
      end

      def inspect_exec(exec_id : String) : JSON::Any
        @transport.get_json("/exec/#{encode(exec_id)}/json")
      end

      def wait(id : String, timeout : Time::Span? = nil) : JSON::Any
        response = @transport.request("POST", "/containers/#{encode(id)}/wait", read_timeout: timeout)
        @transport.handle(response)
      end

      def events(since : Int64? = nil) : Response
        path = "/events?filters=#{encode(%({"type":["container"]}))}"
        path += "&since=#{since}" if since
        @transport.request("GET", path, read_timeout: nil)
      end

      def split_image(image : String) : Tuple(String, String?)
        if index = image.rindex(':')
          prefix = image[0, index]
          if prefix.includes?('/')
            return {image, nil} if image.rindex('/').not_nil! > index
          end
          {prefix, image[(index + 1)..]}
        else
          {image, nil}
        end
      end

      def encode(value : String) : String
        String.build do |io|
          value.each_byte do |byte|
            char = byte.unsafe_chr
            if char.alphanumeric? || "-._~".includes?(char)
              io << char
            else
              io << '%' << byte.to_s(16).upcase.rjust(2, '0')
            end
          end
        end
      end

      def encode_name(value : String) : String
        String.build do |io|
          value.each_byte do |byte|
            char = byte.unsafe_chr
            if char.alphanumeric? || "-._:".includes?(char)
              io << char
            else
              io << '%' << byte.to_s(16).upcase.rjust(2, '0')
            end
          end
        end
      end

      private def parse_error(raw : String) : String
        return "docker error" if raw.empty?
        begin
          parsed = JSON.parse(raw)
          return parsed["message"].as_s if parsed["message"]?
        rescue
        end
        raw
      end

      private def read_json_line(io : IO::Memory) : String?
        data = io.to_s
        index = data.index('\n')
        return nil unless index
        line = data[0, index]
        remaining = data[(index + 1)..]
        io.clear
        io << remaining
        line
      end
    end
  end
end
