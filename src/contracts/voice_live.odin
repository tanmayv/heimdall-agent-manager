package contracts

VOICE_OPEN :: "voice_open"
VOICE_DATA :: "voice_data"
VOICE_CLOSE :: "voice_close"

// Keep base64 audio and control below one bridge websocket frame in either
// direction. Only audio frames use the binary browser channel.
VOICE_AUDIO_BYTES :: 4096
VOICE_UP_TAG :: u8(1)
VOICE_DOWN_TAG :: u8(2)
VOICE_BROWSER_HEADER_BYTES :: 5 // tag + u32 big-endian sequence

Voice_Live_Open :: struct {
	type: string,
	session_id: string, // per-attachment ID, not the public call ID
	stt, tts: Maybe(Voice_Test_Command),
	language: string,
	debug_report: bool `json:"debug_report,omitempty"`,
	browser_ogg_opus: bool, // optional capability for remote file STT
	voice_by_language: map[string]string,
}

Voice_Live_Frame :: struct {
	type: string,
	session_id: string,
	stream, turn_id: string,
	seq: u32,
	turn_seq: u64,
	data_b64: string,
	control: Maybe(Voice_Live_Control),
}

Voice_Live_Control :: struct {
	type: string,
	utterance_id, turn_id, segment_id: string,
	text, language, codec, error, stage: string,
	debug_seq: int `json:"debug_seq,omitempty"`,
	debug_ms: f64 `json:"debug_ms,omitempty"`,
	debug_part: int `json:"debug_part,omitempty"`,
	debug_last: bool `json:"debug_last,omitempty"`,
	final: bool,
	turn_seq: u64,
}
