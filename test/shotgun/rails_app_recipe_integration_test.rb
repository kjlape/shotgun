require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# The Rails app recipe (test/fixtures/rails-app-containerfile) through the
# real CLI: Shotgun builds it from the repo's containerfile key, its built-
# image contract check (uid 65535, the entrypoint) accepts it, and inside the
# sandbox, on the repo profile, the stack works: a native gem compiles from
# source (pg, against libpq), node 20 and yarn run, Chromium starts headless,
# and Postgres and Redis come up from the repo's own bin/sandbox-services
# (docs/services.md) and answer.
# A first build takes minutes (Ruby and node base images, Chromium, Claude
# Code) and needs the network (base images, apk, npm, rubygems).
class Shotgun::RailsAppRecipeIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  FIXTURE = File.expand_path("../fixtures/rails-app-containerfile", __dir__)

  PROBE = <<~'SH'
    set -e
    id -un; id -u
    eval "$(bin/sandbox-services | sed 's/^/export /')"
    psql "$DATABASE_URL/postgres" -Atc 'select 40 + 2'
    redis-cli -u "$REDIS_URL" ping
    bin/sandbox-services >/dev/null && echo services-rerun:OK
    ruby -e 'puts RUBY_VERSION' | cut -d. -f1-2
    gem install --install-dir /tmp/gems --no-document --platform ruby pg >/dev/null && echo pg-gem:OK
    GEM_PATH=/tmp/gems ruby -e 'require "pg"; puts PG::Connection.new(ENV["DATABASE_URL"] + "/postgres").exec("select 1").getvalue(0, 0)'
    node -v | cut -d. -f1
    yarn -v
    chromium --headless --no-sandbox --disable-gpu --dump-dom 'data:text/html,<p>chromium-ok</p>' 2>/dev/null | grep -o chromium-ok
    claude --version
  SH

  def test_the_recipe_builds_passes_the_contract_and_runs_its_stack
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = sandbox_repo(File.join(tmp, "repo"))
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      FileUtils.cp_r(FIXTURE, repo)
      @built = Shotgun::Images.repo_image(repo)

      # --yolo: the build of a repo containerfile needs an approval, and the
      # temp HOME has no store to keep one in
      out, err, status = Open3.capture3({"HOME" => home}.merge(podman_engine_env), exe, "--yolo", repo,
                                        "--", "sh", "-c", PROBE, in: File::NULL)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/detected profile: repo/, out)
      assert_match(%r{^image: \S+ \(built from sandbox/Containerfile\)$}, out)
      assert_includes out, "dev\n65535\n"
      assert_includes out, "\n42\n"
      assert_includes out, "PONG"
      assert_includes out, "services-rerun:OK"
      assert_includes out, "\n3.3\n"
      assert_includes out, "pg-gem:OK"
      assert_includes out, "\nv20\n"
      assert_match(/^1\.22\.\d+$/, out)
      assert_includes out, "chromium-ok"
      assert_match(/^\d+\.\d+\.\d+ \(Claude Code\)$/, out)
    end
  end

  def teardown
    system("podman", "rmi", "-f", @built, out: File::NULL, err: File::NULL) if @built
    super
  end
end
