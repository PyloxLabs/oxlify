require "socket"
require "http"
require "json"

module Oxlify
  module Docker
    class SizedReader < IO
      def initialize(@io : IO, @remaining : Int64)
      end

      def read(slice : Bytes) : Int32
        return 0 if @remaining <= 0
        size = Math.min(slice.size.to_i64, @remaining).to_i
        return 0 if size <= 0
        read = @io.read(slice[0, size])
        @remaining -= read
        read
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("read only stream")
      end
    end

    class ChunkedReader < IO
      def initialize(@io : IO)
        @remaining = 0_i64
        @done = false
      end

      def read(slice : Bytes) : Int32
        return 0 if @done
        if @remaining == 0
          line = @io.gets("\r\n", chomp: true)
          if line.nil?
            @done = true
            return 0
          end
          size_field = line.split(';', 2)[0].strip
          size = size_field.to_i64?(16)
          if size.nil?
            @done = true
            return 0
          end
          if size == 0
            while (trailer = @io.gets("\r\n", chomp: true))
              break if trailer.empty?
            end
            @done = true
            return 0
          end
          @remaining = size
        end
        size = Math.min(slice.size.to_i64, @remaining).to_i
        return 0 if size <= 0
        read = @io.read(slice[0, size])
        if read == 0
          @done = true
          return 0
        end
        @remaining -= read
        if @remaining == 0
          @io.gets("\r\n", chomp: true)
        end
        read
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("read only stream")
      end
    end

    class Response
      getter status : Int32
      getter headers : HTTP::Headers
      getter body_io : IO
      getter socket : UNIXSocket
      getter hijacked : Bool

      def initialize(@status : Int32, @headers : HTTP::Headers, @body_io : IO, @socket : UNIXSocket, @hijacked : Bool)
      end

      def success? : Bool
        @status >= 200 && @status < 300
      end

      def body : String
        @body_io.gets_to_end
      end

      def json : JSON::Any
        JSON.parse(body)
      end

      def write_raw(data : Bytes) : Nil
        @socket.write(data)
        @socket.flush
        nil
      end

      def write_raw(data : String) : Nil
        write_raw(data.to_slice)
        nil
      end

      def close : Nil
        @socket.close rescue nil
        nil
      end
    end

    class Transport
      getter socket_path : String

      def initialize(@socket_path : String)
      end

      def request(
        method : String,
        path : String,
        headers : HTTP::Headers = HTTP::Headers.new,
        body : String? = nil,
        hijack : Bool = false,
        read_timeout : Time::Span? = nil
      ) : Response
        socket = UNIXSocket.new(@socket_path)
        if timeout = read_timeout
          socket.read_timeout = timeout
        end
        buffer = IO::Memory.new
        buffer << method << ' ' << path << " HTTP/1.1\r\n"
        buffer << "Host: docker\r\n"
        buffer << "User-Agent: oxlify/" << Oxlify::VERSION << "\r\n"
        buffer << "Connection: close\r\n" unless hijack
        headers.each do |name, values|
          values.each do |value|
            buffer << name << ": " << value << "\r\n"
          end
        end
        if content = body
          buffer << "Content-Type: application/json\r\n" unless headers.has_key?("Content-Type")
          buffer << "Content-Length: " << content.bytesize << "\r\n"
        end
        buffer << "\r\n"
        socket.write(buffer.to_slice)
        if content = body
          socket.write(content.to_slice)
        end
        socket.flush
        parse(socket)
      rescue ex : IO::Error
        hint = File.exists?(@socket_path) ? "" : " (Docker Engine is not installed or not running)"
        raise DockerError.new("cannot reach docker socket #{@socket_path}: #{ex.message}#{hint}", 500, 503)
      end

      def get(path : String, timeout : Time::Span? = 30.seconds) : Response
        request("GET", path, read_timeout: timeout)
      end

      def post(path : String, body : String? = nil, timeout : Time::Span? = 60.seconds) : Response
        request("POST", path, body: body, read_timeout: timeout)
      end

      def put(path : String, body : String? = nil, timeout : Time::Span? = 300.seconds) : Response
        request("PUT", path, body: body, read_timeout: timeout)
      end

      def delete(path : String, timeout : Time::Span? = 60.seconds) : Response
        request("DELETE", path, read_timeout: timeout)
      end

      def stream(method : String, path : String, body : String? = nil, hijack : Bool = false) : Response
        request(method, path, body: body, hijack: hijack, read_timeout: nil)
      end

      def get_json(path : String, timeout : Time::Span? = 30.seconds) : JSON::Any
        handle(get(path, timeout))
      end

      def post_json(path : String, payload : JSON::Any | String | Hash | Nil = nil, timeout : Time::Span? = 60.seconds) : JSON::Any
        body = case payload
               when JSON::Any then payload.to_json
               when String    then payload
               when Hash      then payload.to_json
               else                nil
               end
        handle(post(path, body, timeout))
      end

      def delete_json(path : String, timeout : Time::Span? = 60.seconds) : JSON::Any
        handle(delete(path, timeout))
      end

      def handle(response : Response) : JSON::Any
        raw = response.body
        unless response.success?
          message = extract_message(raw)
          raise DockerError.new(message, response.status, map_status(response.status))
        end
        return JSON::Any.new(nil) if raw.empty?
        JSON.parse(raw)
      end

      private def extract_message(raw : String) : String
        return "docker error" if raw.empty?
        begin
          parsed = JSON.parse(raw)
          if msg = parsed["message"]?
            return msg.as_s
          end
        rescue
        end
        raw
      end

      private def map_status(status : Int32) : Int32
        case status
        when 404 then 404
        when 409 then 409
        when 400 then 400
        when 304 then 304
        else         500
        end
      end

      private def parse(socket : UNIXSocket) : Response
        status_line = socket.gets("\r\n", chomp: true)
        raise DockerError.new("empty response from docker daemon") if status_line.nil?
        parts = status_line.split(' ', 3)
        status = parts.size > 1 ? parts[1].to_i : 500
        headers = HTTP::Headers.new
        while (line = socket.gets("\r\n", chomp: true))
          break if line.empty?
          name, separator, value = line.partition(':')
          headers.add(name.strip, value.strip) if separator == ":"
        end
        hijacked = status == 101 || headers.has_key?("Upgrade")
        body_io : IO
        if hijacked
          body_io = socket
        elsif (encoding = headers["Transfer-Encoding"]?) && encoding.downcase.includes?("chunked")
          body_io = ChunkedReader.new(socket)
        elsif (length = headers["Content-Length"]?)
          body_io = SizedReader.new(socket, length.to_i64)
        else
          body_io = socket
        end
        Response.new(status, headers, body_io, socket, hijacked)
      end
    end
  end
end
