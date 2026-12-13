# Gemini Live Transcription Spike (`gemini-transcribe-live-1`)

- **Date:** 2026-12-12
- **Spike Target:** `LiveSpikeCLI` (`Sources/LiveSpikeCLI/LiveSpikeCLI.swift`)
- **Model:** `models/gemini-transcribe-live-1`
- **API Key Source:** macOS Keychain (`service: tidaltype.gemini-api-key`, `account: <username>`), read at runtime via `Security.SecItemCopyMatching` and scrubbed from all outputs (`SecretScrubber`).

---

## 1. Summary of Verified Findings

All five probe groups (P1-P5) executed live against `generativelanguage.googleapis.com` using synthesized 16 kHz PCM16 LE mono speech fixtures (`say -v Samantha` for English, `say -v Kanya` for Thai, and concatenated Thai + English) with a 500 ms trailing silence pad (`16,000` zero bytes).

1. **Endpoint & Auth (`P1`):**
   - `v1beta` `BidiGenerateContent` with `?key=[REDACTED]` succeeded (`setupComplete` in `1,559 ms`).
   - `v1beta` `BidiGenerateContent` with `x-goog-api-key` HTTP header (omitting `?key=` from the URL) succeeded (`setupComplete` in `1,593 ms`). **Recommendation for M4:** use `x-goog-api-key` header auth so credentials never appear in `URL` or `NSErrorFailingURLStringKey`.
   - `v1alpha` `BidiGenerateContent` also succeeded (`setupComplete` in `1,786 ms`), so `v1beta` is the preferred stable endpoint.
2. **Audio Input Payload (`P2`):**
   - Both `realtimeInput.audio` (`{"mimeType": "audio/pcm;rate=16000", "data": "<base64>"}`) and `realtimeInput.mediaChunks` (`[{"mimeType": "audio/pcm;rate=16000", "data": "<base64>"}]`) succeeded and streamed real-time interim and final transcriptions.
   - `realtimeInput.audio` achieved slightly lower first-transcript and flush latency (`516 ms` first interim, `480 ms` post-`audioStreamEnd` flush vs `759 ms` / `537 ms` for `mediaChunks`) and is the current Live API proto field.
3. **Modes, Cumulative Semantics & Completion Signal (`P3`):**
   - Both uppercase `"VERBATIM"` and `"SMART"` enum strings are accepted in `setup.inputAudioTranscription.mode`.
   - `serverContent.interimInputTranscription.text` is **cumulative** for the current utterance (not delta) and revises earlier punctuation, spacing, and word hypotheses in-place (e.g., `"Hello."` -> `"Hello,"`; `"สวัสดี ครับ"` -> `"สวัสดีครับ"`). Identical consecutive interim strings can occur; `TranscriptDiffer` must treat `target == lastTyped` as a zero-edit no-op.
   - Finalized text arrives in `serverContent.inputTranscription.text`. `languageCode` (e.g. `"en"`) is optional (`String?`) — present in `P2a`/`P2b`/`P3a`, omitted in `P3b` (`SMART`), `P4a` (Thai), and `P4b` (mixed).
   - Utterance completion uses `serverContent.generationComplete: true` followed by top-level `voiceActivity: {"type": "ACTIVITY_END", ...}` (NOT `turnComplete`).
4. **Thai, Mixed Thai/English & 1,000-Term `customVocabulary` (`P4`):**
   - Thai-only (`P4a`, `languageCodes: []`) transcribed `"สวัสดีครับ ทดสอบระบบพิมพ์ด้วยเสียงไทดัลไทป์"` accurately (`firstTranscriptMs=910 ms`, `flushLatencyMs=622 ms`).
   - Mixed Thai+English (`P4b`, `languageCodes: ["th-TH", "en-US"]`, `customVocabulary` with **1,000 terms**) was accepted with zero `1007` errors and transcribed `"สวัสดีครับ ทดสอบระบบพิมพ์ด้วยเสียงไทดัลไทป์ Hello, testing TidalType voice transcription with Kubernetes."` (`firstTranscriptMs=2,569 ms`, `flushLatencyMs=576 ms`).
   - `customVocabulary` directly corrected domain terms: without `customVocabulary` (`P2`/`P3`), `"TidalType"` transcribed as `"title type"`; with `customVocabulary`, it transcribed as `"TidalType"`.
5. **Invalid Setup Error Behavior (`P5`):**
   - Sending `mode: "INVALID_MODE"` closed the WebSocket immediately (`1,297 ms`) with WebSocket close code `1007` and reason prefix `Invalid value at 'setup.input_audio_transcription.mode' (type.googleapis.com/google.ai.generativelanguage.v1beta.AudioTrans...`.

---

## 2. Verified Wire Schema (Redacted)

### 2.1 WebSocket Endpoint & Auth

- **URL:** `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent`
- **Preferred Auth Header:** `x-goog-api-key: [REDACTED]`
- **Alternative Query Param:** `?key=[REDACTED]`

### 2.2 Client `setup` Message

```json
{
  "setup": {
    "model": "models/gemini-transcribe-live-1",
    "generationConfig": {
      "responseModalities": ["TEXT"]
    },
    "inputAudioTranscription": {
      "languageCodes": ["th-TH", "en-US"],
      "mode": "SMART",
      "customVocabulary": ["TidalType", "ไทดัลไทป์", "Kubernetes"]
    }
  }
}
```

- `languageCodes`: `[]` enables automatic multilingual detection; `["th-TH", "en-US"]` hints Thai + English.
- `mode`: `"VERBATIM"` or `"SMART"`.
- `customVocabulary`: verified up to `1,000` string entries.

