"""A port of Ninjy's Ogg/Opus check (src/lib/speech/audio.odin ogg_duration).

Returns the duration in seconds, or None where Ninjy would reject the stream
("voice_invalid_opus"). Keep it in step with audio.odin.
"""

import struct


def _opus_samples(header: bytes) -> int:
    # RFC 6716 section 3.1: TOC config -> frame size; code -> frame count.
    if not header:
        return 0
    toc = header[0]
    config = toc >> 3
    if config < 12:
        size = (480, 960, 1920, 2880)[config & 3]
    elif config < 16:
        size = (480, 960)[config & 1]
    else:
        size = (120, 240, 480, 960)[config & 3]
    code = toc & 3
    if code == 0:
        count = 1
    elif code in (1, 2):
        count = 2
    else:
        if len(header) < 2:
            return 0
        count = header[1] & 0x3F
    samples = size * count
    return samples if 0 < samples <= 5760 else 0


def ogg_duration(data: bytes):
    serial = pages = 0
    packets = packet_len = preskip = decoded = 0
    prefix = bytearray()
    off = 0
    while off < len(data):
        if len(data) - off < 27 or data[off:off + 4] != b"OggS" or data[off + 4] != 0:
            return None
        flags = data[off + 5]
        if flags & ~7 & 0xFF or bool(flags & 1) != (packet_len != 0) or bool(flags & 2) != (pages == 0):
            return None
        granule = struct.unpack_from("<Q", data, off + 6)[0]
        if pages == 0:
            serial = struct.unpack_from("<I", data, off + 14)[0]
        if serial != struct.unpack_from("<I", data, off + 14)[0] or pages != struct.unpack_from("<I", data, off + 18)[0]:
            return None
        pages += 1
        segs = data[off + 26]
        start = off + 27 + segs
        if start > len(data):
            return None
        for n in data[off + 27:start]:
            if start + n > len(data):
                return None
            if packet_len < 19:
                prefix += data[start:start + min(n, 19 - packet_len)]
            packet_len += n
            start += n
            if n == 255:
                continue
            if packets == 0:
                if packet_len < 19 or bytes(prefix[:8]) != b"OpusHead" or prefix[8] != 1 or prefix[9] == 0:
                    return None
                preskip = struct.unpack_from("<H", prefix, 10)[0]
            elif packets == 1:
                if packet_len < 16 or bytes(prefix[:8]) != b"OpusTags":
                    return None
            else:
                samples = _opus_samples(bytes(prefix[:min(packet_len, 2)]))
                if samples == 0:
                    return None
                decoded += samples
            packets += 1
            packet_len = 0
            prefix = bytearray()
        off = start
        if flags & 4:
            if off != len(data) or packet_len != 0 or packets < 3 or granule <= preskip or \
                    granule > decoded or decoded - granule >= 5760:
                return None
            return (granule - preskip) / 48000
    return None
