# claude-voice

Claude Code voice setup: replies are read aloud by Kokoro TTS when the `Voice` output style is active or the prompt was dictated, and selected text can be read from any app.

## Pieces
- `hooks/`: Stop hook `speak-reply.sh`, UserPromptSubmit hook `dictation-turn.sh`, and the player/queue scripts. Symlinked into `~/.claude-pro/hooks/`.
- `src/`: C sources for `tts-player` (gapless player), `tts-log` and `mic-log` (CoreAudio mic-event logger). Symlinked next to the binaries in `~/.claude-pro/tts/bin/` and built there with clang.
- `output-styles/Voice.md`: the `Voice` output style, symlinked into `~/.claude-pro/output-styles/` and, if present, `~/.claude/output-styles/`.
- `settings-hooks.json`: only the two hook entries, merged with `jq` (idempotent) into `settings.json` of `~/.claude-pro` and, if it exists, `~/.claude`. A `settings.json.bak-claude-voice` is kept the first time a file changes.
- `services/`: Automator Services (copied, not linked: Services discovery through symlinked bundles is not something to rely on, and the workflows use `$HOME`) "Speak with Kokoro" and "Stop Kokoro" (copied to `~/Library/Services`, then `pbs -update`).
- `launchagent/`: template of the `com.mxthz.claude-mic-log` LaunchAgent that runs `mic-log` (`@HOME@` is filled in at install time, so it is generated, not linked).

The repo is the source of truth for the symlinked files: edit them here. The install only replaces an existing real file with a link when it is byte-identical to the repo copy (otherwise it skips and says so), and never re-points a symlink that does not already point into this repo. The scripts do not resolve symlinks (`$0` stays the link path), so assets and state always live in `~/.claude-pro` (derived from their own location; both profiles' hook entries point at `~/.claude-pro/hooks/`).

## Install
```sh
brew bundle --file=~/.Brewfile   # cmake, opus, pkgconf, rustup, jq needed
./claude-voice/install.sh        # also run by the top-level install.sh (skip with SKIP_CLAUDE_VOICE=1)
```
Steps: copy hooks, build the C binaries, download the two Kokoro model files from the kokoro-onnx `model-files-v1.0` release, clone Kokoros at the pinned commit, `cargo build --release`, install `koko` and copy `espeak-ng-data` out of the build output before the build dir is deleted (falls back to the calibre copy), install the output style, merge the hook entries, install the Services, bootstrap the LaunchAgent. Re-running only does what is missing or changed. `CLAUDE_VOICE_FORCE=1` rebuilds koko and re-downloads the models; `CLAUDE_VOICE_SKIP_NET=1`, `CLAUDE_VOICE_SKIP_LAUNCHD=1` and `CLAUDE_VOICE_SKIP_SERVICES=1` skip those steps.

Not stored in the repo: model files, `espeak-ng-data`, the Kokoros clone, binaries, logs, `tts-history`, `tts-queue`, `tts-voice-turn`. Optional `~/.claude-pro/tts-voice` pins a Kokoro voice (default `af_heart`).

## Manual steps
1. System Settings > Keyboard > Keyboard Shortcuts > Services > Text: set a shortcut for "Speak with Kokoro" (currently Ctrl+Opt+Cmd+R; it is stored in the `pbs` defaults, `NSServicesStatus`, key `@~^r`). "Stop Kokoro" has no shortcut on the original machine; Ctrl+Opt+Cmd+S is a free choice. Log out and in if the Services do not appear.
2. Give your terminal microphone access (System Settings > Privacy & Security > Microphone) so voice dictation works. `mic-log` itself needs no permission.
3. Select the output style with `/output-style Voice` (or `"outputStyle": "Voice"` in settings) for always-spoken replies; dictated prompts are spoken without it.

## Per-message reply mode
- A prompt ENDING with `/text`, or with "reply in text", "respond in text" or "answer in text" (an optional "please" is allowed), gets a written, silent reply even if it was dictated.
- A prompt ENDING with `/voice`, or with "reply in voice", "reply out loud" or "read it aloud", gets a spoken reply even if it was typed.
- Markers only count at the very end of the message. The last marker wins.
- The phrase lists live in the `TEXT_PHRASES` / `VOICE_PHRASES` variables at the top of `hooks/dictation-turn.sh`.

## Known gaps
- `mic-running` (stops speech as soon as the mic starts recording; `tts-play.sh` runs `mic-running --watch` and treats exit 0 as "input started", rc 2 as helper failure) is a binary whose source was lost. It is not installed; the scripts skip it when absent. To restore, reimplement it with CoreAudio (`kAudioDevicePropertyDeviceIsRunningSomewhere` on the default input device).
- The model download URLs follow the kokoro-onnx release layout; the int8 file name is not documented in Kokoros, so check it on a first install. The script warns on a sha256 mismatch.
- The `espeak-ng-data` location inside the cargo build output is found by search and was not verified by a real build here.

## Uninstall
```sh
launchctl bootout gui/$(id -u)/com.mxthz.claude-mic-log
rm ~/Library/LaunchAgents/com.mxthz.claude-mic-log.plist
rm -rf ~/Library/Services/{"Speak with Kokoro","Stop Kokoro"}.workflow && /System/Library/CoreServices/pbs -update
rm -rf ~/.claude-pro/tts ~/.claude-pro/hooks/{speak-reply,dictation-turn,tts-start,tts-play,stop-speech,speak-text}.sh \
  ~/.claude-pro/hooks/tts-{queue.sh,trim.py,join.py} ~/.claude-pro/tts-{history,queue,voice-turn} ~/.claude-pro/tts-say.pid
rm -f ~/.claude-pro/output-styles/Voice.md ~/.claude/output-styles/Voice.md
```
Then delete the `speak-reply.sh` and `dictation-turn.sh` entries from the `hooks` of each `settings.json` (or restore `settings.json.bak-claude-voice`).
