# Voice in Heimdall

This guide describes Live Voice Mode and Voice Notes as they roll out. The
speech service alone does not enable calls or voice notes on an older build.

## Set up your voice profile

In **Settings → Voice**, add a speech-to-text (STT) provider for what you say
and a text-to-speech (TTS) provider for the replies you hear. The two can use
the same engine. Choose a running **Ninjy app**, a **Bridge + port** reachable
from that bridge, or a **Custom URL** with an execution bridge. Enter any
credentials the provider requires through Voice settings.

Test each provider, then select both in your voice profile. Choose a voice
and leave language detection on **Auto** for multilingual use, or pin your
language if you prefer. For a local engine, see the
[Speaches recipe](recipes/speaches/README.md).

## Start a call

Open an ACP agent or bot conversation, select the call icon beside its name
and allow microphone access. A stopped agent wakes when called. You can
speak or type in the called conversation and hear the agent reply. Speaking
during a reply interrupts it.

You can mute or hang up in the call strip. Switching pages leaves the call
active. The bottom status bar takes you back to the called conversation and
also lets you mute or hang up. Only one device can capture and play audio
for a call. Use **Move call here** to switch devices. To switch agents,
select the phone button in the other agent's chat and confirm the move.
The call strip shows which agent is on the call. A reload or lost
connection pauses the call, which you can resume within two minutes.

## Send a voice note

Send a recording in Telegram, WhatsApp or Heimdall web chat. With a voice
profile configured, Heimdall transcribes the note before passing it to the
agent and keeps the original audio attached. On Telegram and WhatsApp the
reply comes back as a voice note. In Heimdall you can read the full reply and
play the audio.

If transcription fails, the agent still gets the audio attachment with an
explanation. If synthesis fails, you get the text reply.
