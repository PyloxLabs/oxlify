module Oxlify
  class Error < Exception
    getter status : Int32
    getter code : String?

    def initialize(message : String, @status : Int32 = 500, @code : String? = nil)
      super(message)
    end
  end

  class BadRequest < Error
    def initialize(message : String, code : String? = nil)
      super(message, 400, code)
    end
  end

  class Unauthorized < Error
    def initialize(message : String = "unauthorized", code : String? = nil)
      super(message, 401, code)
    end
  end

  class Forbidden < Error
    def initialize(message : String = "forbidden", code : String? = nil)
      super(message, 403, code)
    end
  end

  class NotFound < Error
    def initialize(message : String = "not found", code : String? = nil)
      super(message, 404, code)
    end
  end

  class Conflict < Error
    def initialize(message : String, code : String? = nil)
      super(message, 409, code)
    end
  end

  class Unprocessable < Error
    def initialize(message : String, code : String? = nil)
      super(message, 422, code)
    end
  end

  class Internal < Error
    def initialize(message : String = "internal server error", code : String? = nil)
      super(message, 500, code)
    end
  end

  class DockerError < Error
    getter docker_code : Int32

    def initialize(message : String, @docker_code : Int32 = 500, status : Int32 = 500)
      super(message, status, "docker_error")
    end
  end

  class DiskLimitError < Error
    getter used_mb : Int64
    getter limit_mb : Int64

    def initialize(@used_mb : Int64, @limit_mb : Int64)
      super("cannot start server: disk limit exceeded", 409, "disk_limit_blocked")
    end
  end
end
