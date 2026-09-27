require_relative "error"

class Shotgun::Runner
  # Execs podman with the given argv under a PTY.
  # @param argv [Array<String>]
  # @return [Integer] container exit code
  # @raise [Shotgun::Error] if podman is not installed or fails to start
  def self.run(argv)
    require "pty"
    require "io/console"

    if ENV["SHOTGUN_NO_LAUNCH"] # test hook: print summary + argv, don't launch
      require "shellwords"
      warn "shotgun: would run: #{Shellwords.join(argv)}"
      return 0
    end

    unless system("podman", "--version", out: File::NULL, err: File::NULL)
      raise Shotgun::Error, "podman is not installed"
    end

    exit_code = nil
    PTY.spawn(*argv) do |master, slave, pid|
      slave.close # parent only needs the master end

      # forward container output (PTY merges stderr) to our stdout.
      # do NOT close master early — the read raises EIO once the child exits.
      reader = Thread.new do
        IO.copy_stream(master, $stdout)
      rescue IOError, Errno::EIO
        # child exited; PTY master drained
      end

      begin
        if $stdin.tty?
          $stdin.raw { |io| IO.copy_stream(io, master) }
        else
          IO.copy_stream($stdin, master)
        end
      rescue Errno::EIO, IOError
        # container closed the PTY
      end

      _, status = Process.waitpid2(pid)
      exit_code = status.exitstatus || 1
      begin
        master.close
      rescue IOError
      end
      reader.join
    end
    exit_code
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  rescue PTY::ChildExited => e
    e.status.exitstatus || 1
  end
end
