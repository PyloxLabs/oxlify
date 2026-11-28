require "./spec_helper"

require "../src/oxlify/version"
require "../src/oxlify/log"
require "../src/oxlify/errors"
require "../src/oxlify/util"
require "../src/oxlify/config"
require "../src/oxlify/docker/transport"
require "../src/oxlify/docker/client"
require "../src/oxlify/system/host"
require "../src/oxlify/files/safe_path"
require "../src/oxlify/archive/zip"
require "../src/oxlify/files/service"
require "../src/oxlify/instance"
require "../src/oxlify/servers/manager"
require "../src/oxlify/servers/installer"
require "../src/oxlify/servers/monitor"
require "../src/oxlify/console/hub"
require "../src/oxlify/sftp/manager"
require "../src/oxlify/context"
require "../src/oxlify/api/router"

describe "full compile" do
  it "type checks the entire daemon" do
    Oxlify::VERSION.size.should be > 0
  end
end
