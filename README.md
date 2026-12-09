# Krillion Hunter

A macOS menu-bar app that reads a [Krillion](https://krillion.io) prompt off your screen and floats answers at the top of the screen. Press a number key to type an answer into the game.

- **⌥⌘K**: Krillion mode (daily dive). Ranks answers by how likely each one is to be the Krillion: rare but gettable, fun, and not "too clever".
- **⌥⌘P**: Puffer Party mode. Watches the prompt panel, gets safe answers as soon as a prompt appears, and hides answers already said on screen.
- **⇧⌥⌘K / ⇧⌥⌘P**: draw the prompt box for each mode.
- **1–9, 0**: type that answer (only while the bar is showing). **Esc** hides the bar or stops Party mode.

Answers come from [Claude Code](https://claude.com/claude-code), run in the background on your Claude subscription. You don't need an API key.

## Build

```sh
./build.sh            # builds KrillionHunter.app
open KrillionHunter.app
```

You need Xcode Command Line Tools and Claude Code installed and logged in. The first time, macOS asks for **Screen Recording** permission (to read the prompt) and **Accessibility** permission (to type answers).

`build.sh` signs the app with a local certificate named "Krillion Hunter Local Signing" if one is in your keychain, so macOS keeps the permissions across rebuilds. Without that certificate it signs ad-hoc, and you'll need to grant the permissions again after each rebuild.

## Testing

`test/MockGame.swift` is a stand-in for the Puffer Party screen, for testing without joining a real game:

```sh
./test/build-mock.sh && open test/MockGame.app
```

Debug log: `~/Library/Logs/KrillionHunter.log`
