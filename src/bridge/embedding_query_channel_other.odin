#+build !linux
package main

import "core:os"

bridge_embedding_query_channel :: proc() -> (^os.File, ^os.File) {
	return nil, nil
}

bridge_embedding_query_exchange :: proc(channel: ^os.File, frame, reply: []byte) -> bool {
	return false
}
