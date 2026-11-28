require "./spec_helper"

describe Oxlify::Files::SafePath do
  root = File.expand_path("/srv/oxlify/volumes/abc")

  it "resolves a relative path inside the root" do
    Oxlify::Files::SafePath.resolve(root, "world/level.dat").should eq(File.join(root, "world", "level.dat"))
  end

  it "treats absolute-looking input as relative to the root" do
    Oxlify::Files::SafePath.resolve(root, "/etc/passwd").should eq(File.join(root, "etc", "passwd"))
  end

  it "normalizes dot segments" do
    Oxlify::Files::SafePath.resolve(root, "./a/./b").should eq(File.join(root, "a", "b"))
  end

  it "returns the root for an empty path" do
    Oxlify::Files::SafePath.resolve(root, "").should eq(root)
  end

  it "rejects an empty path when the root is not allowed" do
    expect_raises(Oxlify::BadRequest) do
      Oxlify::Files::SafePath.resolve(root, "", allow_root: false)
    end
  end

  it "rejects traversal above the root" do
    expect_raises(Oxlify::Forbidden) do
      Oxlify::Files::SafePath.resolve(root, "../../etc/passwd")
    end
  end

  it "computes a relative path for a child" do
    Oxlify::Files::SafePath.relative(root, File.join(root, "a", "b")).should eq("/a/b")
  end

  it "computes the root marker" do
    Oxlify::Files::SafePath.relative(root, root).should eq("/")
  end

  it "rejects a path outside the root" do
    expect_raises(Oxlify::Forbidden) do
      Oxlify::Files::SafePath.relative(root, File.expand_path("/srv/other"))
    end
  end
end
