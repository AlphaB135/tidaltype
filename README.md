TidalType
=========

Thai/English keyboard layout fixer and push-to-talk voice typing for macOS.
It lives in the menu bar. No account, no telemetry, no server of mine.

If you type Thai with the English layout still on, you get garbage like
"l;ylfu". TidalType notices at the end of the word, deletes it, types
"สวัสดี" and switches the layout for you. Same thing the other way:
"เนนเสำ" becomes "google".

It is not clever. It is fast and mostly right. When it is wrong, press
Shift+Delete.


What it does
------------

  - Auto-correct wrong-layout words, Thai <-> English, as you type.
  - Shift+Delete flips the last word by hand. Press it again to flip back.
  - Ctrl+Option+Z undoes the last correction.
  - Hold Right Option and talk. Text shows up while you speak
    (Gemini Transcribe Live, your own API key), with a small non-activating
    status pill anchored near your text cursor. Release to finish, Esc to cancel.
  - Clean Auto-Learn: repeated confirmed Shift+Delete flips (2x) can be
    learned into your personal word list while rejecting wrong-layout
    garbage and poisoned dictionary words. Toggleable from the menu bar
    popover or Settings.
  - Menu bar popover (adapts to macOS Light and Dark mode): switch Auto /
    Manual / Off, check live voice status, convert/undo, toggle Clean
    Auto-Learn, and override the current app's rule in one click.
  - Per-app rules: automatic / manual / off, preferred language.

Every shortcut can be changed in Settings -> Hotkeys.


Requirements
------------

  - macOS 15 or later. Developed and tested on Apple Silicon.
  - Swift 6.2 or later (Xcode or the Command Line Tools).
  - Input sources: ABC (or US) and Thai Kedmanee. Pattachote also works.
  - A Gemini API key, only if you want voice typing.


Build
-----

    make app                      # -> build/TidalType.app
    make test                     # unit tests
    ./e2e/scripts/run-e2e.sh --all
    make verify-app               # bundle, signature, resources

Ad-hoc signed builds lose the Accessibility grant every time you rebuild,
because macOS ties the grant to the signature. Run this once and the
problem goes away:

    ./scripts/create-dev-cert.sh

It creates a local self-signed "TidalType Dev" identity that `make app`
picks up automatically.


Permissions
-----------

  - Accessibility: to see keystrokes and replace text. Required.
  - Microphone: voice typing only.

That is all. Secure input fields (password boxes) are never touched.


How it works
------------

  1. A CGEventTap feeds key events to a worker thread.
  2. Each keystroke is translated through both layouts, so every word
     exists twice: as typed, and as it would have been on the other layout.
  3. Two tries (Thai, English) score both versions with a weighted edit
     distance that knows which keys sit next to each other.
  4. At a word boundary the decider picks a side, or leaves it alone.
  5. The fix is sent as tagged synthetic backspaces plus Unicode text, so
     the tap can tell its own output from yours. Then the input source is
     switched.

Thai is written without spaces, so the Thai side also tries to split a
run of characters into dictionary words. Most of the bugs live there.

Terminals receive a raw DEL per backspace and delete one Unicode scalar at
a time, so TidalType counts scalars, not grapheme clusters, unless a
per-app rule says otherwise. Voice typing in terminals pastes once on
release instead of streaming.


Your words
----------

    ~/Library/Application Support/TidalType/user.en.txt
    ~/Library/Application Support/TidalType/user.th.txt

One word per line. Settings -> Import word list... merges any .txt file
into them. Do not put wrong-layout garbage in there; it teaches the engine
that garbage is a word, and then it stops fixing it.


Privacy
-------

Keystrokes never leave the machine. Audio goes to Google only while the
push-to-talk key is held. The API key is stored in the macOS Keychain and
sent only as the x-goog-api-key header.


Known problems
--------------

  - Some short words are valid in both languages ("ok" typed on the Thai
    layout is "นา", which is a real Thai word). TidalType leaves those
    alone. Use Shift+Delete.
  - Text is replaced by synthetic backspaces in most apps. Accessibility
    range replacement is only enabled for plain AppKit text views, because
    Chromium, Electron and WebKit report success and then do nothing.


License
-------

MIT, see LICENSE.

The bundled word lists keep their own licenses (PyThaiNLP word list:
CC0-1.0; English list from ESDB/SCOWLv2: permissive with notice). See
Resources/Wordlists/LICENSES.md.
