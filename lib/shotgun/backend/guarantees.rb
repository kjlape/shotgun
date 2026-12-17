require_relative "../error"

# Which of Backend::GUARANTEES a resolved launch needs, and the refusal when
# its backend doesn't keep one. A guarantee a backend lacks is never quietly
# dropped: the launch is refused before any prompt (pitch Rabbit Hole "a
# lowest-common-denominator boundary").
#
# Functional core: nothing here reads the host.
module Shotgun::Backend::Guarantees
  # guarantee: a Backend::GUARANTEES key; cause: what in this launch needs
  # it, as the refusal names it ("profile compose", "git mode", …)
  Need = Struct.new(:guarantee, :cause, keyword_init: true)

  # What the refusal says a missing guarantee is (open question 6).
  NOUNS = {
    repo_only_writes: "repo-only writes",
    ro_host_repo: "a read-only host repo",
    secret_masking: "secret masking",
    egress_allowlist: "an egress allowlist",
    resource_limits: "resource limits",
    uid_remap: "uid remapping",
    image_contract: "the sandbox image contract",
    nested_engine: "a nested container engine",
    gui_socket: "a gui socket",
    no_host_env: "no host environment",
    isolation: "process, network and keyring isolation",
    signing_key_delivery: "signing key delivery"
  }.freeze

  ALWAYS = "every launch"
  COMPOSE_PROFILES = %w[compose gui-compose].freeze
  GUI_PROFILES = %w[gui gui-compose].freeze

  # The guarantees a launch needs. repo-only writes, no host env and
  # isolation always (D6); resource limits only when the host or [limits]
  # set them, not for the defaults alone (D4); the image contract only when
  # .pi-sandbox names an image or containerfile (D5); the rest when their
  # trigger applies (D6). uid remap goes with the nested engine: rootless
  # podman inside the sandbox maps its users through it.
  # @param profile [String] the resolved profile
  # @param git [Boolean] git mode
  # @param masked [Boolean] a secret file is masked
  # @param egress [Boolean] the egress allowlist is on
  # @param limits_set [Boolean] a host limit flag or a [limits] table
  # @param image_key [String, nil] "image" or "containerfile" when
  #   .pi-sandbox names one
  # @param signing [Boolean] signing = true
  # @return [Array<Need>] in Backend::GUARANTEES order
  def self.required(profile:, git:, masked:, egress:, limits_set:, image_key:, signing:)
    needs = {
      repo_only_writes: ALWAYS,
      ro_host_repo: git && "git mode",
      secret_masking: masked && "masked secret files",
      egress_allowlist: egress && "the egress allowlist",
      resource_limits: limits_set && "resource limits",
      uid_remap: COMPOSE_PROFILES.include?(profile) && "profile #{profile}",
      image_contract: image_key && ".pi-sandbox #{image_key}",
      nested_engine: COMPOSE_PROFILES.include?(profile) && "profile #{profile}",
      gui_socket: GUI_PROFILES.include?(profile) && "profile #{profile}",
      no_host_env: ALWAYS,
      isolation: ALWAYS,
      signing_key_delivery: signing && "signing = true"
    }
    Shotgun::Backend::GUARANTEES.keys.filter_map do |guarantee|
      cause = needs.fetch(guarantee)
      Need.new(guarantee: guarantee, cause: cause) if cause
    end
  end

  # Refuses a launch whose backend lacks a guarantee it needs. The message
  # names the first missing one in Backend::GUARANTEES order; the exit event
  # lists them all, so a supervisor sees everything a backend would have to
  # add, not just the first.
  # @param backend [Module] NAME and guarantees
  # @param needs [Array<Need>] from required
  # @return [nil]
  # @raise [Shotgun::Refused] refusal "backend_lacks_guarantee" with
  #   backend, guarantee (the first missing) and missing (all of them)
  def self.check!(backend, needs)
    kept = backend.guarantees
    order = Shotgun::Backend::GUARANTEES.keys
    missing = needs.reject { |need| kept.include?(need.guarantee) }.sort_by { |need| order.index(need.guarantee) }
    return nil if missing.empty?

    first = missing.first
    name = backend::NAME
    raise Shotgun::Refused.new("#{first.cause} needs #{NOUNS.fetch(first.guarantee)}, " \
                               "which backend #{name} does not provide",
                               refusal: "backend_lacks_guarantee",
                               details: {"backend" => name, "guarantee" => first.guarantee.to_s,
                                         "missing" => missing.map { |need| need.guarantee.to_s }})
  end
end
