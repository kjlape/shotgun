require_relative "error"
require_relative "launch"
require_relative "slug"
require "open3"

class Shotgun::Images
  # The image contract every repo Containerfile must satisfy: the sandbox
  # user, its uid/gid, and the working layout and entrypoint the launcher
  # relies on (compose mode starts the nested engine through the entrypoint,
  # so a substitute breaks it silently). These constants are the single
  # source of the contract — the scaffold (slice 04) builds its template
  # from them too, and Launch::AGENT_UID / ComposeLaunch::DEV_UID must stay
  # equal to UID/GID.
  USER = "dev"
  UID = Shotgun::Launch::AGENT_UID
  GID = Shotgun::Launch::AGENT_UID
  WORKDIR = "/workspace"
  ENTRYPOINT = "/usr/local/bin/shotgun-entrypoint"

  # Pulls a named image if it isn't present locally. One imperative shell for
  # podman image operations, shared by later sandbox-image-config slices.
  #
  # No-op when `podman image exists <image>` succeeds (exit 0); otherwise
  # `podman pull <image>`. A nonzero existence probe just means "missing" and
  # is not an error; a failed pull raises Shotgun::Error with the image name
  # and podman's own stderr so the CLI reports it instead of exec-ing an argv
  # podman would refuse.
  #
  # @param image [String, nil] the named image; nil or "" (absent key) is a
  #   no-op returning nil
  # @param runner [#call(Array<String>) -> [Integer, String]] shell seam: runs
  #   the argv and returns [exit status, stderr]. Defaults to Open3 capture3 of
  #   `podman`; tests inject a fake so no podman ever runs.
  # @return [String, nil] the image, or nil when absent
  # @raise [Shotgun::Error] when the pull fails, podman is missing, or podman
  #   was killed by a signal (see shell)
  def self.ensure_pulled(image, runner: method(:shell))
    return nil if image.nil? || image.empty?

    status, = runner.(["podman", "image", "exists", image])
    return image if status.zero?

    status, err = runner.(["podman", "pull", image])
    raise Shotgun::Error, "failed to pull image #{image}: #{err.strip}" unless status.zero?

    image
  end

  # Per-repo image tag: deterministic, one image per repo (no per-branch or
  # per-profile images). Reuses Slug's per-path slug, so two repos never
  # share a tag even when their basenames collide.
  # @param repo_dir [String]
  # @return [String] localhost/shotgun-<repo slug>:repo
  def self.repo_image(repo_dir)
    "localhost/#{Shotgun::Slug.state_volume(repo_dir)}:repo"
  end

  # Reads the repo Containerfile, checks the contract — a pure text check,
  # before any build, so a broken file fails with the named expectation
  # instead of a podman error — and builds. The context is the repo root so
  # COPY of repo files works; podman pulls FROM base images itself.
  #
  # @param repo_dir [String]
  # @param rel_path [String] containerfile key as written in .pi-sandbox
  # @param runner [#call(Array<String>) -> [Integer, String]] shell seam as in
  #   ensure_pulled; tests inject a fake so no podman ever runs
  # @return [String] the per-repo tag (repo_image)
  # @raise [Shotgun::Error] when the path escapes the repo, the file is
  #   missing or unreadable, it breaks the contract (the message names the
  #   expectation, e.g. "sandbox/Containerfile: must run as user 'dev' with
  #   uid/gid 65535 (found: USER app)"), or the build fails
  def self.build(repo_dir, rel_path, runner: method(:shell))
    abs = preflight(repo_dir, rel_path)
    tag = repo_image(repo_dir)
    status, err = runner.(["podman", "build", "-t", tag, "-f", abs, repo_dir])
    raise Shotgun::Error, "failed to build #{rel_path}: #{err.strip}" unless status.zero?

    tag
  end

  # Static contract check only: resolves and reads the Containerfile and
  # validates its text, building nothing. A preflight, not proof — it sees
  # instructions, not the built image's actual filesystem ids: a `USER dev`
  # whose own adduser line maps dev to a different uid still passes. The
  # dry run (SHOTGUN_NO_LAUNCH) uses this plus repo_image to plan a build
  # without running podman.
  #
  # @param repo_dir [String]  @param rel_path [String]
  # @return [String] the resolved absolute Containerfile path
  # @raise [Shotgun::Error] as build
  def self.preflight(repo_dir, rel_path)
    abs = resolve_containerfile(repo_dir, rel_path)
    validate_contract(read_containerfile(abs, rel_path), path: rel_path)
    abs
  end

  # Checks the image contract against the Containerfile text. Pure and cheap,
  # so the scaffold (slice 04) can verify its template with the same check.
  # Effective-value based: only the LAST USER/WORKDIR/ENTRYPOINT instruction
  # counts — an earlier directive or a comment mentioning one proves nothing,
  # and later stages override earlier ones. WORKDIR accumulates (relative
  # entries join the previous workdir), so the check resolves to the final
  # directory. Text limits it honestly: "USER dev" is matched by name/number,
  # not by what the adduser line actually assigned.
  #
  # @param text [String] the Containerfile content
  # @param path [String] the path as written, for error messages
  # @return [Hash] the effective {user:, workdir:, entrypoint:} it found
  # @raise [Shotgun::Error] naming the broken expectation
  def self.validate_contract(text, path:)
    user = workdir = entrypoint = nil
    instructions(text).each do |name, value|
      case name
      when "USER" then user = value
      when "WORKDIR" then workdir = effective_workdir(workdir, value)
      when "ENTRYPOINT" then entrypoint = value
      end
    end
    check_user(user, path)
    check_workdir(workdir, path)
    check_entrypoint(entrypoint, path)
    {user: user, workdir: workdir, entrypoint: entrypoint}
  end

  # Runs the argv and returns [exit status, stderr]. Raises instead of
  # inventing a status when podman can't run at all (no podman on PATH), and
  # when podman was killed by a signal — a signaled run's exit status is nil,
  # which .to_i would otherwise silently read as success.
  #
  # @param argv [Array<String>]
  # @return [Array(Integer, String)] [exit status, stderr]
  # @raise [Shotgun::Error] when the program is missing or was signaled
  def self.shell(argv)
    _, err, status = Open3.capture3(*argv)
    raise Shotgun::Error, "#{argv.first} was killed by signal #{status.termsig}: #{err.strip}" if status.termsig

    [status.exitstatus, err]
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

  # Splits the text into logical [instruction, value] pairs: backslash
  # continuations are joined, comment-only and blank lines are dropped.
  # @param text [String]
  # @return [Array<Array<String>>] [UPCASED instruction, value]
  def self.instructions(text)
    out = []
    buffer = nil
    text.each_line do |line|
      line = line.sub(/\r?\n\z/, "")
      # the trailing backslash sits at the end of the previous fragment, the
      # continuation may end one too
      buffer = buffer ? "#{buffer.sub(/\\\z/, '')} #{line.sub(/\\\z/, '')}" : line
      next if buffer.end_with?("\\")

      stripped = buffer.strip
      buffer = nil
      next if stripped.empty? || stripped.start_with?("#")

      name, value = stripped.split(/\s+/, 2)
      out << [name.upcase, value.to_s.strip] if name
    end
    out
  end

  # Relative WORKDIR entries join the previous one, absolute ones replace it.
  # @param current [String, nil]  @param value [String]
  # @return [String]
  def self.effective_workdir(current, value)
    File.expand_path(value, current || "/")
  end

  # @param user [String, nil]  @param path [String]
  # @raise [Shotgun::Error] naming the user expectation
  def self.check_user(user, path)
    name, group = user.to_s.strip.split(":").map { |part| part.delete_prefix('"').delete_suffix('"') }
    return if [USER, UID.to_s].include?(name) &&
              (group.nil? || group.empty? || [USER, GID.to_s].include?(group))

    found = user && !user.empty? ? "USER #{user}" : "no USER instruction"
    raise Shotgun::Error, "#{path}: must run as user '#{USER}' with uid/gid #{UID} (found: #{found})"
  end

  # @param workdir [String, nil]  @param path [String]
  # @raise [Shotgun::Error] naming the workdir expectation
  def self.check_workdir(workdir, path)
    return if workdir == WORKDIR

    found = workdir ? "WORKDIR #{workdir}" : "no WORKDIR instruction"
    raise Shotgun::Error, "#{path}: must set WORKDIR #{WORKDIR} (found: #{found})"
  end

  # The entrypoint is launcher plumbing, not a customization point: compose
  # mode needs the default script to start the nested engine, so the
  # effective entrypoint has to be exactly the contract's, in shell or JSON
  # form.
  # @param entrypoint [String, nil]  @param path [String]
  # @raise [Shotgun::Error] naming the entrypoint expectation
  def self.check_entrypoint(entrypoint, path)
    found = entrypoint && !entrypoint.empty? ? "ENTRYPOINT #{entrypoint}" : "no ENTRYPOINT instruction"
    unless first_entrypoint_arg(entrypoint) == ENTRYPOINT
      raise Shotgun::Error, "#{path}: must declare ENTRYPOINT #{ENTRYPOINT} (found: #{found})"
    end
  end

  # @param value [String, nil] shell or JSON-array ENTRYPOINT form
  # @return [String] its first argument, or "" when absent/empty
  def self.first_entrypoint_arg(value)
    v = value.to_s.strip
    return v.delete_prefix('"').delete_suffix('"') unless v.start_with?("[") && v.end_with?("]")

    v[1..-2].split(",", 2).first.to_s.strip.delete_prefix('"').delete_suffix('"')
  end
end
