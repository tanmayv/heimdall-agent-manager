# Mobile voice call checklist

Run this against a test Heimdall build with Live Voice enabled. Use an ACP agent and a voice profile that already passes the STT and TTS tests in **Settings → Voice**. Browser tests cover the call controls and pause/resume with fake audio inputs. Only a physical phone can check lock-screen behavior, permission prompts, audio routing, and speaker echo.

## Test four combinations

| Phone | Built-in speaker | Headphones |
| --- | --- | --- |
| iPhone, Safari | ☐ | ☐ |
| Android, Chrome | ☐ | ☐ |

Note the phone model, OS, browser version, and whether it was a browser tab or an installed PWA. If you use Heimdall from the home screen, repeat the lock and wake checks in the installed PWA.

## On each combination

1. **Start by tapping.** Open an agent conversation and tap the phone icon. Accept microphone access if prompted. You should see the call strip and hear the connection cue without another tap. Speak a short question and confirm it appears once in chat and the reply is audible.
2. **Check the controls.** At normal phone zoom, confirm that Mute and Hang up are tappable without horizontal scrolling. Switch to another conversation and confirm the call remains live. Tap the status-bar call indicator to return.
3. **Background, then lock.** While a reply is playing, switch apps or lock the screen. The call should stop capturing and playing rather than continuing in the background. Unlock or return within two minutes. The same call should reattach. If the browser blocks audio until a gesture, tap **Resume** in the call strip. Listen for a new cue and ask a new question. A turn interrupted by backgrounding is not replayed. Repeat while muted and confirm mute is preserved.
4. **Check the screen wake lock.** With battery saver off and normal auto-lock enabled, leave the call onscreen past the usual display timeout. On a supported device, the display should stay awake during the call. After Hang up it should again follow the device timeout. Manually locking the screen should still pause the call.
5. **Check expiry.** Lock or leave the app for more than two minutes, then return. The old call should not resume. Start a new call and check that capture and playback work.
6. **Listen for echo.** Ask for a long answer, then stay silent. No new user message should appear and the agent should not stop itself. Now interrupt with a different request. With **Interrupt** selected, the old audio should stop and your request should appear once. With **Queue** selected, your request should wait until the current answer finishes. Repeat at a comfortable speaker volume and with headphones.
7. **Check PCM fallback.** Make a call using a remote file-STT provider on a browser without WebCodecs Opus encoding. Start with a short question and check that it is transcribed. If you can inspect the voice WebSocket, it should report `voice_codec` with `codec: "pcm16"`. Realtime STT always uses PCM.

For any failure, note the step, route, call state, and whether you heard the cue or saw a new transcript. Keep account details and message text out of screenshots unless they are needed to reproduce the issue.
