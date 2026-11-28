module Oxlify
  module Servers
    class Monitor
      def initialize(@config : Config, @manager : Manager, @hub : Console::Hub)
        @last_exit = {} of String => Int32
      end

      def logs : ::Log
        Oxlify::Log.for("monitor")
      end

      def start : Nil
        spawn do
          loop do
            sleep @config.disk_check_interval.seconds
            begin
              tick
            rescue error
              logs.debug { "monitor tick error: #{error.message}" }
            end
          end
        end
        nil
      end

      private def tick : Nil
        @manager.store.all.each do |instance|
          state = begin
            @manager.inspect(instance.uuid)["State"]?
          rescue
            next
          end
          next unless state
          raw = state["Status"]?.try(&.as_s) || "unknown"
          @last_exit.delete(instance.uuid) if raw == "running"
          next unless raw == "exited" || raw == "dead"
          code = state["ExitCode"]?.try(&.as_i) || 0
          oom = state["OOMKilled"]?.try(&.as_bool) || false
          next if @last_exit[instance.uuid]? == code
          @last_exit[instance.uuid] = code
          next if code == 0
          message = oom ? "container killed: out of memory" : "container exited with code #{code}"
          @hub.notify_console(instance.uuid, "\n[oxlify] #{message}\n")
          logs.info { "server #{instance.uuid} #{message}" }
        end
        nil
      end
    end
  end
end
