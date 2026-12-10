package taskv2

// work_checkpoint_oid reports whether oid is a full Git object ID (SHA-1 or
// SHA-256, lowercase hex). Abbreviated or non-Git heads are not trusted.
work_checkpoint_oid :: proc(oid: string) -> bool {
	if len(oid) != 40 && len(oid) != 64 do return false
	for ch in oid do if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') do return false
	return true
}
