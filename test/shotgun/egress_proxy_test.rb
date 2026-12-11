require_relative "../test_helper"
require "json"
require "open3"

module Shotgun
  # container/egress-proxy.mjs's plain-http forwarding and resolved-address
  # checks, run on the host with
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
        script = 'ip link set lo up && for a in 10.9.9.9 10.1.2.3 10.1.2.4 100.64.9.9 203.0.113.9; do ' \
                 'ip addr add "$a/32" dev lo || exit; done; exec node "$0" "$1"'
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

    # --- what an allowed name resolves to (stubbed DNS) -------------------

    def assert_refused(r, why, message = nil)
      assert_match(/\AHTTP\/1\.1 403 /, r["reply"], message)
      assert_match why, r["reply"], message
      assert_match why, r["log"], message
      assert_empty r["upstream"], message
    end

    def test_an_allowed_name_that_resolves_to_a_private_address_is_refused
      ["name corp.example", "name deep.corp.example", "connect corp.example"].each do |name|
        assert_refused results[name], /resolves to a private address: 10\.1\.2\.4; .*also add 10\.1\.2\.4 to \.pi-sandbox \[egress\] allow/, name
      end
    end

    # tailnet (CGNAT), RFC1918, ULA, and IPv6 forms that carry one of them
    def test_every_private_range_is_refused_and_its_neighbours_are_not
      refused, passed = %w[private public].map { |kind| results.select { |k, _| k.start_with?("name #{kind}-") } }
      assert_equal 17, refused.size
      refused.each { |name, r| assert_refused r, /resolves to a private address: /, name }
      assert_equal 11, passed.size
      # an address not on lo fails to connect (502) after passing the check
      passed.each { |name, r| assert_match(/\AHTTP\/1\.1 (200|502) /, r["reply"], name) }
      assert_match(/\AHTTP\/1\.1 200 /, results["name public-203-0-113-9x.test.example"]["reply"])
    end

    def test_an_allow_entry_for_the_exact_address_opts_the_name_in
      ["name opted.example", "connect opted.example", "literal 10.1.2.3"].each do |name|
        assert_match(/\AHTTP\/1\.1 200 /, results[name]["reply"], name)
        assert_equal ["10.1.2.3"], results[name]["at"], name
      end
      # nothing listens on the IPv6 one: past the check, the connection fails
      ["name opted6.example", "literal fd00:9::9", "literal fd00:9::9 long"].each do |name|
        assert_match(/\AHTTP\/1\.1 502 /, results[name]["reply"], name)
      end
    end

    # "*.1.2.4" ends the same as 10.1.2.4, but only the exact address opts in
    def test_a_wildcard_never_opts_an_address_in
      assert_refused results["literal 10.1.2.4"], /private address/
    end

    def test_only_a_checked_address_is_connected_to
      assert_equal ["203.0.113.9"], results["name mixed.example"]["at"], "the public answer, not the private or loopback one"
      assert_equal ["10.1.2.3"], results["name several.example"]["at"], "the opted-in answer, not the other private one"
      # the second lookup would answer 10.1.2.4: one lookup, one address
      assert_equal ["203.0.113.9"], results["name rebind.example"]["at"]
      assert_refused results["name both.example"], /private address: 10\.1\.2\.4 or 100\.64\.0\.1; /
    end

    # loopback, link-local, multicast, unspecified and the proxy's own
    # networks stay refused when the address is an allow entry too
    def test_the_opt_in_never_unblocks_the_always_refused_addresses
      cases = results.select { |k, _| k.start_with?("name never-", "never literal ", "name zone.") }
      assert_equal 29, cases.size
      cases.each do |name, r|
        assert_refused r, /forbidden address/, name
        refute_match(/also add/, r["reply"], name)
      end
    end
  end
end
