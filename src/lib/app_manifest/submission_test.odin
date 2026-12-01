package app_manifest

import "core:testing"

@(test)
test_submission :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	inputs, ok := parse_inputs_text(`[
		{"name":"size","type":"choice","label":"Size","options":["s","m"],"required":true},
		{"name":"tags","type":"multi-choice","label":"Tags","options":["a","b"]},
		{"name":"dry","type":"toggle","label":"Dry"},
		{"name":"photos","type":"file","label":"Photos","accept":[".png"]},
		{"name":"token","type":"secret","label":"Token","required":true}]`)
	testing.expect(t, ok)
	_, broken := parse_inputs_text(`[{"name":"size"}]`)
	testing.expect(t, !broken)

	Case :: struct {text, input: string, ok: bool}
	for c in ([]Case{
		{`{"size":"s","tags":["a"],"dry":true,"photos":[{"name":"a.png","size":4}],"token":{"secret":true}}`, "", true},
		{`{"size":"s","tags":[],"photos":[],"token":{"secret":true}}`, "", true},
		{`{"size":"s"}`, "token", false},
		{`{"size":"xl","token":{"secret":true}}`, "size", false},
		{`{"size":5,"token":{"secret":true}}`, "size", false},
		{`{"size":"s","photos":[{"name":"../a.png","size":4}],"token":{"secret":true}}`, "photos", false},
		{`{"size":"s","photos":[{"name":"a.png","size":4},"b"],"token":{"secret":true}}`, "photos", false},
		// A secret's value is never accepted with the other inputs.
		{`{"size":"s","token":"hunter2"}`, "token", false},
		{`{"size":"s","token":{"secret":true,"value":"hunter2"}}`, "token", false},
		{`{"size":"s","token":{"secret":false}}`, "token", false},
		{`{"size":"s","token":{"secret":true},"other":1}`, "", false},
		{"[]", "", false}, {"{", "", false}, {"{}\x00", "", false},
	}) {
		_, problem, valid := check_submission(inputs, c.text, nil)
		testing.expectf(t, valid == c.ok && problem.input == c.input, "%s: %v %q %q", c.text, valid, problem.input, problem.message)
	}
	// On the bridge the value itself is checked, and it is not among the returned values.
	text := `{"size":"s","token":{"secret":true}}`
	values, _, valid := check_submission(inputs, text, {{"token", "hunter2"}})
	testing.expect(t, valid && len(values) == 1 && values[0].name == "size")
	problem: Value_Error
	_, problem, valid = check_submission(inputs, text, {{"other", "x"}})
	testing.expect(t, !valid && problem.input == "token")
	m, _, parsed := parse(`{"version":1,"name":"D","scripts":{"s":{"run":"x","role":"r","inputs":[ {"name":"a","type":"text","label":"A"} ]}}}`)
	testing.expect(t, parsed && m.scripts[0].inputs_text == `[ {"name":"a","type":"text","label":"A"} ]`)
	manifest_destroy(&m)
}
