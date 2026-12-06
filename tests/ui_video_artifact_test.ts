// Video artifacts (kind `video`, e.g. shared-browser recordings from `ham-ctl browser record
// stop --artifact`): detection, the playback media type and the status line. The Artifact
// Viewer's inline <video> is covered in tests/ui_aux_dock_test.ts.
//
// RUN: node --test tests/ui_video_artifact_test.ts

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { isVideoArtifact, videoContentStatus, videoMimeForArtifact, VIDEO_ARTIFACT_KIND } from '../src/ui/utils/videoArtifact.ts';
import { isAudioArtifact } from '../src/ui/utils/audioArtifact.ts';

test('video artifacts: kind, video/* mime or a video extension', () => {
  assert.equal(VIDEO_ARTIFACT_KIND, 'video');
  assert.equal(isVideoArtifact({ kind: 'video', mime: 'video/mp4', name: 'Recording: Example.mp4' }), true);
  assert.equal(isVideoArtifact({ kind: 'video' }), true);
  assert.equal(isVideoArtifact({ kind: 'file', mime: 'video/webm;codecs=vp9' }), true);
  assert.equal(isVideoArtifact({ name: 'demo.mp4' }), true);
  assert.equal(isVideoArtifact({ ext: '.mov', mime: 'application/octet-stream' }), true);
  // Audio kinds keep the audio player even in an MP4 or WebM container; other mimes win over the name.
  assert.equal(isVideoArtifact({ kind: 'audio', mime: 'audio/mp4', name: 'note.mp4' }), false);
  assert.equal(isVideoArtifact({ kind: 'voice', name: 'reply.webm' }), false);
  assert.equal(isVideoArtifact({ name: 'notes.mp4', mime: 'text/plain' }), false);
  assert.equal(isVideoArtifact({ kind: 'image', mime: 'image/png', name: 'shot.png' }), false);
  assert.equal(isVideoArtifact(null), false);
  // The two never claim the same artifact.
  assert.equal(isAudioArtifact({ kind: 'video', mime: 'video/mp4', name: 'Recording.mp4' }), false);
});

test('video artifacts: the decrypted blob gets a playable media type', () => {
  assert.equal(videoMimeForArtifact({ kind: 'video', mime: 'video/mp4' }), 'video/mp4');
  assert.equal(videoMimeForArtifact({ kind: 'video', mime: 'video/webm; codecs=vp9' }), 'video/webm');
  assert.equal(videoMimeForArtifact({ name: 'clip.webm' }), 'video/webm');
  assert.equal(videoMimeForArtifact({ kind: 'video' }), 'video/mp4');
  assert.equal(videoMimeForArtifact({ kind: 'image', mime: 'image/png' }), '');
});

test('video artifacts: status while loading, locked or failed', () => {
  const base = { loading: false, error: '', locked: false, lockReason: '', blob: null as Blob | null };
  assert.equal(videoContentStatus({ ...base, loading: true }), 'Loading video…');
  assert.equal(videoContentStatus({ ...base, locked: true, lockReason: 'locked' }), 'Encrypted video. Unlock the vault to play it.');
  assert.equal(videoContentStatus({ ...base, locked: true, lockReason: 'other_vault' }), 'Encrypted by a previous vault. This video cannot be opened.');
  assert.equal(videoContentStatus({ ...base, error: 'boom' }), 'Video unavailable.');
  assert.equal(videoContentStatus({ ...base, blob: new Blob(['x']) }), '');
});
