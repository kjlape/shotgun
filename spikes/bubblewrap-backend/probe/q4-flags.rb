# Q4 plumbing check: extends the CLI's flag tables IN MEMORY (product code
# untouched) with --backend (a VALUE_FLAG, like --agent) and --allow-backends
# (a LIST_FLAG, like --allow-profiles: repeats intersect), then runs the real
# take_flags/split_args on sample argvs and applies a stand-in validation.
# Shows the parse is a table entry and where the value would be threaded.
lib = File.expand_path("../../../lib", __dir__)
$LOAD_PATH.unshift(lib)
require "shotgun"
# exe/shotgun ends in `exit dispatch(ARGV)`; load only its module body
src = File.read(File.expand_path("../../../exe/shotgun", __dir__)).sub(/^exit Shotgun::CLI\.dispatch\(ARGV\)\s*\z/, "")
                                                         .sub(%r{^require_relative "\.\./lib/shotgun"$}, "")
eval(src, TOPLEVEL_BINDING, "exe/shotgun")

cli = Shotgun::CLI
{VALUE_FLAGS: {"--backend" => :backend}, LIST_FLAGS: {"--allow-backends" => :allow_backends},
 FLAG_DEFAULTS: {backend: nil, allow_backends: []}}.each do |name, extra|
  merged = cli.const_get(name).merge(extra).freeze
  cli.send(:remove_const, name)
  cli.const_set(name, merged)
end

AVAILABLE = %w[podman bwrap].freeze
# stand-in for the pitch's rule: unknown → refused; outside every --allow-backends → refused (exit 2)
def resolve(opts)
  backend = opts[:backend] || "podman"
  return "refused: unknown backend #{backend.inspect} (available: #{AVAILABLE.join(", ")})" unless AVAILABLE.include?(backend)

  sets = opts[:allow_backends].map { |v| v.split(",") }
  allowed = sets.empty? ? AVAILABLE : sets.reduce(:&)
  return "refused (exit 2, backend_not_allowed): #{backend} not in #{allowed.inspect}" unless allowed.include?(backend)

  "backend=#{backend} → Plan.for(…, backend: #{backend.inspect}) → plan.rb:239 argv dispatch"
end

[
  %w[--backend bwrap /r],
  %w[--backend=bwrap --git /r -- pi],
  %w[/r --backend bwrap],
  %w[--backend docker /r],
  %w[--allow-backends podman,bwrap --allow-backends podman --backend bwrap /r],
  %w[--allow-backends podman,bwrap --backend bwrap /r]
].each do |argv|
  repo, cmd, opts = cli.split_args(argv.dup)
  puts "#{argv.join(" ").ljust(72)} repo=#{repo} cmd=#{cmd.inspect} backend=#{opts[:backend].inspect} " \
       "allow=#{opts[:allow_backends].inspect}\n    #{resolve(opts)}"
end
