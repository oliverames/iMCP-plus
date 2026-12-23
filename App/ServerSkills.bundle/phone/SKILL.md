---
name: phone
description: Read call history, voicemail and Voice Memos recordings, get their transcripts, and start a call with iMCP+. Use it to see who called, read a voicemail, or work with a recording.
---

# Calls, voicemail and Voice Memos

| Task | Tool |
|---|---|
| Call history | `phone_calls_fetch` |
| Start a call | `phone_call` |
| List voicemails | `voicemails_fetch` |
| Read or hear one | `voicemail_transcript_fetch`, `voicemail_audio_fetch` |
| List recordings | `voice_memos_fetch` |
| Read or hear one | `voice_memo_transcript_fetch`, `voice_memo_audio_fetch` |
| Rename a recording | `voice_memo_rename` |

- Calls and voicemails reach the Mac from the iPhone, so the newest can take a while to show up. Say so instead of saying that nobody called.
- Take identifiers from the list tool of the same kind.
- Ask for the transcript before the audio. It is much smaller. Transcripts are the ones that the iPhone or Voice Memos already made: they can be missing, and they can be wrong about names and numbers.
- `voice_memo_audio_fetch` refuses a file larger than `maxBytes`, 25 MB unless you raise it, up to 100 MB. A longer recording has to be shared from Voice Memos by the user.
- A recording is often named for where it was made. Read the transcript before you say what it is about.
- Start a call only when the user asks for it, with a number that you have checked. macOS asks the user to confirm.
- `voice_memo_rename` needs iMCP+ Helper. It backs up the Voice Memos library first, and it is done only when the result says `verified`. Recordings in Recently Deleted can't be renamed.
- If `voice_memo_rename` isn't listed, "Allow tools that make changes" for Voice Memos or this client's access is off. The `access` skill says which one it is.
