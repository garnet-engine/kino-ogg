module Kino::Ogg
  struct Page
    CAPTURE_PATTERN = Bytes[0x4F_u8, 0x67_u8, 0x67_u8, 0x53_u8] # "OggS"
    HEADER_SIZE     =  27
    MAX_SEGMENTS    = 255
    MAX_SEGMENT_LEN = 255
    MAX_PAGE_SIZE   = HEADER_SIZE + MAX_SEGMENTS + (MAX_SEGMENTS * MAX_SEGMENT_LEN)

    CONTINUED = 0x01_u8
    BOS       = 0x02_u8
    EOS       = 0x04_u8

    getter version : UInt8
    getter header_type : UInt8
    getter granule_position : Int64
    getter serial_number : UInt32
    getter sequence_number : UInt32
    getter checksum : UInt32
    getter segments : Array(Bytes)

    def initialize(
      @version : UInt8,
      @header_type : UInt8,
      @granule_position : Int64,
      @serial_number : UInt32,
      @sequence_number : UInt32,
      @checksum : UInt32,
      @segments : Array(Bytes),
    )
    end

    def continued? : Bool
      (@header_type & CONTINUED) != 0
    end

    def bos? : Bool
      (@header_type & BOS) != 0
    end

    def eos? : Bool
      (@header_type & EOS) != 0
    end

    def payload : Bytes
      total = 0
      @segments.each { |segment| total += segment.size }
      return Bytes.empty if total == 0

      result = Bytes.new(total)
      offset = 0
      @segments.each do |segment|
        unless segment.empty?
          result[offset, segment.size].copy_from(segment)
          offset += segment.size
        end
      end
      result
    end

    def ends_with_incomplete_packet? : Bool
      !@segments.empty? && @segments.last.size == MAX_SEGMENT_LEN
    end
  end

  struct Packet
    getter data : Bytes
    getter serial_number : UInt32
    getter granule_position : Int64
    getter? bos : Bool
    getter? eos : Bool

    def initialize(
      @data : Bytes,
      @serial_number : UInt32,
      @granule_position : Int64,
      @bos : Bool = false,
      @eos : Bool = false,
    )
    end

    def bos : Bool
      @bos
    end

    def eos : Bool
      @eos
    end
  end
end
