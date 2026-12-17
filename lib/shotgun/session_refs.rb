require "open3"
require "shellwords"
require_relative "deliver"
require_relative "git_dir"

# A safe read of a session clone's branch list for `shotgun clean`. The clone
# is agent-written, so nothing in it may run on the host: after
# Deliver.check_clone rules out its redirects, `git ls-remote` asks the same
# wrapped `git upload-pack --strict` delivery uses for the refs. Host git runs
# from the directory its caller names (shotgun clean passes "/", since
# ls-remote needs no repo), never in the clone; it copies no objects and
# writes nothing.
# Imperative shell, one job.
module Shotgun::SessionRefs
  # @param repo_dir [String] where git runs (any directory; ls-remote needs no repo, and the clone is never it)
  # @param clone [String] the clone's work tree (the volume's mountpoint)
  # @param wrap [Array<String>] command prefix that can read the clone
  #   (Deliver::UNSHARE for a real volume; [] for a plain directory)
  # @return [Hash] {head: "refs/heads/x" or nil (detached), branches: {"name" => sha}}
  # @raise [Shotgun::Error] when check_clone refuses or ls-remote fails
  def self.list(repo_dir, clone, wrap: [])
    Shotgun::Deliver.check_clone(clone, wrap: wrap)
    upload_pack = Shellwords.join([*wrap, "git", "upload-pack", "--strict"])
    # CLEAN_ENV: an inherited GIT_DIR/GIT_WORK_TREE never steers host git
    out, err, status = Open3.capture3(Shotgun::GitDir::CLEAN_ENV, "git", "-C", repo_dir, "ls-remote", "--symref",
                                      "--upload-pack", upload_pack, File.join(clone, ".git"))
    raise Shotgun::Error, "cannot list branches of #{clone}: #{err.strip}" unless status.success?

    parse(out)
  end

  # @param out [String] ls-remote --symref output
  # @return [Hash] as list; every line that isn't HEAD's symref or a branch is ignored
  def self.parse(out)
    head = nil
    branches = {}
    out.each_line(chomp: true) do |line|
      if (m = line.match(/\Aref: (refs\/heads\/\S.*)\tHEAD\z/))
        head = m[1]
      elsif (m = line.match(/\A([0-9a-f]{40,64})\trefs\/heads\/(.+)\z/))
        branches[m[2]] = m[1]
      end
    end
    {head: head, branches: branches}
  end
end
