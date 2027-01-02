package domain

// Launch_Runtime is the provider and model a person last picked on one machine.
// New agents there start on it unless something more specific is configured.
Launch_Runtime :: struct {
	bridge_id, provider, provider_profile, model: string,
	// A Provider Group pick; provider and model are then what was shown before it.
	provider_group_id, provider_group_strategy: string,
}
