module Oxlify
  module Files
    module SafePath
      extend self

      def resolve(root : String, relative : String, allow_root : Bool = true) : String
        cleaned = relative.gsub('\\', '/')
        parts = [] of String
        cleaned.split('/').each do |segment|
          next if segment.empty? || segment == "."
          if segment == ".."
            if parts.empty?
              raise Forbidden.new("path escapes the server directory")
            end
            parts.pop
          else
            raise BadRequest.new("invalid path segment") if segment.includes?('\u0000')
            parts << segment
          end
        end
        if parts.empty?
          raise BadRequest.new("empty path") unless allow_root
          return File.expand_path(root)
        end
        joined = parts.join(File::SEPARATOR)
        File.expand_path(File.join(root, joined))
      end

      def relative(root : String, absolute : String) : String
        resolved_root = File.expand_path(root)
        resolved = File.expand_path(absolute)
        unless resolved == resolved_root || resolved.starts_with?(resolved_root + File::SEPARATOR)
          raise Forbidden.new("path escapes the server directory")
        end
        if resolved == resolved_root
          "/"
        else
          "/" + resolved[(resolved_root.size + 1)..]
        end
      end

      def assert_inside!(root : String, absolute : String) : String
        relative(root, absolute)
        absolute
      end
    end
  end
end
