package card

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
test_attention_tool_preview_preserves_command_operands_and_marks_omissions :: proc(t: ^testing.T) {
	command :: "  git reset --hard 1a2b3c4 -- task_runner dir_name  "
	object := make(json.Object, context.temp_allocator)
	object["command"] = json.String(command)
	line, incomplete := attention_tool_preview(object, {"inst_owner"})
	testing.expect_value(t, line, command)
	testing.expect(t, !incomplete, "ordinary identifiers, hash and whitespace must not be removed")
	object["command"] = json.String("cmd  --owner=inst_owner\nsecond line")
	line, incomplete = attention_tool_preview(object, {"inst_owner"})
	testing.expect_value(t, line, "cmd  --owner=[id]")
	testing.expect(t, incomplete, "redacted ref and hidden second line are disclosed")
	object["command"] = json.String(strings.repeat("é", 161, context.temp_allocator))
	line, incomplete = attention_tool_preview(object, nil)
	testing.expect_value(t, utf8.rune_count_in_string(line), ATTENTION_TOOL_PREVIEW_RUNES + 1)
	testing.expect(t, incomplete && strings.has_suffix(line, "…"), "UTF-8 truncation is visible")
}
