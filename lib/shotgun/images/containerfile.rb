class Shotgun::Images
  # Text-level reading of a Containerfile: the logical instruction list the
  # approval prompt shows and the contract check against the image contract.
  module Containerfile
    extend self

    # A heredoc opener (`<<EOF`, `<<-"EOF"`): podman supports them, the
    # instruction parser does not model them, so their presence switches the
    # approval prompt to the verbatim recipe. A false match only costs a more
    # literal prompt.
    HEREDOC = /<<-?["']?[A-Za-z_][\w.-]*/

    # The instructions podman's parser reads heredocs for; elsewhere `<<EOF`
    # is literal text.
    HEREDOC_INSTRUCTIONS = %w[RUN COPY ADD].freeze

    # Stable digest of the exact bytes (SHA-256 hex): any byte change
    # re-prompts and makes build refuse a stale approval.
    # @param text [String]
    # @return [String] 64-char lowercase hex
    def digest(text)
      Digest::SHA256.hexdigest(text)
    end

    # The instruction lines shown on the first-approval prompt: one per logical
    # instruction (continuations joined), comment and blank lines dropped,
    # names upcased. A recipe with a heredoc is shown verbatim instead: the
    # parser does not model heredoc bodies, whose `#` lines are content rather
    # than comments, and a faithful raw recipe beats a tidy list that omits a
    # step.
    # @param text [String]
    # @return [Array<String>] e.g. ["FROM docker.io/library/alpine:3.24", "USER dev"]
    def instructions(text)
      return text.lines(chomp: true).reject { |line| line.strip.empty? } if text.match?(HEREDOC)

      parsed_instructions(text).map { |name, value| "#{name} #{value}".strip.gsub(/\s+/, " ") }
    end

    # Checks the image contract against the Containerfile text. Stage-aware:
    # each FROM resets the tracked values, because only the LAST stage's
    # USER/WORKDIR/ENTRYPOINT reach the image the launcher runs. A text check,
    # not proof: "USER dev" is matched by name/number, not by what the adduser
    # line actually assigned — Verify checks the built image for that.
    #
    # @param text [String] the Containerfile content
    # @param path [String] the path as written, for error messages
    # @return [Hash] the effective {user:, workdir:, entrypoint:} it found
    # @raise [Shotgun::Error] naming the broken expectation
    def validate_contract(text, path:)
      user = workdir = entrypoint = nil
      parsed_instructions(text, heredocs: true).each do |name, value|
        case name
        when "FROM" then user = workdir = entrypoint = nil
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

    # Whether a `USER` value (or an image's Config.User) names the contract
    # user: `dev` or the uid, optionally with the matching group. Quotes are
    # stripped.
    # @param user [String, nil]
    # @return [Boolean]
    def contract_user?(user)
      name, group = user.to_s.strip.split(":").map { |part| part.delete_prefix('"').delete_suffix('"') }
      [USER, UID.to_s].include?(name) && (group.nil? || group.empty? || [USER, GID.to_s].include?(group))
    end

    # Splits the text into logical [instruction, value] pairs the way podman
    # reads a Containerfile. Comment and blank lines are removed *before*
    # continuations are joined — they neither continue nor end an instruction,
    # so a comment ending in the marker cannot swallow the real instruction
    # after it. An instruction still continuing at end-of-file is still an
    # instruction (podman runs it).
    #
    # With heredocs: true, bodies are skipped: after a RUN/COPY/ADD whose
    # logical line opens one or more heredocs, the following raw lines are
    # content up to each opener's terminator in turn (`<<-` also allows leading
    # tabs). Otherwise a body line such as `USER dev` would count as a
    # directive. An unterminated heredoc swallows the rest of the file, which
    # can only make the contract check fail (closed).
    # @param text [String]
    # @param heredocs [Boolean] skip heredoc bodies
    # @return [Array<Array<String>>] [UPCASED instruction, value]
    def parsed_instructions(text, heredocs: false)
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

    private

    # The continuation character: a `# escape=` parser directive (backslash or
    # backtick) may change it, but only among the directive lines at the very
    # top of the file — podman stops reading directives at the first line that
    # is not one.
    # @return [String] "\\" or "`"
    def escape_character(text)
      text.each_line do |raw|
        directive = raw.match(/\A#[ \t]*([a-zA-Z][a-zA-Z0-9]*)[ \t]*=[ \t]*(\S+)[ \t]*\r?\n?\z/)
        break unless directive
        return directive[2] if directive[1].casecmp?("escape") && ["\\", "`"].include?(directive[2])
      end
      "\\"
    end

    # The heredoc terminators a logical instruction line opens, in order: each
    # unquoted-word `<<WORD`, `<<-WORD`, `<<"WORD"` or `<<'WORD'` (optionally
    # after an fd number). An opener glued to other text (`"<<EOF"`, `a<<b`) is
    # not one, as in podman's word-based parser.
    # @param value [String] the instruction's arguments
    # @return [Array<Array(String, Boolean)>] [terminator word, dash form?]
    def heredoc_terminators(value)
      value.scan(/(?:\A|\s)\d*<<(-?)(["']?)([A-Za-z_][\w.-]*)\2(?=\s|\z)/).map do |dash, _quote, word|
        [word, !dash.empty?]
      end
    end

    # Relative WORKDIR entries join the previous one, absolute ones replace it.
    def effective_workdir(current, value)
      File.expand_path(value, current || "/")
    end

    def check_user(user, path)
      return if contract_user?(user)

      found = user && !user.empty? ? "USER #{user}" : "no USER instruction"
      raise Shotgun::Error, "#{path}: must run as user '#{USER}' with uid/gid #{UID} (found: #{found})"
    end

    def check_workdir(workdir, path)
      return if workdir == WORKDIR

      found = workdir ? "WORKDIR #{workdir}" : "no WORKDIR instruction"
      raise Shotgun::Error, "#{path}: must set WORKDIR #{WORKDIR} (found: #{found})"
    end

    # The entrypoint is launcher plumbing, not a customization point: compose
    # mode needs the default script to start the nested engine, so the
    # effective entrypoint has to be exactly the contract's, in exec (JSON)
    # form with no extra arguments. Shell form would build as
    # ["/bin/sh", "-c", ...] and drop the launch command; Verify refuses that
    # after the build, so the text check refuses it before.
    def check_entrypoint(entrypoint, path)
      return if exec_form_entrypoint?(entrypoint)

      found = entrypoint && !entrypoint.empty? ? "ENTRYPOINT #{entrypoint}" : "no ENTRYPOINT instruction"
      raise Shotgun::Error, "#{path}: must declare ENTRYPOINT [\"#{ENTRYPOINT}\"] in exec form (found: #{found})"
    end

    # @param value [String, nil] the ENTRYPOINT value as written
    # @return [Boolean] true only for the JSON array [ENTRYPOINT], no arguments
    def exec_form_entrypoint?(value)
      JSON.parse(value.to_s.strip) == [ENTRYPOINT]
    rescue JSON::ParserError
      false
    end
  end
end
