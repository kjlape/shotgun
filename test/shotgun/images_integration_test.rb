require_relative "../integration_helper"
require "fileutils"
require "minitest/mock"
require "tmpdir"

# The contract check must not reject the real default recipe: a copy of
# container/Containerfile (with its companion files — the recipe only
# builds with them) builds under the per-repo tag.
class Shotgun::ImagesIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_builds_a_copy_of_the_default_recipe
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      %w[Containerfile storage.conf containers.conf entrypoint.sh healthchecks.sh egress-proxy.mjs].each do |file|
        FileUtils.cp(File.expand_path("../../container/#{file}", __dir__), repo)
      end

      recipe = File.read(File.join(repo, "Containerfile"))
      tag = register_built_image(repo)
      image = Shotgun::Images.build(repo, "Containerfile",
                                    approved: {path: "Containerfile", digest: Shotgun::Images.digest(recipe)})
      # build returns the verified immutable ID, the one the tag now names
      assert_match(Shotgun::Images::IMAGE_ID, image)
      tag_id, = Open3.capture2("podman", "image", "inspect", "--format", "sha256:{{.Id}}", tag)
      assert_equal tag_id.strip, image
    end
  end

  # The text preflight sees `USER dev` and passes; the built image's dev has
  # uid 1000, which only the built-image verification can catch — and it must
  # catch it before anything launches.
  def test_build_refuses_an_image_whose_dev_user_has_the_wrong_uid
    error = assert_raises(Shotgun::Error) do
      build_derived("RUN sed -i 's/^dev:x:65535:65535:/dev:x:1000:1000:/' /etc/passwd")
    end
    assert_match(/Containerfile: built image's user must have uid\/gid 65535 \(found: uid 1000, gid 1000\)/, error.message)
  end

  def test_build_refuses_an_image_whose_entrypoint_is_not_executable
    error = assert_raises(Shotgun::Error) { build_derived("RUN chmod a-x #{Shotgun::Images::ENTRYPOINT}") }
    assert_match(/built image's entrypoint #{Regexp.escape(Shotgun::Images::ENTRYPOINT)} is missing or not executable/,
                 error.message)
  end

  # Shell-form ENTRYPOINT is refused by the text preflight; the built-image
  # check is the backstop (it builds as /bin/sh -c …, swallowing the launch
  # command), so stub the preflight (Images.build runs it too) to exercise it.
  def test_build_refuses_a_shell_form_entrypoint
    error = Shotgun::Images.stub(:validate_contract, ->(*, **) {}) do
      assert_raises(Shotgun::Error) { build_derived(nil, entrypoint: Shotgun::Images::ENTRYPOINT) }
    end
    assert_match(%r{built image must have entrypoint .* in exec form \(found: \["/bin/sh","-c",}, error.message)
  end

  # The byte recheck fires before podman is ever invoked: approved bytes A,
  # on-disk bytes B must abort, not build.
  def test_build_refuses_bytes_that_changed_since_the_approval
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      FileUtils.touch(File.join(repo, "Gemfile"))
      %w[Containerfile storage.conf containers.conf entrypoint.sh healthchecks.sh egress-proxy.mjs].each do |file|
        FileUtils.cp(File.expand_path("../../container/#{file}", __dir__), repo)
      end

      stale = {path: "Containerfile", digest: Shotgun::Images.digest("FROM scratch\n")}
      error = assert_raises(Shotgun::Error) do
        Shotgun::Images.build(repo, "Containerfile", approved: stale)
      end
      assert_match(/Containerfile: containerfile changed since approval/, error.message)
    end
  end

  # REVIEW.md finding 1, checked against podman itself: every step podman
  # reports running must appear on Shotgun's approval list. The recipes cover
  # the continued comment, comments and blanks inside a continuation, a
  # backslash with trailing blanks, a final continuation, and `# escape=`.
  def test_every_step_podman_runs_is_on_the_approval_list
    recipes = {
      "continuation" => "FROM localhost/shotgun-agent:latest\n# merely a comment \\\n" \
                        "RUN echo REVIEW_HIDDEN_INSTRUCTION\nRUN echo a \\\n   # mid comment \\\n\n  b\n" \
                        "RUN echo e \\  \n  f\n  # indented comment \\\nRUN echo g \\",
      "escape" => "# escape=`\nFROM localhost/shotgun-agent:latest\nRUN echo a `\n  b\n" \
                  "# c \\\nRUN echo d \\\nRUN echo e\n"
    }
    recipes.each do |name, recipe|
      Dir.mktmpdir do |tmp|
        File.write(File.join(tmp, "Containerfile"), recipe)
        tag = "localhost/shotgun-parser-check-#{Process.pid}-#{name}:test"
        begin
          out, status = Open3.capture2e("podman", "build", "--no-cache", "-t", tag,
                                        "-f", File.join(tmp, "Containerfile"), tmp)
          assert status.success?, out
          steps = out.scan(%r{^STEP \d+/\d+: (.*)$}).flatten.map { |s| s.strip.gsub(/\s+/, " ") }
          refute_empty steps, out
          assert_equal steps, Shotgun::Images.instructions(recipe), "#{name}: podman ran\n#{out}"
        ensure
          system("podman", "rmi", "-f", tag, out: File::NULL, err: File::NULL)
        end
      end
    end
  end

  private

  # Builds a contract-declaring recipe derived from the default image, with
  # one root-run tweak before the contract directives, in a fresh repo.
  # @param tweak [String, nil] a RUN line executed as root
  # @param entrypoint [String] the ENTRYPOINT value as written
  # @return [String] the verified image ID (or raises)
  def build_derived(tweak, entrypoint: "[\"#{Shotgun::Images::ENTRYPOINT}\"]")
    Dir.mktmpdir do |tmp|
      repo = File.join(File.realpath(tmp), "repo")
      FileUtils.mkdir_p(repo)
      recipe = "FROM #{Shotgun::Launch::DEFAULT_IMAGE}\nUSER root\n#{"#{tweak}\n" if tweak}" \
               "USER dev\nWORKDIR /workspace\nENTRYPOINT #{entrypoint}\n"
      File.write(File.join(repo, "Containerfile"), recipe)
      Shotgun::Images.validate_contract(recipe, path: "Containerfile") # the preflight passes
      register_built_image(repo)
      Shotgun::Images.build(repo, "Containerfile",
                            approved: {path: "Containerfile", digest: Shotgun::Images.digest(recipe)})
    end
  end

  # Only the per-repo tags these tests build are removed, never another
  # image (other builders' and the default image share the store).
  # @return [String] the tag
  def register_built_image(repo)
    (@built_images ||= []) << Shotgun::Images.repo_image(repo)
    @built_images.last
  end

  def teardown
    (@built_images || []).each { |tag| system("podman", "rmi", "-f", tag, out: File::NULL, err: File::NULL) }
    super
  end
end
