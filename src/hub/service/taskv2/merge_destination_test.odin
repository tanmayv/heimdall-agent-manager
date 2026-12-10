package taskv2

import "core:testing"

@(test)
test_merge_destination_names_the_branch_or_directory :: proc(t: ^testing.T) {
	testing.expect_value(t, merge_destination(Merge_Effect{repo_id = "repo_1", dest = "main"}), "main")
	testing.expect_value(t, merge_destination(Merge_Effect{repo = "/src/app"}), "/src/app")
	testing.expect_value(t, merge_destination(Merge_Effect{repo_id = "repo_1"}), "its destination")
	testing.expect_value(t, merge_destination(Merge_Effect{}), "its destination")
}
