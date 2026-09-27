require_relative "error"

class Shotgun::Runner
  # Runs podman with our stdio inherited. podman -t owns the terminal: it sets
  # raw mode, forwards window size and SIGWINCH, and exits with the container.
  # With -i, piped stdin (and its EOF) reaches the container.
  # @param argv [Array<String>]
  # @return [Integer] container exit code
  # @raise [Shotgun::Error] if podman is not installed or fails to start
  def self.run(argv)
    if ENV["SHOTGUN_NO_LAUNCH"] # test hook: print summary + argv, don't launch
      require "shellwords"
      warn "shotgun: would run: #{Shellwords.join(argv)}"
      return 0
    end

    unless system("podman", "--version", out: File::NULL, err: File::NULL)
      raise Shotgun::Error, "podman is not installed"
    end

    pid = Process.spawn(*argv)
    # Ctrl-C reaches podman directly (same process group; it proxies the
    # signal to the container) — don't die before it does
    previous = trap("INT", "IGNORE")
    begin
      _, status = Process.waitpid2(pid)
    ensure
      trap("INT", previous)
    end
    status.exitstatus || 128 + status.termsig.to_i
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  end
end
