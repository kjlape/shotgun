require_relative "../test_helper"
require "json"

# The egress allowlist's pure parts and the proxy lifecycle against a fake
# podman (enhancements/archive/network-egress-policy.md). Real launches are in
# egress_integration_test.rb.
class Shotgun::EgressTest < Minitest::Test
  Egress = Shotgun::Egress

  def config(**kw)
    Egress.validate!({policy: "allowlist"}.merge(kw))
  end

  # --- [egress] table ---------------------------------------------------

  def test_validate_defaults
    c = Egress.validate!({})
    assert_nil c.policy
    assert_equal [], c.allow
    assert c.defaults
  end

  def test_validate_normalizes_hosts
    c = config(allow: ["API.Example.com.", "*.mycorp.example", "10.1.2.3", "api.example.com"])
    assert_equal ["api.example.com", "*.mycorp.example", "10.1.2.3"], c.allow
  end

  def test_validate_refuses_bad_shapes
    [
      ["not a table", /must be a table/],
      [{policy: "closed"}, /egress.policy must be one of: open, allowlist/],
      [{allow: "github.com"}, /allow must be an array of strings/],
      [{defaults: "no"}, /defaults must be true or false/],
      [{hosts: []}, /unknown key\(s\): hosts/]
    ].each do |value, message|
      error = assert_raises(Shotgun::Error, value.inspect) { Egress.validate!(value) }
      assert_match message, error.message
    end
  end

  def test_host_refuses_ports_schemes_paths_and_broad_wildcards
    {
      "github.com:22" => /has a port/,
      "https://github.com" => /not a host name/,
      "github.com/kjlape" => /not a host name/,
      "*" => /not a host name/,
      "*.com" => /too broad/,
      "a.*.example.com" => /not a host name/,
      "" => /not a host name/,
      "[fd00::5]" => /not a host name/,
      "fd00::/8" => /not a host name/,
      "fe80::1%eth0" => /not a host name/,
      "1:2:3:4:5:6:7:8::9" => /not an IP address/,
      "1::2::3" => /not a host name/,
      "10.0.0.0/8" => /not a host name/,
      "under_score.example.com" => /not a host name/
    }.each do |raw, message|
      error = assert_raises(Shotgun::Error, raw) { Egress.host!(raw) }
      assert_match message, error.message, raw
    end
  end

  # an IPv6 literal has one spelling, so approvals and the proxy agree on it
  def test_host_normalizes_ip_literals
    assert_equal "fd00::5", Egress.host!("FD00:0:0::0005")
    assert_equal "fd00:1:2:3:4:5:6:7", Egress.host!("fd00:1:2:3:4:5:6:7")
    assert_equal "10.1.2.3", Egress.host!(" 10.1.2.3 ")
  end

  # --- policy -----------------------------------------------------------

  def test_off_by_default
    policy = Egress.resolve(nil)
    refute policy.enabled
    assert_equal [], Egress.args(policy)
    assert_equal [], policy.grants
  end

  def test_allow_without_policy_stays_open
    refute Egress.resolve(Egress.validate!({allow: ["x.example.com"]})).enabled
  end

  def test_pi_sandbox_enables_with_the_built_in_list_plus_additions
    policy = Egress.resolve(config(allow: ["gems.mycorp.example"]))
    assert policy.enabled
    assert_equal ".pi-sandbox", policy.source
    assert_equal [*Egress::DEFAULT_HOSTS, "gems.mycorp.example"], policy.hosts
    assert_match(/\Ashotgun-egress-\h{8}\z/, policy.network)
    assert_equal [], policy.grants, "narrower than open egress: nothing to approve"
  end

  def test_defaults_false_replaces_the_built_in_list
    policy = Egress.resolve(config(allow: ["api.anthropic.com"], defaults: false))
    assert_equal ["api.anthropic.com"], policy.hosts
  end

  def test_flag_enables_and_wins_over_open
    policy = Egress.resolve(Egress.validate!({policy: "open"}), flag: true)
    assert policy.enabled
    assert_equal "--egress", policy.source
    assert policy.ignored_open
    assert_equal Egress::DEFAULT_HOSTS, policy.hosts
    assert_includes Egress.summary_lines(policy), 'egress: .pi-sandbox policy = "open" ignored under --egress'
  end

  def test_flag_turns_non_default_additions_into_grants
    policy = Egress.resolve(config(allow: ["api.anthropic.com", "paste.example.com"], defaults: false), flag: true)
    assert_equal ["paste.example.com"], policy.grants
    assert_equal ["api.anthropic.com", "paste.example.com"], policy.hosts
  end

  # opting a name into a private network takes its address too: under
  # --egress both are asked for
  def test_private_address_literals_are_grants_under_the_flag
    policy = Egress.resolve(config(allow: ["corp.example", "10.1.2.3", "fd00::5"]), flag: true)
    assert_equal ["corp.example", "10.1.2.3", "fd00::5"], policy.grants
  end

  # the chosen agent's hosts ride along whenever the policy is on, even
  # without the built-in list, and are never a grant
  def test_agent_hosts_join_the_list_and_are_not_grants
    codex = Shotgun::Agent.fetch("codex")
    policy = Egress.resolve(config(allow: ["chatgpt.com", "paste.example.com"], defaults: false), flag: true, agent: codex)
    assert_equal %w[api.openai.com chatgpt.com auth.openai.com paste.example.com], policy.hosts
    assert_equal ["paste.example.com"], policy.grants
    assert_includes Egress.summary_lines(policy), "egress allow (codex): api.openai.com, chatgpt.com, auth.openai.com"
    assert_includes Egress.proxy_argv(policy, Egress::Proxy.new(network: "n", container: "n", address: "10.0.0.2"), "img"),
                    "SHOTGUN_EGRESS_ALLOW=api.openai.com,chatgpt.com,auth.openai.com,paste.example.com"

    claude = Egress.resolve(nil, flag: true, agent: Shotgun::Agent.fetch("claude"))
    assert_includes claude.hosts, "platform.claude.com"
    assert_equal claude.hosts.uniq, claude.hosts

    pi = Egress.resolve(nil, flag: true, agent: Shotgun::Agent.fetch("pi"))
    assert_equal Egress::DEFAULT_HOSTS, pi.hosts
    refute(Egress.summary_lines(pi).any? { |line| line.start_with?("egress allow (pi)") })
    refute Egress.resolve(nil, agent: codex).enabled, "an agent never turns the policy on"
  end

  def test_each_launch_gets_its_own_network
    refute_equal Egress.resolve(nil, flag: true).network, Egress.resolve(nil, flag: true).network
  end

  # --- sandbox argv -----------------------------------------------------

  def test_args_put_the_sandbox_on_the_network_with_no_dns_and_proxy_vars
    policy = Egress.resolve(nil, flag: true)
    url = "http://EGRESS_PROXY:3128"
    assert_equal ["--network", policy.network, "--dns", "127.0.0.1",
                  "-e", "HTTP_PROXY=#{url}", "-e", "HTTPS_PROXY=#{url}",
                  "-e", "http_proxy=#{url}", "-e", "https_proxy=#{url}",
                  "-e", "NO_PROXY=localhost,127.0.0.1,::1", "-e", "no_proxy=localhost,127.0.0.1,::1"],
                 Egress.args(policy)
  end

  def test_pin_swaps_only_the_proxy_vars
    policy = Egress.resolve(nil, flag: true)
    argv = ["podman", "run", *Egress.args(policy), "img", "echo", "HTTP_PROXY=http://EGRESS_PROXY:3128"]
    pinned = Egress.pin(argv, "10.89.7.2")
    assert_includes pinned, "HTTPS_PROXY=http://10.89.7.2:3128"
    assert_includes pinned, "https_proxy=http://10.89.7.2:3128"
    assert_includes pinned[0...pinned.index("img")], "HTTP_PROXY=http://10.89.7.2:3128"
    assert_equal "HTTP_PROXY=http://EGRESS_PROXY:3128", pinned.last, "the agent's own command is untouched"
  end

  def test_summary_lines
    assert_equal ['egress: open (unrestricted; --egress or .pi-sandbox [egress] policy = "allowlist" limits it)'],
                 Egress.summary_lines(Egress.resolve(nil))
    lines = Egress.summary_lines(Egress.resolve(config(allow: ["x.example.com"])))
    assert_equal "egress: allowlist via proxy (.pi-sandbox); direct connections and DNS are blocked, ports 443 and 80 only",
                 lines[0]
    assert_equal "egress allow (built-in): #{Egress::DEFAULT_HOSTS.join(", ")}", lines[1]
    assert_equal "egress allow (.pi-sandbox): x.example.com", lines[2]
    empty = Egress.summary_lines(Egress.resolve(config(defaults: false)))
    assert_equal "egress allow: nothing (every connection is refused)", empty.last
  end

  def test_proxy_address_is_the_second_host
    assert_equal "10.89.3.2", Egress.proxy_address("10.89.3.0/24")
    assert_raises(Shotgun::Error) { Egress.proxy_address("fd00::/64") }
    assert_raises(Shotgun::Error) { Egress.proxy_address(nil) }
  end

  # --- lifecycle against a fake podman ----------------------------------

  # Records every podman argv and answers from a script of [pattern, out, ok].
  class FakePodman
    attr_reader :calls

    def initialize(answers = {})
      @calls = []
      @answers = answers
    end

    def call(args)
      @calls << args
      key = @answers.keys.find { |k| args.join(" ").include?(k) }
      key ? @answers[key] : ["", true]
    end
  end

  def running_proxy_podman(extra = {})
    FakePodman.new({"network ls" => ["", true],
                    "network inspect --format" => ["10.89.9.0/24 \n", true],
                    "logs" => ["shotgun-egress: listening on 10.89.9.2:3128\ndeny example.com:443 (not on the allowlist)\n" \
                               "deny example.com:443 (not on the allowlist)\n", true]}.merge(extra))
  end

  def test_start_creates_an_internal_network_and_a_sealed_proxy
    policy = Egress.resolve(config(allow: ["x.example.com"]))
    podman = running_proxy_podman
    proxy = Egress.start(policy, image: "localhost/shotgun-agent:latest", podman: podman, sleep: ->(_) {})
    assert_equal "10.89.9.2", proxy.address
    create = podman.calls.find { |c| c[0..1] == %w[network create] }
    assert_equal ["network", "create", "--internal", "--disable-dns", "--label", "shotgun.egress=1", policy.network], create
    run = podman.calls.find { |c| c[0] == "run" }
    assert_includes run.join(" "), "--network podman --network #{policy.network}:ip=10.89.9.2"
    assert_includes run, "--read-only"
    assert_includes run, "--cap-drop=all"
    assert_includes run, "net.ipv4.ip_forward=0"
    assert_includes run, "SHOTGUN_EGRESS_ALLOW=#{policy.hosts.join(",")}"
    assert_equal ["localhost/shotgun-agent:latest", Egress::PROXY_SCRIPT], run.last(2)
    # the proxy is given nothing of the host: no mounts, no sockets, no $HOME
    refute(run.any? { |a| %w[-v --volume --mount].include?(a) || a.start_with?("--volume=", "--mount=") })
    refute(run.any? { |a| a.include?(ENV.fetch("HOME")) || a.include?(".sock") })
  end

  def test_stop_removes_both_and_reports_refusals
    podman = running_proxy_podman
    proxy = Egress::Proxy.new(network: "shotgun-egress-abcd1234", container: "shotgun-egress-abcd1234", address: "10.89.9.2")
    lines = Egress.stop(proxy, podman: podman)
    assert_includes podman.calls, ["rm", "-f", "--time", "0", "shotgun-egress-abcd1234"]
    assert_includes podman.calls, ["network", "rm", "-f", "shotgun-egress-abcd1234"]
    assert_equal 1, lines.size
    assert_match(/egress refused example\.com:443 \(2x\)/, lines.first)
  end

  # the name is already on the list: saying "add it" again would not help
  def test_refused_lines_name_the_private_address_to_opt_in
    log = "deny corp.example:443 (resolves to a private address: 10.1.2.3 or fd00::5; to allow it, also add 10.1.2.3 or fd00::5 to .pi-sandbox [egress] allow)\n" * 2 +
          "deny loop.example:443 (resolves to a forbidden address)\n" \
          "deny example.com:443 (not on the allowlist)\n"
    assert_equal [
      "shotgun: egress refused corp.example:443 (2x): it resolves to a private address; to allow it, also add 10.1.2.3 or fd00::5 to .pi-sandbox [egress] allow",
      "shotgun: egress refused loop.example:443 — add it to .pi-sandbox [egress] allow if it is needed",
      "shotgun: egress refused example.com:443 — add it to .pi-sandbox [egress] allow if it is needed"
    ], Egress.refused_lines(log)
  end

  def test_start_cleans_up_when_the_proxy_never_listens
    podman = running_proxy_podman("logs" => ["node: cannot find module\n", true],
                                  "container inspect" => ["false\n", true])
    error = assert_raises(Shotgun::Error) do
      Egress.start(Egress.resolve(nil, flag: true), image: "img", podman: podman, sleep: ->(_) {})
    end
    assert_match(/egress proxy did not start \(node: cannot find module\).*podman build/, error.message)
    assert(podman.calls.any? { |c| c[0..1] == %w[network rm] }, "the network is removed again")
  end

  def test_sweep_removes_only_old_unattached_networks
    now = Time.now
    nets = {
      "shotgun-egress-00000001" => {"created" => (now - 3600).iso8601, "containers" => {"a" => {"name" => "shotgun-egress-00000001"}}},
      "shotgun-egress-00000002" => {"created" => (now - 3600).iso8601,
                                    "containers" => {"a" => {"name" => "shotgun-egress-00000002"}, "b" => {"name" => "shotgun-1234abcd"}}},
      "shotgun-egress-00000003" => {"created" => (now - 5).iso8601, "containers" => {}}
    }
    podman = FakePodman.new({"network ls" => [nets.keys.join("\n"), true]})
    def podman.call(args)
      return (@calls << args) && [JSON.generate([@nets[args[2]]]), true] if args[0..1] == %w[network inspect]

      super
    end
    podman.instance_variable_set(:@nets, nets)
    Egress.sweep(podman: podman, now: -> { now })
    removed = podman.calls.select { |c| c[0..1] == %w[network rm] }.map(&:last)
    assert_equal ["shotgun-egress-00000001"], removed
  end
end
