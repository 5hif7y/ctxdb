// What a save did, for a caller that goes on from it.
package store

Truncation :: struct {
	truncated:      bool `json:"truncated"`,
	original_bytes: int  `json:"original_bytes"`,
	limit_bytes:    int  `json:"limit_bytes"`,
}

Save_Report :: struct {
	id:                i64               `json:"id"`,
	sync_id:           string            `json:"sync_id"`,
	project:           string            `json:"project"`,
	state:             string            `json:"state"`,
	review_after:      string            `json:"review_after,omitempty"`,
	replayed:          bool              `json:"replayed,omitempty"`,
	truncation:        Truncation        `json:"truncation"`,
	// With recorded relations: each candidate waits for a verdict under its judgment_id.
	judgment_required: bool              `json:"judgment_required"`,
	candidates:        []Candidate       `json:"candidates,omitempty"`,
}

// DescribeSave reads back what AddObservation wrote and looks for observations it may contradict (engram mem_save's
// answer). With record, as over MCP, each candidate is written as a pending relation; a command only lists them.
DescribeSave :: proc(s: ^STORE, result: AddObservationResult, record: bool) -> (Save_Report, string) {
	obs, err := GetObservation(s, result.id)
	if err != "" {
		return {}, err
	}
	report := Save_Report{
		id = obs.id,
		sync_id = obs.sync_id,
		project = obs.project,
		state = observation_state(obs, Now()),
		review_after = obs.review_after,
		replayed = result.replayed,
		truncation = {result.truncated, result.original_bytes, s.cfg.max_observation_length},
	}
	if !result.replayed {
		report.candidates, err = FindCandidates(s, obs, DEFAULT_CANDIDATES, record)
		report.judgment_required = record && len(report.candidates) > 0
	}
	return report, err
}
