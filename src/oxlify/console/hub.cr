require "http"

module Oxlify
  module Console
    class Hub
      def initialize(@manager : Servers::Manager, @store : InstanceStore)
        @sessions = {} of String => Session
        @mutex = Mutex.new
      end

      def subscribe(uuid : String, ws : HTTP::WebSocket) : Session
        session = @mutex.synchronize do
          @sessions[uuid]? || begin
            created = Session.new(uuid, @manager)
            @sessions[uuid] = created
            created
          end
        end
        session.start
        session.add(ws)
        session
      end

      def unsubscribe(uuid : String, ws : HTTP::WebSocket) : Nil
        session = @mutex.synchronize { @sessions[uuid]? }
        return unless session
        session.remove(ws)
        if session.empty?
          @mutex.synchronize do
            @sessions.delete(uuid) if @sessions[uuid]?.try(&.empty?)
          end
        end
        nil
      end

      def command(uuid : String, command : String) : Bool
        session = @mutex.synchronize { @sessions[uuid]? }
        return false unless session
        session.write(command)
      end

      def notify_status(uuid : String, status : String) : Nil
        @mutex.synchronize { @sessions[uuid]? }.try(&.broadcast_status(status))
        nil
      end

      def notify_console(uuid : String, data : String) : Nil
        @mutex.synchronize { @sessions[uuid]? }.try(&.broadcast_console(data))
        nil
      end

      def session_count : Int32
        @mutex.synchronize { @sessions.size }
      end
    end

    class Session
      getter uuid : String
      @response : Docker::Response?

      def initialize(@uuid : String, @manager : Servers::Manager)
        @clients = [] of HTTP::WebSocket
        @mutex = Mutex.new
        @generation = 0
        @status = ""
        @started = false
      end

      def start : Nil
        should_start = @mutex.synchronize do
          if @started
            false
          else
            @started = true
            true
          end
        end
        spawn { run } if should_start
        nil
      end

      def add(ws : HTTP::WebSocket) : Nil
        @mutex.synchronize { @clients << ws }
        send_history(ws)
        broadcast_status(@status) unless @status.empty?
        nil
      end

      def empty? : Bool
        @mutex.synchronize { @clients.empty? }
      end

      def remove(ws : HTTP::WebSocket) : Nil
        @mutex.synchronize { @clients.delete(ws) }
        nil
      end

      def write(command : String) : Bool
        response = @mutex.synchronize { @response }
        return false unless response
        begin
          response.write_raw(command.ends_with?("\n") ? command : command + "\n")
          true
        rescue
          false
        end
      end

      def broadcast_console(data : String) : Nil
        payload = Oxlify::Util.console_message(data)
        each_client { |ws| ws.send(payload) }
        nil
      end

      def broadcast_status(status : String) : Nil
        payload = Oxlify::Util.status_message(status)
        each_client { |ws| ws.send(payload) }
        nil
      end

      def broadcast_error(message : String) : Nil
        payload = Oxlify::Util.error_message(message)
        each_client { |ws| ws.send(payload) }
        nil
      end

      private def each_client(&block : HTTP::WebSocket ->)
        clients = @mutex.synchronize { @clients.dup }
        clients.each do |ws|
          begin
            block.call(ws)
          rescue
          end
        end
      end

      private def run : Nil
        loop do
          sleep 1.second
          stop = false
          begin
            stop = cycle
          rescue error
            Oxlify::Log.for("console").debug { "session #{@uuid} cycle error: #{error.message}" }
          end
          break if stop
        end
        nil
      ensure
        respawn = @mutex.synchronize do
          @started = false
          !@clients.empty?
        end
        start if respawn
      end

      private def cycle : Bool
        if @mutex.synchronize { @clients.empty? }
          close_attach
          return true
        end
        instance = @manager.store.load(@uuid)
        return false unless instance
        status = @manager.status_string(instance)
        if status != @status
          @status = status
          broadcast_status(status)
        end
        if status == "running" || status == "starting"
          ensure_attach(instance)
        else
          close_attach
        end
        false
      end

      private def ensure_attach(instance : Instance) : Nil
        return if @mutex.synchronize { !@response.nil? }
        response = @manager.attach(instance, logs: false)
        generation = @mutex.synchronize do
          @generation += 1
          @response = response
          @generation
        end
        spawn { read_loop(response, generation) }
        nil
      rescue error
        Oxlify::Log.for("console").debug { "attach #{@uuid} failed: #{error.message}" }
        @mutex.synchronize { @response = nil }
        nil
      end

      private def read_loop(response : Docker::Response, generation : Int32) : Nil
        buffer = Bytes.new(8192)
        loop do
          read = response.body_io.read(buffer)
          break if read == 0
          text = Oxlify::Util.utf8(buffer[0, read])
          next if text.empty?
          broadcast_console(text)
        end
        nil
      rescue
        nil
      ensure
        response.close
        @mutex.synchronize do
          @response = nil if @generation == generation
        end
      end

      private def close_attach : Nil
        response = @mutex.synchronize do
          current = @response
          @response = nil
          @generation += 1
          current
        end
        response.try(&.close)
        nil
      end

      private def send_history(ws : HTTP::WebSocket) : Nil
        instance = @manager.store.load(@uuid)
        return unless instance
        return unless @manager.running?(instance)
        response = @manager.console_logs(instance, "200")
        begin
          data = response.body_io.gets_to_end
          text = Oxlify::Util.utf8(data)
          ws.send(Oxlify::Util.console_message(text)) unless text.empty?
        rescue
        ensure
          response.close
        end
        nil
      rescue
        nil
      end
    end
  end
end
