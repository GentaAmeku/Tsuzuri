# Setup

This file is written for a coding agent (Claude Code, Codex CLI, or any agent that can run shell commands). To install, start in one of these ways:

- **Claude Code:** clone the repository, start Claude Code in it, and type `/tsuzuri-setup`.
- **Codex CLI:** clone the repository, open it, and type `$tsuzuri-setup`.
- **Other agents:** clone the repository, open it, and ask: **"Set this up by following SETUP.md."**
- **Before cloning:** ask your agent: "Clone https://github.com/GentaAmeku/Tsuzuri and set it up by following SETUP.md."

The setup is a game book. `scripts/doctor.sh` checks the state and tells you which section to read next. The section numbers are the same in [SETUP.ja.md](SETUP.ja.md) (Japanese).

You can run the setup again at any time, for example after an update (Appendix A). Sections that are done stay done: doctor stops only where something is missing or not decided yet.

## 1. Introduction (for the agent)

First, in the repository root, run `scripts/doctor.sh --checklist` and show its output to the user as it is. It is a Markdown checklist with one line per section: what is done, what is left and which section comes next.

Then repeat this loop until `ok` is `true`:

1. In the repository root, run `scripts/doctor.sh --json`. It uses only what macOS ships with, so it works before Xcode is installed.
2. Read the section named by `next.section`. `next.reason` says what is missing. The exit code is 1 until the setup is complete.
3. Do what that section says, then run doctor again.

When `ok` is `true`, show the checklist again if you finished any section in this run.

`checks` lists every item with `status`: `ok`, `missing` (not there, or a choice not made yet), `outdated` (there, but built from an older version) or `skipped` (something the user declined).

Promises to the user:

- Speak the user's language. Ask only about the choices: WhisperKit or Haas-ja (section 5), downloading the models (section 6) and launching at login (section 8). Decide everything else yourself. Do not ask again about what doctor reports as `ok` or `skipped`.
- Ask before downloading a model. Say how big it is.
- Never change System Settings yourself (privacy permissions, login items). Tell the user where to click.
- Never use `sudo`. When a step needs it, show the command and ask the user to run it.
- Do not change anything a section does not mention.

## 2. Prerequisites

doctor checks macOS 26 or later, Apple silicon, and Xcode with Swift 6.2 or later.

