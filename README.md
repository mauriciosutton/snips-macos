<img src="assets/icon.svg" width="64" height="64" alt="">

# Snips

Slash-command text expansion for macOS. Type `/linkedin` in any text field (a job application, Chrome, Safari, Notes, Slack, ChatGPT, Mail) and Snips replaces it with your LinkedIn URL. You add and change snippets by typing too, so you never have to open a settings window.

```
/add linkedin https://www.linkedin.com/in/you      ⏎   saves a snippet
/add phone +1 (555) 123-4567                       ⏎
/linkedin                                              → https://www.linkedin.com/in/you
/remove phone                                      ⏎   deletes it
```

Snips is a native menu bar app, about 1 MB, with no network access and no dependencies.

## Install

Requirements: macOS 13 or later, and Xcode 16 or later. With only the Command Line Tools (16 or later), the build works but targets just your Mac's processor.

```sh
./scripts/install.sh
```

This builds Snips, copies it to `/Applications`, and opens it. The first time it opens:

1. Click **Grant Access…**, then switch **Snips** on in **System Settings → Privacy & Security → Accessibility**. Snips starts working within a couple of seconds, with no restart needed.
2. Leave **Open Snips at login** checked so it's always running.

Look for the `I` cursor icon in the menu bar. A ⚠︎ icon means Snips still needs Accessibility access.

## Using it

**Expand a snippet.** Type `/` and the snippet's name. It expands as soon as you type the last letter. Names are case-insensitive, so `/LinkedIn` works too. A trigger only counts at the start of a word, so URLs and paths like `example.com/phone` or `and/or` are left alone.

**Add or change a snippet.** At the start of an empty line or text field, type `/add`, a name, and the text, then press Return:

```
/add fn Jane Doe
```

The line disappears and a small confirmation pops up ("Saved /fn"). If `/fn` already exists, its text is replaced. You can also paste the text, even several paragraphs (a cover letter, an address): type `/add cover `, press ⌘V, then Return. It's fine to switch apps in between to copy the text, or to fix a typo with the arrow keys. Just end with the cursor at the end of the command when you press Return. For a line break inside the text in a multi-line field, press Shift-Return.

- Names can use letters, numbers, `-` and `_`, up to 32 characters. `add` and `remove` are reserved.
- The text is everything after the name, up to 10,000 characters.
- If the command is wrong (`/add fn` with no text), Snips beeps and explains why. Press Return again to type the line as-is.
- `/add` only counts at the start of a line. Anything typed after other text (`see /add …`) is left alone.

**Delete a snippet.** `/remove fn`, then Return.

**Names that start other names.** If you have both `/fn` and `/fname`, then `/fname` expands instantly and `/fn` waits until you type a space, punctuation mark, Tab or Return after it. The same applies to a name that starts `add` or `remove` (such as `/a` or `/re`).

**From the menu bar** you can see every snippet, copy or edit one, add one with a dialog (with room for several lines), pause Snips, and turn Open at Login on or off.

### How `/add` stays safe

Before saving a command or deleting its text, Snips reads the text back from the field itself, through the Accessibility API. What gets saved and deleted is exactly what's on screen, even if autocorrect, smart dashes or the accent menu (hold a key, pick é) changed what you typed.

- Text before the command is never touched, and neither is text after the cursor. A command with text after the cursor on its line is refused.
- **Return reaches the app only when the field confirms the line isn't a Snips command.** Anything uncertain is refused with an explanation, never sent.
- **An unfinished command stays tied to its text field** for up to 30 minutes, even if you move the cursor or switch apps (say, to copy a cover letter). Returns you press anywhere else work as usual. When you come back and press Return, the command is checked against the field, not sent.
- **After you move the cursor, a command only counts as spanning several lines if the cursor is still at its end.** Snips notes what came after the command when you started it. If that's no longer right after the cursor (you clicked below into other text), the lines in between aren't the command's, and Snips refuses rather than saving them.
- **If a field visibly cut a typed command short** (for example, a length limit), Snips refuses it rather than saving half a phone number. Pasted text can't be checked this way, so look at the confirmation.

Some apps don't let other apps read their text fields:

- **Chrome-based browsers (Chrome, Comet, Arc, Brave, Edge) and Electron apps (Slack, Discord, VS Code).** When you start typing `/add`, Snips asks the app to make its fields readable, which takes a second or two. If you press Return before it's ready, Snips says "Snips is still connecting". Press Return again a moment later.

  Snips switches this off again once the command is done or abandoned, because it makes those apps slightly slower. It never switches it off while VoiceOver is running.
- **Apps that never expose their text.** Snips still saves a typed command, but leaves the command text for you to delete. It tells you when this happens. If you pasted part of the command, it can't tell what was pasted, so it asks you to use **Add Snippet…** in the menu instead.

### The snippets file

Snippets live in `~/Library/Application Support/Snips/snippets.json`, which only your user account can read. You can edit it by hand (**Open Snippets File** in the menu). Snips picks up changes within two seconds.

```json
{
  "snippets" : {
    "fn" : "Jane Doe",
    "linkedin" : "https://www.linkedin.com/in/jane-doe",
    "sig" : "Best,\nJane"
  },
  "version" : 1
}
```

- Use `\n` for line breaks.
- **If the file has a mistake,** Snips keeps using your previous snippets and warns you.
- **Saving over a broken file:** Snips first copies it to `snippets.broken-<date>.json`.
- **If the file can't be read at all,** Snips won't write to it.
- **If you change the file in an editor,** Snips reads it again before its next save, so your edits aren't overwritten.

## Privacy

Snips needs Accessibility access for four things:

- noticing triggers as you type,
- typing the replacement,
- checking what kind of field has focus before it expands a trigger,
- reading the current field's text when you run `/add` or `/remove`.

