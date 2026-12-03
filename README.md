# kino-ogg

Pure-Crystal RFC 3533 Ogg container muxer and demuxer operating on any Crystal `IO`.

- **Mux (`Kino::Ogg::Writer`):** Writes valid RFC 3533 Ogg pages with strict non-reflected CRC-32 (`0x04C11DB7`), supporting arbitrary packet sizes (0 bytes, exact multiples of 255, and multi-page spanning packets) as well as multi-packet page packing (`flush: false` + `flush_page`).
- **Demux (`Kino::Ogg::Reader`):** Resynchronizes on `"OggS"`, verifies page CRCs, and reassembles logical packets per serial number across arbitrary page boundaries on both seekable and non-seekable `IO`s.
- **Seeking:** Provides `#last_granule_position` and binary-search `#seek_to_granule` on seekable `IO`s.

## Usage

```crystal
require "kino-ogg"

io = IO::Memory.new

# Mux packets into Ogg pages
writer = Kino::Ogg::Writer.new(io, serial_number: 1_u32)
writer.write_packet("OpusHead...".to_slice, 0_i64, bos: true)
writer.write_packet("packet 1".to_slice, 960_i64, flush: false)
writer.write_packet("packet 2".to_slice, 1920_i64, flush: false)
writer.flush_page(1920_i64, eos: true)

# Demux packets from any IO
io.rewind
reader = Kino::Ogg::Reader.new(io)
while packet = reader.read_packet
  # process packet.data, packet.granule_position, packet.bos?, packet.eos?
end
```
