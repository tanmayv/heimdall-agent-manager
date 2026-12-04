# Voice in Heimdall

This guide describes Live Voice Mode and Voice Notes as they roll out. The
speech service alone does not enable calls or voice notes on an older build.

## Choose GPU or CPU

Use **Speaches (NVIDIA GPU)** for live calls when a compatible NVIDIA GPU is
available. Use **Speaches (CPU)** on GPU-less bridges or as a manually selected
fallback. Both variants transcribe with Whisper and speak with Kokoro.

| Warm batch STT per utterance (median) | NVIDIA GPU | CPU |
| --- | ---: | ---: |
| English | 0.55 s | 2.62 s |
| Hindi | 0.71 s | 4.01 s |

These are provider timings on the same two test clips, not whole-call
latencies. The variants also use different models and precision. See the
[Speaches recipe](recipes/speaches/README.md) for install, start, warmup and
benchmark details. Start the app and complete warmup before using the steps
below.

## Add the STT and TTS providers

1. Open **Settings → Voice**. Under **Providers**, click **Add provider**.
   Enter a **Provider name** (up to 120 characters), for example
   `Speaches GPU STT` or `Speaches CPU STT`. Set **Kind** to
   **Speech to text (STT)** and **Protocol** to
   **OpenAI-compatible transcriptions**. This is the batch protocol, even
   when using it in a live call. Do not choose **OpenAI realtime
   transcription (live calls)** for this recipe.
2. Under **Location**, keep **Ninjy app**. Select **App** →
   **Speaches (NVIDIA GPU)** or **Speaches (CPU)**. Set **Environment** to
   **Production** if you followed the recipe, or **Development** if that is
   where you started the app. Then select **HTTP service** → `speaches`.
   It resolves the running service on its bridge. You do not need a public
   link or the app's assigned port.
3. Under **Connection**, keep **Base path** at `/v1` and **Authentication**
   at **None** for this private recipe. Keep **Verify TLS certificates** on,
   leave **Custom CA (PEM, optional)** blank and keep the default timeouts.
   **Bridge-local HTTP** is expected for **Ninjy app**.
4. Under **Model and audio**, click **Refresh choices**, then choose the
   **Model** below. If no choices are advertised, type the full ID. If a
   list appears but does not include your value, choose **Custom**, then
   type it. Leave **Language (optional)** blank for detection by default
   and keep **Speed** at `1`. Click **Save provider**.
5. Click **Add provider** again. Name this provider `Speaches GPU TTS` or
   `Speaches CPU TTS`. Choose **Text to speech (TTS)** for **Kind** and
   **OpenAI-compatible speech** for **Protocol**. Use the same location
   and connection settings. Click **Refresh choices**, then set **Model**
   and **Voice** from the table. Under **Advanced audio options**, keep
   **Sample rate (Hz)** at `24000` and **Extra request JSON** at `{}`.
   Keep **Speed** at `1`. The form defaults to PCM without a format
   selector. Click **Save provider**.

| Field | NVIDIA GPU | CPU |
| --- | --- | --- |
| STT **Model** | `deepdml/faster-whisper-large-v3-turbo-ct2` | `Systran/faster-whisper-small` |
| TTS **Model** | `speaches-ai/Kokoro-82M-v1.0-ONNX` | `speaches-ai/Kokoro-82M-v1.0-ONNX` |
| TTS **Voice** | `af_heart` (English) or `hf_alpha` (Hindi) | `af_heart` (English) or `hf_alpha` (Hindi) |

### Connect a speech service outside Ninjy

Keep the protocol and models appropriate to your server. Under **Location**,
choose one of the following instead of **Ninjy app**.

- **Bridge and port**. Select the **Bridge** that can reach the service.
  Enter its **Port** (1–65535) and **Host**. Use the default `127.0.0.1`
  only if the service listens on that bridge. Set **Scheme** to **HTTP**
  (the default) or **HTTPS** to match the listener.
- **Custom URL**. Enter the server address in **Provider URL** (for example,
  `https://voice.example`) and choose **Run from bridge**. Use a URL
  reachable from that bridge. Put `/v1` in **Base path**, without repeating
  it in **Provider URL**. Do not put credentials, a query or a fragment in
  the URL. If your endpoint uses `http://`, the form requires
  **Allow plain HTTP for this provider**.

Under **Connection**, **Base path** is the API prefix. If not blank, it must
start with a single `/` and have no query, fragment or backslash.
**Authentication** offers **None**, **Bearer token**, **Custom header** and
**Query parameter**. **Deepgram Token** is only shown for
**Deepgram-compatible streaming (live calls)**. For a secured service, enter
the credential under **API key** and, when prompted, fill in
**Authentication header name** or **Query parameter name**. For additional
headers, use **Custom headers** → **Add header**, fill in **Header name** and
**Header value**, and mark credentials **Secret**. The form automatically
marks credential headers such as `Authorization` as secret. Secrets are
sealed in the browser and stored on the execution bridge. To change a saved
bundle, use **Replace stored credentials** and re-enter all values you want
to keep.

For HTTPS, leave **Verify TLS certificates** on and supply **Custom CA (PEM,
optional)** if the service uses a private CA. **Connect timeout (ms)**
defaults to 5000 (range 1–120000). **Request timeout (ms)** defaults to 30000
(range from the connect timeout to 600000). **Speed** accepts 0.25–4 and
**Sample rate (Hz)** accepts 8000–192000. If you change **Extra request JSON**,
use a JSON object.

