package channelvault

import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

@(test)
test_artifact_wire_admits_only_one_correlated_bounded_transfer :: proc(t: ^testing.T) {
	id :: "1234567890abcdef1234567890abcdef"
	wire := strings.repeat("A", contracts.BOT_CHANNEL_ARTIFACT_MAX_WIRE, context.temp_allocator)
	rx: Artifact_Wire
	defer artifact_wire_clear(&rx)
	scratch: [ARTIFACT_WIRE_FRAME_BYTES]byte
	first := artifact_wire_frame(wire,id,0,scratch[:])
	admit :: proc(ctx: rawptr, actual: string) -> bool {return actual == (^string)(ctx)^}
	expected := "different"
	_, denied := artifact_wire_accept(&rx,first,&expected,admit)
	testing.expect(t,!denied && rx.body==nil,"unmatched replies never allocate")
	expected = id
	_, ok := artifact_wire_accept(&rx,first,&expected,admit)
	if !testing.expect(t,ok) do return
	_, interleaved := artifact_wire_accept(&rx,first,&expected,admit)
	testing.expect(t,!interleaved,"a second sequence cannot displace admitted bytes")
	for offset:=ARTIFACT_WIRE_BODY_BYTES; offset<len(wire); offset+=ARTIFACT_WIRE_BODY_BYTES {
		part := artifact_wire_frame(wire,id,offset,scratch[:])
		complete, valid := artifact_wire_accept(&rx,part,&expected,admit)
		if !testing.expect(t,valid && complete==(offset+ARTIFACT_WIRE_BODY_BYTES>=len(wire))) do return
	}
	testing.expect(t,string(rx.body)==wire,"full-sized artifact transfer preserves every byte")
	rx.started=time.tick_add(time.tick_now(),-time.Duration(contracts.BOT_CHANNEL_ARTIFACT_MAX_AGE_MS)*time.Millisecond)
	artifact_wire_expire(&rx)
	testing.expect(t,rx.body==nil,"an expired transfer releases its buffer")
	too_big := ARTIFACT_WIRE_PREFIX+id+":99999999\nA"
	_, accepted := artifact_wire_accept(&rx,too_big,&expected,admit)
	testing.expect(t,!accepted && rx.body==nil,"an oversize claim never allocates")
}
