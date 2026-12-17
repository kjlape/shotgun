require_relative "../test_helper"
require "fileutils"
require "tmpdir"

# KeyTransport's contract and its podman-secret backend, with podman faked:
# exact run flags and paths, the key on stdin only, idempotent teardown, the
# session wrapper's ensure, and clean's listing.
class Shotgun::KeyTransportTest < Minitest::Test
  SECRET = Shotgun::KeyTransport::PodmanSecret
  ID = "20261205-090000-abcd"

  # Records every call; answers from a block (args, stdin) → [out, ok].
  class FakePodman
    attr_reader :calls

    def initialize(&answer)
      @calls = []
      @answer = answer || ->(_args, _stdin) { ["", true] }
    end

    def call(args, stdin = nil)
      @calls << [args, stdin]
      @answer.call(args, stdin)
    end
  end

  BYTES = "-----BEGIN OPENSSH PRIVATE KEY-----\nc2VjcmV0\n-----END OPENSSH PRIVATE KEY-----\n"

  def setup
    @tmp = Dir.mktmpdir
    @home = File.join(@tmp, "home")
    @planned = write_store("SHA256:plannedplannedplanned")
  end

  # A Signing store by hand (no ssh-keygen needed): key.json plus the key.
  # @return [Shotgun::Signing::Key] what Signing.load reads back
  def write_store(fingerprint, bytes: BYTES)
    dir = Shotgun::Signing.dir(@home)
    FileUtils.mkdir_p(dir)
    File.binwrite(Shotgun::Signing.private_key_path(@home), bytes)
    File.write(File.join(dir, Shotgun::Signing::META),
               JSON.generate("fingerprint" => fingerprint, "public_key" => "ssh-ed25519 AAAA agent",
                             "name" => "a", "email" => "a@b", "created" => Date.today.iso8601,
                             "expires" => (Date.today + 30).iso8601))
    Shotgun::Signing.load(home: @home)
  end

  def with_session(podman, &block)
    Shotgun::KeyTransport.with_session(SECRET, ID, @planned, repo: "/r", home: @home, podman: podman, &block)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_default_is_the_podman_secret_backend
    assert_equal SECRET, Shotgun::Backend::Podman.key_transport
  end

  def test_names_paths_and_args_are_exact
    assert_equal "shotgun-signing-#{ID}", SECRET.name(ID)
    assert_equal "/run/secrets/shotgun-signing-#{ID}", SECRET.key_path(ID)
    assert_equal ["--secret", "shotgun-signing-#{ID},type=mount,target=/run/secrets/shotgun-signing-#{ID}," \
                              "uid=65535,gid=65535,mode=0400"], SECRET.args(ID)
  end

  def test_swap_id_renames_the_secret_with_the_rest_of_the_argv
    swapped = Shotgun::Session.swap_id(SECRET.args(ID), ID, "20261205-090000-wxyz")
    assert_equal SECRET.args("20261205-090000-wxyz"), swapped
  end

  def test_prepare_sends_the_key_on_stdin_only
    podman = FakePodman.new
    SECRET.prepare(ID, BYTES, podman: podman)
    assert_equal 2, podman.calls.size
    args, stdin = podman.calls.last
    assert_equal ["secret", "create", "--label", "shotgun.session=#{ID}", "shotgun-signing-#{ID}", "-"], args
    assert_equal BYTES, stdin
    refute(args.any? { |a| a.include?("c2VjcmV0") || a.include?("PRIVATE KEY") }, "no key bytes in argv")
  end

  # the real runner: no env hash, argv as given, the key only as stdin_data
  def test_the_default_runner_passes_stdin_and_no_env
    seen = []
    status = Struct.new(:ok) { def success? = ok }.new(true)
    fake = lambda do |*argv, **opts|
      seen << [argv, opts]
      ["", "", status]
    end
    Open3.stub(:capture3, fake) { SECRET.prepare(ID, BYTES) }
    argv, opts = seen.last
    assert_equal ["podman", "secret", "create", "--label", "shotgun.session=#{ID}", "shotgun-signing-#{ID}", "-"], argv
    assert_equal({stdin_data: BYTES}, opts)
  end

  # A SIGKILLed launcher whose record was then removed by hand leaves a
  # secret under the name a reused --session-id needs: prepare replaces it
  # rather than failing the launch.
  def test_prepare_removes_a_stale_same_named_secret_first
    stale = true
    podman = FakePodman.new do |args, _|
      case args[1]
      when "rm"
        stale = false
        ["", true]
      when "create" then stale ? ["Error: secret name in use", false] : ["", true]
      end
    end
    SECRET.prepare(ID, BYTES, podman: podman)
    assert_equal [["secret", "rm", "shotgun-signing-#{ID}"], "create"], [podman.calls[0][0], podman.calls[1][0][1]]
    refute stale
  end

  def test_prepare_tolerates_no_stale_secret
    podman = FakePodman.new do |args, _|
      args[1] == "rm" ? [%(Error: no secret with name or id "shotgun-signing-#{ID}": no such secret), false] : ["", true]
    end
    SECRET.prepare(ID, BYTES, podman: podman)
    assert_equal %w[rm create], podman.calls.map { |a, _| a[1] }
  end

  def test_prepare_raises_on_a_podman_failure
    failing = FakePodman.new { |args, _| args[1] == "create" ? ["Error: secret name in use", false] : ["", true] }
    err = assert_raises(Shotgun::Error) { SECRET.prepare(ID, BYTES, podman: failing) }
    assert_match(/secret name in use/, err.message)
    refute_match(/c2VjcmV0/, err.message)
  end

  def test_prepare_rejects_an_invalid_id
    podman = FakePodman.new
    assert_raises(Shotgun::Error) { SECRET.prepare("../x", BYTES, podman: podman) }
    assert_empty podman.calls
  end

  def test_teardown_removes_and_swallows_no_such_secret
    podman = FakePodman.new
    assert_equal [], SECRET.teardown(ID, podman: podman)
    assert_equal [["secret", "rm", "shotgun-signing-#{ID}"]], podman.calls.map(&:first)

    gone = FakePodman.new { [%(Error: no secret with name or id "shotgun-signing-#{ID}": no such secret), false] }
    assert_equal [], SECRET.teardown(ID, podman: gone)
  end

  def test_teardown_warns_on_any_other_failure_and_never_raises
    broken = FakePodman.new { ["podman is not installed", false] }
    lines = SECRET.teardown(ID, podman: broken)
    assert_equal 1, lines.size
    assert_match(/\Ashotgun: podman secret rm shotgun-signing-#{ID} failed: podman is not installed/, lines.first)
  end

  def test_remove_raises_on_failure_and_refuses_other_names
    assert_raises(Shotgun::Error) { SECRET.remove("shotgun-signing-x", podman: FakePodman.new { ["boom", false] }) }
    podman = FakePodman.new
    assert_raises(Shotgun::Error) { SECRET.remove("someone-elses-secret", podman: podman) }
    assert_empty podman.calls
  end

  def test_list_maps_names_to_ids_and_ignores_other_secrets
    podman = FakePodman.new do |args, _stdin|
      ["shotgun-signing-#{ID}\nshotgun-signing-20261205-080000-efgh\nmy-db-password\nshotgun-signing-\n", true]
    end
    assert_equal({ID => "shotgun-signing-#{ID}", "20261205-080000-efgh" => "shotgun-signing-20261205-080000-efgh"},
                 SECRET.list(podman: podman))
    assert_equal ["secret", "ls", "--filter", "name=shotgun-signing-", "--format", "{{.Name}}"], podman.calls.first.first
  end

  def test_list_is_empty_when_podman_cant_be_asked
    assert_equal({}, SECRET.list(podman: FakePodman.new { ["podman is not installed", false] }))
  end

  def test_with_session_prepares_yields_and_tears_down
    podman = FakePodman.new
    value = with_session(podman) do
      assert_equal [%w[secret rm], %w[secret create]], podman.calls.map { |a, _| a.first(2) }
      :done
    end
    assert_equal :done, value
    assert_equal %w[rm create rm], podman.calls.map { |a, _| a[1] }
    assert_equal BYTES, podman.calls[1][1], "the store's bytes, read at handover"
  end

  def test_with_session_tears_down_when_the_block_raises
    podman = FakePodman.new
    assert_raises(RuntimeError) do
      with_session(podman) { raise "agent crashed" }
    end
    assert_equal %w[rm create rm], podman.calls.map { |a, _| a[1] }
  end

  def test_with_session_tears_down_after_a_failed_prepare_and_keeps_its_error
    podman = FakePodman.new { |args, _| args[1] == "create" ? ["Error: boom", false] : ["", true] }
    ran = false
    err = assert_raises(Shotgun::Error) do
      with_session(podman) { ran = true }
    end
    refute ran
    assert_match(/boom/, err.message)
    assert_equal %w[rm create rm], podman.calls.map { |a, _| a[1] }
  end

  def test_with_session_warns_on_a_failed_teardown_without_masking_the_block
    podman = FakePodman.new { |args, _| args[1] == "rm" ? ["Error: busy", false] : ["", true] }
    _out, err = capture_io do
      assert_equal 1, with_session(podman) { 1 }
    end
    assert_match(/podman secret rm shotgun-signing-#{ID} failed: Error: busy/, err)
  end

  # D26: the key is re-read at handover; a removed one refuses as missing
  # and nothing is created or run.
  def test_with_session_refuses_a_key_removed_since_planning
    FileUtils.rm_rf(Shotgun::Signing.dir(@home))
    podman = FakePodman.new
    ran = false
    err = assert_raises(Shotgun::SigningRefused) { with_session(podman) { ran = true } }
    refute ran
    assert_equal "signing_key_missing", err.reason
    assert_equal "/r", err.repo
    assert_match(/removed after this launch was planned/, err.message)
    assert_empty podman.calls
  end

  def test_with_session_refuses_a_key_whose_private_half_is_gone
    File.delete(Shotgun::Signing.private_key_path(@home))
    podman = FakePodman.new
    err = assert_raises(Shotgun::SigningRefused) { with_session(podman) { flunk "ran" } }
    assert_equal "signing_key_missing", err.reason
    assert_empty podman.calls
  end

  def test_with_session_refuses_a_key_rotated_since_planning
    write_store("SHA256:rotatedrotatedrotated", bytes: "other key")
    podman = FakePodman.new
    err = assert_raises(Shotgun::SigningRefused) { with_session(podman) { flunk "ran" } }
    assert_equal "signing_key_changed", err.reason
    assert_match(/changed after this launch was planned.*launch again/, err.message)
    assert_includes err.message, @planned.short_fingerprint
    assert_equal "signing_key_changed", JSON.parse(err.to_json_line)["reason"]
    assert_equal 2, JSON.parse(err.to_json_line)["exit_code"]
    assert_empty podman.calls
  end

  def test_with_session_refuses_a_key_that_expired_since_planning
    meta = File.join(Shotgun::Signing.dir(@home), Shotgun::Signing::META)
    File.write(meta, JSON.generate(JSON.parse(File.read(meta)).merge("expires" => (Date.today - 1).iso8601)))
    podman = FakePodman.new
    err = assert_raises(Shotgun::SigningRefused) { with_session(podman) { flunk "ran" } }
    assert_equal "signing_key_expired", err.reason
    assert_equal (Date.today - 1).iso8601, err.expires
    assert_match(/expired on #{Date.today - 1} after this launch was planned/, err.message)
    assert_equal 2, JSON.parse(err.to_json_line)["exit_code"]
    assert_empty podman.calls
  end

  def test_with_session_refuses_a_key_record_malformed_since_planning
    File.write(File.join(Shotgun::Signing.dir(@home), Shotgun::Signing::META), "{ truncated")
    podman = FakePodman.new
    err = assert_raises(Shotgun::SigningRefused) { with_session(podman) { flunk "ran" } }
    assert_equal "signing_key_malformed", err.reason
    assert_equal "/r", err.repo
    assert_match(/malformed after this launch was planned.*signing remove/m, err.message)
    assert_equal "signing_key_malformed", JSON.parse(err.to_json_line)["reason"]
    assert_equal 2, JSON.parse(err.to_json_line)["exit_code"]
    assert_empty podman.calls
  end
end
