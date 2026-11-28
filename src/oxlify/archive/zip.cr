require "compress/zip"

module Oxlify
  module Archive
    module Zip
      extend self

      def zip_directory(io : IO, base : String, prefix : String = "", ignored : Array(String) = [] of String) : Nil
        writer = Compress::Zip::Writer.new(io)
        add_tree(writer, base, base, prefix, ignored)
        writer.close
        nil
      end

      def zip_path(io : IO, path : String, name : String) : Nil
        writer = Compress::Zip::Writer.new(io)
        if File.directory?(path)
          add_tree(writer, path, path, name, [] of String)
        else
          add_file(writer, path, name)
        end
        writer.close
        nil
      end

      def extract(zip_path : String, destination : String) : Nil
        root = File.expand_path(destination)
        Compress::Zip::Reader.open(zip_path) do |reader|
          reader.each_entry do |entry|
            name = entry.filename
            next if name.empty? || name.includes?('\u0000')
            sanitized = sanitize(name)
            next if sanitized.nil?
            target = File.expand_path(File.join(root, sanitized))
            unless target == root || target.starts_with?(root + File::SEPARATOR)
              raise Forbidden.new("archive entry escapes the destination")
            end
            if entry.dir? || name.ends_with?('/')
              Dir.mkdir_p(target)
            else
              Dir.mkdir_p(File.dirname(target))
              File.open(target, "wb") { |output| IO.copy(entry.io, output) }
            end
          end
        end
        nil
      rescue error : Error
        raise error
      rescue error
        raise BadRequest.new("failed to extract archive: #{error.message}")
      end

      private def add_tree(writer : Compress::Zip::Writer, root : String, current : String, prefix : String, ignored : Array(String)) : Nil
        children = Dir.children(current).sort!
        children.each do |child|
          full = File.join(current, child)
          relative = full[(root.size + 1)..]
          next if excluded?(relative, child, ignored)
          archive_name = prefix.empty? ? relative : File.join(prefix, relative)
          if File.directory?(full)
            writer.add_dir(archive_name)
            add_tree(writer, root, full, prefix, ignored)
          else
            add_file(writer, full, archive_name)
          end
        end
        nil
      end

      private def add_file(writer : Compress::Zip::Writer, path : String, name : String) : Nil
        mtime = safe_mtime(path)
        entry = Compress::Zip::Writer::Entry.new(name, mtime)
        File.open(path, "rb") do |file|
          writer.add(entry, file)
        end
        nil
      end

      private def excluded?(relative : String, name : String, ignored : Array(String)) : Bool
        return false if ignored.empty?
        normalized = relative.gsub('\\', '/')
        ignored.any? do |pattern|
          value = pattern.strip
          next false if value.empty?
          File.match?(value, name) || File.match?(value, normalized) || normalized.starts_with?(value.rstrip('/') + "/")
        end
      end

      private def safe_mtime(path : String) : Time
        File.info(path, follow_symlinks: false).modification_time
      rescue
        Time.utc
      end

      private def sanitize(name : String) : String?
        normalized = name.gsub('\\', '/')
        parts = [] of String
        normalized.split('/').each do |segment|
          next if segment.empty? || segment == "."
          if segment == ".."
            return nil if parts.empty?
            parts.pop
          else
            parts << segment
          end
        end
        return nil if parts.empty?
        parts.join(File::SEPARATOR)
      end
    end
  end
end
