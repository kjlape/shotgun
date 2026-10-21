class Shotgun::Images
  # Checks a built image against the image contract — what the text check
  # cannot see: inherited base-image metadata, the uid/gid `dev` actually got,
  # and whether the entrypoint exists and is executable.
  module Verify
    extend self

    # The probe's podman run flags: strictly less than any launch profile gets
    # — no mounts (so no host path, protected dir or socket is reachable), no
    # network, every capability dropped, no privilege gain, a read-only root,
    # never a pull (the ID is local), removed on exit, and killed after
    # PROBE_TIMEOUT seconds so a wedged image can't hang the CLI.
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

    # Two steps, both on the immutable image ID, never the mutable tag:
    #
    # 1. Metadata (`podman image inspect`): Config.User names dev (or
    #    65535[:65535]), Config.WorkingDir is /workspace, and Config.Entrypoint
    #    is exactly [ENTRYPOINT]. Exactly, not just a first element: a
    #    shell-form ENTRYPOINT becomes ["/bin/sh", "-c", …], which drops the
    #    launch command, and extra arguments would run before it.
    # 2. A probe container (PROBE_FLAGS) that overrides the entrypoint with the
    #    image's /bin/sh to print `id -u`, `id -g`, `id -un` and whether
    #    ENTRYPOINT is an executable file, as the image's own configured user.
    #    It has strictly less reach than the real launch. The answers come from
    #    the image's own sh and id, so this is a correctness check, not an
    #    attestation: an image that lies about itself gains nothing, since the
    #    launch applies the same sandbox. An image without a working sh/id
    #    fails closed.
    #
    # @param image_id [String] "sha256:<64 hex>" from the build's iidfile
    # @param path [String] the containerfile as written, for error messages
    # @param runner [#call(Array<String>) -> Images::Result] shell seam
    # @return [String] image_id, verified
    # @raise [Shotgun::Error] naming the unmet expectation, e.g.
    #   "sandbox/Containerfile: built image's user must have uid/gid 65535
    #   (found: uid 1000, gid 1000)", or when it could not be checked at all
    def verify(image_id, path:, runner:)
      check_image_config(inspect_config(image_id, path, runner), path)
      check_probe(probe(image_id, path, runner), path)
      image_id
    end

    private

    # @return [Hash] the image's Config from `podman image inspect`
    def inspect_config(image_id, path, runner)
      result = runner.(["podman", "image", "inspect", "--format", "json", image_id])
      unless result.status.zero?
        raise Shotgun::Error, "#{path}: could not inspect the built image #{image_id}: #{result.err.to_s.strip}"
      end

      config = JSON.parse(result.out.to_s).first&.fetch("Config", nil)
      raise JSON::ParserError, "no Config" unless config.is_a?(Hash)

      config
    rescue JSON::ParserError, NoMethodError, TypeError => e
      raise Shotgun::Error, "#{path}: could not read the built image's metadata: #{e.message}"
    end

    def check_image_config(config, path)
      user = config["User"].to_s
      unless Containerfile.contract_user?(user)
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

    # @return [Array<String>] the probe's four answer lines
    # @raise [Shotgun::Error] when the probe can't run (fail closed)
    def probe(image_id, path, runner)
      result = runner.(["podman", "run", *PROBE_FLAGS, image_id, "-c", PROBE_SCRIPT])
      lines = result.out.to_s.lines(chomp: true)
      return lines if result.status.zero? && lines.size == 4 && lines[0].match?(/\A\d+\z/) && lines[1].match?(/\A\d+\z/)

      detail = [result.err, result.out].map { |s| s.to_s.strip }.reject(&:empty?).join(" / ")
      detail = "exit #{result.status}" if detail.empty?
      raise Shotgun::Error, "#{path}: could not verify the built image's user and entrypoint " \
                            "(the check runs /bin/sh and id inside the image): #{detail}"
    end

    # @param lines [Array<String>] uid, gid, name, entrypoint state
    def check_probe(lines, path)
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
  end
end
