require_relative "error"
require_relative "launch"
require_relative "slug"
require "digest"
require "json"
require "open3"
require "tempfile"

# The per-repo sandbox image: pulling named images, building the repo
# Containerfile from approved bytes, and verifying the result against the image
# contract. Text parsing lives in Images::Containerfile, the re-approval diff in
# Images::Diff, and the built-image checks in Images::Verify.
class Shotgun::Images
  # The image contract every repo Containerfile must satisfy: the sandbox
  # user, its uid/gid, and the working layout and entrypoint the launcher
  # relies on (compose mode starts the nested engine through the entrypoint,
  # so a substitute breaks it silently). The scaffold builds its template from
  # these too, and Launch::AGENT_UID / ComposeLaunch::DEV_UID must stay equal
  # to UID/GID.
  USER = "dev"
  UID = Shotgun::Launch::AGENT_UID
  GID = Shotgun::Launch::AGENT_UID
  WORKDIR = "/workspace"
  ENTRYPOINT = "/usr/local/bin/shotgun-entrypoint"

  # What podman's --iidfile holds for a built image.
  IMAGE_ID = /\Asha256:[0-9a-f]{64}\z/

  # What a podman invocation produced.
  Result = Struct.new(:status, :out, :err)

  # Pulls a named image if it isn't present locally.
  #
  # No-op when `podman image exists <image>` succeeds; otherwise
  # `podman pull <image>`. A nonzero existence probe just means "missing", not
  # an error; a failed pull raises with the image name and podman's stderr so
  # the CLI reports it instead of exec-ing an argv podman would refuse.
  #
  # @param image [String, nil] the named image; nil or "" is a no-op returning nil
  # @param runner [#call(Array<String>) -> Result] shell seam; tests inject a fake
  # @return [String, nil] the image, or nil when absent
  # @raise [Shotgun::Error] when the pull fails, podman is missing, or podman
  #   was killed by a signal (see shell)
  def self.ensure_pulled(image, runner: method(:shell))
    return nil if image.nil? || image.empty?
    return image if runner.(["podman", "image", "exists", image]).status.zero?

    pull = runner.(["podman", "pull", image])
    raise Shotgun::Error, "failed to pull image #{image}: #{pull.err.strip}" unless pull.status.zero?

    image
  end

  # Per-repo image tag: deterministic, one image per repo. Reuses Slug's
  # per-path slug, so two repos never share a tag even when their basenames
  # collide.
  # @param repo_dir [String]
  # @return [String] localhost/shotgun-<repo slug>:repo
  def self.repo_image(repo_dir)
    "localhost/#{Shotgun::Slug.state_volume(repo_dir)}:repo"
  end

  # Reads the repo Containerfile, checks the contract before any build (so a
  # broken file fails with the named expectation instead of a podman error),
  # and rechecks the exact bytes against the approved snapshot immediately
  # before podman runs. The context is the repo root so COPY of repo files
  # works.
  #
  # The file lives in the writable workspace, so a digest check alone cannot
  # close the window to podman's own read of it. The build therefore never
  # hands podman the original: the validated bytes go to a private 0600
  # tempfile outside the repo, and that copy is what podman reads.
  #
  # What build returns, and what the launch should run, is the built image's
  # immutable ID, verified against the contract: a mutable tag could be moved
  # between the check and the launch.
  #
  # @param repo_dir [String]
  # @param rel_path [String] containerfile key as written in .pi-sandbox
  # @param approved [Hash{Symbol => String}] the snapshot the request approved:
  #   :path (as written) and :digest (SHA-256 hex of the approved bytes)
  # @param runner [#call(Array<String>) -> Result] shell seam; tests inject a fake
  # @return [String] the verified image ID ("sha256:<hex>")
  # @raise [Shotgun::Error] when the path escapes the repo, the file is
  #   missing or unreadable, the bytes changed since approval, it breaks the
  #   contract (the message names the expectation, e.g. "sandbox/Containerfile:
  #   must run as user 'dev' with uid/gid 65535 (found: USER app)"), the
  #   build fails, or the built image breaks the contract
  def self.build(repo_dir, rel_path, approved:, runner: method(:shell))
    abs = resolve_containerfile(repo_dir, rel_path)
    text = read_containerfile(abs, rel_path)
    if approved[:path] != rel_path || digest(text) != approved[:digest]
      raise Shotgun::Error, "#{rel_path}: containerfile changed since approval — " \
                            "run shotgun again to review the new content"
    end
    validate_contract(text, path: rel_path)

    tag = repo_image(repo_dir)
    file = Tempfile.new("shotgun-containerfile-")
    # podman writes the built image's ID here: the identity of exactly what
    # this build produced, read from the build itself rather than by resolving
    # the mutable tag afterwards, which another build could have moved.
    iid = Tempfile.new("shotgun-iid-")
    begin
      file.write(text)
      file.close
      iid.close
      built = runner.(["podman", "build", "-t", tag, "-f", file.path, "--iidfile", iid.path, repo_dir])
      raise Shotgun::Error, "failed to build #{rel_path}: #{built.err.strip}" unless built.status.zero?

      id = File.read(iid.path).strip
      unless id.match?(IMAGE_ID)
        raise Shotgun::Error, "failed to build #{rel_path}: podman reported no image ID (got #{id.inspect})"
      end

      verify(id, path: rel_path, runner: runner)
    ensure
      file.close unless file.closed?
      file.unlink
      iid.unlink
    end
  end

  # @see Verify#verify
  def self.verify(image_id, path:, runner: method(:shell))
    Verify.verify(image_id, path: path, runner: runner)
  end

  # Reads and vets the repo Containerfile without building anything: resolves
  # it inside the repo, reads the exact bytes, hashes and contract-checks them.
  # This one snapshot is what the approval prompt shows, what the approval
  # record persists, and what build later rechecks against. Pure host file
  # access, no podman. A text check, not proof: only build's verify sees the
  # built image's actual ids.
  #
  # @param repo_dir [String]  @param rel_path [String]
  # @return [Hash{Symbol => String}] {path:, digest:, text:}
  # @raise [Shotgun::Error] as build's early checks
  def self.snapshot(repo_dir, rel_path)
    abs = resolve_containerfile(repo_dir, rel_path)
    text = read_containerfile(abs, rel_path)
    validate_contract(text, path: rel_path)
    {path: rel_path, digest: digest(text), text: text}
  end

  # @see Containerfile#digest
  def self.digest(text) = Containerfile.digest(text)

  # @see Containerfile#instructions
  def self.instructions(text) = Containerfile.instructions(text)

  # @see Containerfile#validate_contract
  def self.validate_contract(text, path:) = Containerfile.validate_contract(text, path: path)

  # Runs the argv and returns its Result. Raises instead of inventing a status
  # when podman can't run at all (no podman on PATH), and when podman was
  # killed by a signal — a signaled run's exit status is nil, which .to_i would
  # otherwise silently read as success.
  #
  # @param argv [Array<String>]
  # @return [Result]
  # @raise [Shotgun::Error] when the program is missing or was signaled
  def self.shell(argv)
    out, err, status = Open3.capture3(*argv)
    raise Shotgun::Error, "#{argv.first} was killed by signal #{status.termsig}: #{err.strip}" if status.termsig

    Result.new(status.exitstatus, out, err)
  rescue Errno::ENOENT => e
    raise Shotgun::Error, "could not run #{argv.first}: #{e.message}"
  end

  # The containerfile key comes from .pi-sandbox — the writable workspace, so
  # untrusted. The path must stay inside the repo even through symlinks: no
  # absolute paths, no ../ escape, no link out of the repo. (The build context
  # is the repo root anyway, but the read happens host-side, so this check is
  # what contains it.)
  #
  # @param repo_dir [String]  @param rel_path [String]
  # @return [String] the resolved absolute path inside the repo
  # @raise [Shotgun::Error] when the path would leave the repo or doesn't exist
  def self.resolve_containerfile(repo_dir, rel_path)
    root = begin
      File.realpath(File.expand_path(repo_dir))
    rescue Errno::ENOENT
      raise Shotgun::Error, "#{repo_dir}: repo directory not found"
    end
    inside = ->(p) { p.start_with?(root + File::SEPARATOR) }
    abs = File.expand_path(rel_path, root)
    raise Shotgun::Error, "#{rel_path}: containerfile must live inside the repo" unless inside.(abs)

    real = begin
      File.realpath(abs)
    rescue Errno::ENOENT
      raise Shotgun::Error, "#{rel_path}: containerfile not found"
    end
    raise Shotgun::Error, "#{rel_path}: containerfile must live inside the repo" unless inside.(real)

    real
  end

  # @param abs [String] resolved absolute path  @param rel_path [String]
  # @return [String] the file content
  # @raise [Shotgun::Error] when unreadable (missing, a directory, permissions)
  def self.read_containerfile(abs, rel_path)
    File.read(abs)
  rescue Errno::EISDIR, Errno::EACCES, Errno::ENOENT => e
    raise Shotgun::Error, "#{rel_path}: containerfile not readable: #{e.message}"
  end
end

require_relative "images/containerfile"
require_relative "images/diff"
require_relative "images/verify"
