require "json"

module Shotgun
  class Error < StandardError; end

  # A refusal a supervisor can tell from any other: exit 2 like every
  # refusal, plus a stable token (and its details) on the --events exit
  # record, so a runner can react without parsing the message.
  #   refusal  stable token, e.g. "profile_not_allowed", "profile_widening",
  #            "git_needs_repo_profile"
  #   details  extra exit-record fields (String keys)
  class Refused < Error
    attr_reader :refusal, :details

    def initialize(message, refusal:, details: {})
      super(message)
      @refusal = refusal
      @details = details
    end

    # @return [Hash] the fields merged into the exit record
    def fields
      {"refusal" => refusal}.merge(details)
    end
  end

  # A headless launch needs a human's approval (see Approval.check). Its own
  # class so the CLI can give it a dedicated exit code and a machine-readable
  # reason instead of folding it into the generic refusal.
  #   reason  stable token: "request_not_approved" or "profile_change_not_approved"
  #   repo    real path of the repo
  #   lines   the unapproved request, one privilege per line
  class ApprovalRequired < Error
    # Exit status of a headless launch that needs approval. 75 (EX_TEMPFAIL:
    # "try again later") sits clear of 0, 2 (usage/refusal) and 3 (launch
    # failure); the agent's own exit status passes through on a normal launch,
    # so no code is free of that, but this one is not a common command status.
    EXIT_CODE = 75

    attr_reader :reason, :repo, :lines

    def initialize(message, reason:, repo:, lines:)
      super(message)
      @reason = reason
      @repo = repo
      @lines = lines
    end

    # @return [String] one JSON object on one line, for a supervisor to parse
    def to_json_line
      JSON.generate("headless" => "approval_required", "reason" => reason, "repo" => repo,
                    "requests" => lines, "exit_code" => EXIT_CODE)
    end
  end
end
