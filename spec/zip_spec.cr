require "./spec_helper"

private def write_zip(path : String, entries : Array({String, String}))
  File.open(path, "wb") do |io|
    writer = Compress::Zip::Writer.new(io)
    entries.each do |(name, data)|
      entry = Compress::Zip::Writer::Entry.new(name, Time.utc)
      writer.add(entry, data)
    end
    writer.close
  end
end

private def read_zip(path : String) : Hash(String, String)
  result = {} of String => String
  Compress::Zip::Reader.open(path) do |reader|
    reader.each_entry do |entry|
      next if entry.dir?
      result[entry.filename] = entry.io.gets_to_end
    end
  end
  result
end

private def with_tmpdir(&)
  dir = File.join(Dir.current, "tmp", "oxlify-spec-#{Time.utc.to_unix_ms}")
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Oxlify::Archive::Zip do
  it "archives a directory tree" do
    with_tmpdir do |tmp|
      src = File.join(tmp, "src")
      Dir.mkdir_p(File.join(src, "sub"))
      File.write(File.join(src, "a.txt"), "hello")
      File.write(File.join(src, "sub", "b.txt"), "world")

      zip_path = File.join(tmp, "out.zip")
      File.open(zip_path, "wb") { |io| Oxlify::Archive::Zip.zip_directory(io, src) }

      entries = read_zip(zip_path)
      entries["a.txt"].should eq("hello")
      entries[File.join("sub", "b.txt")].should eq("world")
    end
  end

  it "honours ignored entries" do
    with_tmpdir do |tmp|
      src = File.join(tmp, "src")
      Dir.mkdir_p(File.join(src, "logs"))
      File.write(File.join(src, "keep.txt"), "keep")
      File.write(File.join(src, "logs", "dump.log"), "noise")

      zip_path = File.join(tmp, "out.zip")
      File.open(zip_path, "wb") { |io| Oxlify::Archive::Zip.zip_directory(io, src, ignored: ["logs"]) }

      entries = read_zip(zip_path)
      entries.has_key?("keep.txt").should be_true
      entries.has_key?(File.join("logs", "dump.log")).should be_false
    end
  end

  it "extracts an archive into a destination" do
    with_tmpdir do |tmp|
      zip_path = File.join(tmp, "in.zip")
      write_zip(zip_path, [{"a.txt", "hello"}, {File.join("sub", "b.txt"), "world"}])

      dest = File.join(tmp, "dest")
      Dir.mkdir_p(dest)
      Oxlify::Archive::Zip.extract(zip_path, dest)

      File.read(File.join(dest, "a.txt")).should eq("hello")
      File.read(File.join(dest, "sub", "b.txt")).should eq("world")
    end
  end

  it "refuses entries that escape the destination" do
    with_tmpdir do |tmp|
      zip_path = File.join(tmp, "evil.zip")
      write_zip(zip_path, [{"../evil.txt", "pwned"}])

      dest = File.join(tmp, "dest")
      Dir.mkdir_p(dest)
      Oxlify::Archive::Zip.extract(zip_path, dest)

      File.exists?(File.join(tmp, "evil.txt")).should be_false
      File.exists?(File.join(dest, "..", "evil.txt")).should be_false
    end
  end
end
