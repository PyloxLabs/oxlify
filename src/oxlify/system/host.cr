require "json"

lib LibC
  struct Statvfs
    f_bsize : UInt64
    f_frsize : UInt64
    f_blocks : UInt64
    f_bfree : UInt64
    f_bavail : UInt64
    f_files : UInt64
    f_ffree : UInt64
    f_favail : UInt64
    f_fsid : UInt64
    f_unused : Int32
    f_flag : UInt64
    f_namemax : UInt64
    f_spare : UInt32[6]
  end

  fun statvfs(path : UInt8*, buf : Statvfs*) : Int32
end

module Oxlify
  module Host
    extend self

    def info(client : Docker::Client) : JSON::Any
      client.info
    end

    def total_memory(client : Docker::Client) : Int64
      data = client.info
      if value = data["MemTotal"]?
        return value.as_i64
      end
      proc_mem_total
    rescue
      proc_mem_total
    end

    def cpus(client : Docker::Client) : Int32
      data = client.info
      if value = data["NCPU"]?
        return value.as_i
      end
      System.cpu_count.to_i
    rescue
      System.cpu_count.to_i
    end

    def total_disk(path : String) : Int64
      buffer = uninitialized LibC::Statvfs
      if LibC.statvfs(path, pointerof(buffer)) == 0
        (buffer.f_frsize.to_i64 * buffer.f_blocks.to_i64)
      else
        0_i64
      end
    end

    def free_disk(path : String) : Int64
      buffer = uninitialized LibC::Statvfs
      if LibC.statvfs(path, pointerof(buffer)) == 0
        (buffer.f_frsize.to_i64 * buffer.f_bavail.to_i64)
      else
        0_i64
      end
    end

    def usage(path : String) : Int64
      return 0_i64 unless Dir.exists?(path)
      total = 0_i64
      walk(path) { |size| total += size }
      total
    end

    private def walk(path : String, &block : Int64 ->)
      seen = 0
      Dir.each_child(path) do |child|
        seen += 1
        Fiber.yield if (seen % 32).zero?
        full = File.join(path, child)
        begin
          info = File.info(full, follow_symlinks: false)
          if info.directory?
            walk(full, &block)
          elsif info.file?
            block.call(info.size.to_i64)
          end
        rescue
        end
      end
    rescue
    end

    private def proc_mem_total : Int64
      File.each_line("/proc/meminfo") do |line|
        if line.starts_with?("MemTotal:")
          kib = line.split(':')[1].strip.split(' ')[0].to_i64
          return kib * 1024
        end
      end
      0_i64
    rescue
      0_i64
    end
  end
end
