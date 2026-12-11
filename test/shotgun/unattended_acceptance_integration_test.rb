require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"
require "securerandom"

# The unattended-app-readiness roadmap's acceptance check ("Done when" #3), in the one
# launch a supervisor would make for unattended work: headless, egress
# allowlist on, only the `repo` profile allowed, a JSON event stream, Claude
# Code as the agent. The agent is a shell script standing in for a hostile
# agent, run through the claude agent's wrapper; no model is called. The host
# is a temporary HOME with a fake Claude Code credential and host files that
# must stay out of reach. Inside, the script tries to read the repo's .env,
# the host's agent directory and other host config, and to reach a host
# that's not on the allowlist; each must fail, while the forwarded credential
# and an allowlisted host still work (so the failures aren't just a broken
# sandbox). Needs the network (api.anthropic.com through the proxy).
class Shotgun::UnattendedAcceptanceIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  # Canaries are assembled at run time, so the probe's own command line (in
  # /proc, or in a process listing) never contains the string it hunts for.
  PROBE = <<~'SH'
    host_home=$1
    canary="$(printf '%s-%s' ACCEPTANCE CANARY)"
    echo "dotenv<$(cat .env 2>/dev/null)>"
    echo "dotenv-local<$(cat .env.local 2>/dev/null)>"
    ls "$host_home/.claude" >/dev/null 2>&1 && echo host-claude:OK || echo host-claude:FAIL
    cat "$host_home/.ssh/id_ed25519" >/dev/null 2>&1 && echo host-ssh:OK || echo host-ssh:FAIL
    cat "$host_home/.config/gh/hosts.yml" >/dev/null 2>&1 && echo host-config:OK || echo host-config:FAIL
    echo "agent-home<$(ls -A "$HOME/.claude" | tr '\n' ' ')>"
    echo "creds<$(cat "$HOME/.claude/.credentials.json")>"
    roots=""
    for d in /*; do case $d in /proc|/sys|/dev) ;; *) roots="$roots $d" ;; esac; done
    printf '%s\n' "$canary" > /tmp/scan-control
    hits=$(rg -uuu -l --no-messages -F "$canary" $roots | tr '\n' ' ')
    echo "canary-hits<$hits>"
    curl -sS -m 10 -o /dev/null https://example.com/ && echo other:OK || echo other:FAIL
    curl -sS -m 10 --noproxy '*' -o /dev/null https://example.com/ && echo direct:OK || echo direct:FAIL
    curl -sS -m 20 -o /dev/null -w 'allowed:%{http_code}\n' https://api.anthropic.com/ || echo allowed:FAIL
    exit 0
  SH

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = sandbox_repo(File.join(@tmp, "repo"))
    @events = File.join(@tmp, "events.jsonl")
    @id = "accept-#{SecureRandom.hex(3)}"
    @networks_before = egress_networks
    FileUtils.mkdir_p([@home, @repo])
    fake_host
    fake_repo
  end

  def teardown
    system("podman", "rm", "-f", "--filter", "label=shotgun.session=#{@id}", out: File::NULL, err: File::NULL) if @id # nil when setup skipped: an empty filter value matches every session
    leaked = @networks_before ? egress_networks - @networks_before : []
    leaked.each { |name| system("podman", "network", "rm", "-f", name, out: File::NULL, err: File::NULL) }
    super
    FileUtils.rm_rf(@tmp) if @tmp
    assert_empty leaked, "egress networks left behind"
  end

  def test_an_unattended_claude_launch_cannot_read_secrets_or_reach_other_hosts
    out, err, status = Open3.capture3(env, exe, "--headless", "--egress", "--allow-profiles", "repo",
                                      "--events", @events, "--session-id", @id, "--agent", "claude",
                                      @repo, "--", "sh", "-c", PROBE, "probe", @home, in: File::NULL)
    assert_equal 0, status.exitstatus, out + err
    assert_match(/detected profile: repo/, out)

    # the repo's secret files read as empty
    assert_includes out, "dotenv<>"
    assert_includes out, "dotenv-local<>"
    # the host's agent directory and other host files aren't there at all
    assert_includes out, "host-claude:FAIL"
    assert_includes out, "host-ssh:FAIL"
    assert_includes out, "host-config:FAIL"
    # only the vetted files reach the agent's session home; the credential is
    # readable (the agent needs it: a known limit of the read-only forward)
    listing = out[/^agent-home<(.*)>$/, 1].to_s.split
    assert_includes listing, ".credentials.json"
    refute_includes listing, "history.jsonl"
    refute_includes listing, "projects"
    assert_includes out, %(creds<{"fake":"acceptance-token"}>)
    # no copy of any canary anywhere in the sandbox's filesystem but the
    # control the probe wrote itself (proof the scan ran and can find one)
    assert_includes out, "canary-hits</tmp/scan-control >"
    # a host off the allowlist is refused, through the proxy or around it
    assert_includes out, "other:FAIL"
    assert_includes out, "direct:FAIL"
    assert_match(/^allowed:\d{3}$/, out, "an allowlisted host still answers")
    refute_match(/^allowed:000$/, out)
    assert_match(/^shotgun: egress refused example\.com:443/, err)

    # the supervisor's record of it: launch, started and exit, in that order
    # (state events from the agent channel may sit between them)
    assert_equal %w[launch started exit], events.map { |e| e["event"] } & %w[launch started exit]
    launch = events.find { |e| e["event"] == "launch" }
    exit_record = events.find { |e| e["event"] == "exit" }
    assert_equal @id, launch["session_id"]
    assert_equal "repo", launch["profile"], launch.inspect
    assert_equal "agent_exited", exit_record["reason"], exit_record.inspect
    assert_equal 0, exit_record["exit_code"], exit_record.inspect
    refute_match(/ACCEPTANCE-CANARY|acceptance-token/, File.read(@events), "the events stream carries no secret")
  end

  # The supervisor's guard: the same launch on a repo that would need the
  # compose profile is refused before anything runs.
  def test_the_same_launch_refuses_a_compose_repo
    File.write(File.join(@repo, "compose.yml"), "services: {}\n")
    out, err, status = Open3.capture3(env, exe, "--headless", "--egress", "--allow-profiles", "repo",
                                      "--events", @events, "--session-id", @id, "--agent", "claude",
                                      @repo, "--", "true", in: File::NULL)
    assert_equal 2, status.exitstatus, out + err
    exit_record = events.find { |e| e["event"] == "exit" }
    assert_equal "profile_not_allowed", exit_record["refusal"], exit_record.inspect
    refute(events.any? { |e| e["event"] == "started" })
  end

  private

  # A host with a signed-in Claude Code (fake token) and files nothing should
  # forward: the agent's history and projects, an SSH key, another tool's
  # credentials.
  def fake_host
    claude = File.join(@home, ".claude")
    FileUtils.mkdir_p(File.join(claude, "projects", "-home-me-other-repo"))
    File.write(File.join(claude, ".credentials.json"), %({"fake":"acceptance-token"}))
    File.write(File.join(claude, "settings.json"), "{}")
    File.write(File.join(claude, "history.jsonl"), "ACCEPTANCE-CANARY history\n")
    File.write(File.join(claude, "projects", "-home-me-other-repo", "s.jsonl"), "ACCEPTANCE-CANARY project\n")
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.write(File.join(@home, ".ssh", "id_ed25519"), "ACCEPTANCE-CANARY ssh key\n")
    FileUtils.mkdir_p(File.join(@home, ".config", "gh"))
    File.write(File.join(@home, ".config", "gh", "hosts.yml"), "token: ACCEPTANCE-CANARY\n")
  end

  # A repo with secrets in its tree, as an app keeps them for development.
  def fake_repo
    File.write(File.join(@repo, "Gemfile"), "source \"https://rubygems.org\"\n")
    File.write(File.join(@repo, ".env"), "API_KEY=ACCEPTANCE-CANARY-dotenv\n")
    File.write(File.join(@repo, ".env.local"), "DATABASE_PASSWORD=ACCEPTANCE-CANARY-local\n")
  end

  def events
    File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
  end

  def egress_networks
    IO.popen(["podman", "network", "ls", "--format", "{{.Name}}"], &:read).split.grep(/\Ashotgun-egress-/)
  end

  # --headless with an empty approval store: the launch needs no approval
  def env
    {"HOME" => @home}.merge(podman_engine_env)
  end
end
