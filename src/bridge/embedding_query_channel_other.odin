#+build !linux
#+build !darwin
package main

import "core:os"
import "core:time"

bridge_embedding_query_channel :: proc() -> (^os.File, ^os.File) {
	return nil, nil
}

bridge_embedding_query_exchange :: proc(channel: ^os.File, frame, reply: []byte, deadline := time.Tick{}) -> bool {
	return false
}
