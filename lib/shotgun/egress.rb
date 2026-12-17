require "ipaddr"
require "json"
require "open3"
require "resolv"
require "securerandom"
require "time"
require_relative "error"

# The opt-in egress allowlist (enhancements/archive/network-egress-policy.md). Off by
# default: the sandbox reaches whatever the host network can. On (through
# `.pi-sandbox` [egress] policy = "allowlist", or the host-side --egress
# flag), the sandbox runs on an internal podman network with no route out,
# and its only way off that network is a proxy container that allows listed
# hosts on ports 443 and 80 (container/egress-proxy.mjs).
#
# Why a network and a proxy, not firewall rules: the sandbox would need
# CAP_NET_ADMIN over its own netns to install rules, and whatever can install
# them can remove them. An internal network has nothing to remove: netavark
# gives it no gateway and no NAT, so a container on it has a route for its
# subnet and nothing else, and its netns belongs to the rootless user
# namespace podman made it in (a parent of the container's), so even root in
# a nested engine can't add a route. Nested compose containers use
# slirp4netns, whose sockets open in the outer sandbox's netns, so the same
# rule covers them. HTTP_PROXY and friends are set for convenience only: a
# program that ignores them gets "Network unreachable", not the internet.
class Shotgun::Egress
  # The built-in allowlist: model APIs, package registries, GitHub, and the
  # container registries a nested compose pulls from (with their blob CDNs,
  # which a pull is redirected to).
  DEFAULT_HOSTS = %w[
    api.anthropic.com api.openai.com
    rubygems.org index.rubygems.org
    registry.npmjs.org registry.yarnpkg.com repo.yarnpkg.com
    github.com codeload.github.com objects.githubusercontent.com
    docker.io registry-1.docker.io auth.docker.io
    production.cloudflare.docker.com production.cloudfront.docker.com
    ghcr.io pkg-containers.githubusercontent.com
    quay.io *.quay.io
  ].freeze

  POLICIES = %w[open allowlist].freeze
  KEYS = %i[policy allow defaults].freeze
  FLAG = "--egress"
  PORT = 3128
  # The proxy's address isn't known until podman assigns the network's subnet
  # at launch, so the plan's argv carries this token in its proxy variables;
  # pin swaps in the address once the proxy is up.
  PLACEHOLDER = "EGRESS_PROXY"
  PROXY_VARS = %w[HTTP_PROXY HTTPS_PROXY http_proxy https_proxy].freeze
  NO_PROXY = "localhost,127.0.0.1,::1"
  # Network and proxy container share this prefix (and a name per launch).
  PREFIX = "shotgun-egress-"
  LABEL = "shotgun.egress"
  # podman's default network: the proxy's way out (NAT through the rootless
  # netns). Never the sandbox's.
  UPLINK = "podman"
  # baked into the default agent image (container/Containerfile)
  PROXY_SCRIPT = "/usr/local/lib/shotgun/egress-proxy.mjs"
  # A leftover network younger than this may belong to a launch in progress
  # (network and proxy up, sandbox not attached yet); sweep leaves it alone.
  SWEEP_AGE = 60
  READY_TIMEOUT = 10

  LABEL_RE = /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/
  HOST_RE = /\A(?:\*\.)?(?:#{LABEL_RE}\.)*#{LABEL_RE}\z/

  # .pi-sandbox's [egress] table, validated.
  #   policy    "open", "allowlist", or nil (not set: open)
  #   allow     normalized hosts added to the list
  #   defaults  whether the built-in list is included (true unless set false)
  Config = Struct.new(:policy, :allow, :defaults, keyword_init: true)

  # What this launch does about egress.
  #   enabled       the allowlist applies
  #   source        "--egress" or ".pi-sandbox" (nil when open)
  #   defaults      the built-in list is part of it
  #   added         hosts .pi-sandbox adds
  #   ignored_open  .pi-sandbox asked for "open" and --egress overruled it
  #   network       the per-launch network (and proxy container) name
  #   agent         the launched agent's name, when it brings hosts
  #   agent_hosts   the hosts that agent needs (Agent::Spec#hosts): allowed
  #                 whenever the policy is on, built-in list or not, since
  #                 the agent can't work without them
  Policy = Struct.new(:enabled, :source, :defaults, :added, :ignored_open, :network, :agent, :agent_hosts,
                      keyword_init: true) do
    # @return [Array<String>] every allowed host, built-in ones first
    def hosts
      [*(DEFAULT_HOSTS if defaults), *agent_hosts, *added].uniq
    end

    # Hosts that widen a policy the host set: under --egress, .pi-sandbox
    # additions beyond the built-in list (the flag's own policy). They go
    # through Approval like a ~/ path. A .pi-sandbox-only policy grants
    # nothing (every allowlist is narrower than open egress), and a built-in
    # host is never wider, even with defaults = false.
    # @return [Array<String>]
    def grants
      return [] unless enabled && source == FLAG

      added - DEFAULT_HOSTS - (agent_hosts || [])
    end
  end

  # The running proxy for one launch: its network, container and address on
  # that network.
  Proxy = Struct.new(:network, :container, :address, keyword_init: true)

  # Checks .pi-sandbox's [egress] table.
  # @param value [Object] the parsed TOML value
  # @return [Config]
  # @raise [Shotgun::Error] on anything but a table of known, well-typed keys
  def self.validate!(value)
    raise Shotgun::Error, ".pi-sandbox: egress must be a table ([egress])" unless value.is_a?(Hash)

    unknown = value.keys.reject { |k| KEYS.include?(k.to_sym) }
    unless unknown.empty?
      raise Shotgun::Error, ".pi-sandbox: egress: unknown key(s): #{unknown.join(", ")} " \
                            "(expected #{KEYS.join(", ")})"
    end

    policy = value[:policy]
    unless policy.nil? || POLICIES.include?(policy)
      raise Shotgun::Error, ".pi-sandbox: egress.policy must be one of: #{POLICIES.join(", ")}"
    end

    allow = value.fetch(:allow, [])
    unless allow.is_a?(Array) && allow.all?(String)
      raise Shotgun::Error, ".pi-sandbox: egress.allow must be an array of strings"
    end

    defaults = value.fetch(:defaults, true)
    raise Shotgun::Error, ".pi-sandbox: egress.defaults must be true or false" unless [true, false].include?(defaults)

    Config.new(policy: policy, allow: allow.map { |h| host!(h) }.uniq, defaults: defaults)
  end

  # Normalizes and checks one allowlist entry: an exact name, an IPv4 or
  # IPv6 literal (which also lets allowed names resolve to it when it is a
  # private address; the proxy refuses them otherwise), or "*.<name>" with at
  # least two labels after the star (so "*.com" can't stand in for open
  # egress). Ports, schemes and paths are refused rather than ignored: the
  # proxy only ever allows 443 and 80.
  # @param raw [String]  @return [String] lowercased, without a trailing dot;
  #   an IPv6 literal in its one canonical spelling
  # @raise [Shotgun::Error]
  def self.host!(raw)
    host = raw.strip.downcase.chomp(".")
    bad = ->(why) { raise Shotgun::Error, ".pi-sandbox: egress.allow: #{raw.inspect} #{why}" }
    if host.match?(Resolv::IPv6::Regex_8Hex) || host.match?(Resolv::IPv6::Regex_CompressedHex)
      begin
        return IPAddr.new(host).to_s
      rescue IPAddr::Error # the regexes let too many groups through
        bad.call("is not an IP address")
      end
    end
    bad.call("has a port; ports are fixed to 443 and 80") if host.match?(/:\d+\z/) && !host.include?("::")
    bad.call("is not a host name (use api.example.com or *.example.com)") unless host.match?(HOST_RE)
    if host.start_with?("*.") && host.count(".") < 2
      bad.call("is too broad: a wildcard needs a domain under the top level (*.example.com)")
    end
    host
  end

  # @param config [Config, nil] .pi-sandbox's [egress] table
  # @param flag [Boolean] --egress was passed
  # @param agent [Agent::Spec, nil] the launched agent; its hosts join the list
  # @return [Policy]
  def self.resolve(config, flag: false, agent: nil)
    config ||= Config.new(policy: nil, allow: [], defaults: true)
    enabled = flag || config.policy == "allowlist"
    return Policy.new(enabled: false, added: [], defaults: true, ignored_open: false, agent_hosts: []) unless enabled

    agent_hosts = agent&.hosts || []
    Policy.new(enabled: true, source: flag ? FLAG : ".pi-sandbox", defaults: config.defaults,
               agent: (agent.name if agent_hosts.any?), agent_hosts: agent_hosts,
               added: config.allow, ignored_open: flag && config.policy == "open",
               network: "#{PREFIX}#{SecureRandom.hex(4)}")
  end

  # Sandbox flags for podman run (every profile: Launch puts them in the base
  # argv). Empty when the policy is off.
  #   --network <internal network>   no route off the subnet; the proxy is
  #                                  the only other host on it
  #   --dns 127.0.0.1                nothing listens there, so a lookup fails
  #                                  at once and the host's resolvers stay
  #                                  unnamed; CONNECT carries the host name
  #                                  and the proxy resolves it
  #   -e HTTP(S)_PROXY, http(s)_proxy=http://EGRESS_PROXY:3128 (pinned at launch)
  #   -e NO_PROXY, no_proxy=localhost,127.0.0.1,::1  (in-sandbox services)
  # @param policy [Policy, nil]  @return [Array<String>]
  def self.args(policy)
    return [] unless policy&.enabled

    url = "http://#{PLACEHOLDER}:#{PORT}"
    ["--network", policy.network, "--dns", "127.0.0.1",
     *PROXY_VARS.flat_map { |var| ["-e", "#{var}=#{url}"] },
     "-e", "NO_PROXY=#{NO_PROXY}", "-e", "no_proxy=#{NO_PROXY}"]
  end

  # Swaps the proxy's address into the proxy variables args put in argv.
  # Only the first "-e" occurrence of each changes: podman flags come before
  # the image, so the agent's own command (after it) is never touched.
  # @param argv [Array<String>]  @param address [String]
  # @return [Array<String>] a copy
  def self.pin(argv, address)
    pending = PROXY_VARS.to_h { |var| ["#{var}=http://#{PLACEHOLDER}:#{PORT}", var] }
    argv.each_with_index.map do |arg, i|
      var = argv[i - 1] == "-e" && i.positive? && pending.delete(arg)
      var ? "#{var}=http://#{address}:#{PORT}" : arg
    end
  end

  # @param policy [Policy]  @return [Array<String>] pre-launch summary lines
  def self.summary_lines(policy)
    unless policy&.enabled
      return ["egress: open (unrestricted; --egress or .pi-sandbox [egress] policy = \"allowlist\" limits it)"]
    end

    hosts = policy.hosts
    [
      "egress: allowlist via proxy (#{policy.source}); direct connections and DNS are blocked, ports 443 and 80 only",
      *(["egress: .pi-sandbox policy = \"open\" ignored under #{FLAG}"] if policy.ignored_open),
      *(["egress allow (built-in): #{DEFAULT_HOSTS.join(", ")}"] if policy.defaults),
      *(["egress allow (#{policy.agent}): #{policy.agent_hosts.join(", ")}"] if policy.agent_hosts&.any?),
      *(["egress allow (.pi-sandbox): #{policy.added.join(", ")}"] if policy.added.any?),
      *(["egress allow: nothing (every connection is refused)"] if hosts.empty?)
    ]
  end

  # Brings up the policy's network and proxy and waits until the proxy
  # listens. Sweeps leftovers from killed launches first. On any failure,
  # removes whatever it created before raising.
  # The proxy container gets no mounts, no host sockets and no $HOME (its
  # whole input is two environment variables), runs read-only with every
  # capability dropped and no-new-privileges, and has forwarding off: it
  # answers proxy requests, it never routes the sandbox's packets.
  # @param policy [Policy] enabled
  # @param image [String] the image carrying PROXY_SCRIPT: shotgun's own,
  #   never a repo's (.pi-sandbox image/containerfile pick the sandbox's)
  # @param podman [#call] runs a podman argv, returns [stdout, success]
  # @return [Proxy]
  # @raise [Shotgun::Error] when podman fails or the proxy never listens
  def self.start(policy, image:, podman: method(:podman), sleep: method(:sleep), now: -> { Time.now })
    sweep(podman: podman, now: now)
    name = policy.network
    podman!(podman, "network", "create", "--internal", "--disable-dns", "--label", "#{LABEL}=1", name)
    proxy = Proxy.new(network: name, container: name, address: nil)
    begin
      subnet = podman!(podman, "network", "inspect", "--format", "{{range .Subnets}}{{.Subnet}} {{end}}", name).split.first
      proxy.address = proxy_address(subnet)
      podman!(podman, *proxy_argv(policy, proxy, image))
      wait_listening(proxy, podman: podman, sleep: sleep)
      proxy
    rescue StandardError
      stop(proxy, podman: podman)
      raise
    end
  end

  # The proxy's podman run argv.
  # @return [Array<String>]
  def self.proxy_argv(policy, proxy, image)
    ["run", "-d", "--name", proxy.container, "--label", "#{LABEL}=1", "--pull=never",
     "--network", UPLINK, "--network", "#{proxy.network}:ip=#{proxy.address}",
     "--read-only", "--cap-drop=all", "--security-opt", "no-new-privileges",
     "--sysctl", "net.ipv4.ip_forward=0",
     "--entrypoint", "node",
     "-e", "SHOTGUN_EGRESS_LISTEN=#{proxy.address}:#{PORT}",
     "-e", "SHOTGUN_EGRESS_ALLOW=#{policy.hosts.join(",")}",
     image, PROXY_SCRIPT]
  end

  # The proxy's fixed address: the subnet's second host. The internal network
  # has no gateway, so podman hands the sandbox the first free one (.1).
  # @param subnet [String] CIDR  @return [String]
  # @raise [Shotgun::Error] when podman reported no IPv4 subnet
  def self.proxy_address(subnet)
    net = IPAddr.new(subnet.to_s)
    raise Shotgun::Error, "egress network has no IPv4 subnet (got #{subnet.inspect})" unless net.ipv4?

    net.to_range.first.succ.succ.to_s
  rescue IPAddr::Error
    raise Shotgun::Error, "egress network has no IPv4 subnet (got #{subnet.inspect})"
  end

  # Removes the proxy and its network (best effort: either may already be
  # gone) and reports what the proxy refused, read from its log first.
  # @param proxy [Proxy]  @param podman [#call]
  # @return [Array<String>] one line per refused host:port, with a count
  def self.stop(proxy, podman: method(:podman))
    log, ok = podman.call(["logs", proxy.container])
    podman.call(["rm", "-f", "--time", "0", proxy.container])
    podman.call(["network", "rm", "-f", proxy.network])
    ok ? refused_lines(log) : []
  end

  # One line per refused host:port, with what would let it through. A name
  # that resolved to a private address is on the list already: what's missing
  # is the address, which the proxy's reason names.
  # @param log [String] the proxy's output  @return [Array<String>]
  def self.refused_lines(log)
    counts = Hash.new(0)
    log.each_line do |line|
      next unless line =~ /\Adeny (\S+)(?: \(resolves to a private address: .*; (to allow it, .*)\)$)?/

      counts[Regexp.last_match.captures] += 1
    end
    counts.map do |(what, opt_in), n|
      refused = "shotgun: egress refused #{what}#{" (#{n}x)" if n > 1}"
      next "#{refused}: it resolves to a private address; #{opt_in}" if opt_in

      "#{refused} — add it to .pi-sandbox [egress] allow if it is needed"
    end
  end

  # Removes egress networks (and their proxies) a killed launch left: older
  # than SWEEP_AGE and with nothing but the proxy attached. A running
  # session's sandbox keeps its network attached, so it is never swept.
  # @param podman [#call]  @param now [#call]
  def self.sweep(podman: method(:podman), now: -> { Time.now })
    sweepable(podman: podman, now: now).each { |name| stop(Proxy.new(network: name, container: name), podman: podman) }
  end

  # The egress networks sweep would remove (`shotgun clean` lists them first).
  # @param podman [#call]  @param now [#call]
  # @return [Array<String>] network names (each also its proxy's name); []
  #   when podman can't be asked
  def self.sweepable(podman: method(:podman), now: -> { Time.now })
    out, ok = podman.call(["network", "ls", "--filter", "label=#{LABEL}", "--format", "{{.Name}}"])
    return [] unless ok

    out.split.select { |n| n.start_with?(PREFIX) }.select do |name|
      info, ok = podman.call(["network", "inspect", name])
      next false unless ok

      net = JSON.parse(info).first || {}
      created = (Time.parse(net["created"].to_s) rescue nil)
      next false if created.nil? || now.call - created < SWEEP_AGE

      attached = (net["containers"] || {}).values.map { |c| c["name"] }
      (attached - [name]).empty?
    end
  end

  # Waits for the proxy's "listening" line. A proxy that exits instead (an
  # image without PROXY_SCRIPT, say) is reported with its log.
  def self.wait_listening(proxy, podman:, sleep:)
    deadline = READY_TIMEOUT * 10
    deadline.times do
      log, = podman.call(["logs", proxy.container])
      return if log.to_s.include?("shotgun-egress: listening")

      state, ok = podman.call(["container", "inspect", "--format", "{{.State.Running}}", proxy.container])
      unless ok && state.strip == "true"
        raise Shotgun::Error, "egress proxy did not start (#{log.to_s.strip.lines.last&.strip || "no output"}); " \
                              "rebuild the agent image: podman build -t localhost/shotgun-agent:latest container/"
      end
      sleep.call(0.1)
    end
    raise Shotgun::Error, "egress proxy did not start listening within #{READY_TIMEOUT}s"
  end
  private_class_method :wait_listening

  # @return [String] stdout  @raise [Shotgun::Error] when podman fails
  def self.podman!(podman, *args)
    out, ok = podman.call(args)
    raise Shotgun::Error, "egress: podman #{args.first(2).join(" ")} failed: #{out.to_s.strip}" unless ok

    out
  end
  private_class_method :podman!

  # Runs podman with stdout and stderr captured together.
  # @param args [Array<String>]  @return [Array(String, Boolean)]
  def self.podman(args)
    out, status = Open3.capture2e("podman", *args)
    [out, status.success?]
  rescue Errno::ENOENT
    ["podman is not installed", false]
  end
end
