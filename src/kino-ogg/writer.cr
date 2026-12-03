module Kino::Ogg
  class Writer
    getter serial_number : UInt32
    getter sequence_number : UInt32 = 0_u32

    @io : IO
    @pending_segments : Array(Bytes)
    @pending_continued : Bool = false
    @pending_bos : Bool = false
    @pending_eos : Bool = false
    @pending_has_completed : Bool = false
    @pending_granule : Int64 = -1_i64

    def initialize(@io : IO, @serial_number : UInt32 = 1_u32)
      @pending_segments = Array(Bytes).new
    end

    def write_packet(
      data : Bytes,
      granule_position : Int64,
      *,
      bos : Bool = false,
      eos : Bool = false,
      flush : Bool = true,
    ) : Nil
      flush_before_new_packet(bos)

      @pending_bos = true if bos
      source = flush ? data : data.dup
      append_packet_segments(source, granule_position, eos)

      emit_page(@pending_granule, @pending_eos) if flush
    end

    def flush_page(granule_position : Int64? = nil, eos : Bool = false) : Nil
      if @pending_segments.empty?
        emit_page(granule_position || 0_i64, true) if eos
        return
      end

      granule = granule_position || (@pending_has_completed ? @pending_granule : -1_i64)
      emit_page(granule, eos || @pending_eos)
    end

    private def flush_before_new_packet(bos : Bool) : Nil
      return if @pending_segments.empty?
      return unless bos || @pending_segments.size == Page::MAX_SEGMENTS

      granule = @pending_has_completed ? @pending_granule : -1_i64
      emit_page(granule, @pending_eos)
    end

    private def append_packet_segments(
      source : Bytes,
      granule_position : Int64,
      eos : Bool,
    ) : Nil
      offset = 0
      loop do
        remaining = source.size - offset
        seg_len = remaining >= Page::MAX_SEGMENT_LEN ? Page::MAX_SEGMENT_LEN : remaining
        @pending_segments << source[offset, seg_len]
        offset += seg_len

        if seg_len < Page::MAX_SEGMENT_LEN
          @pending_has_completed = true
          @pending_granule = granule_position
          @pending_eos = true if eos
          break
        end

        if @pending_segments.size == Page::MAX_SEGMENTS
          granule = @pending_has_completed ? @pending_granule : -1_i64
          emit_page(granule, false)
          @pending_continued = true
        end
      end
    end

    private def emit_page(granule_position : Int64, page_eos : Bool) : Nil
      header = build_header(granule_position, page_eos)
      seg_table = StaticArray(UInt8, Page::MAX_SEGMENTS).new(0_u8)
      @pending_segments.each_with_index do |segment, index|
        seg_table[index] = segment.size.to_u8
      end
      seg_slice = seg_table.to_slice[0, @pending_segments.size]

      crc = compute_page_crc(header.to_slice, seg_slice)
      IO::ByteFormat::LittleEndian.encode(crc, header.to_slice[22, 4])

      @io.write(header.to_slice)
      @io.write(seg_slice) unless seg_slice.empty?
      @pending_segments.each do |segment|
        @io.write(segment) unless segment.empty?
      end

      @sequence_number &+= 1_u32
      reset_pending
    end

    private def build_header(granule_position : Int64, page_eos : Bool) : StaticArray(UInt8, 27)
      header = StaticArray(UInt8, 27).new(0_u8)
      slice = header.to_slice
      slice[0, 4].copy_from(Page::CAPTURE_PATTERN)
      slice[4] = 0_u8

      header_type = 0_u8
      header_type |= Page::CONTINUED if @pending_continued
      header_type |= Page::BOS if @pending_bos
      header_type |= Page::EOS if page_eos
      slice[5] = header_type

      IO::ByteFormat::LittleEndian.encode(granule_position, slice[6, 8])
      IO::ByteFormat::LittleEndian.encode(@serial_number, slice[14, 4])
      IO::ByteFormat::LittleEndian.encode(@sequence_number, slice[18, 4])
      slice[26] = @pending_segments.size.to_u8
      header
    end

    private def compute_page_crc(header : Bytes, seg_slice : Bytes) : UInt32
      crc = CRC32.update(0_u32, header)
      crc = CRC32.update(crc, seg_slice)
      @pending_segments.each do |segment|
        crc = CRC32.update(crc, segment) unless segment.empty?
      end
      crc
    end

    private def reset_pending : Nil
      @pending_segments.clear
      @pending_continued = false
      @pending_bos = false
      @pending_eos = false
      @pending_has_completed = false
      @pending_granule = -1_i64
    end
  end
end