- **macOS older than 26, or an Intel Mac:** stop. Tsuzuri uses frameworks that exist only on macOS 26 on Apple silicon. Tell the user.
- **No Xcode, or `xcode-select` points to the Command Line Tools:** ask the user to install Xcode 26 or later from the App Store, open it once to finish installing its components, and then run in their terminal:

  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  ```

- **Swift is found but too old, or Xcode's license is not accepted yet:** ask the user to update Xcode, or to run `sudo xcodebuild -license accept`.

## 3. Signing certificate

doctor checks that the keychain holds an *Apple Development* signing certificate (or that `TSUZURI_SIGNING_IDENTITY` names one). macOS ties the microphone and Accessibility permissions to the app's signature: without a stable certificate, every rebuild would lose them.

If there is none, ask the user to create one (a free Apple ID is enough):

1. Open Xcode, then **Xcode > Settings… > Accounts**, and add their Apple ID if it is not there.
2. Select the account, press **Manage Certificates…**, press **+** and choose **Apple Development**.

Then run doctor again. If the keychain has several identities and the user wants a specific one, set `TSUZURI_SIGNING_IDENTITY` to its full name (as `security find-identity -v -p codesigning` prints it) for the commands in section 4.

## 4. Build and install the app

doctor checks that `/Applications/Tsuzuri.app` exists, that its signature verifies, and that it was built from the repository's current commit (`outdated` after a `git pull`).

```bash
scripts/build-app-bundle.sh --install
```

- The first build downloads the Swift packages (WhisperKit, KeyboardShortcuts, swift-argument-parser) and takes several minutes. Later builds are quicker.
- The script quits a running Tsuzuri, replaces `/Applications/Tsuzuri.app`, signs it, and opens it.
- If macOS asks whether `codesign` may use the signing key in the keychain, the user should press **Always Allow**.
- Tsuzuri lives in the menu bar (a microphone icon), not in the Dock. On first launch its Settings window opens and asks for permissions; that is section 7, so tell the user they can leave it open for now.

## 5. Recognizer

Tsuzuri transcribes on the Mac only (neither audio nor text leaves it). doctor checks that the user chose the recognizer that writes the text (the `localEngine` preference).

Ask the user which they want, and explain the difference:

| | WhisperKit | Haas-ja (made for Japanese) |
| --- | --- | --- |
| Text pasted after you stop | About 2 s (longer for long recordings) | About 0.1 s |
| Accuracy | Slightly better with English words in the sentence | Slightly better on Japanese kanji and kana |
| Needs | The WhisperKit model (about 600 MB, section 6) | speech.cpp and the Haas-ja model (about 0.68 GB, section 6) |
| Memory | About 0.15 GB | About 0.8 GB, all the time |

The user can switch at any time from the menu (**認識**). Record the choice and restart the app so it reads it (`whisperkit` or `haas`):

```bash
defaults write work.ameku.Tsuzuri localEngine whisperkit
pkill -x TsuzuriApp; sleep 1; open -a Tsuzuri
```

## 6. On-device models

doctor checks the model for the recognizer chosen in section 5, and Apple's Japanese speech model. Ask about them at once, with their sizes.

- **WhisperKit** (Whisper large-v3, about 600 MB in `~/Library/Caches/Tsuzuri/models`): writes the text when WhisperKit is chosen. Required with WhisperKit.
- **Haas-ja** (Haas-ja-v1.5, about 0.68 GB; runs in speech.cpp 0.20.0 or later, installed separately under `~/.local`): writes the text when Haas-ja is chosen. Required with Haas-ja.
- **Apple's Japanese speech model** (installed by macOS; its size is decided by the system): shows live captions while you talk. Optional.

For WhisperKit and Apple's model, if the user agrees (leave out `--apple` for WhisperKit only; with Haas-ja, WhisperKit is not needed, so use `--apple-only` for Apple's model alone):

```bash
swift run -c release tsuzuri-eval fetch-model --apple
```

For Haas-ja, if the user agrees, in this order:

1. speech.cpp. Install it only if doctor's `haas-model` says speech.cpp is not installed or says `outdated`. If only the model is missing, keep the installed version and skip this step (it would replace even a newer version with 0.20.3).

   ```bash
   curl -fsSL https://raw.githubusercontent.com/nyosegawa/speech.cpp/v0.20.3/install.sh | sh -s -- --version 0.20.3
   ```

2. The model. In place of `~/.local/bin/speech`, use the `speech` path that doctor's `haas-model` shows (the app uses the same one). The app looks only in the default folder, so run it without `SPEECH_MODEL_DIR`.

   ```bash
   env -u SPEECH_MODEL_DIR ~/.local/bin/speech pull haas-ja-v1.5
   ```

If doctor says the model is `damaged`, remove it with `env -u SPEECH_MODEL_DIR ~/.local/bin/speech rm haas-ja-v1.5` and run step 2 again (`pull` treats a damaged file as already fetched).

If the user had Haas-ja-v1.0, follow the same order. The earlier model stays: once v1.5 writes text and the user agrees, remove it with `env -u SPEECH_MODEL_DIR ~/.local/bin/speech rm haas-ja-v1.0`.

Step 2 downloads into `~/Library/Caches/speech.cpp/models`. The downloads take a few minutes. Then restart the app so it loads the model: `pkill -x TsuzuriApp; sleep 1; open -a Tsuzuri`.

If the user declines Apple's model, record it so doctor stops asking. The chosen recognizer's model cannot be declined (to avoid it, choose the other recognizer).

```bash
defaults write work.ameku.Tsuzuri setupAppleModel declined
```

To be asked again later, delete the key: `defaults delete work.ameku.Tsuzuri setupAppleModel`.

## 7. Permissions

doctor reads `~/Library/Application Support/Tsuzuri/setup-status.json`, which the app rewrites within a few seconds whenever its permissions change. It checks that the app is running, that the microphone is allowed, and that Accessibility is allowed and the recording key is being watched.

- **Not running:** `open -a Tsuzuri`.
- **Microphone:** in Tsuzuri's Settings window (it opens by itself while a permission is missing, or menu bar icon > **設定…** > **一般**), the user presses **許可する** next to **マイク** and allows it in the macOS dialog. If it was denied before, the button opens **System Settings > Privacy & Security > Microphone**, where the user turns on Tsuzuri.
- **Accessibility:** the user presses **許可する** next to **アクセシビリティ**. **System Settings > Privacy & Security > Accessibility** opens; the user turns on Tsuzuri (macOS may ask for their password).

Tsuzuri needs Accessibility to see the recording key, to catch Esc and Return while recording, and to paste with ⌘V. It looks only at key codes and never reads or stores what the user types ([SECURITY.md](SECURITY.md)). Tell the user this before they grant it.

Wait a few seconds after the user grants each one, then run doctor again. If Accessibility is on in System Settings but doctor still says it is not granted, the entry belongs to an older signature: ask the user to select Tsuzuri in the list, remove it with **−**, and turn it on again with **+** (choose `/Applications/Tsuzuri.app`).

## 8. Launch at login

Optional. Ask whether Tsuzuri should start when the user logs in.

- **Yes:** the user turns on **ログイン時に起動する** in Settings > **一般**. If macOS asks for approval, it is in **System Settings > General > Login Items**.
- **No:** record it:

  ```bash
  defaults write work.ameku.Tsuzuri setupLoginItem declined
  ```

## 9. Try it

doctor checks that the history has at least one dictated text.

Ask the user to try it:

1. Click into any text field — Notes, a chat box, a prompt.
2. Press the right ⌘ key briefly. A small pill with a red stop button appears at the bottom of the screen.
3. Say a sentence, for example 「Claude Code で TanStack Query のキャッシュを無効にして」.
4. Press the right ⌘ key again. The text is pasted where they were typing.

Then run doctor again. When it reports `ok`, tell the user what to try next: holding the right ⌘ key instead of tapping it, Return while recording to paste and send, ⌃⌥⌘V to paste the last text again, **辞書を編集…** to add their own words, and **辞書の候補** in the menu for the words Tsuzuri suggests.

## Appendix A. Update

```bash
git pull
```

Then run the setup again: `/tsuzuri-setup` in Claude Code, `$tsuzuri-setup` in Codex CLI, or ask other agents "Set this up by following SETUP.md." It starts with the checklist. Section 4 reports the app as `outdated` and rebuilds it; the other sections stay done, unless the model or speech.cpp the app needs has changed (section 6 then says `outdated` or `missing`).

If the user updates from a version older than 2026-12-10, their Soniox API key is still there. Tsuzuri no longer uses Soniox (recognition runs on the Mac only), so after confirming with the user, do both of these. Never print the key.

1. Ask the user to revoke the key in the Soniox console (the agent cannot do this).
2. Delete the Keychain item: `security delete-generic-password -s Tsuzuri.Soniox -a api-key` (if there is no such item, it only reports that it was not found and changes nothing).

## Appendix B. Uninstall

Ask before each step; the second one deletes the user's dictionary and history.

1. Quit Tsuzuri (menu bar icon > **Tsuzuri を終了**) and delete `/Applications/Tsuzuri.app`.
2. Delete the data and models: `~/Library/Application Support/Tsuzuri` and `~/Library/Caches/Tsuzuri`.
3. Delete the preferences: `defaults delete work.ameku.Tsuzuri`. If the user ran a version older than 2026-12-10, also delete the Soniox API key: `security delete-generic-password -s Tsuzuri.Soniox -a api-key` (and ask them to revoke it in the Soniox console, as in Appendix A).
4. Ask the user to remove Tsuzuri from **System Settings > Privacy & Security > Microphone** and **Accessibility**, and from **Login Items** if they turned it on.

Apple's Japanese speech model belongs to macOS and stays.

## Appendix C. Troubleshooting

- **Nothing happens when pressing the right ⌘ key:** check section 7 again. If the key is set to fn in Settings > **キー**, the system setting **Keyboard > Press 🌐 key to** must be **Do Nothing**.
- **The build fails with a signing error:** run `security find-identity -v -p codesigning` and check that an Apple Development identity is listed and valid (section 3).
- **The menu says 「認識: …使えません」:** the chosen recognizer's model (WhisperKit), or speech.cpp and the Haas-ja model, is missing or too old. Go through sections 5 and 6 again. The recording stays in the history, so once it is installed, **直前の録音を認識し直す** in the menu turns it into text.
