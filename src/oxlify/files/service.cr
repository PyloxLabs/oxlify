require "file_utils"
require "base64"

module Oxlify
  module Files
    class Entry
      include JSON::Serializable

      property name : String
      property size : Int64
      property isDirectory : Bool
      property modified : String

      def initialize(@name : String, @size : Int64, @isDirectory : Bool, @modified : String)
      end
    end

    class Service
      getter root : String

      def initialize(@config : Config, @uuid : String)
        @root = @config.volume_path(@uuid)
        Dir.mkdir_p(@root)
      end

      def volume_path : String
        @root
      end

      def list(relative : String) : Array(Entry)
        path = resolve(relative)
        raise NotFound.new("directory not found") unless Dir.exists?(path)
        entries = [] of Entry
        Dir.children(path).each do |child|
          full = File.join(path, child)
          begin
            info = File.info(full, follow_symlinks: false)
            directory = info.directory?
            size = directory ? 0_i64 : info.size.to_i64
            entries << Entry.new(child, size, directory, Oxlify::Util.iso(info.modification_time))
          rescue
          end
        end
        entries.sort_by! { |entry| {entry.isDirectory ? 0 : 1, entry.name.downcase} }
        entries
      end

      def read(relative : String) : Bytes
        path = resolve(relative)
        raise NotFound.new("file not found") unless File.file?(path)
        bytes = Bytes.new(File.size(path).to_i)
        File.open(path, "rb") { |file| file.read_fully(bytes) }
        bytes
      end

      def read_string(relative : String) : String
        String.new(read(relative))
      end

      def write(relative : String, content : String, encoding : String? = nil) : Nil
        path = resolve(relative)
        Dir.mkdir_p(File.dirname(path))
        if encoding == "base64"
          File.write(path, Base64.decode(content))
        else
          File.write(path, content)
        end
        nil
      end

      def mkdir(relative : String) : Nil
        path = resolve(relative)
        raise Conflict.new("a file with that name already exists") if File.file?(path)
        Dir.mkdir_p(path)
        nil
      end

      def delete(relative : String) : Nil
        path = resolve(relative)
        raise Forbidden.new("cannot delete the server root") if path == File.expand_path(@root)
        FileUtils.rm_rf(path)
        nil
      end

      def upload(relative : String, io : IO) : Nil
        path = resolve(relative)
        Dir.mkdir_p(File.dirname(path))
        File.open(path, "wb") { |file| IO.copy(io, file) }
        nil
      end

      def rename(relative : String, new_name : String) : Nil
        raise BadRequest.new("new name is required") if new_name.empty?
        raise BadRequest.new("invalid new name") if new_name.includes?('/') || new_name == "." || new_name == ".."
        source = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(source)
        target = File.join(File.dirname(source), new_name)
        raise Conflict.new("target already exists") if File.exists?(target)
        FileUtils.mv(source, target)
        nil
      end

      def move(relative : String, to_dir : String) : Nil
        source = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(source)
        raise Forbidden.new("cannot move the server root") if File.expand_path(source) == File.expand_path(@root)
        directory = resolve(to_dir)
        raise NotFound.new("destination directory not found") unless Dir.exists?(directory)
        target = File.join(directory, File.basename(source))
        raise Conflict.new("target already exists") if File.exists?(target)
        FileUtils.mv(source, target)
        nil
      end

      def copy(relative : String, new_name : String) : Nil
        raise BadRequest.new("new name is required") if new_name.empty?
        raise BadRequest.new("invalid new name") if new_name.includes?('/') || new_name == "." || new_name == ".."
        source = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(source)
        target = File.join(File.dirname(source), new_name)
        raise Conflict.new("target already exists") if File.exists?(target)
        FileUtils.cp_r(source, target)
        nil
      end

      def chmod(relative : String, mode : String) : Nil
        path = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(path)
        value = mode.strip
        value = value[1..] if value.starts_with?('0') && value.size > 1
        permissions = value.to_i?(8)
        raise BadRequest.new("invalid permission mode") unless permissions
        File.chmod(path, permissions)
        nil
      end

      def compress(relative : String, name : String? = nil) : String
        source = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(source)
        archive_name = if name && !name.empty?
                         name.ends_with?(".zip") ? name : "#{name}.zip"
                       else
                         "#{File.basename(source)}.zip"
                       end
        archive_name = File.basename(archive_name)
        target = File.join(File.dirname(source), archive_name)
        entry_name = File.basename(source)
        File.open(target, "wb") do |file|
          Archive::Zip.zip_path(file, source, entry_name)
        end
        relative(target)
      end

      def extract(relative : String) : Nil
        source = resolve(relative)
        raise NotFound.new("archive not found") unless File.file?(source)
        raise BadRequest.new("unsupported archive format") unless source.downcase.ends_with?(".zip")
        archive = source
        destination = File.dirname(source)
        Archive::Zip.extract(archive, destination)
        nil
      end

      def download_headers(relative : String) : NamedTuple(content_type: String, disposition: String)
        path = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(path)
        if Dir.exists?(path)
          {content_type: "application/zip", disposition: %(attachment; filename="#{File.basename(path)}.zip")}
        else
          {content_type: "application/octet-stream", disposition: %(attachment; filename="#{File.basename(path)}")}
        end
      end

      def write_download(io : IO, relative : String) : Nil
        path = resolve(relative)
        raise NotFound.new("path not found") unless File.exists?(path)
        if Dir.exists?(path)
          Archive::Zip.zip_path(io, path, File.basename(path))
        else
          File.open(path, "rb") { |file| IO.copy(file, io) }
        end
        nil
      end

      def stream_backup(io : IO, ignored : Array(String)) : Nil
        Archive::Zip.zip_directory(io, @root, "", ignored)
        nil
      end

      def restore(zip_path : String) : Nil
        Dir.mkdir_p(@config.tmp_dir)
        staging = File.join(@config.tmp_dir, "restore-#{@uuid}-#{Oxlify::Util.random_hex(4)}")
        FileUtils.rm_rf(staging)
        Dir.mkdir_p(staging)
        Archive::Zip.extract(zip_path, staging)

        Dir.children(@root).each do |child|
          FileUtils.rm_rf(File.join(@root, child))
        end
        Dir.children(staging).each do |child|
          FileUtils.mv(File.join(staging, child), File.join(@root, child))
        end
        FileUtils.rm_rf(staging)
        nil
      end

      def usage : Int64
        Host.usage(@root)
      end

      def resolve(relative : String) : String
        Files::SafePath.resolve(@root, relative)
      end

      def relative(absolute : String) : String
        Files::SafePath.relative(@root, absolute)
      end
    end
  end
end
