require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

class Shotgun::SessionTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = File.join(@tmp, "client")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_id_format_and_uniqueness
    time = Time.new(2026, 9, 27, 8, 42, 15)
    assert_equal "20260927-084215-k3f9", Shotgun::Session.id(time, "k3f9")
    assert_match(/\A\d{8}-\d{6}-\h{4}\z/, Shotgun::Session.id)
    refute_equal Shotgun::Session.id(time, "0001"), Shotgun::Session.id(time, "0002")
  end

  def test_claim_never_overwrites_an_existing_record_or_shares_its_volume
    dir = Shotgun::Session.dir(@repo, home: @home)
    time = Time.new(2026, 9, 27, 8, 42, 15)
    id = Shotgun::Session.id(time, "k3f9")
    first = Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: id, base: "a" * 40, started: time))
    before = File.read(File.join(dir, "#{id}.json"))

    suffixes = %w[k3f9 beef].each
    second = Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: id, base: "b" * 40, started: time),
                                    suffix: -> { suffixes.next })

    assert_equal "20260927-084215-k3f9", first["id"]
    assert_equal "20260927-084215-beef", second["id"]
    assert_equal before, File.read(File.join(dir, "#{id}.json"))
    assert_equal "b" * 40, JSON.parse(File.read(File.join(dir, "#{second["id"]}.json")))["base"]
    refute_equal first["volume"], second["volume"]
    assert_equal Shotgun::Session.volume(@repo, second["id"]), second["volume"]
    assert_equal "shotgun/#{second["id"]}", second["branch"]
    assert_equal 2, Shotgun::Session.all(dir).size
  end

  def test_claim_is_loud_when_every_retry_clashes
    dir = Shotgun::Session.dir(@repo, home: @home)
    time = Time.new(2026, 9, 27, 8, 42, 15)
    id = Shotgun::Session.id(time, "k3f9")
    Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: id, base: "a" * 40, started: time))
    err = assert_raises(Shotgun::Error) do
      Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: id, base: "b" * 40, started: time),
                             suffix: -> { "k3f9" })
    end
    assert_match(/could not find an unused session id/, err.message)
    assert_equal "a" * 40, JSON.parse(File.read(File.join(dir, "#{id}.json")))["base"]
    assert_empty Dir.glob(File.join(dir, "*.tmp"))
  end

  def test_many_same_second_claims_get_distinct_ids
    dir = Shotgun::Session.dir(@repo, home: @home)
    time = Time.new(2026, 9, 27, 8, 42, 15)
    # a 4-char suffix space shared by 300 launches: clashes are likely, silent reuse is not
    ids = Array.new(300) do
      id = Shotgun::Session.id(time)
      Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: id, base: "a" * 40, started: time))["id"]
    end
    assert_equal 300, ids.uniq.size
    assert_equal 300, Shotgun::Session.all(dir).size
    assert_equal 300, Shotgun::Session.all(dir).map { |r| r["volume"] }.uniq.size
  end

  def test_validate_id_takes_only_names_a_volume_branch_and_label_accept
    %w[run-42 a A_b-9 0].each { |id| assert_equal id, Shotgun::Session.validate_id!(id) }
    assert_equal "x" * 64, Shotgun::Session.validate_id!("x" * 64)
    ["", "-lead", "_lead", "a.b", "a..b", "x.lock", "a/b", "a b", "a:b", "../x", "x" * 65, "é", nil].each do |id|
      assert_raises(Shotgun::Error, id.inspect) { Shotgun::Session.validate_id!(id) }
    end
  end

  def test_a_caller_id_is_refused_not_redrawn_when_taken
    dir = Shotgun::Session.dir(@repo, home: @home)
    Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: "run-1"), redraw: false)
    err = assert_raises(Shotgun::Session::Taken) do
      Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: "run-1", base: "a" * 40), redraw: false)
    end
    assert_match(/run-1 is already in use/, err.message)
    assert_equal false, JSON.parse(File.read(File.join(dir, "run-1.json")))["git"]
  end

  def test_an_id_is_unique_across_repos
    other = File.join(@tmp, "other")
    Shotgun::Session.claim(Shotgun::Session.dir(@repo, home: @home), Shotgun::Session.workspace_record(@repo, id: "run-1"),
                           redraw: false)
    assert_raises(Shotgun::Session::Taken) do
      Shotgun::Session.claim(Shotgun::Session.dir(other, home: @home),
                             Shotgun::Session.workspace_record(other, id: "run-1"), redraw: false)
    end
    assert Shotgun::Session.taken?("run-1", home: @home)
    refute Shotgun::Session.taken?("run-2", home: @home)
    assert_empty Dir.glob(File.join(Shotgun::Session.dir(other, home: @home), "*"))
  end

  def test_find_by_id_alone_through_the_index_or_an_old_record
    dir = Shotgun::Session.dir(@repo, home: @home)
    Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: "run-1"))
    # a record from before the index: written, not claimed
    Shotgun::Session.write(dir, Shotgun::Session.new_record(@repo, id: "20260101-000000-aaaa", base: "a" * 40))
    found_dir, record = Shotgun::Session.find("run-1", home: @home)
    assert_equal dir, found_dir
    assert_equal "run-1", record["id"]
    assert_equal "20260101-000000-aaaa", Shotgun::Session.find("20260101-000000-aaaa", home: @home)[1]["id"]
    assert Shotgun::Session.taken?("20260101-000000-aaaa", home: @home)
    assert_nil Shotgun::Session.find("nope", home: @home)
  end

  def test_workspace_records_are_listed_but_never_delivered
    dir = Shotgun::Session.dir(@repo, home: @home)
    Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: "ws", started: Time.new(2026, 1, 2)))
    Shotgun::Session.claim(dir, Shotgun::Session.new_record(@repo, id: "gm", base: "a" * 40, started: Time.new(2026, 1, 1)))
    assert_equal %w[gm], Shotgun::Session.all(dir).map { |r| r["id"] }
    assert_equal %w[ws gm], Shotgun::Session.records(dir).map { |r| r["id"] }
    other = File.join(@tmp, "other")
    Shotgun::Session.claim(Shotgun::Session.dir(other, home: @home),
                           Shotgun::Session.workspace_record(other, id: "o", started: Time.new(2026, 1, 3)))
    assert_equal %w[o ws gm], Shotgun::Session.records_everywhere(home: @home).map { |r| r["id"] }
    assert_equal 1, Shotgun::Session.pending_count(dir, running: -> { [] }), "only the git record"
  end

  def test_reid_follows_the_volume_into_the_mounts_list
    record = Shotgun::Session.new_record(@repo, id: "20260101-000000-aaaa", base: "a" * 40)
    state = File.join(@home, Shotgun::Paths::STATE_ROOT, "20260101-000000-aaaa")
    files = File.join(@home, Shotgun::Paths::SESSION_FILES_ROOT)
    record["mounts"] = [{"type" => "volume", "source" => record["volume"], "target" => "/workspace", "mode" => "rw"},
                        {"type" => "bind", "source" => @repo, "target" => "/host", "mode" => "ro"},
                        {"type" => "bind", "source" => state, "target" => "/run/shotgun-state", "mode" => "ro"},
                        {"type" => "bind", "source" => "#{files}/20260101-000000-aaaa/x.json", "target" => "/x", "mode" => "ro"}]
    renamed = Shotgun::Session.reid(record, "20260101-000000-bbbb")
    assert_equal [renamed["volume"], @repo, File.join(File.dirname(state), "20260101-000000-bbbb"),
                  "#{files}/20260101-000000-bbbb/x.json"],
                 renamed["mounts"].map { |m| m["source"] }, "the agent-state dir and session files follow the id too"
    assert_equal({"id" => "x", "repo" => @repo, "git" => false, "started" => "t"},
                 Shotgun::Session.reid({"id" => "y", "repo" => @repo, "git" => false, "started" => "t"}, "x"))
  end

  def test_swap_id_rewrites_every_occurrence
    argv = ["run", "-v", "vol-OLD:/workspace", "--label", "shotgun.session=OLD", "sh", "-c", "switch -c shotgun/OLD"]
    assert_equal argv.map { |a| a.gsub("OLD", "NEW") }, Shotgun::Session.swap_id(argv, "OLD", "NEW")
  end

  def test_names_derive_from_the_id_and_the_repo
    id = "20260927-084215-abcd"
    assert_equal "shotgun/#{id}", Shotgun::Session.branch(id)
    assert_equal "#{Shotgun::Slug.state_volume(@repo)}-#{id}", Shotgun::Session.volume(@repo, id)
    dir = Shotgun::Session.dir(@repo, home: @home)
    assert_equal File.join(@home, ".config", "shotgun", "sessions", Shotgun::Slug.state_volume(@repo)), dir
    assert Shotgun::Paths.protected_hit(dir, @home), "records must sit where the sandbox can't reach"
  end

  def test_record_round_trip
    dir = Shotgun::Session.dir(@repo, home: @home)
    assert_equal [], Shotgun::Session.all(dir)

    old = Shotgun::Session.new_record(@repo, id: "20260927-084215-aaaa", base: "a" * 40,
                                             started: Time.new(2026, 9, 27, 8, 42, 15))
    new = Shotgun::Session.new_record(@repo, id: "20260927-114002-bbbb", base: "b" * 40,
                                             started: Time.new(2026, 9, 27, 11, 40, 2))
    assert_equal({"id" => "20260927-084215-aaaa", "repo" => @repo, "git" => true,
                  "volume" => Shotgun::Session.volume(@repo, "20260927-084215-aaaa"),
                  "branch" => "shotgun/20260927-084215-aaaa", "base" => "a" * 40,
                  "started" => Time.new(2026, 9, 27, 8, 42, 15).iso8601, "delivered" => false}, old)
    path = Shotgun::Session.write(dir, old)
    Shotgun::Session.write(dir, new)
    assert_equal File.join(dir, "20260927-084215-aaaa.json"), path
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_equal 0o700, File.stat(dir).mode & 0o777

    File.write(File.join(dir, "broken.json"), "{nope")
    File.write(File.join(dir, "array.json"), "[]")
    File.write(File.join(dir, "nobase.json"), JSON.generate(old.reject { |k, _| k == "base" }))
    assert_equal [new, old], Shotgun::Session.all(dir)
  end

  def test_pending
    records = [
      {"id" => "a", "delivered" => false},
      {"id" => "b", "delivered" => true},
      {"id" => "c", "delivered" => false}
    ]
    assert_equal %w[a c], Shotgun::Session.pending(records, running: []).map { |r| r["id"] }
    assert_equal %w[a], Shotgun::Session.pending(records, running: %w[c x]).map { |r| r["id"] }
  end

  def test_pending_count
    dir = Shotgun::Session.dir(@repo, home: @home)
    assert_equal 0, Shotgun::Session.pending_count(dir, running: -> { flunk "no records, no podman" })

    write = lambda do |id, delivered: false|
      record = Shotgun::Session.new_record(@repo, id: id, base: "a" * 40)
      Shotgun::Session.write(dir, record.merge("delivered" => delivered))
    end
    write.call("ended-1")
    write.call("ended-2")
    write.call("done", delivered: true)
    write.call("live")
    File.write(File.join(dir, "broken.json"), "{nope")

    assert_equal 2, Shotgun::Session.pending_count(dir, running: -> { %w[live] })
    assert_equal 0, Shotgun::Session.pending_count(dir, running: -> { raise Shotgun::Error, "podman ps failed" })

    %w[ended-1 ended-2 live].each { |id| write.call(id, delivered: true) }
    assert_equal 0, Shotgun::Session.pending_count(dir, running: -> { flunk "all delivered, no podman" })
  end

  def test_pending_counts_separates_held_back_sessions
    dir = Shotgun::Session.dir(@repo, home: @home)
    assert_equal [0, 0], Shotgun::Session.pending_counts(dir, running: -> { flunk "no records" })
    rec = ->(id) { Shotgun::Session.new_record(@repo, id: id, base: "a" * 40) }
    Shotgun::Session.write(dir, rec.call("fresh"))
    Shotgun::Session.write(dir, Shotgun::Session.mark_held(rec.call("held")))
    Shotgun::Session.write(dir, Shotgun::Session.mark_held(rec.call("live")))
    Shotgun::Session.write(dir, Shotgun::Session.mark_delivered(Shotgun::Session.mark_held(rec.call("done"))))

    assert_equal [1, 1], Shotgun::Session.pending_counts(dir, running: -> { %w[live] })
    assert_equal 1, Shotgun::Session.pending_count(dir, running: -> { %w[live] })
    assert_equal [0, 0], Shotgun::Session.pending_counts(dir, running: -> { raise Shotgun::Error, "x" })
    done = Shotgun::Session.all(dir).find { |r| r["id"] == "done" }
    assert_equal true, done["delivered"]
    refute done.key?("held_back")
  end

  # A batch refused for a dirty session writes nothing, so the launch
  # reminder keeps counting every blocked session, clean ones included.
  def test_pending_after_a_refused_delivery
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    system(*git, "init", "-q", "-b", "master", @repo, exception: true)
    system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "base", exception: true)
    base = IO.popen(["git", "-C", @repo, "rev-parse", "HEAD"], &:read).strip
    dir = Shotgun::Session.dir(@repo, home: @home)
    volumes = {}
    record = lambda do |id, commits: 0, dirty: false, delivered: false|
      clone = File.join(@tmp, "vol-#{id}")
      system("git", "clone", "-q", @repo, clone, exception: true)
      commits.times { system(*git, "-C", clone, "commit", "-q", "--allow-empty", "-m", "w", exception: true) }
      File.write(File.join(clone, "wip.txt"), "x") if dirty
      # started comes from the id's time of day so the order doesn't depend on the clock
      started = Time.new(2026, 9, 27, *id.split("-")[1].scan(/../).map(&:to_i))
      rec = Shotgun::Session.new_record(@repo, id: id, base: base, started: started).merge("delivered" => delivered)
      volumes[rec["volume"]] = clone
      Shotgun::Session.write(dir, rec)
      rec
    end
    record.call("20260927-140000-aaaa", commits: 1)
    record.call("20260927-130000-bbbb", commits: 1, dirty: true)
    record.call("20260927-120000-cccc", dirty: true)
    record.call("20260927-110000-dddd")
    record.call("20260927-100000-eeee", dirty: true, delivered: true)
    record.call("20260927-090000-ffff", dirty: true)
    volumes.delete(Shotgun::Session.volume(@repo, "20260927-110000-dddd"))
    snapshot = Dir.glob(File.join(dir, "*.json")).sort.to_h { |p| [p, File.binread(p)] }

    running = %w[20260927-090000-ffff]
    eligible = Shotgun::Session.pending(Shotgun::Session.all(dir), running: running)
    held = []
    Shotgun::Deliver.prepare(@repo, eligible, mountpoint: ->(v) { volumes[v] }, wrap: [], failures: [], held: held)
    refute_empty held

    assert_equal snapshot, Dir.glob(File.join(dir, "*.json")).sort.to_h { |p| [p, File.binread(p)] }
    assert_equal %w[20260927-140000-aaaa 20260927-130000-bbbb 20260927-120000-cccc 20260927-110000-dddd],
                 Shotgun::Session.pending(Shotgun::Session.all(dir), running: running).map { |r| r["id"] }
    assert_equal 4, Shotgun::Session.pending_count(dir, running: -> { running })
    assert_equal 5, Shotgun::Session.pending_count(dir, running: -> { [] })
  end

  def test_setup_command
    base = "c" * 40
    argv = Shotgun::Session.setup_command(id: "20260927-084215-abcd", base: base,
                                          name: "O'Brien Dev", email: "ob@example.com", command: ["echo", "hi"])
    assert_equal ["sh", "-c"], argv.first(2)
    script = argv[2]
    assert_equal ["shotgun-setup", "echo", "hi"], argv[3..]
    assert_match(/^set -e$/, script)
    assert_includes script, "git clone --quiet --no-checkout --no-hardlinks /host /workspace"
    assert_includes script, "git switch --quiet -c shotgun/20260927-084215-abcd #{base}"
    assert_includes script, "git config user.name O\\'Brien\\ Dev"
    assert_includes script, "git config user.email ob@example.com"
    assert_equal %(exec "$@"), script.lines.last.strip

    # the escaped name survives a real shell
    out = IO.popen(["sh", "-c", "set -- #{script[/user\.name (.+)$/, 1]}; printf %s \"$1\""], &:read)
    assert_equal "O'Brien Dev", out

    fallback = Shotgun::Session.setup_command(id: "x", base: base, name: nil, email: nil, command: [])
    assert_includes fallback[2], "git config user.name #{Shotgun::Session::FALLBACK_NAME}"
    assert_includes fallback[2], "git config user.email #{Shotgun::Session::FALLBACK_EMAIL}"
    assert_equal ["shotgun-setup", "pi"], fallback[3..]
  end

  def test_setup_command_without_signing_is_unchanged
    base = "c" * 40
    script = Shotgun::Session.setup_command(id: "x", base: base, name: "N", email: "n@e.x", command: ["true"])[2]
    expected = <<~SH
      set -e
      git clone --quiet --no-checkout --no-hardlinks /host /workspace
      cd /workspace
      git switch --quiet -c shotgun/x #{base}
      git config user.name N
      git config user.email n@e.x
      exec "$@"
    SH
    assert_equal expected, script
  end

  def test_setup_command_with_signing
    script = Shotgun::Session.setup_command(id: "x", base: "c" * 40, name: "N", email: "n@e.x", command: ["true"],
                                            signing: {key_path: "/run/secrets/a key"})[2]
    assert_operator script.index("command -v ssh-keygen"), :<, script.index("git clone")
    assert_includes script, "exit 127"
    assert_includes script, "install openssh-keygen in yours (docs/profiles.md, The image contract)"
    tail = script.lines.drop_while { |l| !l.start_with?("git config user.email") }.map(&:strip)
    assert_equal ["git config user.email n@e.x", "git config gpg.format ssh",
                  "git config user.signingkey /run/secrets/a\\ key",
                  "git config commit.gpgsign true", "git config tag.gpgsign true", %(exec "$@")], tail

    # without ssh-keygen on PATH the script exits 127 before cloning
    Dir.mktmpdir do |empty|
      _, err, status = Open3.capture3({"PATH" => empty}, "/bin/sh", "-c", script, "shotgun-setup", "true")
      assert_equal 127, status.exitstatus
      assert_match(/signing = true needs ssh-keygen/, err)
    end
  end

  def test_running_ids_reads_the_session_label
    bin = File.join(@tmp, "bin")
    FileUtils.mkdir_p(bin)
    fake = File.join(bin, "podman")
    File.write(fake, "#!/bin/sh\necho \"$*\" > #{@tmp}/args\nprintf 'a\\n\\nb\\na\\n'\n")
    File.chmod(0o755, fake)
    with_path(bin) { assert_equal %w[a b], Shotgun::Session.running_ids }
    assert_match(/ps --filter label=shotgun.session --format \{\{.Label "shotgun.session"\}\}/,
                 File.read(File.join(@tmp, "args")))

    File.write(fake, "#!/bin/sh\nexit 125\n")
    error = with_path(bin) { assert_raises(Shotgun::Error) { Shotgun::Session.running_ids } }
    assert_match(/podman ps failed/, error.message)
  end

  def test_running_ids_without_podman
    Dir.mktmpdir do |empty|
      error = with_path(empty) { assert_raises(Shotgun::Error) { Shotgun::Session.running_ids } }
      assert_match(/podman is not installed/, error.message)
    end
  end

  private

  def with_path(dir)
    old = ENV["PATH"]
    ENV["PATH"] = dir
    yield
  ensure
    ENV["PATH"] = old
  end
end
