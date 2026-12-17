require_relative "../../error"
require_relative "../../egress"
require_relative "../../images"
require_relative "../../key_transport"
require_relative "../../launch"
require_relative "../../lifecycle"
require_relative "../../runner"

# Podman backend, running a launch: sandbox_name, prepare_image,
# with_session_resources, run, classify, launch_failed_message. The CLI's
# launch path calls only these. The bodies moved here from exe/shotgun
# unchanged, so every podman command and its order stay the same (D14).
#
# The launch-time patches (the container name and cidfile in run, the proxy
# address in with_session_resources, the built image id in prepare_image)
# are Podman's own steps on the planned argv, not render inputs: the argv
# exists at planning time, which keeps the dry-run output identical.
module Shotgun::Backend::Podman
  # The container's name, minted before podman runs so the record and
  # `shotgun stop` can name it.
  # @return [String]
  def self.sandbox_name
    Shotgun::Runner.container_name
  end

  # Builds the plan's per-repo image from the approved Containerfile snapshot
  # — a named image is pulled instead, and a built tag is never pulled (the
  # build just made it; ensure_pulled on it could only fail). Runs after
  # approval and before anything else writes state, so a failed or declined
  # build never follows an unapproved prompt or leaves a session record
  # behind; Images.build rechecks the exact approved bytes immediately
  # before podman runs and feeds podman a private copy of them, so bytes
  # approved are bytes built.
  # A built image is verified against the contract inside Images.build, and
  # the launch runs the verified image ID in the tag's argv slot — not the
  # mutable per-repo tag, which another build of the same repo could move
  # between the verification and podman run. The tag still names the image
  # in the summary (and in the dry run, which pulls and builds nothing).
  # @param plan [Shotgun::Plan]
  # @return [Array<String>] the launch argv (the plan's, with the image ID
  #   pinned after a build)
  # @raise [Shotgun::Error] when the pull, build or verification fails
  def self.prepare_image(plan)
    argv = plan.argv
    return argv if ENV["SHOTGUN_NO_LAUNCH"]

    if plan.containerfile
      id = Shotgun::Images.build(plan.repo_dir, plan.containerfile[:path],
                                 approved: {path: plan.containerfile[:path],
                                            digest: plan.containerfile[:digest]})
      pin_image(argv, plan.image, id)
    else
      Shotgun::Images.ensure_pulled(plan.image)
      argv
    end
  end

  # Swaps the image slot of a profile argv for the verified image ID. The
  # image is the first argv element equal to the tag (every profile puts
  # mounts and flags before it, none of them a bare image name, and the
  # command after it), as ComposeLaunch and GUILaunch locate it too.
  # @param argv [Array<String>]  @param tag [String]  @param id [String]
  # @return [Array<String>] a copy with the image slot replaced
  # @raise [Shotgun::Error] when the argv does not contain the tag
  def self.pin_image(argv, tag, id)
    at = argv.index(tag) or raise Shotgun::Error, "internal: built image #{tag} not in the launch command"
    argv.dup.tap { |pinned| pinned[at] = id }
  end
  private_class_method :pin_image

  # Runs the block with the session's resources up, key copy first, then
  # egress (S12: the nesting run_session had).
  #
  # Key copy (signing plans): KeyTransport.with_session with this backend's
  # transport, a podman secret (D2). It is created from Shotgun's store once
  # that still holds the planned key, under the claimed id (argv already
  # names it: Session.swap_id renamed the planned one), and removed in an
  # ensure that also runs after Runner's HUP/TERM teardown.
  #
  # Egress (policy on): the proxy comes up and its address is pinned into
  # argv. The proxy and its network are removed whatever happens, again in
  # an ensure that runs after Runner's teardown, and what the proxy refused
  # is printed afterwards so the allowlist can be tuned. The proxy runs
  # shotgun's own image, never the repo's: a .pi-sandbox image or
  # containerfile picks only the sandbox's userland.
  #
  # A dry run (SHOTGUN_NO_LAUNCH) creates neither, and the block gets argv
  # unchanged (it shows the address placeholder).
  # @param plan [Shotgun::Plan]  @param id [String] the claimed session id
  # @param argv [Array<String>]
  # @param podman [#call, nil] args, stdin → [output, success]; nil uses the
  #   transport's and Egress's own (D12)
  # @yieldparam argv [Array<String>]  @return the block's value
  # @raise [Shotgun::SigningRefused] the key was removed or rotated since
  #   planning
  # @raise [Shotgun::Error] when podman refuses the secret or the proxy
  def self.with_session_resources(plan, id, argv, podman: nil, &block)
    dry = ENV["SHOTGUN_NO_LAUNCH"]
    runner = podman ? {podman: podman} : {}
    with_egress = lambda do
      next block.call(argv) unless plan.egress&.enabled && !dry

      proxy = Shotgun::Egress.start(plan.egress, image: Shotgun::Launch::DEFAULT_IMAGE, **runner)
      begin
        block.call(Shotgun::Egress.pin(argv, proxy.address))
      ensure
        Shotgun::Egress.stop(proxy, **runner).each { |line| warn line }
      end
    end
    return with_egress.call unless plan.signing && !dry

    Shotgun::KeyTransport.with_session(key_transport, id, plan.signing, repo: plan.repo_dir, **runner, &with_egress)
  end

  # Runs podman attached (Runner): patches --name/--cidfile in, turns
  # HUP/TERM into `podman stop`, and under SHOTGUN_NO_LAUNCH prints the
  # `would run:` line instead.
  # @param argv [Array<String>]  @param name [String, nil]
  # @param cidfile [String, nil]  @param info [Hash] gets :interrupted
  # @return [Integer] podman's exit status
  # @raise [Shotgun::Error] when podman is not installed
  def self.run(argv, name: nil, cidfile: nil, info: {})
    Shotgun::Runner.run(argv, name: name, cidfile: cidfile, info: info)
  end

  # @param status [Integer] what run returned
  # @param stop [String, nil] the session's stop request, if any
  # @param interrupted [Boolean] Runner trapped HUP/TERM
  # @return [Array(String, Integer)] reason and exit code, Lifecycle's table
  #   (podman's own 125 is launch_failed)
  def self.classify(status, stop:, interrupted:)
    Shotgun::Lifecycle.classify(status, stop: stop, interrupted: interrupted)
  end

  # @param status [Integer]  @return [String] the launch_failed message (D7)
  def self.launch_failed_message(status)
    "podman run exited #{status}"
  end
end
