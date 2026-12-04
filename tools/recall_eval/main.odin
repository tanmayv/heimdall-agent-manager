package recall_eval_cli

import "core:fmt"
import "core:os"
import bridge "odin_test:bridge"
import recall_eval "odin_test:lib/recall_eval"

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	// stdin supports a local decryptor pipe. Never open an output file or
	// include fixture fields in output, errors, or process arguments.
	raw, err := os.read_entire_file(os.stdin, context.temp_allocator)
	if err != nil {
		fmt.eprintln("Could not read recall fixture from stdin.")
		return 2
	}
	fixture, parsed := recall_eval.fixture_parse(string(raw), context.temp_allocator)
	if !parsed {
		fmt.eprintln("Invalid version 1 recall fixture.")
		return 2
	}
	rep, ok := bridge.recall_eval_chain_baseline(fixture)
	if !ok {
		fmt.eprintln("Cannot score fixture. Supply decrypted chain documents and queries.")
		return 2
	}
	defer recall_eval.report_destroy(rep)
	fmt.printf("| Questions | Recall@5 | Recall@10 | MRR |\n")
	fmt.printf("|---|---|---|---|\n")
	fmt.printf("| %d | %.3f | %.3f | %.3f |\n", rep.count, rep.recall_at_5, rep.recall_at_10, rep.mrr)
	return 0
}
