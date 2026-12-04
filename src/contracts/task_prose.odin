package contracts

// Bridge-only maintenance. Rows carry only scoped fields and an opaque CAS
// version, never unrelated task content. Updates contain sealed JSON patches.
Task_Prose_Row :: struct {
	row: i64,
	version: string,
	fields: string,
}

Task_Prose_Patch :: struct {
	row: i64,
	version: string,
	fields: string,
}
