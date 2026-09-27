require_relative "error"

class Shotgun::Runner
  # Execs podman with the given argv under a PTY.
  # @param argv [Array<String>]
  # @return [Integer] container exit code
  # @raise [Shotgun::Error] if podman is not installed or fails to start
  def self.run(argv)
    require "pty"
    require "io/console"

    unless system("podman", "--version", out: File::NULL, err: File::NULL)
      raise Shotgun::Error, "podman is not installed"
    end

    PTY.spawn(*argv) do |master, slave, pid|
      begin
        $stdin.raw { |io| IO.copy_stream(io, master) }
      rescue Errno::EIO, IOError
        # container closed the PTY
      ensure
        master.close
      end
      _, status = Process.waitpid2(pid)
      status.exitstatus || 1
    end
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  rescue PTY::ChildExited => e
    e.status.exitstatus || 1
  end
end
