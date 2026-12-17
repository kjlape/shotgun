require_relative "../test_helper"

module Shotgun
  # Backend::Podman's workspace and cleanup facade: it delegates to Deliver,
  # Clean and Egress, so these pin that it hands them the same handles and
  # argv (D11, D14).
  class BackendPodmanWorkspaceTest < Minitest::Test
    P = Shotgun::Backend::Podman

    def test_workspace_handle_prefers_the_backend_object_then_the_volume
      record = {"id" => "x", "git" => true, "volume" => "shotgun-old-x",
                "backend" => {"name" => "podman", "sandbox" => "c", "workspace" => "shotgun-new-x"}}
      assert_equal "shotgun-new-x", P.workspace_handle(record)
      # a record from before backends (D8)
      assert_equal "shotgun-old-x", P.workspace_handle(record.except("backend"))
      assert_equal "shotgun-old-x", P.workspace_handle(record.merge("backend" => {"name" => "podman", "workspace" => nil}))
    end

    def test_workspace_handle_falls_back_to_the_volume_for_a_malformed_backend
      record = {"id" => "x", "git" => true, "volume" => "shotgun-old-x"}
      ["podman", ["podman"], 1, {"workspace" => 1}, {"workspace" => ["v"]}].each do |backend|
        assert_equal "shotgun-old-x", P.workspace_handle(record.merge("backend" => backend)), backend.inspect
      end
      assert_nil P.workspace_handle({"id" => "x", "git" => true, "backend" => "podman"})
    end

    def test_workspace_handle_is_nil_outside_git_mode
      assert_nil P.workspace_handle({"id" => "x", "git" => false})
      assert_nil P.workspace_handle({"id" => "x", "git" => false, "volume" => "shotgun-v",
                                     "backend" => {"name" => "podman", "workspace" => nil}})
      assert_nil P.workspace_handle({"id" => "x", "git" => true})
    end

    def test_workspace_reader_is_podman_unshare
      assert_equal Shotgun::Deliver::UNSHARE, P.workspace_reader
    end

    def test_network_exists_asks_podman_network_exists
      calls = []
      podman = lambda do |args|
        calls << args
        ["", args.last == "shotgun-egress-aaaa"]
      end
      assert P.network_exists?("shotgun-egress-aaaa", podman: podman)
      refute P.network_exists?("shotgun-egress-bbbb", podman: podman)
      assert_equal [%w[network exists shotgun-egress-aaaa], %w[network exists shotgun-egress-bbbb]], calls
    end

    def test_orphan_networks_are_egress_sweepable
      calls = []
      podman = lambda do |args|
        calls << args
        case args[0..1]
        when %w[network ls] then ["shotgun-egress-dead\nother-net\n", true]
        when %w[network inspect] then ['[{"created":"2020-01-01T00:00:00Z","containers":{}}]', true]
        else ["", false]
        end
      end
      assert_equal ["shotgun-egress-dead"], P.orphan_networks(podman: podman)
      assert_equal ["network", "ls", "--filter", "label=#{Shotgun::Egress::LABEL}", "--format", "{{.Name}}"], calls.first
      assert_equal %w[network inspect shotgun-egress-dead], calls.last
    end

    def test_image_tags_parses_podman_images
      calls = []
      podman = lambda do |args|
        calls << args
        [<<~IMAGES, true]
          localhost/shotgun-repo-111111:repo sha256:bbb
          localhost/shotgun-agent:latest sha256:ccc
          <none>:<none> sha256:ddd
        IMAGES
      end
      assert_equal [["localhost/shotgun-repo-111111:repo", "sha256:bbb"], ["localhost/shotgun-agent:latest", "sha256:ccc"]],
                   P.image_tags(podman: podman)
      assert_equal [["images", "--no-trunc", "--format", "{{.Repository}}:{{.Tag}} {{.ID}}"]], calls
    end

    def test_image_tags_raises_when_podman_images_fails
      error = assert_raises(Shotgun::Error) { P.image_tags(podman: ->(_args) { ["boom\n", false] }) }
      assert_equal "podman images failed: boom", error.message
    end
  end
end
