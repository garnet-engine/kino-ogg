require "spec"
require "../src/kino-ogg"

private class NonSeekableIO < IO
  def initialize(@inner : IO, @max_read_chunk : Int32? = nil)
  end

  def read(slice : Bytes) : Int32
    if limit = @max_read_chunk
      capped = slice.size > limit ? slice[0, limit] : slice
      @inner.read(capped)
    else
      @inner.read(slice)
    end
  end

  def write(slice : Bytes) : Nil
    @inner.write(slice)
  end
end

private def expect_some(value : T?) : T forall T
  if value.nil?
    fail("Expected non-nil value")
  else
    value
  end
end

private def make_pattern(size : Int32, seed : Int32 = 0) : Bytes
  Bytes.new(size) { |index| ((index * 31 + seed * 17 + 7) & 0xFF).to_u8 }
end

private def build_multiplexed_stream(
  serial_a : UInt32,
  packets_a : Array({Bytes, Int64}),
  serial_b : UInt32,
  packets_b : Array({Bytes, Int64}),
) : Bytes
  buf_a = IO::Memory.new
  writer_a = Kino::Ogg::Writer.new(buf_a, serial_number: serial_a)
  packets_a.each_with_index do |(data, granule), index|
    writer_a.write_packet(
      data,
      granule,
      bos: index == 0,
      eos: index == packets_a.size - 1,
    )
  end

  buf_b = IO::Memory.new
  writer_b = Kino::Ogg::Writer.new(buf_b, serial_number: serial_b)
  packets_b.each_with_index do |(data, granule), index|
    writer_b.write_packet(
      data,
      granule,
      bos: index == 0,
      eos: index == packets_b.size - 1,
    )
  end

  pages_a = split_raw_pages(buf_a.to_slice)
  pages_b = split_raw_pages(buf_b.to_slice)

  muxed = IO::Memory.new
  max_count = Math.max(pages_a.size, pages_b.size)
  max_count.times do |index|
    muxed.write(pages_a[index]) if index < pages_a.size
    muxed.write(pages_b[index]) if index < pages_b.size
  end
  muxed.to_slice
end

private def split_raw_pages(raw : Bytes) : Array(Bytes)
  pages = Array(Bytes).new
  offset = 0
  while offset + 27 <= raw.size
    seg_count = raw[offset + 26].to_i
    body_size = 0
    seg_count.times { |idx| body_size += raw[offset + 27 + idx].to_i }
    total = 27 + seg_count + body_size
    pages << raw[offset, total]
    offset += total
  end
  pages
end

private def run_ffmpeg(ffmpeg : String, args : Array(String)) : Bool
  status = Process.run(
    ffmpeg,
    args,
    output: Process::Redirect::Close,
    error: Process::Redirect::Close,
  )
  status.success?
end

