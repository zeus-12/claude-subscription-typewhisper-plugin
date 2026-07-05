# Claude Subscription — TypeWhisper Plugin

A [TypeWhisper](https://github.com/TypeWhisper/typewhisper-mac) transcription plugin that streams your microphone live to Claude's speech-to-text endpoint using your **Claude Code subscription** — no API key, no per-token billing.

It reads the Claude Code OAuth token straight from your macOS Keychain and opens a realtime WebSocket to Anthropic's voice endpoint (Deepgram nova-3 behind the subscription), so transcription happens *while you speak*.

> **Heads up on quality:** this uses Claude's raw speech-to-text (no LLM cleanup pass). As of mid-2026 it's noticeably rougher than Whisper-based engines that post-process with an LLM (e.g. Groq). It works and it's free with the subscription — but if you want the best raw dictation today, a Whisper engine may read better. Kept here because it's genuinely useful and will improve as Claude's STT models do.

## Companion project

Built alongside **[claude-proxy](https://github.com/zeus-12/claude-proxy)** — a macOS menu-bar app that exposes your Claude Code subscription as an OpenAI-compatible local API (chat completions) and includes its own global "hold Right Option to dictate" feature. This plugin is the TypeWhisper-native counterpart to that dictation.

## Build & install

Requires only Command Line Tools (no full Xcode):

```bash
./build.sh
```

This builds the `TypeWhisperPluginSDK` module from source, compiles the plugin into a loadable `.bundle`, signs it, and installs it to `~/Library/Application Support/TypeWhisper/Plugins/`.

Then in TypeWhisper: **Settings ▸ Integrations** → enable **"Claude (subscription)"**, and pick it as your transcription engine. First dictation triggers a one-time Keychain approval (choose *Always Allow*).

## How it's built (the non-obvious bit)

The shipped `TypeWhisperPluginSDK.framework` is built **without Swift library evolution**, so the plugin must be compiled against an SDK module built the same way — otherwise the bundle references protocol dispatch thunks the host doesn't export and fails to load (`"the bundle couldn't be loaded"`). `build.sh` handles this and guards against regressions. See comments in `build.sh`.

## Layout

- `plugin/ClaudePlugin.swift` — the plugin (Keychain token + live WebSocket streaming to Claude).
- `sdk/` — minimal SwiftPM package that builds the `TypeWhisperPluginSDK` module from source.
- `build.sh` — build, sign, install.
