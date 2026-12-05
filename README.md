# Talkback

A personal, AI-native iOS podcast player built for driving. Pause a podcast mid-episode, ask about it out loud, and get back to it.

This is Phase 0: a test app for a few days in the Tesla Model Y L (Bluetooth only, phone in a mount), plus the start of the Go backend.

- `ios/`: SwiftUI app with a full-screen Drive view.
- `server/`: Go server for Fly.io (`lox-talkback.fly.dev`; the name `talkback` is taken on Fly). It holds the OpenAI key and mints short-lived voice credentials for the phone.

## What the test answers

Tap **Talk** in the Drive view. The app:

1. pauses the podcast (stereo, A2DP),
2. switches the audio session to `.playAndRecord` / `.voiceChat`, which moves the car to Bluetooth HFP and its cabin microphones,
3. asks the server for a 60-second OpenAI Realtime client secret and opens a `gpt-realtime-2.1` voice session over WebSocket, with Apple's echo cancellation on the mic,
4. chimes when it's listening. Ask a question; the model answers by voice,
5. switches back to stereo and resumes 5 s before where you paused when you say "carry on", tap the small button, or stay quiet for 12 s.

Each Talk is saved as a record with millisecond timings from the tap (`paused`, `token_minted`, `voice_session_active`, `session_ready`, `listening`, `first_speech`, `answer_started`, `resume_requested`, `playing`, and every route change), the input and output routes iOS reported, speed in km/h at the tap, what the model heard (its transcription of your question), what it replied, and a WAV of the mic audio it was sent. Records stay on the phone (Talk log, shareable) and are posted to the server.

To judge how well it hears at highway speed, compare **Heard** with what you said, and play back the mic recording. Steering-wheel commands are logged as events but don't trigger anything yet.

## Server

Needs Go 1.27.

```sh
cd server
go test ./...
TALKBACK_TOKEN=dev OPENAI_API_KEY=sk-... go run .
```

| Endpoint | Auth | Purpose |
| --- | --- | --- |
| `GET /healthz` | none | Health check |
| `POST /realtime/token` | app token | Mint a Realtime client secret. Body: `show`, `title`, `speakers`, `position_seconds`, `duration_seconds`. The prompt, voice, VAD and `resume` tool are set here. Limited to 60 per hour. |
| `GET /episodes?feed=URL` | app token | Newest 25 episodes from an RSS feed |
| `POST /spike/reports` | app token | Store one Talk record |
| `GET /spike/reports` | app token | All Talk records as JSON lines |

Config: `TALKBACK_TOKEN` (the token the app sends), `OPENAI_API_KEY`, and optionally `REALTIME_MODEL` (default `gpt-realtime-2.1`), `REALTIME_VOICE` (default `marin`), `DATA_DIR`.

### Deploy to Fly.io

```sh
cd server
fly apps create lox-talkback
fly volumes create talkback_data --region syd --size 1
fly secrets set OPENAI_API_KEY=sk-... TALKBACK_TOKEN=$(openssl rand -hex 24)
fly deploy
```

One machine stays running so a Talk tap never waits for a cold start.

## iOS app

Needs Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd ios
xcodegen generate
open Talkback.xcodeproj
```

Release builds read the app token from the `TALKBACK_TOKEN` build setting (pass it to `xcodebuild archive`); otherwise enter it in the app. On first launch, load a feed, and tap an episode to download it to the phone. Then open the Drive view. Location and microphone permissions are asked for on the home screen so no prompt appears while driving.
