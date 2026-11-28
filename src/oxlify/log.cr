require "log"

module Oxlify
  module Log
    @@configured = false

    def self.setup(level : String = "info", file : String? = nil)
      return if @@configured
      @@configured = true
      severity = case level.downcase
                 when "debug" then ::Log::Severity::Debug
                 when "warn"  then ::Log::Severity::Warn
                 when "error" then ::Log::Severity::Error
                 else              ::Log::Severity::Info
                 end
      formatter = ::Log::Formatter.new do |entry, io|
        io << entry.timestamp.to_s("%Y-%m-%dT%H:%M:%S.%6N%z")
        io << " ["
        io << entry.severity.to_s.upcase
        io << "] "
        io << entry.source
        io << ": "
        io << entry.message
        if ex = entry.exception
          io << " ("
          io << ex.class.name
          io << ": "
          io << ex.message
          io << ")"
        end
      end
      backends = [] of ::Log::Backend
      stdout = ::Log::IOBackend.new(STDOUT)
      stdout.formatter = formatter
      backends << stdout
      if file
        begin
          Dir.mkdir_p(File.dirname(file))
          file_backend = ::Log::IOBackend.new(File.open(file, "a"))
          file_backend.formatter = formatter
          backends << file_backend
        rescue
        end
      end
      ::Log.setup do |c|
        backends.each do |backend|
          c.bind "*", severity, backend
        end
      end
    end

    def self.for(source : String) : ::Log
      ::Log.for(source)
    end
  end
end
