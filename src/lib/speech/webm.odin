package speech

// MediaRecorder's WebM commonly omits Duration and uses an unknown-size
// Segment. Count actual Opus packets and their timestamp extent instead.
@(private)
webm_vint :: proc(data: []byte, id: bool = false) -> (u64,int,bool) {
	if len(data)==0 || data[0]==0 do return 0,0,false
	mask := byte(0x80)
	n := 1
	for data[0]&mask==0 {
		mask>>=1
		n+=1
	}
	if n>len(data) || (id && n>4) do return 0,0,false
	value := u64(data[0] if id else data[0] & (mask-1))
	for b in data[1:n] do value=(value<<8)|u64(b)
	return value,n,true
}

@(private)
WebM_Element :: struct {
	tag: u64,
	header, end: int,
	unknown: bool,
}

@(private)
webm_element :: proc(data: []byte) -> (WebM_Element,bool) {
	tag,n,id_ok := webm_vint(data,true)
	if !id_ok do return {},false
	size,k,size_ok := webm_vint(data[n:])
	if !size_ok do return {},false
	header := n+k
	if size==(u64(1)<<uint(7*k))-1 do return {tag,header,len(data),true},true
	if size>u64(len(data)-header) do return {},false
	return {tag,header,header+int(size),false},true
}

@(private)
webm_uint :: proc(data: []byte) -> (u64,bool) {
	if len(data)==0 || len(data)>8 do return 0,false
	v: u64
	for b in data do v=(v<<8)|u64(b)
	return v,true
}

@(private)
webm_doc :: proc(data: []byte) -> bool {
	for left:=data; len(left)>0; {
		e,ok:=webm_element(left)
		if !ok || e.unknown do return false
		if e.tag==0x4282 do return string(left[e.header:e.end])=="webm"
		left=left[e.end:]
	}
	return false
}

@(private)
webm_track :: proc(data: []byte) -> (u64,bool) {
	number, kind: u64
	codec: string
	// Audio notes have one TrackEntry. Refuse other tracks, as their
	// duration must not be ignored when the container is sent to STT.
	found := false
	for left:=data; len(left)>0; {
		e,ok:=webm_element(left)
		if !ok || e.unknown do return 0,false
		if e.tag==0xae {
			if found do return 0,false
			found=true
			for fields:=left[e.header:e.end]; len(fields)>0; {
				field,field_ok:=webm_element(fields)
				if !field_ok || field.unknown do return 0,false
				value:=fields[field.header:field.end]
				switch field.tag {
				case 0xd7: number,_=webm_uint(value)
				case 0x83: kind,_=webm_uint(value)
				case 0x86: codec=string(value)
				case 0x23314f: return 0,false // Nonstandard track timestamp scale.
				}
				fields=fields[field.end:]
			}
		}
		left=left[e.end:]
	}
	return number,found && number>0 && kind==2 && codec=="A_OPUS"
}

@(private)
webm_scale :: proc(data: []byte) -> (u64,bool) {
	scale := u64(1_000_000)
	for left:=data; len(left)>0; {
		e,ok:=webm_element(left)
		if !ok || e.unknown do return 0,false
		if e.tag==0x2ad7b1 {
			value,valid := webm_uint(left[e.header:e.end])
			if !valid || value==0 || value>1_000_000_000 do return 0,false
			scale=value
		}
		left=left[e.end:]
	}
	return scale,true
}

@(private)
webm_packets :: proc(data: []byte, lacing: byte) -> (int,bool) {
	if len(data)==0 do return 0,false
	if lacing==0 {
		n:=opus_samples(data[:min(len(data),2)])
		return n,n>0
	}
	count := int(data[0])+1
	data := data[1:]
	sizes: [256]int
	pos,total := 0,0
	for i in 0..<count-1 {
		n: int
		switch lacing {
		case 1: // Xiph
			for {
				if pos>=len(data) do return 0,false
				b:=int(data[pos])
				pos+=1
				n+=b
				if b!=255 do break
			}
		case 2: // Fixed
			if len(data)%count!=0 do return 0,false
			n=len(data)/count
		case 3: // EBML, first size unsigned, subsequent sizes signed deltas.
			v,width,ok := webm_vint(data[pos:])
			if !ok do return 0,false
			pos+=width
			size:=i64(v)
			if i>0 do size+=i64(sizes[i-1])-((i64(1)<<uint(7*width-1))-1)
			if size<=0 || size>i64(len(data)) do return 0,false
			n=int(size)
		}
		if n<=0 || n>len(data)-total do return 0,false
		sizes[i]=n
		total+=n
	}
	data=data[pos:]
	if total>=len(data) do return 0,false
	sizes[count-1]=len(data)-total
	samples: int
	for n in sizes[:count] {
		packet:=opus_samples(data[:min(n,2)])
		if packet==0 do return 0,false
		samples+=packet
		data=data[n:]
	}
	return samples,true
}

