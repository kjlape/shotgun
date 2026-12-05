require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "timeout"

# The egress allowlist on real launches (enhancements/archive/network-egress-policy.md):
# an allowlisted host connects through the proxy; anything else, a direct
# connection that ignores the proxy, and a raw DNS query fail; the same holds
# for nested compose containers; and the network and proxy are gone after.
# Needs the network (api.anthropic.com) and a current agent image (it carries
# the proxy script).
class Shotgun::EgressIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  PROBE = <<~SH
    curl -sS -m 20 -o /dev/null -w 'allowed:%{http_code}\\n' https://api.anthropic.com/ || echo allowed:FAIL
    curl -sS -m 20 -o /dev/null -w 'plain:%{http_code}\\n' http://github.com/ || echo plain:FAIL
    curl -sS -m 10 -o /dev/null https://example.com/ && echo other:OK || echo other:FAIL
    curl -sS -m 10 --noproxy '*' -o /dev/null https://api.anthropic.com/ && echo direct:OK || echo direct:FAIL
    curl -sS -m 10 --noproxy '*' -o /dev/null https://1.1.1.1/ && echo direct-ip:OK || echo direct-ip:FAIL
    nslookup example.com 8.8.8.8 >/dev/null 2>&1 && echo dns:OK || echo dns:FAIL
    exit 0
  SH

  def setup
    super
    @networks_before = egress_networks
  end

  def teardown
    return super if @networks_before.nil? # skipped before setup finished

    leaked = egress_networks - @networks_before
    # remove before failing, so one broken run doesn't leave the next to sweep
    leaked.each do |name|
      system("podman", "rm", "-f", "--time", "0", name, out: File::NULL, err: File::NULL)
      system("podman", "network", "rm", "-f", name, out: File::NULL, err: File::NULL)
    end
    super
    assert_empty leaked, "egress networks left behind"
  end

  def test_repo_profile_allows_listed_hosts_only
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      out, err, status = Open3.capture3(exe, "--egress", "run", dir, "--", "sh", "-c", PROBE)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^allowed:\d{3}$/, out, "an allowlisted host answers through the proxy")
      refute_match(/^allowed:000$/, out)
      assert_match(/^plain:30\d$/, out, "plain http is forwarded (github.com redirects to https)")
      assert_includes out, "other:FAIL"
      assert_includes out, "direct:FAIL"
      assert_includes out, "direct-ip:FAIL"
      assert_includes out, "dns:FAIL"
      assert_match(/CONNECT tunnel failed, response 403/, err)
      assert_match(/^shotgun: egress refused example\.com:443/, err)
    end
  end

  # .pi-sandbox alone turns it on, and `allow` extends it
  def test_pi_sandbox_policy_with_an_added_host
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write(File.join(dir, ".pi-sandbox"),
                 %([egress]\npolicy = "allowlist"\ndefaults = false\nallow = ["example.com"]\n))
      script = "curl -sS -m 20 -o /dev/null -w 'example:%{http_code}\\n' https://example.com/; " \
               "curl -sS -m 10 -o /dev/null https://api.anthropic.com/ && echo anthropic:OK || echo anthropic:FAIL"
      out, err, status = Open3.capture3(exe, "--headless", "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^example:200$/, out)
      assert_includes out, "anthropic:FAIL", "defaults = false drops the built-in list"
    end
  end

  # Nested containers are behind the same outer netns: a direct connection
  # and DNS fail there too, and they reach the proxy by address. The nested
  # image pull itself goes through the proxy (Docker Hub is on the list).
  def test_compose_nested_containers_are_covered
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write(File.join(dir, "compose.yml"), "services: {}\n")
      script = <<~SH
        p=${HTTPS_PROXY#http://}; ip=${p%:*}
        ip route add default via "$ip" 2>/dev/null && echo ROUTE-ADDED
        podman run --rm -e IP="$ip" docker.io/library/busybox:latest sh -c '
          printf "CONNECT api.anthropic.com:443 HTTP/1.1\\r\\n\\r\\n" | nc -w 5 "$IP" 3128 | head -1
          printf "CONNECT example.com:443 HTTP/1.1\\r\\n\\r\\n" | nc -w 5 "$IP" 3128 | head -1
          nc -w 5 1.1.1.1 443 </dev/null && echo nested-direct:OK || echo nested-direct:FAIL
          nslookup example.com 8.8.8.8 >/dev/null 2>&1 && echo nested-dns:OK || echo nested-dns:FAIL'
        exit 0
      SH
      out, err, status = Open3.capture3(exe, "--egress", "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/detected profile: compose/, out)
      refute_includes out, "ROUTE-ADDED", "the sandbox can't change its own netns"
      assert_includes out, "HTTP/1.1 200 Connection Established", out + err
      assert_includes out, "HTTP/1.1 403 Forbidden"
      assert_includes out, "nested-direct:FAIL"
      assert_includes out, "nested-dns:FAIL"
    end
  end

  # SIGTERM to shotgun (a closed pane) stops the sandbox, and the proxy and
  # network go with it
  def test_teardown_on_sigterm_removes_the_proxy_and_network
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      Open3.popen3(exe, "--egress", "run", dir, "--", "sh", "-c", "echo READY; sleep 60") do |stdin, stdout, _err, wait|
        stdin.close
        Timeout.timeout(60) { nil until stdout.gets.to_s.start_with?("READY") }
        refute_empty egress_networks - @networks_before, "the network exists while the session runs"
        Process.kill("TERM", wait.pid)
        Timeout.timeout(30) { wait.value }
      end
      assert_empty egress_networks - @networks_before
      assert_empty IO.popen(["podman", "ps", "-a", "--filter", "name=^shotgun-egress-", "--format", "{{.Names}}"], &:read)
        .split - @networks_before
    end
  end

  private

  def egress_networks
    IO.popen(["podman", "network", "ls", "--format", "{{.Name}}"], &:read).split.grep(/\Ashotgun-egress-/)
  end
end
