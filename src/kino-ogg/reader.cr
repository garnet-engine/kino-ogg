module Kino::Ogg
  class Reader
    private SEEK_WINDOW_SIZE      = 65_536_i64
    private LINEAR_SCAN_THRESHOLD =  8_192_i64
    private ZERO_CRC_BYTES        = Bytes[0_u8, 0_u8, 0_u8, 0_u8]

    private class StreamState
      property buffer : IO::Memory
      property? in_progress : Bool = false
      property? bos : Bool = false

      def initialize
        @buffer = IO::Memory.new
      end

      def reset_packet : Nil
        @buffer.clear
        @in_progress = false
        @bos = false
      end
    end

    @io : IO
    @serial_number : UInt32?
    @verify_crc : Bool
    @streams : Hash(UInt32, StreamState)
    @packet_queue : Deque(Packet)

    def initialize(
      @io : IO,
      *,
      @serial_number : UInt32? = nil,
      @verify_crc : Bool = true,
    )
      @streams = Hash(UInt32, StreamState).new
      @packet_queue = Deque(Packet).new
    end

    def read_page : Page?
      loop do
        page = read_raw_page
        return nil unless page
        return page if @serial_number.nil? || page.serial_number == @serial_number
      end
    end

    def read_packet : Packet?
      return @packet_queue.shift unless @packet_queue.empty?

      while page = read_page
        process_page_packets(page)
        return @packet_queue.shift unless @packet_queue.empty?
      end

      nil
    end

    def last_granule_position(serial : UInt32? = nil) : Int64?
      bounds = try_seek_bounds
      return nil unless bounds

      saved_pos, file_size = bounds
      begin
        find_last_granule(file_size, serial || @serial_number)
      ensure
        @io.seek(saved_pos)
      end
    end

    def seek_to_granule(target : Int64, serial : UInt32? = nil) : Bool
      return false if target < 0

      bounds = try_seek_bounds
      return false unless bounds

      saved_pos, file_size = bounds
      if file_size == 0
        @io.seek(saved_pos)
        return false
      end

      seek_to_granule_in_bounds(target, serial || @serial_number, saved_pos, file_size)
    end

    private def read_raw_page : Page?
      return nil unless find_capture_pattern

      header = StaticArray(UInt8, 27).new(0_u8)
      header_slice = header.to_slice
      header_slice[0, 4].copy_from(Page::CAPTURE_PATTERN)
      read_exact(header_slice[4, 23])

      version = header_slice[4]
      raise Error.new("Unsupported Ogg page version: #{version}") unless version == 0_u8

      segment_count = header_slice[26].to_i
      segment_table = Bytes.new(segment_count)
      read_exact(segment_table) if segment_count > 0

      payload_size = sum_segments(segment_table)
      payload = Bytes.new(payload_size)
      read_exact(payload) if payload_size > 0

      checksum = IO::ByteFormat::LittleEndian.decode(UInt32, header_slice[22, 4])
      if @verify_crc
        computed = compute_page_crc(header_slice, segment_table, payload)
        if computed != checksum
          raise Error.new(
            "Ogg page CRC mismatch (expected 0x#{checksum.to_s(16).rjust(8, '0')}, " \
            "got 0x#{computed.to_s(16).rjust(8, '0')})"
          )
        end
      end

      build_page(header_slice, checksum, segment_table, payload)
    end

    private def find_capture_pattern : Bool
      matched = 0
      while matched < 4
        byte = @io.read_byte
        return false unless byte

        if byte == Page::CAPTURE_PATTERN[matched]
          matched += 1
        elsif byte == Page::CAPTURE_PATTERN[0]
          matched = 1
        else
          matched = 0
        end
      end
      true
    end

    private def read_exact(slice : Bytes) : Nil
      offset = 0
      while offset < slice.size
        bytes_read = @io.read(slice[offset, slice.size - offset])
        raise Error.new("Unexpected EOF while reading Ogg page") if bytes_read == 0
        offset += bytes_read
      end
    end

    private def try_read_exact(slice : Bytes) : Bool
      offset = 0
      while offset < slice.size
        bytes_read = @io.read(slice[offset, slice.size - offset])
        return false if bytes_read == 0
        offset += bytes_read
      end
      true
    end

    private def sum_segments(segment_table : Bytes) : Int32
      total = 0
      segment_table.each { |seg_len| total += seg_len.to_i }
      total
    end

    private def compute_page_crc(header : Bytes, segment_table : Bytes, payload : Bytes) : UInt32
      crc = CRC32.update(0_u32, header[0, 22])
      crc = CRC32.update(crc, ZERO_CRC_BYTES)
      crc = CRC32.update(crc, header[26, 1])
      crc = CRC32.update(crc, segment_table) unless segment_table.empty?
      crc = CRC32.update(crc, payload) unless payload.empty?
      crc
    end

    private def build_page(
      header : Bytes,
      checksum : UInt32,
      segment_table : Bytes,
      payload : Bytes,
    ) : Page
      segments = Array(Bytes).new(segment_table.size)
      offset = 0
      segment_table.each do |seg_len|
        len = seg_len.to_i
        segments << payload[offset, len]
        offset += len
      end

      Page.new(
        version: header[4],
        header_type: header[5],
        granule_position: IO::ByteFormat::LittleEndian.decode(Int64, header[6, 8]),
        serial_number: IO::ByteFormat::LittleEndian.decode(UInt32, header[14, 4]),
        sequence_number: IO::ByteFormat::LittleEndian.decode(UInt32, header[18, 4]),
        checksum: checksum,
        segments: segments,
      )
    end

    private def process_page_packets(page : Page) : Nil
      state = (@streams[page.serial_number] ||= StreamState.new)
      start_index = resolve_continuation(page, state)
      completed = Array({Bytes, Bool}).new

      index = start_index
      while index < page.segments.size
        segment = page.segments[index]
        unless state.in_progress?
          state.in_progress = true
          state.bos = page.bos? && completed.empty?
        end

        state.buffer.write(segment) unless segment.empty?
        if segment.size < Page::MAX_SEGMENT_LEN
          completed << {state.buffer.to_slice.dup, state.bos?}
          state.reset_packet
        end
        index += 1
      end

      enqueue_completed_packets(page, completed)
    end

    private def resolve_continuation(page : Page, state : StreamState) : Int32
      if page.continued?
        return 0 if state.in_progress?

        index = 0
        while index < page.segments.size
          seg_len = page.segments[index].size
          index += 1
          break if seg_len < Page::MAX_SEGMENT_LEN
        end
        index
      else
        state.reset_packet if state.in_progress?
        0
      end
    end

    private def enqueue_completed_packets(
      page : Page,
      completed : Array({Bytes, Bool}),
    ) : Nil
      last_index = completed.size - 1
      completed.each_with_index do |(data, is_bos), index|
        is_last = index == last_index
        granule = is_last ? page.granule_position : -1_i64
        eos = is_last && page.eos?
        @packet_queue << Packet.new(data, page.serial_number, granule, bos: is_bos, eos: eos)
      end
    end

    private def try_seek_bounds : {Int64, Int64}?
      saved_pos = @io.pos.to_i64
      @io.seek(0, IO::Seek::End)
      file_size = @io.pos.to_i64
      {saved_pos, file_size}
    rescue IO::Error
      nil
    end

    private def seek_to_granule_in_bounds(
      target : Int64,
      requested_serial : UInt32?,
      saved_pos : Int64,
      file_size : Int64,
    ) : Bool
      first = scan_valid_page(0_i64, file_size, requested_serial)
      unless first
        @io.seek(saved_pos)
        return false
      end

      first_page, first_offset, _ = first
      target_serial = requested_serial || first_page.serial_number

      if target == 0 || (first_page.granule_position >= 0 && first_page.granule_position >= target)
        seek_and_reset(first_offset)
        return true
      end

      last_gp = find_last_granule(file_size, target_serial)
      if last_gp.nil? || target > last_gp
        @io.seek(saved_pos)
        return false
      end

      low, best_offset = bisect_granule(first_offset, file_size, target, target_serial)
      if linear_seek_granule(low, best_offset, file_size, target, target_serial)
        return true
      end

      if best_offset
        seek_and_reset(best_offset)
        return true
      end

      @io.seek(saved_pos)
      false
    end

    private def bisect_granule(
      first_offset : Int64,
      file_size : Int64,
      target : Int64,
      target_serial : UInt32,
    ) : {Int64, Int64?}
      low = first_offset
      high = file_size
      best_offset : Int64? = nil

      while high - low > LINEAR_SCAN_THRESHOLD
        mid = low + (high - low) // 2
        found = scan_next_page_with_granule(mid, high, target_serial)
        unless found
          high = mid
          next
        end

        page, page_offset, page_end = found
        if page.granule_position >= target
          best_offset = page_offset
          high = page_offset
        elsif page.ends_with_incomplete_packet?
          low = page_offset
        else
          low = page_end
        end
      end

      {low, best_offset}
    end

    private def linear_seek_granule(
      low : Int64,
      best_offset : Int64?,
      file_size : Int64,
      target : Int64,
      target_serial : UInt32,
    ) : Bool
      spanning_start : Int64? = nil
      scan_pos = low
      scan_limit = best_offset ? best_offset + 1 : file_size

      while found = scan_valid_page(scan_pos, scan_limit, target_serial)
        page, page_offset, page_end = found
        if page.granule_position >= target
          dest = (page.continued? && spanning_start) ? spanning_start : page_offset
          seek_and_reset(dest)
          return true
        end

        spanning_start = update_spanning_start(page, page_offset, spanning_start)
        scan_pos = page_end
      end

      false
    end

    private def update_spanning_start(
      page : Page,
      page_offset : Int64,
      current : Int64?,
    ) : Int64?
      if page.granule_position < 0
        page.continued? ? current : page_offset
      elsif page.ends_with_incomplete_packet?
        page_offset
      else
        nil
      end
    end

    private def find_last_granule(file_size : Int64, target_serial : UInt32?) : Int64?
      return nil if file_size == 0

      window_end = file_size
      while window_end > 0
        window_start = window_end > SEEK_WINDOW_SIZE ? window_end - SEEK_WINDOW_SIZE : 0_i64
        last_gp : Int64? = nil
        scan_pos = window_start

        while found = scan_valid_page(scan_pos, window_end, target_serial)
          page, _, page_end = found
          last_gp = page.granule_position if page.granule_position >= 0
          scan_pos = page_end
        end

        return last_gp if last_gp
        window_end = window_start
      end

      nil
    end

    private def scan_next_page_with_granule(
      start_pos : Int64,
      limit : Int64,
      target_serial : UInt32,
    ) : {Page, Int64, Int64}?
      scan_pos = start_pos
      while found = scan_valid_page(scan_pos, limit, target_serial)
        page, _, page_end = found
        return found if page.granule_position >= 0
        scan_pos = page_end
      end
      nil
    end

    private def scan_valid_page(
      start_pos : Int64,
      limit : Int64,
      target_serial : UInt32?,
    ) : {Page, Int64, Int64}?
      pos = start_pos
      @io.seek(pos)
      matched = 0

      while pos < limit + 3
        byte = @io.read_byte
        return nil unless byte
        pos += 1

        matched = advance_capture_match(matched, byte)
        next unless matched == 4

        candidate = pos - 4
        return nil if candidate >= limit

        page = try_read_page_after_capture
        if page
          page_end = @io.pos.to_i64
          if target_serial.nil? || page.serial_number == target_serial
            return {page, candidate, page_end}
          end
          pos = page_end
        else
          pos = candidate + 1
          @io.seek(pos)
        end
        matched = 0
      end

      nil
    end

    private def advance_capture_match(matched : Int32, byte : UInt8) : Int32
      if byte == Page::CAPTURE_PATTERN[matched]
        matched + 1
      elsif byte == Page::CAPTURE_PATTERN[0]
        1
      else
        0
      end
    end

    private def try_read_page_after_capture : Page?
      header = StaticArray(UInt8, 27).new(0_u8)
      header_slice = header.to_slice
      header_slice[0, 4].copy_from(Page::CAPTURE_PATTERN)
      return nil unless try_read_exact(header_slice[4, 23])
      return nil unless header_slice[4] == 0_u8

      segment_count = header_slice[26].to_i
      segment_table = Bytes.new(segment_count)
      return nil if segment_count > 0 && !try_read_exact(segment_table)

      payload_size = sum_segments(segment_table)
      payload = Bytes.new(payload_size)
      return nil if payload_size > 0 && !try_read_exact(payload)

      checksum = IO::ByteFormat::LittleEndian.decode(UInt32, header_slice[22, 4])
      if @verify_crc
        computed = compute_page_crc(header_slice, segment_table, payload)
        return nil unless computed == checksum
      end

      build_page(header_slice, checksum, segment_table, payload)
    end

    private def seek_and_reset(offset : Int64) : Nil
      @io.seek(offset)
      @packet_queue.clear
      @streams.clear
    end
  end
end
