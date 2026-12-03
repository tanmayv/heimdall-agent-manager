package speech


Audio_Format :: enum { Unknown, WAV, Ogg_Opus, MP3, WebM_Opus }

@(private)
Wav_PCM :: struct {
	bytes: []byte,
	rate, channels, bits, align: int,
}

@(private)
wav_pcm :: proc(data: []byte) -> (out: Wav_PCM, ok: bool) {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WAVE" ||
		u64(le32(data[4:])) + 8 != u64(len(data)) {
		return {}, false
	}
	for off := 12; off < len(data); {
		if len(data)-off < 8 do return {}, false
		size := u64(le32(data[off+4:]))
		start := off+8
		if size+size%2 > u64(len(data)-start) do return {}, false
		chunk := data[start:start+int(size)]
		switch string(data[off:off+4]) {
		case "fmt ":
			if len(chunk) < 16 || out.rate != 0 || le16(chunk) != 1 do return {}, false
			out.channels, out.bits = int(le16(chunk[2:])), int(le16(chunk[14:]))
			rate := le32(chunk[4:])
			out.align = int(le16(chunk[12:]))
			if rate < 8000 || rate > 192000 || out.channels < 1 || out.channels > 8 ||
				(out.bits != 8 && out.bits != 16 && out.bits != 24 && out.bits != 32) ||
				out.align != out.bits/8*out.channels || le32(chunk[8:]) != rate*u32(out.align) {
				return {}, false
			}
			out.rate = int(rate)
		case "data":
			if len(out.bytes) != 0 || len(chunk) == 0 do return {}, false
			out.bytes = chunk
		}
		off = start+int(size+size%2)
	}
	if out.rate == 0 || len(out.bytes) == 0 || len(out.bytes)%out.align != 0 do return {}, false
	return out, true
}

@(private)
wav_seconds :: proc(pcm: Wav_PCM) -> f64 {
	return f64(len(pcm.bytes))/f64(pcm.rate*pcm.align)
}

audio_info :: proc(data: []byte) -> (Audio_Format, f64) {
	if wav, ok := wav_pcm(data); ok do return .WAV, wav_seconds(wav)
	if d, ok := ogg_duration(data); ok do return .Ogg_Opus, d
	if d, ok := mp3_duration(data); ok do return .MP3, d
	if d, ok := webm_duration(data); ok do return .WebM_Opus, d
	return .Unknown, 0
}

@(private)
le16 :: proc(data: []byte) -> u16 { return u16(data[0]) | u16(data[1])<<8 }

@(private)
le32 :: proc(data: []byte) -> u32 {
	return u32(le16(data)) | u32(le16(data[2:]))<<16
}

@(private)
le64 :: proc(data: []byte) -> u64 {
	return u64(le32(data)) | u64(le32(data[4:]))<<32
}

// Walk the single logical stream and account for actual packet durations, so
// a forged final granule cannot make a long provider test appear short.
@(private)
ogg_duration :: proc(data: []byte) -> (f64, bool) {
	serial, pages: u32
	packets, packet_len, preskip, decoded: int
	prefix: [19]byte
	for off := 0; off < len(data); {
		if len(data)-off < 27 || string(data[off:off+4]) != "OggS" || data[off+4] != 0 do return 0, false
		flags := data[off+5]
		if flags & ~byte(7) != 0 || (flags&1 != 0) != (packet_len != 0) || (flags&2 != 0) != (pages == 0) do return 0, false
		granule := le64(data[off+6:])
		if pages == 0 do serial = le32(data[off+14:])
		if serial != le32(data[off+14:]) || pages != le32(data[off+18:]) do return 0, false
		pages += 1
		segs := int(data[off+26])
		start := off+27+segs
		if start > len(data) do return 0, false
		for lacing in data[off+27:start] {
			n := int(lacing)
			if start+n > len(data) do return 0, false
			if packet_len < len(prefix) do copy(prefix[packet_len:], data[start:start+n])
			packet_len += n
			start += n
			if n == 255 do continue
			switch packets {
			case 0:
				if packet_len < 19 || string(prefix[:8]) != "OpusHead" || prefix[8] != 1 || prefix[9] == 0 do return 0, false
				preskip = int(le16(prefix[10:]))
			case 1:
				if packet_len < 16 || string(prefix[:8]) != "OpusTags" do return 0, false
			case:
				samples := opus_samples(prefix[:min(packet_len, 2)])
				if samples == 0 do return 0, false
				decoded += samples
			}
			packets += 1
			packet_len = 0
		}
		off = start
		if flags&4 != 0 {
			// One packet of encoder padding is possible at the tail.
			if off != len(data) || packet_len != 0 || packets < 3 || granule <= u64(preskip) ||
				granule > u64(decoded) || u64(decoded)-granule >= 5760 {
				return 0, false
			}
			return f64(granule-u64(preskip))/48000, true
		}
	}
	return 0, false
}

@(private)
opus_samples :: proc(header: []byte) -> int {
	if len(header) == 0 do return 0
	toc := header[0]
	samples: int
	switch {
	case toc&128 != 0: samples = 120 << ((toc>>3)&3)
	case toc&96 == 96: samples = 480 << ((toc>>3)&1)
	case (toc>>3)&3 == 3: samples = 2880
	case: samples = 480 << ((toc>>3)&3)
	}
	switch toc&3 {
	case 1,2: samples *= 2
	case 3:
		if len(header) < 2 do return 0
		samples *= int(header[1]&63)
	}
	return samples if samples <= 5760 else 0
}
