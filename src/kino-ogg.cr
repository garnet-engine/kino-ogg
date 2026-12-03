module Kino::Ogg
  class Error < Exception
  end

  def self.crc32(data : Bytes) : UInt32
    CRC32.checksum(data)
  end
end

require "./kino-ogg/crc32"
require "./kino-ogg/page"
require "./kino-ogg/writer"
require "./kino-ogg/reader"
