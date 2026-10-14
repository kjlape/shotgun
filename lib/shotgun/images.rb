require_relative "error"
require_relative "launch"
require_relative "slug"
require "digest"
require "json"
require "open3"
require "tempfile"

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

  # A heredoc opener (`<<EOF`, `<<-"EOF"`): podman supports them, the
  # instruction parser does not model them, so their presence switches the
  # approval prompt to the verbatim recipe. A false match only costs a more
  # literal prompt.
  HEREDOC = /<<-?["']?[A-Za-z_][\w.-]*/
  # What podman's --iidfile holds for a built image.
  IMAGE_ID = /\Asha256:[0-9a-f]{64}\z/

  # The verification probe's podman run flags: strictly less than any launch
  # profile gets — no mounts at all (so no host path, protected dir or socket
  # can be reached), no network, every capability dropped, no privilege gain,
  # a read-only root, never a pull (the ID is local), removed on exit, and
  # killed after PROBE_TIMEOUT seconds so a wedged image can't hang the CLI.
  PROBE_TIMEOUT = 30
  PROBE_FLAGS = ["--rm", "--pull=never", "--network=none", "--cap-drop=all",
                 "--security-opt=no-new-privileges", "--read-only",
                 "--timeout=#{PROBE_TIMEOUT}", "--entrypoint=/bin/sh"].freeze
  # Four lines out: uid, gid, user name, and whether the entrypoint is an
  # executable file for that user. Only sh builtins (test, printf) and id.
  PROBE_SCRIPT = <<~SH.freeze
    printf '%s\\n' "$(id -u)" "$(id -g)" "$(id -un 2>/dev/null)"
    if [ -f #{ENTRYPOINT} ] && [ -x #{ENTRYPOINT} ]; then echo executable; else echo missing; fi
  SH

  # The instructions podman's parser reads heredocs for; elsewhere `<<EOF` is
  # literal text.
  HEREDOC_INSTRUCTIONS = %w[RUN COPY ADD].freeze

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
  # instead of a podman error — and rechecks the exact bytes against the
  # approved snapshot immediately before podman runs. The context is the repo
  # root so COPY of repo files works; podman pulls FROM base images itself.
  # The recheck catches a stale plan — the file lives in the writable
  # workspace, so bytes approved at the prompt may no longer match disk — but
  # a digest check of a writable path cannot by itself close the window to
  # podman's own read of that path: the recipe could be edited between the
  # check and podman opening it. So the build never hands podman the
  # writable original — the validated bytes are copied to a private 0600
  # tempfile outside the repo, and that copy is what podman reads. Approval
  # is of exact bytes, and bytes approved are the bytes built, whatever
  # happens to the original afterwards (the next run's recheck re-prompts).
  #
  # The image is tagged repo_image, but what build returns — and what the
  # launch should run — is the built image's immutable ID, verified against
  # the contract (verify) before it is returned: a mutable tag could be moved
  # between the check and the launch.
  #
  # @param repo_dir [String]
  # @param rel_path [String] containerfile key as written in .pi-sandbox
  # @param approved [Hash{Symbol => String}] the snapshot the request approved:
  #   :path (as written) and :digest (SHA-256 hex of the approved bytes) — the
  #   Plan's containerfile metadata
  # @param runner [#call(Array<String>) -> [Integer, String, String]] shell
  #   seam as in verify; tests inject a fake so no podman ever runs
  # @return [String] the verified image ID ("sha256:<hex>")
  # @raise [Shotgun::Error] when the path escapes the repo, the file is
  #   missing or unreadable, the bytes changed since approval, it breaks the
  #   contract (the message names the expectation, e.g. "sandbox/Containerfile:
  #   must run as user 'dev' with uid/gid 65535 (found: USER app)"), the
  #   build fails, or the built image breaks the contract (verify)
  def self.build(repo_dir, rel_path, approved:, runner: method(:shell))
    abs = resolve_containerfile(repo_dir, rel_path)
    text = read_containerfile(abs, rel_path)
    if approved[:path] != rel_path || digest(text) != approved[:digest]
      raise Shotgun::Error, "#{rel_path}: containerfile changed since approval — " \
                            "run shotgun again to review the new content"
    end
    validate_contract(text, path: rel_path)

    tag = repo_image(repo_dir)
    # The private copy podman reads instead of the writable original (see
    # above): a Tempfile — 0600 by construction, outside the repo — flushed by
    # close before podman opens the path, and unlinked on every exit: success,
    # failed build, anything raised in between. The original is left as-is;
    # the context stays the repo root.
    file = Tempfile.new("shotgun-containerfile-")
    # podman writes the built image's ID here (--iidfile): the identity of
    # exactly what this build produced, read from the build itself rather
    # than by resolving the mutable tag afterwards, which another build of
    # the same repo could have moved in between.
    iid = Tempfile.new("shotgun-iid-")
    begin
      file.write(text)
      file.close
      iid.close
      status, err = runner.(["podman", "build", "-t", tag, "-f", file.path, "--iidfile", iid.path, repo_dir])
      raise Shotgun::Error, "failed to build #{rel_path}: #{err.strip}" unless status.zero?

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

  # Verifies the built image itself against the contract — what the text
  # preflight cannot see: inherited base-image metadata, the uid/gid `dev`
  # actually got, and whether the entrypoint exists and is executable. Two
  # steps, both on the immutable image ID, never the mutable tag:
  #
  # 1. Metadata (`podman image inspect`): Config.User names dev (or
  #    65535[:65535]), Config.WorkingDir is /workspace, and Config.Entrypoint
  #    is exactly [ENTRYPOINT]. Exactly, not just a first element: a shell-form
  #    ENTRYPOINT becomes ["/bin/sh", "-c", …], which drops the launch
  #    command, and extra arguments would run before it.
  # 2. A probe container of that ID (PROBE_FLAGS: no mounts, no network, no
  #    capabilities, no-new-privileges, read-only root, removed on exit, a
  #    hard timeout) that overrides the entrypoint with the image's /bin/sh to
  #    print `id -u`, `id -g`, `id -un` and whether ENTRYPOINT is an
  #    executable file — as the image's own configured user, the user the
  #    launch starts as. It runs inside a container, never on the host, with
  #    strictly less than the real launch gets, so verifying adds no reach.
  #    The answers come from the image's own sh and id: a correctness check
  #    against mistakes, not an attestation — an image that lies about itself
  #    gains nothing, since the launch still applies the same sandbox. An
  #    image without a working sh/id fails closed.
  #
  # @param image_id [String] "sha256:<64 hex>" from the build's iidfile
  # @param path [String] the containerfile as written, for error messages
  # @param runner [#call(Array<String>) -> [Integer, String, String]] shell
  #   seam returning [exit status, stderr, stdout]; tests inject a fake
  # @return [String] image_id, verified
  # @raise [Shotgun::Error] naming the unmet expectation, e.g.
  #   "sandbox/Containerfile: built image's user must have uid/gid 65535
  #   (found: uid 1000, gid 1000)", or when it could not be checked at all
  def self.verify(image_id, path:, runner: method(:shell))
    check_image_config(inspect_config(image_id, path, runner), path)
    check_probe(probe(image_id, path, runner), path)
    image_id
  end

  # Reads and vets the repo Containerfile without building anything: resolves
  # it inside the repo (containment), reads the exact bytes, hashes and
  # contract-checks them. This one snapshot is what the approval prompt shows,
  # what the approval record persists, and what build later rechecks against —
  # a single read, so plan, prompt and build all speak about the same bytes.
  # Pure host file access, no podman; the dry run's only containerfile work.
  # A text check, not proof: it sees instructions, not the built image's
  # actual filesystem ids — a `USER dev` whose own adduser line maps dev to a
  # different uid still passes here, and only build's verify catches it.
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

  # Stable digest of the Containerfile's exact bytes (SHA-256 hex): the
  # approval record persists it, and build refuses to run podman when the
  # file's digest no longer matches — any byte change re-prompts.
  # @param text [String]
  # @return [String] 64-char lowercase hex
  def self.digest(text)
    Digest::SHA256.hexdigest(text)
  end

  # The instruction lines shown on the first-approval prompt: one per logical
  # instruction (continuations joined), comment and blank lines dropped,
  # names upcased. The user grants these exact lines. A recipe with a heredoc
  # is shown verbatim instead (every non-blank line as written): the parser
  # does not model heredoc bodies, whose `#` lines are content rather than
  # comments, and a faithful raw recipe beats a tidy list that omits a step.
  # @param text [String]
  # @return [Array<String>] e.g. ["FROM docker.io/library/alpine:3.24", "USER dev"]
  def self.instructions(text)
    return text.lines(chomp: true).reject { |line| line.strip.empty? } if text.match?(HEREDOC)

    parsed_instructions(text).map { |name, value| "#{name} #{value}".strip.gsub(/\s+/, " ") }
  end

  # Unified-diff-style change lines between the approved text and the current
  # text, in file order: "+ ..." for lines only in the new text, "- ..." for
  # lines only in the old one (within each changed run, added lines first),
  # and "  ..." for every unchanged line as context. Order-sensitive (a
  # longest-common-subsequence line diff) because RUN order is behavior: a
  # multiset diff sees a moved line on both sides and reports nothing for it,
  # so a swap riding along with any addition or deletion would show only the
  # harmless line. Here a moved line always shows as removed at its old place
  # and added at its new one, with CONTEXT unchanged lines around each end so
  # the reviewer sees what it now runs before and after. Longer unchanged
  # stretches collapse to one ELISION marker, so a one-line edit in a long
  # recipe isn't buried in the whole file. The diff only has to be honest,
  # never minimal, since the digest, not the diff, is what gets approved.
  # Texts differing only in line endings diff to nothing but context, so that
  # case renders both sides whole instead.
  # @param old_text [String] the approved bytes  @param new_text [String] the current bytes
  # @return [Array<String>] empty only when the texts are equal
  def self.changes(old_text, new_text)
    return [] if old_text == new_text

    old_lines = old_text.to_s.lines(chomp: true)
    new_lines = new_text.to_s.lines(chomp: true)
    diff = line_diff(old_lines, new_lines)
    return trim_context(diff) unless diff.all? { |line| line.start_with?("  ") }

    new_lines.map { |line| "+ #{line}" } + old_lines.map { |line| "- #{line}" }
  end

  # Unchanged lines kept on each side of a changed run in the re-approval diff.
  CONTEXT = 3

  # Stands in for an elided stretch of unchanged lines. Starting with "@@"
  # keeps it from reading as a recipe line in the prompt: it carries none of
  # the "+ "/"- "/"  " prefixes, isn't a Containerfile instruction or comment,
  # and echoes the hunk header reviewers know from unified diff.
  ELISION = "@@ %d unchanged lines @@"

  # Checks the image contract against the Containerfile text. Pure and cheap,
  # so the scaffold (slice 04) can verify its template with the same check.
  # Effective-value based, stage-aware: each FROM resets the tracked values,
  # because only the LAST stage's USER/WORKDIR/ENTRYPOINT reach the image the
  # launcher runs — an earlier stage's directive (or a comment mentioning one)
  # proves nothing about the final image. WORKDIR accumulates within a stage
  # (relative entries join the previous workdir), so the check resolves to the
  # final directory. Heredoc bodies are content, not instructions, so they
  # are skipped (a `USER dev` line inside `RUN <<EOF … EOF` proves nothing).
  # Text limits it honestly: "USER dev" is matched by name/number, not by
  # what the adduser line actually assigned — build verifies the built image
  # itself (verify) for that.
  #
  # @param text [String] the Containerfile content
  # @param path [String] the path as written, for error messages
  # @return [Hash] the effective {user:, workdir:, entrypoint:} it found
  # @raise [Shotgun::Error] naming the broken expectation
  def self.validate_contract(text, path:)
    user = workdir = entrypoint = nil
    parsed_instructions(text, heredocs: true).each do |name, value|
      case name
      when "FROM"
        # a FROM starts a new stage built from its base image: whatever an
        # earlier stage set says nothing about the image that actually runs,
        # so only the final stage's values must satisfy the contract
        user = workdir = entrypoint = nil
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

  # Runs the argv and returns [exit status, stderr, stdout] — stdout last, so
  # callers that only need the status and stderr destructure two. Raises
  # instead of inventing a status when podman can't run at all (no podman on
  # PATH), and when podman was killed by a signal — a signaled run's exit
  # status is nil, which .to_i would otherwise silently read as success.
  #
  # @param argv [Array<String>]
  # @return [Array(Integer, String, String)] [exit status, stderr, stdout]
  # @raise [Shotgun::Error] when the program is missing or was signaled
  def self.shell(argv)
    out, err, status = Open3.capture3(*argv)
    raise Shotgun::Error, "#{argv.first} was killed by signal #{status.termsig}: #{err.strip}" if status.termsig

    [status.exitstatus, err, out]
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

  # Splits the text into logical [instruction, value] pairs the way podman
  # reads a Containerfile, so the approval list shows every step podman runs:
  # comment lines (first non-blank character `#`) and blank lines are removed
  # *before* continuations are joined — they neither continue nor end an
  # instruction, so a comment ending in the marker cannot swallow the real
  # instruction after it. The continuation marker is a trailing escape
  # character (backslash, or the `# escape=` directive's), optionally followed
  # by blanks; it is checked on the raw line and only then stripped, so an
  # instruction may span any number of lines, and one still continuing at
  # end-of-file is still an instruction (podman runs it). The pair form the
  # contract check and the prompt-line form build on.
  #
  # With heredocs: true (the contract check) heredoc bodies are skipped: after
  # a RUN/COPY/ADD — the only instructions podman's parser gives heredocs —
  # whose logical line opens one or more (`<<EOF`, `<<-EOF`, `<<"EOF"`), the
  # following raw lines are body content, not instructions, up to each
  # opener's terminator in turn (`<<-` also allows leading tabs before it).
  # Without this a body line such as `USER dev` would count as a directive.
  # An unterminated heredoc swallows the rest of the file, which can only make
  # the contract check fail (closed), never pass. The prompt-line form keeps
  # the default: a recipe with a heredoc is shown verbatim anyway.
  # @param text [String]
  # @param heredocs [Boolean] skip heredoc bodies
  # @return [Array<Array<String>>] [UPCASED instruction, value]
  def self.parsed_instructions(text, heredocs: false)
    marker = /#{Regexp.escape(escape_character(text))}[ \t]*\z/
    out = []
    buffer = nil
    pending = [] # heredoc terminators still to consume, in order: [word, dash]
    flush = lambda do
      name, value = buffer.to_s.strip.split(/\s+/, 2)
      if name
        out << [name.upcase, value.to_s.strip]
        pending.concat(heredoc_terminators(value.to_s)) if heredocs && HEREDOC_INSTRUCTIONS.include?(name.upcase)
      end
      buffer = nil
    end
    text.each_line do |raw|
      line = raw.sub(/\r?\n\z/, "")
      unless pending.empty?
        word, dash = pending.first
        pending.shift if (dash ? line.sub(/\A\t+/, "") : line) == word
        next
      end
      next if line.strip.empty? || line.lstrip.start_with?("#")

      continuing = line.match?(marker)
      fragment = line.sub(marker, "")
      buffer = buffer ? "#{buffer} #{fragment}" : fragment
      flush.call unless continuing
    end
    flush.call if buffer
    out
  end

  # The continuation character: a `# escape=` parser directive (backslash or
  # backtick) may change it, but only among the directive lines at the very
  # top of the file — podman stops reading directives at the first line that
  # is not one, after which `# escape=` is an ordinary comment.
  # @param text [String]
  # @return [String] "\\" or "`"
  def self.escape_character(text)
    text.each_line do |raw|
      directive = raw.match(/\A#[ \t]*([a-zA-Z][a-zA-Z0-9]*)[ \t]*=[ \t]*(\S+)[ \t]*\r?\n?\z/)
      break unless directive
      return directive[2] if directive[1].casecmp?("escape") && ["\\", "`"].include?(directive[2])
    end
    "\\"
  end
  private_class_method :escape_character

  # The heredoc terminators a logical instruction line opens, in order: each
  # unquoted-word `<<WORD`, `<<-WORD`, `<<"WORD"` or `<<'WORD'` (optionally
  # after an fd number). An opener glued to other text (`"<<EOF"`, `a<<b`)
  # is not one, as in podman's word-based parser.
  # @param value [String] the instruction's arguments
  # @return [Array<Array(String, Boolean)>] [terminator word, dash form?]
  def self.heredoc_terminators(value)
    value.scan(/(?:\A|\s)\d*<<(-?)(["']?)([A-Za-z_][\w.-]*)\2(?=\s|\z)/).map do |dash, _quote, word|
      [word, !dash.empty?]
    end
  end
  private_class_method :heredoc_terminators

  # LCS line diff of old against new: walks both in order, emitting common
  # lines as "  " context and flushing each changed run as its "+" lines then
  # its "-" lines. Containerfiles are small, so the O(n*m) suffix table is fine.
  # @param old_lines [Array<String>]  @param new_lines [Array<String>]
  # @return [Array<String>] "+ "/"- "/"  " lines; only context when the arrays are equal
  def self.line_diff(old_lines, new_lines)
    # lcs[i][j]: length of the LCS of old_lines[i..] and new_lines[j..]
    lcs = Array.new(old_lines.size + 1) { Array.new(new_lines.size + 1, 0) }
    (old_lines.size - 1).downto(0) do |i|
      (new_lines.size - 1).downto(0) do |j|
        lcs[i][j] = if old_lines[i] == new_lines[j]
                      lcs[i + 1][j + 1] + 1
                    else
                      [lcs[i + 1][j], lcs[i][j + 1]].max
                    end
      end
    end

    out = []
    added = []
    removed = []
    flush = lambda do
      out.concat(added.map { |line| "+ #{line}" }, removed.map { |line| "- #{line}" })
      added.clear
      removed.clear
    end
    i = j = 0
    while i < old_lines.size || j < new_lines.size
      if i < old_lines.size && j < new_lines.size && old_lines[i] == new_lines[j]
        flush.call
        out << "  #{old_lines[i]}"
        i += 1
        j += 1
      elsif j >= new_lines.size || (i < old_lines.size && lcs[i + 1][j] >= lcs[i][j + 1])
        removed << old_lines[i]
        i += 1
      else
        added << new_lines[j]
        j += 1
      end
    end
    flush.call
    out
  end
  private_class_method :line_diff

  # Keeps CONTEXT context lines around each changed run of a line_diff result
  # and replaces each longer unchanged stretch with an ELISION marker, as
  # unified diff does; windows that overlap or touch merge. A one-line gap is
  # shown rather than elided, since the marker would save nothing.
  # @param diff [Array<String>] line_diff output with at least one change
  # @return [Array<String>]
  def self.trim_context(diff)
    keep = Array.new(diff.size, false)
    diff.each_with_index do |line, index|
      next if line.start_with?("  ")

      ([index - CONTEXT, 0].max..[index + CONTEXT, diff.size - 1].min).each { |k| keep[k] = true }
    end

    out = []
    index = 0
    while index < diff.size
      if keep[index]
        out << diff[index]
        index += 1
        next
      end
      stop = index
      stop += 1 while stop < diff.size && !keep[stop]
      out.concat(stop - index == 1 ? [diff[index]] : [format(ELISION, stop - index)])
      index = stop
    end
    out
  end
  private_class_method :trim_context

  # @return [Hash] the image's Config from `podman image inspect`
  # @raise [Shotgun::Error] when podman can't inspect it or answers garbage
  def self.inspect_config(image_id, path, runner)
    status, err, out = runner.(["podman", "image", "inspect", "--format", "json", image_id])
    raise Shotgun::Error, "#{path}: could not inspect the built image #{image_id}: #{err.to_s.strip}" unless status.zero?

    config = JSON.parse(out.to_s).first&.fetch("Config", nil)
    raise JSON::ParserError, "no Config" unless config.is_a?(Hash)

    config
  rescue JSON::ParserError, NoMethodError, TypeError => e
    raise Shotgun::Error, "#{path}: could not read the built image's metadata: #{e.message}"
  end
  private_class_method :inspect_config

  # @param config [Hash] image Config  @param path [String]
  # @raise [Shotgun::Error] naming the first unmet metadata expectation
  def self.check_image_config(config, path)
    user = config["User"].to_s
    unless user_matches?(user)
      raise Shotgun::Error, "#{path}: built image must run as user '#{USER}' with uid/gid #{UID} " \
                            "(found: #{user.empty? ? "no user (root)" : "user #{user}"})"
    end
    workdir = config["WorkingDir"].to_s
    unless workdir == WORKDIR
      raise Shotgun::Error, "#{path}: built image must have working directory #{WORKDIR} " \
                            "(found: #{workdir.empty? ? "none" : workdir})"
    end
    entrypoint = config["Entrypoint"]
    return if entrypoint == [ENTRYPOINT]

    raise Shotgun::Error, "#{path}: built image must have entrypoint [\"#{ENTRYPOINT}\"] in exec form " \
                          "(found: #{entrypoint.nil? || entrypoint.empty? ? "none" : JSON.generate(entrypoint)})"
  end
  private_class_method :check_image_config

  # @return [Array<String>] the probe's four answer lines
  # @raise [Shotgun::Error] when the probe can't run (fail closed)
  def self.probe(image_id, path, runner)
    status, err, out = runner.(["podman", "run", *PROBE_FLAGS, image_id, "-c", PROBE_SCRIPT])
    lines = out.to_s.lines(chomp: true)
    return lines if status.zero? && lines.size == 4 && lines[0].match?(/\A\d+\z/) && lines[1].match?(/\A\d+\z/)

    detail = [err, out].map { |s| s.to_s.strip }.reject(&:empty?).join(" / ")
    detail = "exit #{status}" if detail.empty?
    raise Shotgun::Error, "#{path}: could not verify the built image's user and entrypoint " \
                          "(the check runs /bin/sh and id inside the image): #{detail}"
  end
  private_class_method :probe

  # @param lines [Array<String>] uid, gid, name, entrypoint state  @param path [String]
  # @raise [Shotgun::Error] naming the first unmet expectation
  def self.check_probe(lines, path)
    uid, gid, name, entry = lines
    unless uid == UID.to_s && gid == GID.to_s
      raise Shotgun::Error, "#{path}: built image's user must have uid/gid #{UID} (found: uid #{uid}, gid #{gid})"
    end
    unless name == USER
      raise Shotgun::Error, "#{path}: built image's uid #{UID} must be named '#{USER}' in its user database " \
                            "(found: #{name.to_s.empty? ? "no entry" : name})"
    end
    return if entry == "executable"

    raise Shotgun::Error, "#{path}: built image's entrypoint #{ENTRYPOINT} is missing or not executable " \
                          "by '#{USER}'"
  end
  private_class_method :check_probe

  # Config.User accepts what check_user accepts from a USER line.
  # @param user [String]
  # @return [Boolean]
  def self.user_matches?(user)
    name, group = user.strip.split(":")
    [USER, UID.to_s].include?(name) && (group.nil? || group.empty? || [USER, GID.to_s].include?(group))
  end
  private_class_method :user_matches?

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