describe Kino::Ogg do
  describe "CRC32" do
    it "computes strict RFC 3533 non-reflected CRC-32 with polynomial 0x04C11DB7" do
      Kino::Ogg::CRC32.checksum(Bytes.empty).should eq(0_u32)
      Kino::Ogg.crc32(Bytes.empty).should eq(0_u32)

      # Standard non-reflected MPEG-2 / Ogg CRC-32 check vector for "123456789"
      # (init=0, xorout=0, poly=0x04C11DB7) is 0x89A1897F.
      Kino::Ogg::CRC32.checksum("123456789".to_slice).should eq(0x89A1_897F_u32)

      # Incremental updates must match one-shot checksum.
      full = "OggS\x00\x02hello world".to_slice
      part_crc = Kino::Ogg::CRC32.update(0_u32, full[0, 5])
      part_crc = Kino::Ogg::CRC32.update(part_crc, full[5, full.size - 5])
      part_crc.should eq(Kino::Ogg::CRC32.checksum(full))
    end
  end

  describe "packet sizes and lacing" do
    it "round-trips 0, 1, 254, 255, 256, 510, 65025, and 100000 byte packets" do
      sizes = [0, 1, 254, 255, 256, 510, 65_025, 100_000]
      inputs = sizes.map_with_index { |size, idx| make_pattern(size, idx + 1) }

      io = IO::Memory.new
      writer = Kino::Ogg::Writer.new(io, serial_number: 0x1234_5678_u32)
      inputs.each_with_index do |data, idx|
        writer.write_packet(
          data,
          (idx.to_i64 + 1_i64) * 1000_i64,
          bos: idx == 0,
          eos: idx == inputs.size - 1,
        )
      end

      io.rewind
      reader = Kino::Ogg::Reader.new(io)
      decoded = Array(Kino::Ogg::Packet).new
      while packet = reader.read_packet
        decoded << packet
      end

      decoded.size.should eq(inputs.size)
      decoded.each_with_index do |pkt, idx|
        pkt.data.should eq(inputs[idx])
        pkt.serial_number.should eq(0x1234_5678_u32)
        pkt.granule_position.should eq((idx.to_i64 + 1_i64) * 1000_i64)
        pkt.bos.should eq(idx == 0)
        pkt.eos.should eq(idx == inputs.size - 1)
      end
    end

    it "emits exact lacing segments and multi-page continuation headers per RFC 3533" do
      # Exact 255-byte packet requires [255, 0] lacing.
      io255 = IO::Memory.new
      Kino::Ogg::Writer.new(io255, serial_number: 7_u32).write_packet(
        make_pattern(255, 1),
        500_i64,
        bos: true,
        eos: true,
      )
      io255.rewind
      page255 = expect_some(Kino::Ogg::Reader.new(io255).read_page)
      page255.segments.map(&.size).should eq([255, 0])
      page255.payload.size.should eq(255)
      page255.bos?.should be_true
      page255.eos?.should be_true
      page255.continued?.should be_false

      # Exact 255*255 (65025) byte packet spans 2 pages:
      # page 1 has 255x255 segments and granule -1; page 2 has [0] with CONTINUED.
      io_exact_full = IO::Memory.new
      Kino::Ogg::Writer.new(io_exact_full, serial_number: 8_u32).write_packet(
        make_pattern(65_025, 2),
        1234_i64,
        bos: true,
        eos: true,
      )
      io_exact_full.rewind
      reader_exact = Kino::Ogg::Reader.new(io_exact_full)
      p1 = expect_some(reader_exact.read_page)
      p2 = expect_some(reader_exact.read_page)
      reader_exact.read_page.should be_nil

      p1.segments.size.should eq(255)
      p1.segments.all? { |seg| seg.size == 255 }.should be_true
      p1.granule_position.should eq(-1_i64)
      p1.bos?.should be_true
      p1.eos?.should be_false
      p1.continued?.should be_false
      p1.sequence_number.should eq(0_u32)

      p2.segments.map(&.size).should eq([0])
      p2.granule_position.should eq(1234_i64)
      p2.bos?.should be_false
      p2.eos?.should be_true
      p2.continued?.should be_true
      p2.sequence_number.should eq(1_u32)

      # 100_000-byte packet spans 2 pages: 65025 + 34975 bytes.
      io_big = IO::Memory.new
      Kino::Ogg::Writer.new(io_big, serial_number: 9_u32).write_packet(
        make_pattern(100_000, 3),
        9999_i64,
        eos: true,
      )
      io_big.rewind
      reader_big = Kino::Ogg::Reader.new(io_big)
      b1 = expect_some(reader_big.read_page)
      b2 = expect_some(reader_big.read_page)
      reader_big.read_page.should be_nil

      b1.granule_position.should eq(-1_i64)
      b1.continued?.should be_false
      b1.eos?.should be_false
      b1.payload.size.should eq(65_025)

      b2.granule_position.should eq(9999_i64)
      b2.continued?.should be_true
      b2.eos?.should be_true
      b2.payload.size.should eq(34_975)
    end
  end

  describe "multi-packet pages" do
    it "packs multiple packets into one page with flush: false and flush_page" do
      io = IO::Memory.new
      writer = Kino::Ogg::Writer.new(io, serial_number: 42_u32)
      writer.write_packet("header".to_slice, 0_i64, bos: true)

      mutable_buf = "alpha".to_slice.dup
      writer.write_packet(mutable_buf, 100_i64, flush: false)
      # Mutating caller buffer after write_packet(flush: false) must not corrupt output.
      mutable_buf.fill(0xFF_u8)

      writer.write_packet(make_pattern(255, 5), 200_i64, flush: false)
      writer.write_packet("gamma".to_slice, 300_i64, flush: false)
      writer.flush_page(300_i64, eos: true)

      # Verify only 2 pages were written (BOS + packed page).
      io.rewind
      page_reader = Kino::Ogg::Reader.new(io)
      pages = Array(Kino::Ogg::Page).new
      while page = page_reader.read_page
        pages << page
      end
      pages.size.should eq(2)
      pages[1].segments.map(&.size).should eq([5, 255, 0, 5])
      pages[1].granule_position.should eq(300_i64)
      pages[1].eos?.should be_true

      # Verify packet reassembly yields all 4 packets accurately.
      io.rewind
      pkt_reader = Kino::Ogg::Reader.new(io)
      packets = Array(Kino::Ogg::Packet).new
      while packet = pkt_reader.read_packet
        packets << packet
      end
      packets.size.should eq(4)
      packets[0].data.should eq("header".to_slice)
      packets[0].bos.should be_true
      packets[0].granule_position.should eq(0_i64)

      packets[1].data.should eq("alpha".to_slice)
      packets[1].granule_position.should eq(-1_i64)
      packets[1].eos.should be_false

      packets[2].data.should eq(make_pattern(255, 5))
      packets[2].granule_position.should eq(-1_i64)
      packets[2].eos.should be_false

      packets[3].data.should eq("gamma".to_slice)
      packets[3].granule_position.should eq(300_i64)
      packets[3].eos.should be_true
    end

    it "preserves prior completed packet granule when a later packet spills across pages" do
      io = IO::Memory.new
      writer = Kino::Ogg::Writer.new(io, serial_number: 55_u32)
      writer.write_packet("small".to_slice, 100_i64, bos: true, flush: false)
      big = make_pattern(70_000, 9)
      writer.write_packet(big, 200_i64, eos: true, flush: true)

      io.rewind
      page_reader = Kino::Ogg::Reader.new(io)
      p1 = expect_some(page_reader.read_page)
      p2 = expect_some(page_reader.read_page)
      page_reader.read_page.should be_nil

      p1.granule_position.should eq(100_i64)
      p1.bos?.should be_true
      p1.eos?.should be_false
      p2.granule_position.should eq(200_i64)
      p2.continued?.should be_true
      p2.eos?.should be_true

      io.rewind
      pkt_reader = Kino::Ogg::Reader.new(io)
      pkt1 = expect_some(pkt_reader.read_packet)
      pkt2 = expect_some(pkt_reader.read_packet)
      pkt_reader.read_packet.should be_nil

      pkt1.data.should eq("small".to_slice)
      pkt1.granule_position.should eq(100_i64)
      pkt1.bos.should be_true
      pkt2.data.should eq(big)
      pkt2.granule_position.should eq(200_i64)
      pkt2.eos.should be_true
    end
  end

  describe "multiplexed streams" do
    it "reassembles interleaved multi-page packets per serial and filters by serial_number" do
      packets_a = [
        {make_pattern(32, 1), 0_i64},
        {make_pattern(70_000, 2), 960_i64},
        {make_pattern(510, 3), 1920_i64},
      ]
      packets_b = [
        {make_pattern(48, 10), 0_i64},
        {make_pattern(80_000, 11), 500_i64},
        {make_pattern(255, 12), 1000_i64},
      ]

      muxed = build_multiplexed_stream(100_u32, packets_a, 200_u32, packets_b)

      # Read all serials simultaneously.
      all_reader = Kino::Ogg::Reader.new(IO::Memory.new(muxed, writeable: false))
      by_serial = Hash(UInt32, Array(Kino::Ogg::Packet)).new do |hash, key|
        hash[key] = Array(Kino::Ogg::Packet).new
      end
      while packet = all_reader.read_packet
        by_serial[packet.serial_number] << packet
      end

      by_serial[100_u32].map(&.data).should eq(packets_a.map(&.[0]))
      by_serial[100_u32].map(&.granule_position).should eq(packets_a.map(&.[1]))
      by_serial[200_u32].map(&.data).should eq(packets_b.map(&.[0]))
      by_serial[200_u32].map(&.granule_position).should eq(packets_b.map(&.[1]))

      # Read filtered to serial 200 only.
      filtered_reader = Kino::Ogg::Reader.new(
        IO::Memory.new(muxed, writeable: false),
        serial_number: 200_u32,
      )
      filtered = Array(Kino::Ogg::Packet).new
      while packet = filtered_reader.read_packet
        filtered << packet
      end
      filtered.size.should eq(3)
      filtered.all? { |pkt| pkt.serial_number == 200_u32 }.should be_true
      filtered.map(&.data).should eq(packets_b.map(&.[0]))
    end
  end

  describe "resynchronization and error handling" do
    it "resynchronizes past leading junk including partial capture prefixes" do
      valid = IO::Memory.new
      writer = Kino::Ogg::Writer.new(valid, serial_number: 77_u32)
      writer.write_packet("first".to_slice, 10_i64, bos: true)
      writer.write_packet("second".to_slice, 20_i64, eos: true)

      with_junk = IO::Memory.new
      with_junk.write("garbage O Og Ogg OOO".to_slice)
      with_junk.write(valid.to_slice)
      with_junk.write("trailing non-ogg bytes".to_slice)

      with_junk.rewind
      reader = Kino::Ogg::Reader.new(with_junk)
      p1 = expect_some(reader.read_packet)
      p2 = expect_some(reader.read_packet)
      reader.read_packet.should be_nil

      p1.data.should eq("first".to_slice)
      p2.data.should eq("second".to_slice)
    end

    it "raises Kino::Ogg::Error on corrupted CRC when verify_crc is true" do
      io = IO::Memory.new
      Kino::Ogg::Writer.new(io, serial_number: 3_u32).write_packet(
        "integrity check".to_slice,
        42_i64,
        bos: true,
        eos: true,
      )

      corrupted = io.to_slice.dup
      corrupted[corrupted.size - 1] ^= 0x01_u8

      expect_raises(Kino::Ogg::Error, /CRC mismatch/) do
        Kino::Ogg::Reader.new(IO::Memory.new(corrupted, writeable: false)).read_page
      end

      # With verify_crc: false, the corrupted page can still be inspected.
      page = expect_some(
        Kino::Ogg::Reader.new(
          IO::Memory.new(corrupted, writeable: false),
          verify_crc: false,
        ).read_page
      )
      page.serial_number.should eq(3_u32)
    end
  end

  describe "non-seekable streaming" do
    it "streams through NonSeekableIO with short reads and reports non-seekable cleanly" do
      raw = IO::Memory.new
      writer = Kino::Ogg::Writer.new(NonSeekableIO.new(raw), serial_number: 11_u32)
      expected = [
        make_pattern(0, 1),
        make_pattern(255, 2),
        make_pattern(70_000, 3),
        make_pattern(19, 4),
      ]
      expected.each_with_index do |data, idx|
        writer.write_packet(
          data,
          (idx.to_i64 + 1_i64) * 480_i64,
          bos: idx == 0,
          eos: idx == expected.size - 1,
        )
      end

      raw.rewind
      reader = Kino::Ogg::Reader.new(NonSeekableIO.new(raw, max_read_chunk: 13))
      reader.last_granule_position.should be_nil
      reader.seek_to_granule(480_i64).should be_false

      actual = Array(Bytes).new
      while packet = reader.read_packet
        actual << packet.data
      end
      actual.should eq(expected)
    end
  end

  describe "seeking and last_granule_position" do
    it "finds last_granule_position without disturbing reader position and seeks via bisection" do
      io = IO::Memory.new
      writer = Kino::Ogg::Writer.new(io, serial_number: 99_u32)

      # Header page with granule 0, then 60 pages (> 120 KB) including embedded "OggS" bytes.
      writer.write_packet("HEADER".to_slice, 0_i64, bos: true)
      60.times do |idx|
        payload = make_pattern(2048, idx)
        # Embed a false "OggS" marker inside payload to test seek resync robustness.
        payload[500, 4].copy_from("OggS".to_slice)
        granule = (idx.to_i64 + 1_i64) * 1000_i64
        writer.write_packet(payload, granule, eos: idx == 59)
      end

      io.rewind
      reader = Kino::Ogg::Reader.new(io)

      # Verify last_granule_position preserves current read position.
      first_pkt = expect_some(reader.read_packet)
      first_pkt.data.should eq("HEADER".to_slice)
      reader.last_granule_position.should eq(60_000_i64)
      second_pkt = expect_some(reader.read_packet)
      second_pkt.granule_position.should eq(1000_i64)

      # Exact granule seek.
      reader.seek_to_granule(37_000_i64).should be_true
      pkt37 = expect_some(reader.read_packet)
      pkt37.granule_position.should eq(37_000_i64)
      pkt37.data.size.should eq(2048)

      # In-between granule seeks to first page with granule >= target.
      reader.seek_to_granule(12_345_i64).should be_true
      pkt13 = expect_some(reader.read_packet)
      pkt13.granule_position.should eq(13_000_i64)

      # Seek to last granule.
      reader.seek_to_granule(60_000_i64).should be_true
      pkt_last = expect_some(reader.read_packet)
      pkt_last.granule_position.should eq(60_000_i64)
      pkt_last.eos.should be_true
      reader.read_packet.should be_nil

      # Seek back to 0.
      reader.seek_to_granule(0_i64).should be_true
      pkt0 = expect_some(reader.read_packet)
      pkt0.data.should eq("HEADER".to_slice)
      pkt0.bos.should be_true

      # Out-of-range targets return false.
      reader.seek_to_granule(60_001_i64).should be_false
      reader.seek_to_granule(-1_i64).should be_false
    end

    it "seeks cleanly to multi-page spanning packets and per-serial in multiplexed streams" do
      # Multi-page spanning packet seek.
      io = IO::Memory.new
      writer = Kino::Ogg::Writer.new(io, serial_number: 1_u32)
      writer.write_packet("pkt0".to_slice, 100_i64, bos: true)
      huge = make_pattern(100_000, 42)
      writer.write_packet(huge, 200_i64)
      writer.write_packet("pkt2".to_slice, 300_i64, eos: true)

      io.rewind
      reader = Kino::Ogg::Reader.new(io)
      reader.last_granule_position.should eq(300_i64)
      reader.seek_to_granule(150_i64).should be_true
      spanning = expect_some(reader.read_packet)
      spanning.data.should eq(huge)
      spanning.granule_position.should eq(200_i64)

      # Multiplexed per-serial last_granule_position & seek_to_granule.
      packets_a = (1..20).map { |idx| {make_pattern(1500, idx), idx.to_i64 * 100_i64} }
      packets_b = (1..20).map { |idx| {make_pattern(1500, idx + 50), idx.to_i64 * 500_i64} }
      muxed = build_multiplexed_stream(10_u32, packets_a, 20_u32, packets_b)

      mux_reader = Kino::Ogg::Reader.new(
        IO::Memory.new(muxed, writeable: false),
        serial_number: 20_u32,
      )
      mux_reader.last_granule_position.should eq(10_000_i64)
      mux_reader.last_granule_position(10_u32).should eq(2_000_i64)
      mux_reader.seek_to_granule(7_500_i64).should be_true
      sought = expect_some(mux_reader.read_packet)
      sought.serial_number.should eq(20_u32)
      sought.granule_position.should eq(7_500_i64)
    end
  end

  describe "ffmpeg interoperability" do
    it "verifies CRCs, demuxes packets, seeks, and remuxes real ffmpeg-generated Ogg files" do
      ffmpeg = Process.find_executable("ffmpeg")
      next unless ffmpeg

      input_tmp = File.tempfile("kino_ogg_in", ".ogg")
      remux_tmp = File.tempfile("kino_ogg_out", ".ogg")
      input_path = input_tmp.path
      remux_path = remux_tmp.path
      input_tmp.close
      remux_tmp.close

      begin
        # Generate a real 1.5-second 48kHz Ogg FLAC file with ffmpeg.
        generated = run_ffmpeg(ffmpeg, [
          "-y", "-hide_banner", "-loglevel", "error",
          "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.5",
          "-c:a", "flac", "-f", "ogg", input_path,
        ])
        generated.should be_true

        # Demux pages with strict CRC verification.
        page_count = 0
        serial = 0_u32
        File.open(input_path, "rb") do |file|
          page_reader = Kino::Ogg::Reader.new(file, verify_crc: true)
          expected_seq = 0_u32
          last_page : Kino::Ogg::Page? = nil
          while page = page_reader.read_page
            page.version.should eq(0_u8)
            page.sequence_number.should eq(expected_seq)
            if page_count == 0
              page.bos?.should be_true
              serial = page.serial_number
            else
              page.serial_number.should eq(serial)
            end
            expected_seq += 1
            page_count += 1
            last_page = page
          end
          page_count.should be >= 3
          expect_some(last_page).eos?.should be_true
        end

        # Demux packets and test last_granule_position + seek_to_granule on the File IO.
        packets = Array(Kino::Ogg::Packet).new
        File.open(input_path, "rb") do |file|
          reader = Kino::Ogg::Reader.new(file, verify_crc: true)
          expect_some(reader.last_granule_position).should eq(72_000_i64)

          while packet = reader.read_packet
            packets << packet
          end
          packets.size.should be >= 3
          packets.first.bos.should be_true
          packets.first.data[0, 5].should eq(
            Bytes[0x7F_u8, 'F'.ord.to_u8, 'L'.ord.to_u8, 'A'.ord.to_u8, 'C'.ord.to_u8]
          )
          packets.last.eos.should be_true
          packets.last.granule_position.should eq(72_000_i64)

          # Seek to 0.75s (36_000 samples).
          reader.seek_to_granule(36_000_i64).should be_true
          sought_page = expect_some(reader.read_page)
          sought_page.granule_position.should be >= 36_000_i64
        end

        # Remux the packets with Kino::Ogg::Writer and verify ffmpeg decodes our output cleanly.
        File.open(remux_path, "wb") do |file|
          writer = Kino::Ogg::Writer.new(file, serial_number: serial)
          packets.each do |packet|
            writer.write_packet(
              packet.data,
              packet.granule_position,
              bos: packet.bos,
              eos: packet.eos,
            )
          end
        end

        decoded_ok = run_ffmpeg(ffmpeg, [
          "-hide_banner", "-loglevel", "error",
          "-i", remux_path, "-f", "null", "-",
        ])
        decoded_ok.should be_true
      ensure
        File.delete?(input_path)
        File.delete?(remux_path)
      end
    end

    it "verifies CRCs and demuxes multi-packet pages from ffmpeg-generated Ogg Opus files" do
      ffmpeg = Process.find_executable("ffmpeg")
      next unless ffmpeg

      opus_tmp = File.tempfile("kino_ogg_opus", ".opus")
      opus_path = opus_tmp.path
      opus_tmp.close

      begin
        generated = run_ffmpeg(ffmpeg, [
          "-y", "-hide_banner", "-loglevel", "error",
          "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.0",
          "-c:a", "libopus", "-f", "ogg", opus_path,
        ])
        next unless generated

        File.open(opus_path, "rb") do |file|
          reader = Kino::Ogg::Reader.new(file, verify_crc: true)
          last_gp = expect_some(reader.last_granule_position)
          last_gp.should be >= 48_000_i64

          packets = Array(Kino::Ogg::Packet).new
          while packet = reader.read_packet
            packets << packet
          end
          packets.size.should be >= 50
          packets[0].bos.should be_true
          packets[0].data[0, 8].should eq("OpusHead".to_slice)
          packets[1].data[0, 8].should eq("OpusTags".to_slice)
          packets.last.eos.should be_true
          packets.last.granule_position.should eq(last_gp)
        end
      ensure
        File.delete?(opus_path)
      end
    end
  end
end
