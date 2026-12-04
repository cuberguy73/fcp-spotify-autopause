# fcp-spotify-autopause

Listen to music while you edit. This [Hammerspoon](https://www.hammerspoon.org) script pauses Spotify when your Final Cut Pro timeline starts playing, then resumes it when you stop.

- **Instant with the keyboard.** Space, J, K and L act the moment you press them. Typing a space in a text box doesn't count.
- **Also catches clicks.** Pressing the viewer's play button, or reaching the end of the timeline, is detected by watching the viewer timecode.
- **Leaves your choices alone.** Spotify only resumes if the script paused it. If you paused Spotify yourself, it stays paused.
- **Ignores skimming and frame-stepping.** Moving the mouse over the timeline doesn't count as playback, and neither does stepping with the arrow keys (or any key other than Space/J/L), even when held down.
- **Space/J/L only, if you like.** Turn on **Only pause for Space / J / L** in the ♫ menu to ignore everything else, including clicking the play button.
- **Ignores typing.** Spaces typed into a title or text field don't trigger it.
- **Smooth with rapid tapping.** Pausing is instant, but resuming waits for a short hold. Tapping Space several times in a row sends Spotify one pause and one resume instead of flipping it on and off. You can set the hold from the ♫ menu under **Resume Spotify after…**: instantly, 0.5 (default), 1 or 2 seconds.
- **Menu bar toggle.** A ♫ icon turns it on and off, and shows ♫ ⏸ while it's holding Spotify paused.

## Requirements

- macOS
- [Hammerspoon](https://www.hammerspoon.org)
- The Spotify desktop app (the web player isn't supported)
- Final Cut Pro (perpetual, trial and Creator Studio versions are all detected)

## Install

1. Install Hammerspoon, either from the website or with `brew install --cask hammerspoon`.
2. Copy `fcp_spotify.lua` into `~/.hammerspoon/`.
3. Add this line to `~/.hammerspoon/init.lua`, creating the file if needed:

   ```lua
   require("fcp_spotify")
   ```

4. Choose **Reload Config** from the Hammerspoon menu.
5. When macOS asks, allow **Accessibility** access for Hammerspoon. The first time the script pauses Spotify, also allow Hammerspoon to **control Spotify**.

The script turns on Hammerspoon's "launch at login" setting so it's always running.

## Check it's working

Open a project in Final Cut Pro, then choose **Show detected timecode fields** from the ♫ menu. You should see your viewer's timecode. If it says "None found", open the **Hammerspoon Console** from the same menu and file an issue with what it shows.

## How it works

Final Cut Pro has no public "is playing" API, so the script combines two signals:

1. **Keys.** Pressed on their own, Space, J and L pause Spotify immediately. If the timeline doesn't start within 0.8 seconds (for example, because no project is open), Spotify comes straight back. If you pressed another key in the last 0.8 seconds, or the cursor is in a text box, it may be typing, so the script waits for the timecode to start moving instead. Typing never moves it. Space or K stops playback straight away.
2. **The viewer timecode.** If the timecode keeps moving while the mouse is still, that counts as playback. If it stops moving for 0.4 seconds, playback has ended. The script reads it through macOS Accessibility, the same system screen readers use. It reads only the timecode's text. It never captures the screen and doesn't need Screen Recording permission.

### Keeping it light

- **Event mode.** If Final Cut sends a notification whenever the timecode changes, the script listens for those instead of checking repeatedly. It double-checks only once a second.
- **Poll mode.** If those notifications never arrive, or one gets missed, the script falls back to reading the timecode itself. It reads every 50 ms while Final Cut is in front and every 250 ms while it's in the background.
- **Picking a mode.** The script starts in poll mode and switches to event mode once it has confirmed that the notifications are reliable. The ♫ menu shows which mode is active.
- **Final Cut closed.** Nothing runs while Final Cut Pro is closed.

Spotify is controlled with a single AppleScript call per action. The script never launches Spotify if it isn't already open.

## Tuning

Timings are in the `CONFIG` table at the top of `fcp_spotify.lua`. You can turn on **Debug logging** in the ♫ menu to see what the script detects in the Hammerspoon Console.

## Known limits

- It uses Final Cut's default Space/J/K/L shortcuts. If you've remapped playback, update the key codes in the script.
- Full-screen playback may not be detected, because the viewer timecode isn't on screen.
- If you click play and keep moving the mouse, the pause waits until the mouse is still.

## Acknowledgements

The timecode-watching approach is inspired by [CommandPost](https://github.com/CommandPost/CommandPost).

## License

[MIT](LICENSE)
