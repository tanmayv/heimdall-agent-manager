package channelvault

import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

// The normal channel-vault lane fits one frame. This prefix identifies a
// separately bounded, in-memory transfer before JSON or generic chunk routing.
// A sender holds the ordinary writer lock across the sequence.
ARTIFACT_WIRE_PREFIX :: "!bot-channel-artifact!"
ARTIFACT_WIRE_FRAME_BYTES :: contracts.BRIDGE_WS_HUB_TO_BRIDGE_CHUNK_PAYLOAD_BYTES
ARTIFACT_WIRE_BODY_BYTES :: ARTIFACT_WIRE_FRAME_BYTES - 128

Artifact_Wire :: struct {
	body: []byte,
	used: int,
	started: time.Tick,
	request_id: [32]byte,
}

artifact_wire_clear :: proc(rx: ^Artifact_Wire) {
	if len(rx.body)>0 {
		wipe(string(rx.body[:rx.used]))
		delete(rx.body)
	}
	rx^ = {}
}

artifact_wire_expire :: proc(rx: ^Artifact_Wire) {
	if rx.body != nil && time.tick_since(rx.started) >= time.Duration(contracts.BOT_CHANNEL_ARTIFACT_MAX_AGE_MS)*time.Millisecond {
		artifact_wire_clear(rx)
	}
}

artifact_wire_frame :: proc(wire, id: string, offset: int, scratch: []byte) -> string {
	if len(wire)==0 || len(wire)>contracts.BOT_CHANNEL_ARTIFACT_MAX_WIRE ||
	   offset<0 || offset>=len(wire) || len(id)!=32 || !valid_id(id) ||
	   len(scratch)<ARTIFACT_WIRE_FRAME_BYTES {return ""}
	at := copy(scratch, ARTIFACT_WIRE_PREFIX)
	if offset==0 {
		at += copy(scratch[at:], id)
		at += copy(scratch[at:], ":")
		at += len(strconv.write_int(scratch[at:], i64(len(wire)), 10))
	}
	at += copy(scratch[at:], "\n")
	at += copy(scratch[at:], wire[offset:min(offset+ARTIFACT_WIRE_BODY_BYTES,len(wire))])
	return string(scratch[:at])
}

artifact_wire_is_frame :: proc(frame: string) -> bool {
	return strings.has_prefix(frame, ARTIFACT_WIRE_PREFIX)
}

// admission may reject the first fragment before allocating a buffer. The
// completed body remains borrowed until clear, and must not go through a
// generic command cache or chunk-reassembly table.
artifact_wire_accept :: proc(rx: ^Artifact_Wire, frame: string, ctx: rawptr = nil,
	admission: proc(ctx: rawptr, request_id: string) -> bool = nil) -> (complete, ok: bool) {
	artifact_wire_expire(rx)
	if len(frame)>ARTIFACT_WIRE_FRAME_BYTES || !artifact_wire_is_frame(frame) do return false,false
	raw := frame[len(ARTIFACT_WIRE_PREFIX):]
	split := strings.index_byte(raw,'\n')
	if split < 0 || split >= len(raw)-1 do return false,false
	header, part := raw[:split], raw[split+1:]
	if len(part)>ARTIFACT_WIRE_BODY_BYTES do return false,false
	if len(header)>0 {
		if rx.body!=nil || len(header)<34 || len(header)>42 || header[32]!=':' || !valid_id(header[:32]) do return false,false
		size, valid := strconv.parse_int(header[33:])
		if !valid || size < len(part) || size > contracts.BOT_CHANNEL_ARTIFACT_MAX_WIRE do return false,false
		if admission!=nil && !admission(ctx,header[:32]) do return false,false
		rx.body=make([]byte,size)
		rx.started=time.tick_now()
		copy(rx.request_id[:],header[:32])
	}
	if rx.body==nil || len(part)>len(rx.body)-rx.used do return false,false
	rx.used += copy(rx.body[rx.used:],part)
	return rx.used==len(rx.body),true
}
