require_relative "../test_helper"
require "json"
require "open3"

module Shotgun
  # container/egress-proxy.mjs's plain-http forwarding, run on the host with
  # node in a private network namespace (`unshare -rn`), so no podman,
  # image or internet is needed: test/fixtures/egress-proxy/driver.mjs puts
  # an upstream on an address on lo and sends raw requests through the
  # proxy. Skips without node or unprivileged user namespaces.
  class EgressProxyTest < Minitest::Test
    ROOT = File.expand_path("../..", __dir__)
    PROXY = File.join(ROOT, "container", "egress-proxy.mjs")
    DRIVER = File.join(ROOT, "test", "fixtures", "egress-proxy", "driver.mjs")

    # one driver run for the whole class: each case is a line of its output
    def results
      self.class.instance_variable_get(:@results) || self.class.instance_variable_set(:@results, begin
        skip "node is not installed" unless system("node", "--version", out: File::NULL, err: File::NULL)
        unless system("unshare", "-rn", "true", out: File::NULL, err: File::NULL)
          skip "unprivileged user and network namespaces are unavailable"
        end
        script = 'ip link set lo up && ip addr add 10.9.9.9/32 dev lo && exec node "$0" "$1"'
        out, err, status = Open3.capture3("unshare", "-rn", "sh", "-c", script, DRIVER, PROXY)
        assert status.success?, err
        out.lines.to_h { |l| j = JSON.parse(l); [j["case"], j] }
      end)
    end

    def test_a_request_whose_host_matches_its_url_is_forwarded_with_that_host
      r = results["match"]
      assert_match(/\AHTTP\/1\.1 200 OK/, r["reply"])
      assert_equal 1, r["upstream"].size
      assert_match(%r{\AGET /a HTTP/1\.1\r\n}, r["upstream"].first)
      assert_equal ["Host: 10.9.9.9"], r["upstream"].first.lines.grep(/\Ahost:/i).map(&:strip)
    end

    # a Host header naming another site behind the allowlisted address
    # (domain fronting) never reaches it
    def test_a_host_header_that_does_not_match_the_url_is_refused
      r = results["mismatch"]
      assert_match(/\AHTTP\/1\.1 400 /, r["reply"])
      assert_match(/Host header does not match/, r["reply"])
      assert_empty r["upstream"].join
    end

    # The check is per request: only the one the proxy checked goes
    # upstream, never what the client pipelines after it.
    def test_only_the_checked_request_is_forwarded
      %w[pipelined body].each do |name|
        r = results[name]
        assert_match(/\AHTTP\/1\.1 200 OK/, r["reply"], name)
        sent = r["upstream"].join
        refute_includes sent, "evil.example", "#{name}: a pipelined request went upstream"
        assert_equal 1, sent.scan(/^(GET|POST) /).size, name
      end
      assert results["body"]["upstream"].join.end_with?("\r\n\r\nhello"), "the body itself is forwarded"
    end

    def test_a_chunked_request_body_is_refused
      r = results["chunked"]
      assert_match(/\AHTTP\/1\.1 411 /, r["reply"])
      assert_empty r["upstream"].join
    end
  end
end
