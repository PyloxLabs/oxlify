module Oxlify
  module Banner
    ACCENT = "\e[38;2;255;90;44m"
    MUTED = "\e[38;2;154;154;163m"
    DIM = "\e[2m"
    RESET = "\e[0m"
    ART = [
      " ██████╗ ██╗  ██╗██╗     ██╗███████╗██╗   ██╗",
      "██╔═══██╗╚██╗██╔╝██║     ██║██╔════╝╚██╗ ██╔╝",
      "██║   ██║ ╚███╔╝ ██║     ██║█████╗   ╚████╔╝ ",
      "██║   ██║ ██╔██╗ ██║     ██║██╔══╝    ╚██╔╝  ",
      "╚██████╔╝██╔╝ ██╗███████╗██║██║        ██║   ",
      " ╚═════╝ ╚═╝  ╚═╝╚══════╝╚═╝╚═╝        ╚═╝   "
    ]
    RULE = "─────────────────────────────────────────────"
    TAGLINE = "game server daemon written in Crystal"
    LINE_STEP = 35.milliseconds
    RULE_STEP = 4.milliseconds

    def self.show : Nil
      return unless STDOUT.tty?
      paint = !ENV.has_key?("NO_COLOR") && ENV["TERM"]? != "dumb"

      ART.each do |row|
        if paint
          STDOUT.puts "#{ACCENT}#{row}#{RESET}"
        else
          STDOUT.puts row
        end
        STDOUT.flush
        sleep LINE_STEP
      end

      if paint
        STDOUT.print DIM
        RULE.each_char do |char|
          STDOUT.print char
          STDOUT.flush
          sleep RULE_STEP
        end
        STDOUT.puts RESET
      else
        STDOUT.puts RULE
      end

      if paint
        STDOUT.puts "#{ACCENT}v#{VERSION}#{RESET}#{MUTED}  #{TAGLINE}#{RESET}"
      else
        STDOUT.puts "v#{VERSION}  #{TAGLINE}"
      end
      STDOUT.puts
      STDOUT.flush
      nil
    end
  end
end
