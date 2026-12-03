import { useState } from 'react';
import { Panel, Text, Toggle } from '@ui';
import { voiceDebugSetting } from '../../../services/voice/debugReport';
import { getExpectedUserId } from '../../../utils/expectedUser';

export function VoiceDebugSetting() {
  const userId = getExpectedUserId();
  const [enabled, setEnabled] = useState(() => voiceDebugSetting(userId));
  return <Panel className="flex flex-wrap items-start justify-between gap-3">
    <div className="min-w-0 flex-1 basis-48">
      <Text as="h3" role="heading" id="voice-debug-label">Voice debug report</Text>
      <Text as="p" role="body-sm" tone="muted" id="voice-debug-help">
        Record timing, transcripts and spoken replies for new calls on this device. Reports stay in this tab until you export them.
      </Text>
    </div>
    <Toggle mobileTouchTarget checked={enabled} disabled={!userId}
      aria-labelledby="voice-debug-label" aria-describedby="voice-debug-help" data-debug-id="voice-debug-toggle"
      onChange={value => setEnabled(voiceDebugSetting(userId, value))} />
  </Panel>;
}