## Test before enabling voice

In **Test providers**, test the two saved providers without changing
**Voice profile**.

1. In **Connection provider**, select each provider in turn and click
   **Check connection**. Passing shows the endpoint is reachable, not that
   both speech operations work.
2. Select the new **STT provider**. Start with the built-in speech sample
   and click **Test STT** to see the transcript. For your own clip, click
   **Record (up to 10 s)**, allow microphone access and use
   **Stop recording** when done. Click **Use built-in sample** to switch back.
3. Select the new **TTS provider**, enter a short example (up to 300
   characters) in **Text to speak**, click **Test TTS** and play the result.
4. Try **Round trip** with both providers selected. It transcribes the clip
   and speaks the transcript. Use a clip in the language of the saved TTS
   **Voice** when checking the sound.

## Enable the voice profile

1. In **Voice profile**, turn on **Enable voice** and select your saved
   **Speech-to-text provider** and **Text-to-speech provider**.
2. For **Language**, keep **Auto-detect** for multilingual use, or choose
   **Pinned language** and enter a **Language code** such as `en` or `hi`.
   To use different voices by language, go to **Voice per language** and
   click **Add language voice**. Enter a **Language code** and **Voice**
   for each row (for example, `en` → `af_heart` and `hi` → `hf_alpha`).
   Use each language code only once, regardless of capitalization. The
   provider’s **Voice** is the fallback when no mapping matches.
3. Start with the defaults under **Voice detection and call behavior**.

   | Setting | Default | Allowed range |
   | --- | ---: | ---: |
   | **Speech detection threshold (0–1)** | 0.5 | 0–1 |
   | **Minimum speech (ms)** | 250 | 0–5000 |
   | **End-of-speech silence (ms)** | 600 | 1–10000 |
   | **Speech to stop playback (ms)** | 1500 | 1–10000 |
   | **Auto-hangup (minutes, 0 disables)** | 30 | 0–1440 |

   **End-of-speech silence (ms)** controls how long a pause ends a turn.
   **Speech to stop playback (ms)** controls how much speech is needed to
   interrupt ongoing playback (barge-in). **Play a cue when the agent uses
   a tool** is off by default.
4. Click **Save profile** and confirm **Profile saved.**

To switch between GPU and CPU, start and warm the other app, add and test a
separate provider pair, then select that pair in **Voice profile** and click
**Save profile**. Start a new call to try it. Keep the old providers saved
if you want to switch back. There is no automatic CPU failover.

## Troubleshoot setup

| What you see | What to check |
| --- | --- |
| **No HTTP services were found for this environment.** or **Couldn’t load HTTP services for this environment.** | Verify the app and environment, check that the manifest declares `speaches` as HTTP and confirm that the app is running. Select **HTTP service** again after changing app or environment. |
| `app not running` | Start the app in the selected environment and wait for its HTTP service to be ready. |
| **Complete the connection to load choices, or enter values manually.** | Select the app and service, or fill in the bridge and address fields. If auth needs a name or custom headers, fill in those names. |
| **Couldn’t load choices.** or **The provider returned an HTTP error.** | Check that the app is running or the bridge can reach the URL. Verify `/v1`, the protocol, TLS settings and authentication. If only audio tests fail, verify the full model ID and voice and check the warmup logs. |
| **The provider did not return a valid model list.** or **No choices were advertised. Enter values manually.** | Check the API prefix and service. Enter full model IDs and voice IDs manually if your provider supports audio but does not advertise them. Confirm with the saved audio tests. |
| **Unlock the execution bridge and refresh choices.** or **The bridge restarted. Refresh choices.** | Unlock or reconnect the bridge if needed, then click **Refresh choices**. If the connection or execution bridge changed and the form asks for credentials, select **Replace stored credentials** and save again before testing. |
| **A secret header value is missing.** or **The execution bridge could not unlock the provider credentials.** | Check that the selected bridge is unlocked. In **Edit**, check **Authentication**, re-enter required values with **Replace stored credentials** if needed, then click **Save provider**. |
| **No speech was detected to send to the TTS provider.** | Use the built-in sample or record a clear clip. Use **Test STT** to check the transcript before retrying **Round trip**. |

For call-specific problems, **Voice debug report** can capture timing,
transcripts and spoken replies for new calls on this device. The reports
stay in the tab until you export them.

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

## Hand a live call to another agent

The agent currently on the call can run:

```bash
./bin/ham-ctl voice transfer 'Scout' --summary 'We reviewed the options and still need to compare costs.'
./bin/ham-ctl voice transfer --back --summary 'The cost comparison is complete.'
```

Use an instance ID if more than one running agent matches the name. Both agents must belong to the same account. The recipient must already be running and ready for live voice. The summary goes to its chat as a sealed handoff message. The browser announces the move and updates the call recipient. Only the most recent previous holder is remembered, and switching back is manual.

## Send a voice note

Send a recording in Telegram, WhatsApp or Heimdall web chat. With a voice
profile configured, Heimdall transcribes the note before passing it to the
agent and keeps the original audio attached. On Telegram and WhatsApp the
reply comes back as a voice note. In Heimdall you can read the full reply and
play the audio.

If transcription fails, the agent still gets the audio attachment with an
explanation. If synthesis fails, you get the text reply.
