package speech

import "core:testing"

@(test)
test_mp3_duration_counts_samples_not_tag_size_or_bitrate :: proc(t: ^testing.T) {
	// ID3v2.4, then 128 and 160 kbit/s MPEG1 Layer III at 44.1 kHz.
	clip := make([]byte,10+417+522,context.temp_allocator)
	copy(clip[:10],([]byte{'I','D','3',4,0,0,0,0,0,0}))
	copy(clip[10:],([]byte{0xff,0xfb,0x90,0}))
	copy(clip[427:],([]byte{0xff,0xfb,0xa0,0}))
	format,duration := audio_info(clip)
	testing.expect_value(t,format,Audio_Format.MP3)
	testing.expect_value(t,duration,2304.0/44100.0)
	truncated,_ := audio_info(clip[:len(clip)-1])
	testing.expect_value(t,truncated,Audio_Format.Unknown)
}