It keeps only the current line of typing in memory, to match triggers. It forgets that line as soon as you click, switch apps or move the cursor. If you were in the middle of a Snips command, it remembers just the command's start (such as `/add cover`) and which field it's in, for up to 30 minutes. It also keeps a fingerprint of what came after the command, a length and a hash, never the text itself, to tell later whether the cursor is still at the command.

It never reads your clipboard, never logs or stores what you type, and makes no network connections. Password fields are invisible to it, because macOS hides them from all apps.

## Limitations

- **Password fields and "secure input".** macOS hides typing in password fields from all apps. Some apps also turn on secure input for every field, such as Terminal with *Secure Keyboard Entry* or some password managers. Snips can't expand there. When this is happening, the menu says so.
- **Input methods.** While a Japanese, Chinese, Korean or similar input method is active, Snips pauses, because it can't follow composed text reliably.
- **Apps that ignore synthetic keystrokes.** A few apps, such as some games, virtual machines and remote-desktop clients, ignore typed-in text from other apps.
- **Multi-line snippets** keep their line breaks only in fields Snips can identify as multi-line, such as Notes, Messages, a `<textarea>` or a chat box.
  - The line breaks are typed as new lines that don't send or submit anything: Option-Return in Mac apps, Shift-Return on the web and in chat apps.
  - Everywhere else, the lines are joined with spaces. That includes single-line form fields, terminals, and apps Snips can't identify (such as Chrome-based browsers between commands).
- **Triggers expand immediately.** If `/ph` is a snippet and `/phd` isn't, typing `/phd` produces your `/ph` text followed by `d`.
- **No expansion into lists or buttons.** Snips won't expand when a list, table or button has focus, such as Mail's message list, where Backspace would delete a message.

## Development

```sh
swift build                        # debug build of everything
swift test                         # unit tests: engine, command parser, store, key handling
.build/debug/SnipsSelfTest         # end-to-end test, see below
./scripts/build-app.sh             # build/Snips.app (universal, signed)
./scripts/install.sh               # build, install to /Applications, open
```

**End-to-end test.** `SnipsSelfTest` runs the real Snips engine and event tap. It opens a test window (a separate app) and types real keystrokes into it through the system event stream. The window has native fields plus WebKit `<input>`, `<textarea>`, `contenteditable` and `maxlength` fields. The test covers:

- expansion and prefixes
- `/add` and `/remove`
- the field read-back: autocorrect-style changes, held keys, ⌘V, a length limit, text before a command
- multi-line handling, emoji, dead-key accents
- the rule against expanding into lists

It uses a temporary snippets file and never touches your clipboard. Before running it:

- Give your terminal Accessibility access.
- Quit Snips.
- Don't type or click while it runs, for about a minute. It stops if its window loses focus.

It waits until the keyboard and mouse have been idle for 3 seconds before starting. `SNIPS_SELFTEST_IDLE=20` makes it wait for a longer quiet spell. `SNIPS_SELFTEST_ONLY=paste` runs only the tests whose names contain "paste".

`.build/debug/SnipsSelfTest --browser "/Applications/Google Chrome.app"` runs the core checks in a real Chromium browser. It uses a separate browser instance with a throwaway profile, so your own windows and data are untouched. Browsers that force their own welcome screen on a new profile (Comet, for example) make this check less reliable.

| Path | What |
| --- | --- |
| `Sources/SnipsCore/` | Pure logic, unit-tested: `ExpansionEngine` (keystrokes → expansions and commands), `CommandResolver` (field text + typing → run, refuse or let Return through), `CommandParser`, `SnippetStore` (the JSON file), `KeyClassifier` |
| `Sources/SnipsApp/` | The app: `AppController` (event tap handling, menu, onboarding), `KeyInjector` (deletes the trigger, types the text), `FocusedField` (Accessibility reads), `LayoutTranslator` (keyboard layouts and dead keys), `HUD`, `SnippetEditor` |
| `Sources/Snips/` | The shipped executable, plus the "move to Applications" prompt |
| `Sources/SnipsSelfTest/`, `Sources/SnipsTestTarget/` | The end-to-end test and its test window (not shipped) |

### How it works

A session event tap sees each key press before the focused app does. The engine keeps the current line in memory. When a key completes a trigger:

1. Snips swallows that key.
2. It posts Backspace events to delete the rest of the trigger.
3. It posts the snippet as Unicode key events.

These events are posted from inside the tap, so they land ahead of anything you type next. The clipboard is never touched. Commands are confirmed against the field's real text before anything is saved or deleted.

## Distributing

`./scripts/package.sh` builds a universal app signed with your Developer ID and the hardened runtime. It notarizes and staples the app, wraps it in a DMG, then notarizes and staples the DMG. One-time setup:

```sh
xcrun notarytool store-credentials snips-notary \
  --apple-id you@example.com --team-id YOURTEAMID --password <app-specific-password>
NOTARY_PROFILE=snips-notary ./scripts/package.sh
```

If someone opens Snips straight from the disk image, it offers to move itself to Applications first. Otherwise the Accessibility permission and Open at Login would point at a copy that disappears. Opening Snips again while it's running shows "Snips is already running" instead of starting a second copy.

Snips can't be sold on the Mac App Store, because sandboxed apps aren't allowed to watch global keystrokes. Every text expander (TextExpander, Espanso, Raycast) ships outside the store for the same reason. Distribute the notarized DMG directly or through a Homebrew cask.

Before publishing:

- Change the bundle identifier `app.snips.Snips` in `Resources/Info.plist` to one you control. Also change the fallback copy in `AppInfo` in `Sources/SnipsApp/AppController.swift`.
- Choose a license.
- Consider an update mechanism, such as Sparkle.
