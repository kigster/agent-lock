# frozen_string_literal: true

require_relative "platform"

module Agent
  module Lock
    # Whether a lock was taken in the very directory a checkout is, so that
    # the paths it names are files here.
    #
    # Judged by the directory itself, not by the machine. On Linux the
    # machine carries the pid namespace, so two containers sharing one
    # checkout through a bind mount were strangers to each other, though
    # they write the same files. The bare machine id would not do either:
    # images bake `/etc/machine-id` in, so containers on many hosts, each
    # with a checkout at `/workspace`, would all have been one machine, and
    # a thaw on one would have cleared flags on another's files.
    #
    # What a lock keeps instead is the kernel it was taken under (the bare
    # boot id, see Platform::Posix#boot_id) and the device and inode of the
    # checkout root, which name one directory for as long as that kernel
    # runs, whatever the namespace and whatever path it is mounted at.
    # Sibling containers that each clone into `/workspace` have overlay
    # mounts of their own, and so devices of their own.
    #
    # A reboot ends the kernel, and device numbers need not survive it, so
    # a lock from an earlier boot is local only by the same evidence
    # liveness takes a reboot on (Record#node, `machine`), at the same path,
    # with the same inode. Without that, a holder killed by the reboot left
    # its files frozen and no lock to thaw them from.
    #
    # Anything unreadable, on either side, is not local: a lock an older gem
    # wrote without the mark, a platform that cannot read a boot id, a root
    # that cannot be stat'ed, an inode the filesystem reports as 0.
    module Locality
      # The directory a lock was taken in, as one kernel knows it.
      #
      # @!attribute [r] boot
      #   @return [String] Platform::Posix#boot_id when it was read
      # @!attribute [r] device
      #   @return [Integer] `File::Stat#dev` of the checkout root
      # @!attribute [r] inode
      #   @return [Integer] `File::Stat#ino` of the checkout root
      Mark = Data.define(:boot, :device, :inode) do
        # @return [String] `<boot>:<device>:<inode>`, as Record#tree_id keeps it
        def to_s = "#{boot}:#{device}:#{inode}"
      end

      # {Mark#to_s}, read back. The boot is matched greedily, so a boot id
      # with a colon of its own still parses.
      FORMAT = /\A(?<boot>.+):(?<device>\d+):(?<inode>\d+)\z/

      module_function

      # @param root [String] the root of a checkout, absolute
      # @param platform [Platform::Posix, Platform::Unknown]
      # @return [String, nil] what a lock taken there records; nil when it
      #   cannot be read, which no reader takes for local
      def of(root, platform = Platform.current) = read(root, platform)&.to_s

      # @param record [Record]
      # @param root [String] the root of a checkout, absolute
      # @param platform [Platform::Posix, Platform::Unknown]
      # @return [Boolean] whether `record` was taken in the directory at `root`
      def local?(record, root, platform = Platform.current)
        there = parse(record.tree_id)
        here = read(root, platform)
        return false if there.nil? || here.nil? || there.inode != here.inode
        return there.device == here.device if there.boot == here.boot

        record.tree == root && record.node(platform) == :rebooted
      end

      # @param text [String, nil] as Record#tree_id holds it
      # @return [Mark, nil] nil for nothing, or for anything else it cannot read
      def parse(text)
        found = FORMAT.match(text.to_s.strip)
        found && Mark.new(boot: found[:boot], device: Integer(found[:device]), inode: Integer(found[:inode]))
      end

      # `File::Stat#dev` and `#ino` are plain Ruby on every platform. macOS
      # and Linux give the device and inode numbers; Ruby on Windows gives
      # the volume serial number and the file index, and an inode of 0
      # where it has none, which is no answer.
      #
      # @param root [String, nil]
      # @param platform [Platform::Posix, Platform::Unknown]
      # @return [Mark, nil] nil when the boot or the directory cannot be read
      def read(root, platform)
        boot = platform.boot_id
        return nil if boot.nil? || root.nil?

        stat = File.stat(root)
        Mark.new(boot: boot, device: stat.dev, inode: stat.ino) unless stat.ino.zero?
      rescue SystemCallError
        nil
      end
      private_class_method :read
    end
  end
end
