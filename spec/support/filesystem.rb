# frozen_string_literal: true

# What the filesystem under a spec really does, asked of the filesystem. A
# stub answering for it would only test the stub.
module FilesystemHelpers
  # Whether a directory is found under its own name in the other case, which
  # is true on APFS and NTFS as they ship and false on ext4. Nothing is
  # written: the directory is already there to be asked about.
  #
  # @param dir [String] a directory that exists, with a letter in its name
  # @return [Boolean]
  def case_insensitive?(dir)
    File.exist?(File.join(File.dirname(dir), File.basename(dir).swapcase))
  end
end

RSpec.configure do |config|
  config.include FilesystemHelpers
end