@(private)
WebM_Duration :: struct {
	track, scale: u64,
	samples: u64,
	extent: f64,
}

@(private)
webm_block :: proc(state: ^WebM_Duration, block: []byte, stamp: u64) -> bool {
	track,n,ok:=webm_vint(block)
	if !ok || track!=state.track || len(block)-n<4 do return false
	relative:=i16(u16(block[n])<<8|u16(block[n+1]))
	samples,parsed:=webm_packets(block[n+3:],(block[n+2]>>1)&3)
	if !parsed do return false
	state.samples+=u64(samples)
	secs:=max(0,f64(stamp)+f64(relative))*f64(state.scale)/1e9
	state.extent=max(state.extent,secs+f64(samples)/48000)
	return true
}

// An unknown-sized Cluster ends at the next Segment-level element.
@(private)
webm_cluster :: proc(state: ^WebM_Duration, data: []byte, unknown: bool) -> (int,bool) {
	stamp: u64
	stamped := false
	off := 0
	for off<len(data) {
		left:=data[off:]
		e,ok:=webm_element(left)
		if !ok do return 0,false
		switch e.tag {
		case 0x1f43b675,0x1549a966,0x1654ae6b,0x1c53bb6b,0x1254c367,0x114d9b74,0x1941a469,0x1043a770:
			return off,unknown
		}
		if e.unknown do return 0,false
		value:=left[e.header:e.end]
		switch e.tag {
		case 0xe7:
			if stamped do return 0,false
			stamp,stamped=webm_uint(value)
			if !stamped do return 0,false
		case 0xa3:
			if !stamped || !webm_block(state,value,stamp) do return 0,false
		case 0xa0:
			if !stamped do return 0,false
			found:=false
			for len(value)>0 {
				item,item_ok:=webm_element(value)
				if !item_ok || item.unknown do return 0,false
				if item.tag==0xa1 {
					if found || !webm_block(state,value[item.header:item.end],stamp) do return 0,false
					found=true
				}
				value=value[item.end:]
			}
			if !found do return 0,false
		}
		off+=e.end
	}
	return off,true
}

@(private)
webm_duration :: proc(data: []byte) -> (f64,bool) {
	header,ok:=webm_element(data)
	if !ok || header.unknown || header.tag!=0x1a45dfa3 || !webm_doc(data[header.header:header.end]) do return 0,false
	seg:=data[header.end:]
	segment,seg_ok:=webm_element(seg)
	if !seg_ok || segment.tag!=0x18538067 || segment.end!=len(seg) do return 0,false
	state:=WebM_Duration{scale=1_000_000}
	has_info, has_cluster := false,false
	for left:=seg[segment.header:segment.end]; len(left)>0; {
		e,entry_ok:=webm_element(left)
		if !entry_ok || (e.unknown && e.tag!=0x1f43b675) do return 0,false
		value:=left[e.header:e.end]
		switch e.tag {
		case 0x1549a966: // Info
			if has_info || has_cluster do return 0,false
			has_info=true
			scale,scale_ok:=webm_scale(value)
			if !scale_ok do return 0,false
			state.scale=scale
		case 0x1654ae6b: // Tracks
			if state.track!=0 || has_cluster do return 0,false
			track,tracked:=webm_track(value)
			if !tracked do return 0,false
			state.track=track
		case 0x1f43b675: // Cluster
			if state.track==0 do return 0,false
			has_cluster=true
			used,parsed:=webm_cluster(&state,value,e.unknown)
			if !parsed do return 0,false
			e.end=e.header+used
		}
		left=left[e.end:]
	}
	return max(state.extent,f64(state.samples)/48000),state.samples>0
}
