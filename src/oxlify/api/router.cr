require "http"
require "json"

module Oxlify
  module Api
    class Router
      include HTTP::Handler

      def initialize(@context : Context)
        @ws_handler = HTTP::WebSocketHandler.new do |ws, ctx|
          handle_ws(ws, ctx)
        end
      end

      def logs : ::Log
        Oxlify::Log.for("api")
      end

      def call(context : HTTP::Server::Context) : Nil
        context.response.headers["X-Daemon-Software"] = "oxlify"
        path = context.request.path
        if path == "/ws"
          @ws_handler.call(context)
          return
        end
        begin
          if path == "/health" || path == "/"
            return health(context)
          end
          authenticate!(context.request)
          route(context)
        rescue error : Error
          respond_error(context, error)
        rescue error
          logs.error(exception: error) { "unhandled error on #{context.request.method} #{path}" }
          respond_error(context, Internal.new(error.message || "internal server error"))
        end
        nil
      end

      private def health(context)
        respond_json(context, 200, {"status" => "ok", "version" => Oxlify::VERSION}.to_json)
      end

      private def authenticate!(request : HTTP::Request) : Nil
        token = request.headers["x-daemon-token"]?
        raise Unauthorized.new("missing daemon token") if token.nil? || token.empty?
        raise Unauthorized.new("invalid daemon token") unless token == @context.config.token
      end

      private def route(context : HTTP::Server::Context) : Nil
        request = context.request
        segments = request.path.split('/').reject(&.empty?)
        method = request.method

        case
        when segments == ["api", "info"]
          info(context)
        when segments.size >= 2 && segments[0] == "api" && segments[1] == "servers"
          servers(context, segments[2..], method)
        else
          raise NotFound.new("unknown endpoint #{request.path}")
        end
        nil
      end

      private def info(context)
        docker = begin
          @context.docker.version
        rescue
          JSON::Any.new(nil)
        end
        payload = {
          "version"      => Oxlify::VERSION,
          "total_memory" => Host.total_memory(@context.docker),
          "cpus"         => Host.cpus(@context.docker),
          "total_disk"   => Host.total_disk(@context.config.data_dir),
          "docker"       => docker,
        }.to_json
        respond_json(context, 200, payload)
      end

      private def servers(context, rest : Array(String), method : String) : Nil
        if rest.empty?
          return create_server(context) if method == "POST"
          return list_servers(context) if method == "GET"
          raise NotFound.new("unknown endpoint")
        end

        uuid = rest[0]
        tail = rest[1..]

        if tail.empty?
          return delete_server(context, uuid) if method == "DELETE"
          raise NotFound.new("unknown endpoint")
        end

        case tail[0]
        when "install"
          install(context, uuid)
        when "start"
          power(context, uuid, "start")
        when "restart"
          power(context, uuid, "restart")
        when "stop"
          power(context, uuid, "stop")
        when "kill"
          power(context, uuid, "kill")
        when "status"
          status(context, uuid)
        when "stats"
          stats(context, uuid)
        when "limits"
          limits(context, uuid)
        when "exec"
          exec(context, uuid)
        when "backup"
          backup(context, uuid)
        when "restore"
          restore(context, uuid)
        when "files"
          files(context, uuid, tail[1..], method)
        when "sftp"
          sftp(context, uuid, tail[1..])
        else
          raise NotFound.new("unknown endpoint")
        end
        nil
      end

      private def list_servers(context)
        entries = @context.store.all.map do |instance|
          {
            "uuid"   => instance.uuid,
            "name"   => instance.name,
            "status" => @context.manager.status_string(instance),
          }
        end
        respond_json(context, 200, {"servers" => entries}.to_json)
      end

      private def create_server(context)
        body = body_json(context)
        instance = build_instance(body)
        @context.manager.ensure(instance)
        @context.sftp.sync
        respond_json(context, 200, {"status" => "ok", "uuid" => instance.uuid}.to_json)
      end

      private def delete_server(context, uuid)
        wipe = Util.parse_bool(query(context, "wipe"))
        @context.manager.delete(uuid, wipe)
        @context.sftp.sync
        respond_json(context, 200, %({"status":"ok"}))
      end

      private def power(context, uuid, action : String)
        instance = @context.store.load!(uuid)
        case action
        when "start"   then @context.manager.start(instance)
        when "restart" then @context.manager.restart(instance)
        when "stop"    then @context.manager.stop(instance)
        when "kill"    then @context.manager.kill(instance)
        end
        respond_json(context, 200, {"status" => "ok"}.to_json)
      end

      private def status(context, uuid)
        instance = @context.store.load(uuid)
        respond_json(context, 200, @context.manager.status(instance).to_json)
      end

      private def stats(context, uuid)
        instance = @context.store.load(uuid)
        if instance.nil?
          respond_json(context, 200, {"status" => "not_created", "startedAt" => "", "containerId" => ""}.to_json)
          return
        end
        apply_stats_limits(instance, context)
        payload = {} of String => JSON::Any
        @context.manager.stats(instance).each { |key, value| payload[key] = JSON::Any.new(value) }
        @context.manager.status(instance).each { |key, value| payload[key] = JSON::Any.new(value) }
        respond_json(context, 200, payload.to_json)
      end

      private def apply_stats_limits(instance : Instance, context)
        memory = query(context, "memory")
        cpu = query(context, "cpu")
        disk = query(context, "disk")
        changed = false
        if value = memory.try(&.to_i64?)
          if value != instance.memory
            instance.memory = value
            changed = true
          end
        end
        if value = cpu.try(&.to_i?)
          if value != instance.cpu
            instance.cpu = value
            changed = true
          end
        end
        if value = disk.try(&.to_i64?)
          if value != instance.disk
            instance.disk = value
            changed = true
          end
        end
        if changed
          @context.store.save(instance)
          @context.manager.sync_limits(instance)
        end
      end

      private def limits(context, uuid)
        instance = @context.store.load!(uuid)
        body = body_json(context)
        memory = body["memory"]?.try(&.as_i64) || instance.memory
        cpu = body["cpu"]?.try(&.as_i) || instance.cpu
        disk = body["disk"]?.try(&.as_i64) || instance.disk
        @context.manager.apply_limits(instance, memory, cpu, disk)
        respond_json(context, 200, %({"status":"ok"}))
      end

      private def exec(context, uuid)
        instance = @context.store.load!(uuid)
        body = body_json(context)
        command = body["command"]?.try(&.as_s) || ""
        raise BadRequest.new("command is required") if command.empty?
        output = @context.manager.exec(instance, command)
        respond_json(context, 200, {"output" => output}.to_json)
      end

      private def install(context, uuid)
        instance = @context.store.load!(uuid)
        body = body_json(context)
        spec_json = body["install"]?
        raise BadRequest.new("install specification is required") unless spec_json
        spec = Servers::InstallSpec.from_json(spec_json.to_json)
        env = body["env"]?.try(&.as_a.map(&.as_s)) || instance.env
        @context.manager.ensure_image(instance.image)
        output = @context.installer.run(instance, spec, env) do |chunk|
          @context.hub.notify_console(instance.uuid, chunk)
        end
        respond_json(context, 200, {"success" => true, "output" => output}.to_json)
      end

      private def backup(context, uuid)
        instance = @context.store.load!(uuid)
        ignored = (query(context, "ignored") || "").split(',').map(&.strip).reject(&.empty?)
        service = @context.files(uuid)
        response = context.response
        response.status_code = 200
        response.content_type = "application/zip"
        response.headers["Content-Disposition"] = %(attachment; filename="#{instance.uuid}.zip")
        service.stream_backup(response, ignored)
      end

      private def restore(context, uuid)
        @context.store.load!(uuid)
        service = @context.files(uuid)
        Dir.mkdir_p(@context.config.tmp_dir)
        tmp = File.join(@context.config.tmp_dir, "restore-upload-#{Util.random_hex(6)}.zip")
        begin
          File.open(tmp, "wb") do |file|
            if body = context.request.body
              IO.copy(body, file)
            end
          end
          service.restore(tmp)
        ensure
          File.delete?(tmp)
        end
        respond_json(context, 200, %({"success":true}))
      end

      private def files(context, uuid, tail : Array(String), method : String) : Nil
        service = @context.files(uuid)
        if tail.empty?
          return file_list(context, service) if method == "GET"
          raise NotFound.new("unknown endpoint")
        end
        case tail[0]
        when "read"
          file_read(context, service)
        when "download"
          file_download(context, service, uuid)
        when "write"
          file_write(context, service)
        when "mkdir"
          file_mkdir(context, service)
        when "delete"
          file_delete(context, service)
        when "upload"
          file_upload(context, service)
        when "rename"
          file_rename(context, service)
        when "move"
          file_move(context, service)
        when "copy"
          file_copy(context, service)
        when "chmod"
          file_chmod(context, service)
        when "compress"
          file_compress(context, service)
        when "extract"
          file_extract(context, service)
        else
          raise NotFound.new("unknown file endpoint")
        end
        nil
      end

      private def file_list(context, service)
        path = query(context, "path") || "/"
        entries = service.list(path)
        respond_json(context, 200, {"files" => entries}.to_json)
      end

      private def file_read(context, service)
        path = query(context, "path") || ""
        raise BadRequest.new("path is required") if path.empty?
        bytes = service.read(path)
        response = context.response
        response.status_code = 200
        response.content_type = "application/octet-stream"
        response.write(bytes)
      end

      private def file_download(context, service, uuid)
        path = query(context, "path") || "/"
        headers = service.download_headers(path)
        response = context.response
        response.status_code = 200
        response.content_type = headers[:content_type]
        response.headers["Content-Disposition"] = headers[:disposition]
        service.write_download(response, path)
      end

      private def file_write(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        content = body["content"]?.try(&.as_s) || ""
        encoding = body["encoding"]?.try(&.as_s)
        raise BadRequest.new("path is required") if path.empty?
        service.write(path, content, encoding)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_mkdir(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        raise BadRequest.new("path is required") if path.empty?
        service.mkdir(path)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_delete(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        raise BadRequest.new("path is required") if path.empty?
        service.delete(path)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_upload(context, service)
        path = query(context, "path") || ""
        raise BadRequest.new("path is required") if path.empty?
        if body = context.request.body
          service.upload(path, body)
        end
        respond_json(context, 200, %({"success":true}))
      end

      private def file_rename(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        new_name = body["newName"]?.try(&.as_s) || ""
        service.rename(path, new_name)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_move(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        to_dir = body["toDir"]?.try(&.as_s) || "/"
        service.move(path, to_dir)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_copy(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        new_name = body["newName"]?.try(&.as_s) || ""
        service.copy(path, new_name)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_chmod(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        mode = if raw = body["mode"]?
                 raw.as_s? || raw.raw.to_s
               else
                 ""
               end
        raise BadRequest.new("path is required") if path.empty?
        service.chmod(path, mode)
        respond_json(context, 200, %({"success":true}))
      end

      private def file_compress(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        name = body["name"]?.try(&.as_s)
        raise BadRequest.new("path is required") if path.empty?
        result = service.compress(path, name)
        respond_json(context, 200, {"success" => true, "path" => result}.to_json)
      end

      private def file_extract(context, service)
        body = body_json(context)
        path = body["path"]?.try(&.as_s) || ""
        raise BadRequest.new("path is required") if path.empty?
        service.extract(path)
        respond_json(context, 200, %({"success":true}))
      end

      private def sftp(context, uuid, tail : Array(String)) : Nil
        raise NotFound.new("unknown endpoint") unless tail == ["password"]
        body = body_json(context)
        password = body["password"]?.try(&.as_s) || ""
        @context.sftp.set_password(uuid, password)
        respond_json(context, 200, %({"status":"ok"}))
        nil
      end

      private def build_instance(body : JSON::Any) : Instance
        uuid = body["uuid"]?.try(&.as_s)
        raise BadRequest.new("uuid is required") if uuid.nil? || uuid.empty?
        instance = @context.store.load(uuid) || Instance.new(uuid)
        instance.name = body["name"]?.try(&.as_s) || instance.name
        instance.image = body["image"]?.try(&.as_s) || instance.image
        if env = body["env"]?
          instance.env = env.as_a.map(&.as_s)
        end
        instance.memory = body["memory"]?.try(&.as_i64) || instance.memory
        instance.swap = body["swap"]?.try(&.as_i64) || instance.swap
        instance.cpu = body["cpu"]?.try(&.as_i) || instance.cpu
        instance.io = body["io"]?.try(&.as_i) || instance.io
        instance.disk = body["disk"]?.try(&.as_i64) || instance.disk
        instance.startup = body["startup"]?.try(&.as_s) || instance.startup
        instance.stop_command = body["stopCommand"]?.try(&.as_s) || instance.stop_command
        instance.startup_done = body["startupDone"]?.try(&.as_s) || instance.startup_done
        instance.sftp_password = body["sftpPassword"]?.try(&.as_s) || instance.sftp_password
        if ports = body["ports"]?
          instance.ports = ports.as_a.map do |port|
            Port.new(port["container"].as_i, port["host"].as_i)
          end
        end
        raise BadRequest.new("image is required") if instance.image.empty?
        instance
      end

      private def body_json(context) : JSON::Any
        raw = context.request.body.try(&.gets_to_end) || ""
        raise BadRequest.new("request body is required") if raw.empty?
        JSON.parse(raw)
      rescue JSON::ParseException
        raise BadRequest.new("invalid JSON body")
      end

      private def query(context, name : String) : String?
        context.request.query_params[name]?
      end

      private def respond_json(context, status : Int32, payload : String) : Nil
        response = context.response
        response.status_code = status
        response.content_type = "application/json"
        response.print(payload)
        nil
      end

      private def respond_error(context, error : Error) : Nil
        payload = JSON.build do |json|
          json.object do
            json.field "error", error.message || "error"
            if code = error.code
              json.field "code", code
            end
            if error.is_a?(DiskLimitError)
              json.field "used_mb", error.used_mb
              json.field "limit_mb", error.limit_mb
            end
          end
        end
        response = context.response
        response.status_code = error.status
        response.content_type = "application/json"
        response.print(payload)
        nil
      rescue
        nil
      end

      private def handle_ws(ws : HTTP::WebSocket, context : HTTP::Server::Context) : Nil
        upgrade = context.request.headers["Upgrade"]?.try(&.downcase)
        unless upgrade == "websocket"
          context.response.status_code = 400
          context.response.content_type = "application/json"
          context.response.print(%({"error":"expected a websocket upgrade request"}))
          return
        end
        params = context.request.query_params
        token = params["token"]?
        uuid = params["server"]?
        if token.nil? || uuid.nil? || token != @context.config.token
          ws.close(1008, "unauthorized")
          return
        end
        unless @context.store.exists?(uuid)
          ws.send(Oxlify::Util.error_message("server is not configured"))
          ws.close
          return
        end
        hub = @context.hub
        hub.subscribe(uuid, ws)
        ws.on_message do |message|
          handle_ws_message(uuid, message, ws)
        end
        ws.on_close do |_code, _message|
          hub.unsubscribe(uuid, ws)
        end
        nil
      end

      private def handle_ws_message(uuid : String, message : String, ws : HTTP::WebSocket) : Nil
        data = JSON.parse(message)
        action = data["action"]?.try(&.as_s)
        case action
        when "command"
          command = data["command"]?.try(&.as_s) || ""
          @context.hub.command(uuid, command)
        when "start", "stop", "restart", "kill"
          action_name = action.not_nil!
          spawn do
            begin
              perform_power(uuid, action_name)
            rescue error : Error
              ws.send(Oxlify::Util.error_message(error.message || "power action failed"))
            rescue error
              ws.send(Oxlify::Util.error_message(error.message || "power action failed"))
            end
          end
        when "status"
          instance = @context.store.load(uuid)
          ws.send(Oxlify::Util.status_message(@context.manager.status_string(instance)))
        end
        nil
      rescue
        nil
      end

      private def perform_power(uuid : String, action : String) : Nil
        instance = @context.store.load!(uuid)
        case action
        when "start"   then @context.manager.start(instance)
        when "restart" then @context.manager.restart(instance)
        when "stop"    then @context.manager.stop(instance)
        when "kill"    then @context.manager.kill(instance)
        end
        nil
      end
    end
  end
end