### 2.3 Client `realtimeInput` Audio & End-of-Stream Messages

100 ms frames of 16 kHz, 16-bit signed integer PCM, little-endian, mono (`3,200` bytes per frame):

```json
{
  "realtimeInput": {
    "audio": {
      "mimeType": "audio/pcm;rate=16000",
      "data": "<base64-pcm16-le-mono>"
    }
  }
}
```

On push-to-talk key release (after appending ~500 ms silence or flushing final mic buffer):

```json
{
  "realtimeInput": {
    "audioStreamEnd": true
  }
}
```

### 2.4 Server Messages (Observed Verbatim Structure)

**Handshake acknowledgment:**
```json
{
  "setupComplete": {}
}
```

**Voice activity start/end:**
```json
{
  "serverContent": {},
  "voiceActivity": {
    "type": "ACTIVITY_START",
    "audioOffset": "0.200s"
  }
}
```
```json
{
  "serverContent": {},
  "voiceActivity": {
    "type": "ACTIVITY_END",
    "audioOffset": "4.594500s"
  }
}
```

**Provisional streaming transcript (cumulative):**
```json
{
  "serverContent": {
    "interimInputTranscription": {
      "text": "Hello, testing title type"
    }
  }
}
```

**Finalized transcript + generation completion:**
```json
{
  "serverContent": {
    "inputTranscription": {
      "text": "Hello, testing title type voice transcription with Kubernetes.",
      "languageCode": "en"
    }
  }
}
```
```json
{
  "serverContent": {
    "generationComplete": true
  }
}
```

Note: `serverContent.inputTranscription.languageCode` is optional and may be omitted depending on mode and language mix.

---

## 3. Probe Matrix Measurements

| Probe | Config | `setupComplete` (ms) | First Interim (ms) | Final Transcript (ms) | `audioStreamEnd` Flush (ms) | Result |
|---|---|---:|---:|---:|---:|---|
| `P1a` | `v1beta`, `?key=` | 1,559 | - | - | - | Pass (`setupComplete`) |
| `P1b` | `v1beta`, `x-goog-api-key` header | 1,593 | - | - | - | Pass (`setupComplete`) |
| `P1c` | `v1alpha`, `?key=` | 1,786 | - | - | - | Pass (`setupComplete`) |
| `P2a` | `v1beta`, `realtimeInput.audio`, `VERBATIM`, EN | 1,413 | 516 | 2,986 | 480 | Pass (17 frames) |
| `P2b` | `v1beta`, `realtimeInput.mediaChunks`, `VERBATIM`, EN | 2,404 | 759 | 3,019 | 537 | Pass (18 frames) |
| `P3a` | `v1beta`, `audio`, `VERBATIM`, EN | 1,535 | 642 | 2,985 | 506 | Pass (18 frames) |
| `P3b` | `v1beta`, `audio`, `SMART`, EN | 1,601 | 571 | 2,775 | 295 | Pass (18 frames) |
| `P4a` | `v1beta`, `audio`, `SMART`, `languageCodes: []`, 7 vocab, TH | 2,477 | 910 | 3,256 | 622 | Pass (17 frames) |
| `P4b` | `v1beta`, `audio`, `SMART`, `["th-TH","en-US"]`, 1,000 vocab, TH+EN | 1,653 | 2,569 | 5,588 | 576 | Pass (23 frames) |
| `P5` | `v1beta`, `mode: "INVALID_MODE"` | - | - | - | - | Expected close `1007` (1,297 ms) |

---

## 4. Implementation & M4 `VoiceKit` Recommendations

1. **Buffer Audio During WebSocket Handshake (`~1.5-2.5 s`):** `setupComplete` takes `1.4-2.5 s` cold. Start `AVAudioEngine` capture immediately on push-to-talk `keyDown`, ring-buffer 100 ms PCM16 frames while `setupComplete` is pending, and drain buffered frames immediately upon `setupComplete` so initial syllables are never clipped.
2. **Use `x-goog-api-key` Header Auth:** Prefer `URLRequest` with `x-goog-api-key` over `?key=` query parameters to keep secrets out of `NSError` URL metadata, while retaining `SecretScrubber` on all diagnostic logs.
3. **Decode WebSocket Frames from Both `.string` and `.data`:** `URLSessionWebSocketTask.receive()` can deliver JSON frames as UTF-8 `.data` as well as `.string`. Always decode both.
4. **Cancel `URLSessionWebSocketTask` on Timeouts:** `URLSessionWebSocketTask.receive()` does not abort on Swift `Task` cancellation alone; timeout paths must call `webSocketTask.cancel(...)` so `withThrowingTaskGroup` or receive loops never hang.
5. **Handle `generationComplete` and Duplicate Interims:** Trigger finalization state completion on `inputTranscription` + `generationComplete` (or `ACTIVITY_END`), not `turnComplete`. In `TranscriptDiffer`, skip injection when `edit.backspaceCount == 0 && edit.insertText.isEmpty` because the server occasionally repeats identical `interimInputTranscription.text` frames.
6. **Do Not Assume 44-Byte WAV Headers:** `afconvert -f WAVE` inserts a `4,044`-byte `FLLR` padding chunk before `data`, and `AVAudioFile(forReading:)` defaults `processingFormat` to `Float32`. Any WAV fixture reader must scan RIFF chunks for `"data"` or open `AVAudioFile` with `commonFormat: .pcmFormatInt16`.
