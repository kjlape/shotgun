require_relative "../test_helper"

# A realistic app recipe, written the way the scaffold suggests: a Rails app's
# image (test/fixtures/rails-app-containerfile) on a Ruby base with native gem
# build deps, node 20 and yarn, Chromium, Postgres and Redis servers, and
# Claude Code. The image contract's text preflight must accept it, and it must
# keep the plumbing the launcher relies on. The integration test builds it.
class Shotgun::ImagesRecipeFixtureTest < Minitest::Test
  REPO = File.expand_path("../fixtures/rails-app-containerfile", __dir__)
  REL = "sandbox/Containerfile"
  CONTAINER = File.expand_path("../../container", __dir__)

  def test_the_rails_app_recipe_passes_the_image_contract
    report = Shotgun::Images.validate_contract(recipe, path: REL)
    assert_equal Shotgun::Images::USER, report[:user]
    assert_equal Shotgun::Images::WORKDIR, report[:workdir]
    assert_equal "[\"#{Shotgun::Images::ENTRYPOINT}\"]", report[:entrypoint]
    assert_includes recipe, "adduser -D -u #{Shotgun::Images::UID} -G #{Shotgun::Images::USER}"
    assert_includes recipe, "addgroup -g #{Shotgun::Images::GID} #{Shotgun::Images::USER}"
    assert_match(/adduser [^\n]*-s \/bin\/bash /, recipe, "bash as dev's shell, as in the default image")
  end

  def test_the_rails_app_recipe_is_a_repo_profile_repo_with_its_containerfile_set
    assert_equal "repo", Shotgun::Profile.detect(Shotgun::Scan.repo_facts(REPO))
    assert_equal REL, Shotgun::Override.load(REPO)["containerfile"]
  end

  def test_the_rails_app_recipe_has_the_stack_it_claims
    assert_match(%r{^FROM docker\.io/library/ruby:3\.3-alpine$}, recipe)
    %w[build-base libpq-dev yaml-dev libxml2-dev libxslt-dev chromium postgresql16 redis].each do |pkg|
      assert_match(/^RUN apk add [^\n]*(\\\n[^\n]*)*\b#{Regexp.escape(pkg)}\b/, recipe, pkg)
    end
    assert_includes recipe, "COPY --from=docker.io/library/node:20-alpine /usr/local/bin/node"
    assert_includes recipe, "yarn@"
  end

  # Custom images bring their own agent: the recipe installs Claude Code
  # pinned as in the default image, with the install step its package needs,
  # and the musl runtime its binary links against.
  def test_the_rails_app_recipe_installs_the_agent_it_runs
    pinned = File.read(File.join(CONTAINER, "Containerfile"))[/^ARG CLAUDE_CODE_VERSION=(\S+)$/, 1]
    assert_includes recipe, "ARG CLAUDE_CODE_VERSION=#{pinned}"
    assert_includes recipe, "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}"
    assert_includes recipe, "node /usr/local/lib/node_modules/@anthropic-ai/claude-code/install.cjs"
    assert_match(/^RUN apk add [^\n]*(\\\n[^\n]*)*\blibstdc\+\+/, recipe)
    assert_match(/^CMD \["claude"\]$/, recipe)
  end

  def test_the_rails_app_recipe_embeds_the_default_image_s_companion_files
    written = recipe.scan(/echo '([A-Za-z0-9+\/=]+)' \| base64 -d > (\S+)/).to_h { |(blob, path)| [path, blob.unpack1("m")] }
    assert_equal File.read(File.join(CONTAINER, "entrypoint.sh")).b, written.fetch(Shotgun::Images::ENTRYPOINT).b
    assert_equal File.read(File.join(CONTAINER, "healthchecks.sh")).b,
                 written.fetch("/usr/local/bin/shotgun-healthchecks").b
    assert_equal File.read(File.join(CONTAINER, "storage.conf")).b,
                 written.fetch("/home/dev/.config/containers/storage.conf").b
    assert_equal File.read(File.join(CONTAINER, "containers.conf")).b,
                 written.fetch("/home/dev/.config/containers/containers.conf").b
  end

  # docs/services.md shows the fixture's start script; the integration test
  # runs the fixture's, so the two must not drift
  def test_the_services_guide_shows_the_fixture_s_start_script
    script = File.read(File.join(REPO, "bin", "sandbox-services"))
    body = script[script.index("set -eu")..]
    guide = File.read(File.expand_path("../../docs/services.md", __dir__))
    shown = guide[/```sh\n#!\/bin\/sh\n(.*?)```/m, 1]
    assert_equal body, shown
  end

  private

  def recipe
    @recipe ||= File.read(File.join(REPO, REL))
  end
end
