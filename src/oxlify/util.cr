require "json"
require "base64"
require "random/secure"

module Oxlify
  module Util
    extend self

    def now_iso : String
      Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ")
    end

    def iso(time : Time) : String
      time.to_utc.to_s("%Y-%m-%dT%H:%M:%SZ")
    end

    def parse_docker_time(value : String?) : Time?
      return nil if value.nil? || value.empty?
      return nil if value.starts_with?("0001-01-01")
      cleaned = value.ends_with?("Z") ? value[0, value.size - 1] + "+00:00" : value
      Time.parse_rfc3339(cleaned)
    rescue
      nil
    end

    def base64_decode(value : String) : Bytes
      Base64.decode(value)
    end

    def base64_encode(value : Bytes) : String
      Base64.strict_encode(value)
    end

    def random_hex(bytes : Int32 = 8) : String
      Random::Secure.hex(bytes)
    end

    def parse_bool(value : String?) : Bool
      return false if value.nil?
      case value.downcase
      when "1", "true", "yes", "on" then true
      else                               false
      end
    end

    def utf8(data : Bytes) : String
      String.new(data).scrub
    end

    def utf8(data : String) : String
      data.scrub
    end

    def console_message(data : String) : String
      JSON.build do |json|
        json.object do
          json.field "event", "console"
          json.field "data", data
        end
      end
    end

    def status_message(status : String) : String
      JSON.build do |json|
        json.object do
          json.field "event", "status"
          json.field "status", status
        end
      end
    end

    def error_message(message : String) : String
      JSON.build do |json|
        json.object do
          json.field "event", "error"
          json.field "message", message
        end
      end
    end
  end
end
