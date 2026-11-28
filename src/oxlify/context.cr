module Oxlify
  class Context
    getter config : Config
    getter docker : Docker::Client
    getter store : InstanceStore
    getter manager : Servers::Manager
    getter installer : Servers::Installer
    getter hub : Console::Hub
    getter sftp : Sftp::Manager

    def initialize(@config : Config)
      @docker = Docker::Client.new(@config.docker_socket)
      @store = InstanceStore.new(@config)
      @manager = Servers::Manager.new(@config, @docker, @store)
      @installer = Servers::Installer.new(@config, @manager)
      @hub = Console::Hub.new(@manager, @store)
      @sftp = Sftp::Manager.new(@config, @store)
    end

    def files(uuid : String) : Files::Service
      Files::Service.new(@config, uuid)
    end
  end
end
