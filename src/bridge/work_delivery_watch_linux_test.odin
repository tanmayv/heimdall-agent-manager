package main

import "core:fmt"
import "core:os"
import "core:testing"

when ODIN_OS == .Linux {
@(test)
test_wd_watch_dirty_files_and_git_ref_changes_in_fixture :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	g := WD_Git{run=wd_fixture_run,user=&f}
	repo, ok := wd_read_repo(g,f.path,"main","git",{})
	if !testing.expect(t,ok) do return
	watch: WD_Watch
	defer wd_watch_close(&watch)
	wd_watch_reset(&watch,&repo)
	if !testing.expect(t,watch.active) do return
	_ = os.write_entire_file(fmt.tprintf("%s/edit",f.path),[]byte{1})
	dirty, _ := wd_watch_poll(&watch)
	testing.expect(t,dirty)
	_ = wd_fixture_cmd(&f,"branch","observed-ref")
	ref, _ := wd_watch_poll(&watch)
	testing.expect(t,ref)
	_ = wd_fixture_cmd(&f,"config","remote.origin.url","https://example.invalid/origin")
	config, _ := wd_watch_poll(&watch)
	testing.expect(t,config)
}
}
