package speech

// An MP3 can carry arbitrary ID3 metadata including an invented duration.
// Count complete Layer III frames (including VBR) instead. Free-rate frames
// and streams that change sampling rate are refused rather than undercounted.
@(private)
mp3_duration :: proc(data: []byte) -> (f64,bool) {
	off, end := 0,len(data)
	if end>=10 && string(data[:3])=="ID3" {
		version := data[3]
		if version<2 || version>4 do return 0,false
		tag: int
		for b in data[6:10] {
			if b&0x80!=0 do return 0,false
			tag=(tag<<7)|int(b)
		}
		off=10+tag
		if version==4 && data[5]&0x10!=0 do off+=10
		if off>end do return 0,false
	}
	if end-off>=128 && string(data[end-128:end-125])=="TAG" do end-=128
	mpeg1_rates := [15]int{0,32,40,48,56,64,80,96,112,128,160,192,224,256,320}
	low_rates := [15]int{0,8,16,24,32,40,48,56,64,80,96,112,128,144,160}
	rates := [3]int{44100,48000,32000}
	stream_rate, frames: int
	samples: i64
	for off<end {
		if end-off<4 || data[off]!=0xff || data[off+1]&0xe0!=0xe0 do return 0,false
		version, layer := (data[off+1]>>3)&3,(data[off+1]>>1)&3
		bitrate_idx, rate_idx := data[off+2]>>4,(data[off+2]>>2)&3
		if version==1 || layer!=1 || bitrate_idx==0 || bitrate_idx==15 || rate_idx==3 do return 0,false
		rate := rates[rate_idx]
		if version==2 do rate/=2
		if version==0 do rate/=4
		if frames>0 && stream_rate!=rate do return 0,false
		stream_rate=rate
		frame_samples := 1152 if version==3 else 576
		bitrate := mpeg1_rates[bitrate_idx] if version==3 else low_rates[bitrate_idx]
		frame_bytes := (frame_samples/8)*bitrate*1000/rate+int((data[off+2]>>1)&1)
		if frame_bytes<4 || frame_bytes>end-off do return 0,false
		off+=frame_bytes
		samples+=i64(frame_samples)
		frames+=1
	}
	if frames<2 do return 0,false
	return f64(samples)/f64(stream_rate),true
}
