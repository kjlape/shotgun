require "date"
require "json"
require "fileutils"
require "open3"
require "tmpdir"

module Shotgun
  # The agent's signing key: one dedicated ed25519 key Shotgun makes and keeps
  # in its own store under $HOME, so the user can register its public half on
  # a forge and recognise commits made by a Shotgun session. The store is
  # host-only: it is in Paths::PROTECTED_DIRS, so no .pi-sandbox path can
  # reach it. Key is the pure value (date math, wording); the module functions
  # are the imperative shell over host files and `ssh-keygen`.
  module Signing
    # under $HOME (Paths.home, never XDG)
    DIR = File.join(".local", "share", "shotgun", "signing")
    KEY = "agent_ed25519"
    META = "key.json"
    DEFAULT_EXPIRES = "30d"
    NEAR_EXPIRY_DAYS = 7

    Key = Struct.new(:fingerprint, :public_key, :name, :email, :created, :expires, keyword_init: true) do
      # @return [Date] the last day Shotgun hands the key out
      def expires_on = Date.iso8601(expires)

      # The key is usable through the displayed date (D4).
      def expired?(today) = today > expires_on

      def days_left(today) = (expires_on - today).to_i

      def near_expiry?(today) = !expired?(today) && days_left(today) <= NEAR_EXPIRY_DAYS

      # @return [String] "SHA256:Qm4v…9xT": enough to recognise, not to compare
      def short_fingerprint
        algo, digest = fingerprint.split(":", 2)
        return fingerprint if digest.nil? || digest.length <= 8

        "#{algo}:#{digest[0, 4]}…#{digest[-3..]}"
      end

      # @return [String] "Name <email>"
      def identity = "#{name} <#{email}>"

      # @return [String] the expiry as `status` shows it: the date plus the
      #   days left, "(expired)" once past (D10)
      def expires_text(today)
        return "#{expires} (expired)" if expired?(today)

        "#{expires} (#{days_left(today)} days left)"
      end

      # The launch summary's tail and `status` share this wording.
      # @return [String] "agent key SHA256:Qm4v…9xT as Name <email>, expires 2027-01-04[, in N days]"
      def summary(today)
        tail = near_expiry?(today) ? ", in #{days_left(today)} days" : ""
        "agent key #{short_fingerprint} as #{identity}, expires #{expires}#{tail}"
      end

      # D16's record shape; never the private key.
      def to_record
        {"fingerprint" => fingerprint, "public_key" => public_key, "name" => name,
         "email" => email, "expires" => expires}
      end
    end

    # key.json is unreadable or not a key record. Only remove may delete past
    # it (D28); everything else keeps refusing.
    class Malformed < Shotgun::Error; end

    # create when a key already exists (D5): rotating is remove, then create.
    class Exists < Shotgun::Error
      attr_reader :key

      def initialize(key)
        @key = key
        super("an agent signing key already exists (#{key.fingerprint}, expires #{key.expires}); " \
              "run `shotgun signing remove` first")
      end
    end

    # @return [String] the store directory
    def self.dir(home = Shotgun::Paths.home) = File.join(home, DIR)

    # @return [String] the private key's host path (read by the key transport only)
    def self.private_key_path(home = Shotgun::Paths.home) = File.join(dir(home), KEY)

    # @param home [String] $HOME
    # @return [Key, nil] nil when key.json or the key file is absent
    # @raise [Shotgun::Error] on a symlinked store dir
    # @raise [Malformed] on a malformed key.json
    def self.load(home: Shotgun::Paths.home)
      refuse_symlinks!(home)
      meta = File.join(dir(home), META)
      return nil unless File.file?(meta) && File.file?(private_key_path(home))

      data = JSON.parse(File.read(meta))
      fields = Key.members.map(&:to_s)
      raise Malformed, "signing: #{meta} is not a key record" unless data.is_a?(Hash) && fields.all? { |f| data[f].is_a?(String) }

      key = Key.new(**fields.to_h { |f| [f.to_sym, data[f]] })
      key.expires_on # a bad date is a malformed record too
      key
    rescue JSON::ParserError, Date::Error
      raise Malformed, "signing: #{File.join(dir(home), META)} is malformed"
    end

    # @param text [String] "Nd", "Nw" or "YYYY-MM-DD"; no cap, no "never"
    # @param today [Date]
    # @return [Date]
    # @raise [Shotgun::Error] on anything else, or a date before today (D20;
    #   "0d" is allowed: usable through today only)
    def self.parse_expires(text, today:)
      text = text.to_s
      date =
        case text
        when /\A(\d+)d\z/ then today + Regexp.last_match(1).to_i
        when /\A(\d+)w\z/ then today + (Regexp.last_match(1).to_i * 7)
        when /\A\d{4}-\d{2}-\d{2}\z/
          begin
            Date.iso8601(text)
          rescue Date::Error
            raise Shotgun::Error, "signing: --expires #{text.inspect} is not a date"
          end
        else
          raise Shotgun::Error, "signing: --expires must be Nd, Nw or YYYY-MM-DD (got #{text.inspect})"
        end
      raise Shotgun::Error, "signing: --expires #{date.iso8601} is in the past" if date < today

      date
    end

    # Makes the key pair in the store and records it.
    # @param name [String] @param email [String]
    # @param expires [Date, String] a Date, or text for parse_expires
    # @param today [Date]
    # @param keygen [String] the ssh-keygen to run (a seam for tests)
    # @return [Key]
    # @raise [Exists] when a key is already there (D5)
    # @raise [Shotgun::Error] on a symlinked dir, or no runnable ssh-keygen
    #   (with an install hint, D3); nothing is written in either case
    def self.create(name:, email:, expires:, today:, home: Shotgun::Paths.home, keygen: "ssh-keygen")
      expires = parse_expires(expires, today: today) unless expires.is_a?(Date)
      existing = load(home: home)
      raise Exists.new(existing) if existing
      raise Shotgun::Error, "signing: ssh-keygen is needed to make the key; install OpenSSH (e.g. the openssh package)" unless runnable?(keygen)

      store = dir(home)
      FileUtils.mkdir_p(store, mode: 0o700)
      File.chmod(0o700, store)
      Dir.mktmpdir(".new-", store) do |tmp|
        File.chmod(0o700, tmp)
        # -N "": sessions run unattended, so a passphrase would sit next to the key
        run!(keygen, "-q", "-t", "ed25519", "-N", "", "-C", email, "-f", File.join(tmp, KEY))
        pub = File.read(File.join(tmp, "#{KEY}.pub")).strip
        fingerprint = run!(keygen, "-lf", File.join(tmp, "#{KEY}.pub")).split[1]
        raise Shotgun::Error, "signing: could not read the new key's fingerprint" unless fingerprint&.start_with?("SHA256:")

        File.chmod(0o600, File.join(tmp, KEY))
        File.chmod(0o644, File.join(tmp, "#{KEY}.pub"))
        key = Key.new(fingerprint: fingerprint, public_key: pub, name: name, email: email,
                      created: today.iso8601, expires: expires.iso8601)
        File.rename(File.join(tmp, KEY), File.join(store, KEY))
        File.rename(File.join(tmp, "#{KEY}.pub"), File.join(store, "#{KEY}.pub"))
        write_meta(store, key)
        key
      end
    end

    # What remove would delete, without raising on a malformed record.
    # @return [Key, :malformed, nil]
    # @raise [Shotgun::Error] on a symlinked store dir
    def self.stored(home: Shotgun::Paths.home)
      load(home: home)
    rescue Malformed
      :malformed
    end

    # Deletes the store's key files, and the dir when nothing else is in it.
    # key.json goes first, so load sees no key from then on. A malformed
    # key.json is deleted too (D28); a symlinked store is still refused.
    # @param home [String] $HOME
    # @return [Key, :malformed, nil] what was removed; nil when there was no
    #   key (D21)
    # @raise [Shotgun::Error] on a symlinked store dir
    def self.remove(home: Shotgun::Paths.home)
      key = stored(home: home)
      return nil unless key

      store = dir(home)
      [META, KEY, "#{KEY}.pub"].each { |f| FileUtils.rm_f(File.join(store, f)) }
      Dir.rmdir(store) if Dir.empty?(store)
      key
    end

    # key.json last, so load sees a key only once its files are in place.
    # Atomic 0600 write (tmp + rename), like Approval.write_store.
    def self.write_meta(store, key)
      path = File.join(store, META)
      tmp = "#{path}.#{Process.pid}.tmp"
      File.write(tmp, JSON.pretty_generate(key.to_h.transform_keys(&:to_s)) + "\n", perm: 0o600)
      File.rename(tmp, path)
    end
    private_class_method :write_meta

    # A planted symlink could aim the store, and so the private key, elsewhere.
    def self.refuse_symlinks!(home)
      [File.dirname(dir(home)), dir(home)].each do |path|
        raise Shotgun::Error, "signing: #{path} is a symlink; refusing to use it" if File.symlink?(path)
      end
    end
    private_class_method :refuse_symlinks!

    # The one PATH lookup (also Deliver's): a path with a "/" is checked as
    # given, a bare name is searched in $PATH. A directory is not runnable.
    # @param cmd [String]
    # @return [Boolean]
    def self.runnable?(cmd)
      return executable_file?(cmd) if cmd.include?("/")

      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |d| executable_file?(File.join(d, cmd)) }
    end

    def self.executable_file?(path) = File.executable?(path) && !File.directory?(path)
    private_class_method :executable_file?

    def self.run!(*argv)
      out, err, status = Open3.capture3(*argv)
      raise Shotgun::Error, "signing: #{argv.first} failed: #{err.strip}" unless status.success?

      out
    end
    private_class_method :run!
  end
end
