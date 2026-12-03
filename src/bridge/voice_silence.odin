package main

import "core:strings"
import speech "odin_test:lib/speech"

Bridge_Voice_Speech_Evidence :: enum {Silent, Weak, Plausible}

bridge_voice_file_evidence :: proc(clip: []byte, pcm: bool) -> Bridge_Voice_Speech_Evidence {
	if !pcm {
		// We can measure duration but not amplitude in encoded browser audio.
		_, seconds := speech.audio_info(clip)
		if seconds > 0 && seconds < 0.08 do return .Silent
		return .Weak if seconds > 0 && seconds < 0.25 else .Plausible
	}
	if len(clip) < BRIDGE_VOICE_PCM_BYTES_PER_SECOND*80/1000 do return .Silent

	// Count active 10 ms windows rather than averaging the whole clip. A brief
	// answer can be surrounded by much longer VAD padding. Subtract DC offset
	// and require multiple windows so an isolated spike does not count.
	window :: BRIDGE_VOICE_PCM_BYTES_PER_SECOND / 100
	samples :: i64(window / 2)
	active, clear: int
	for start := 0; start+window <= len(clip); start += window {
		sum, squares: i64
		for i := start; i < start+window; i += 2 {
			sample := i64(i16(u16(clip[i]) | u16(clip[i+1]) << 8))
			sum += sample
			squares += sample*sample
		}
		variance := samples*squares - sum*sum
		if variance >= samples*samples*24*24 do active += 1
		if variance >= samples*samples*128*128 do clear += 1
		if clear >= 8 && len(clip) >= BRIDGE_VOICE_PCM_BYTES_PER_SECOND/4 do return .Plausible
	}
	return .Silent if active < 2 else .Weak
}

bridge_voice_filter_transcript :: proc(result: speech.Transcription, evidence: Bridge_Voice_Speech_Evidence) -> bool {
	if evidence == .Silent do return true
	normalized := strings.to_lower(strings.trim(result.text, " \t\r\n.,!?;:()\"'"), context.temp_allocator)
	// Model confidence alone must not erase a plausible one-word answer.
	if normalized == "yes" || normalized == "no" do return false
	if result.likely_no_speech do return true
	if evidence != .Weak && !result.weak_confidence do return false
	switch normalized {
	case "", "you", "thank you", "thanks", "thanks for watching", "please subscribe",
		"bye", "subtitles by the amara.org community", "[music]":
		return true
	}
	return false
}
