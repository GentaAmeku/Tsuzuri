# Security

Tsuzuri is a Mac app you build, sign and run yourself. There is no server and no account, and it talks to no service: recognition runs on the Mac.

## What it can reach

- **Microphone.** Recording starts when you press the recording key and stops when you stop it. It does not start while macOS has secure input on (a password field, for example). When the key turns out to be part of a shortcut such as ⌘C, the moment of audio already captured is thrown away without being sent or saved.
- **Accessibility.** Used for three things: a `CGEventTap` that looks at key codes to see the recording key, Esc and Return (it never reads characters or stores what you type); reading the role of the focused element to decide whether there is a text field to paste into; posting ⌘V and Return; and, only when you press the fix key (⌃⌥⌘D), reading the selected text of the focused element.
- **Network.** None. Audio and text never leave the Mac. The models are downloaded only when you run `swift run tsuzuri-eval fetch-model` (or `speech pull` for the optional Haas-ja), from Hugging Face over HTTPS.
- **speech.cpp (optional).** If you choose Haas-ja as the on-device recognizer, Tsuzuri starts `speech worker`, a separate program you install yourself, from `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin`, and passes it the audio and the dictionary words over a pipe. It gets the model as a file path, so it fetches nothing, and it makes no network requests. It runs as your account outside the app's hardened runtime, and `Package.resolved` does not pin it: you choose its version.
- **Files.** `~/Library/Application Support/Tsuzuri` holds the dictionary, the candidates (with up to 20 characters around each word), how often each dictionary word came out and was fixed (with up to 3 snippets of 20 characters around it), the last 100 texts and, unless you turn it off, the last 7 days of audio. They are plain files, readable only by your account (and encrypted at rest if FileVault is on); the app does not encrypt them itself.

## Decisions made for safety

- **Pasting goes where you stopped.** If a different app comes to the front between stopping and pasting, the text is left on the clipboard instead of being typed (and Return sent) into, say, a terminal.
- **The clipboard is borrowed, not kept.** The pasted text is marked `org.nspasteboard.TransientType` so clipboard-history apps skip it, and the previous contents are put back 0.3 seconds later. Contents marked concealed by a password manager are never copied or put back.
- **The fix key reads only what you selected, and never the clipboard.** It reads the selection through Accessibility only. If the app does not expose the selection (some Electron apps, for example), it does not send ⌘C or read the clipboard, because it could not tell whose copy it would be reading; the fix window asks you to type the wrong word instead (or pick it from the last text), and the word only goes into the dictionary. Selections longer than 30 characters or spanning lines are treated the same way, and nothing is read while secure input is on. Before putting the corrected word back, it checks secure input again, reads the selection again and pastes only if Accessibility shows the same field with the same range and text still selected, then checks secure input once more just before sending ⌘V; otherwise the word only goes into the dictionary.
- **Hardened runtime, one entitlement.** The build script signs the app with the hardened runtime and only `com.apple.security.device.audio-input`, so other code cannot be injected into it to borrow its permissions. It is not sandboxed: synthetic key events and Accessibility are not available to sandboxed apps.
- **No debug entry points in the release build.** The launch arguments used to check the screens (`--render-hud` and others) exist only in debug builds.
- **Pinned dependencies.** `Package.resolved` pins every Swift package to a revision, and CI pins its GitHub Action to a commit and runs with read-only permissions.
- **The worker gets little.** `speech worker` starts with only `HOME` in its environment, its log is discarded, and it stops when you switch back to WhisperKit or quit the app.
- **Suggestions are only suggestions.** The on-device model that proposes dictionary words reads your own pasted text, and nothing it says is acted on until you add it in the dictionary window. To find hints that made things worse, Haas-ja transcribes the same audio again without hints, on the Mac, and only counts the result.

## Reporting a vulnerability

Please report security issues through [GitHub's private vulnerability reporting](https://github.com/GentaAmeku/Tsuzuri/security/advisories/new) rather than a public issue, so a fix can go out before the details are public. Include what you found, how to reproduce it, and its impact if you can.
