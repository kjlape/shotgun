require "socket"
require "json"

# A stand-in for herdr's control socket: accepts connections, records each
# request line (parsed), and answers it the way herdr does (one JSON line
# with the request's id). Tests point HERDR_SOCKET_PATH at it, so no test
# ever reaches the developer's real herdr.
class FakeHerdr
  attr_reader :path

  def initialize(path)
    @path = path
    @server = UNIXServer.new(path)
    @requests = []
    @lock = Mutex.new
    @thread = Thread.new { serve }
  end

  # @return [Array<Hash>] the requests received so far
  def requests
    @lock.synchronize { @requests.dup }
  end

  # Polls until the block holds for the requests, or the timeout passes.
  def wait_for(seconds = 5)
    (seconds * 20).times do
      return true if yield(requests)

      sleep 0.05
    end
    false
  end

  def close
    @thread.kill
    @server.close
    File.delete(@path) if File.socket?(@path)
  end

  private

  def serve
    loop do
      client = @server.accept
      Thread.new(client) do |c|
        while (line = c.gets)
          request = JSON.parse(line) rescue {"unparsed" => line}
          @lock.synchronize { @requests << request }
          c.write(JSON.generate({"id" => request["id"], "result" => {}}) + "\n")
        end
      rescue IOError, SystemCallError
        nil
      ensure
        c.close
      end
    end
  rescue IOError, SystemCallError
    nil
  end
end
