# Krillion Hunter

A macOS menu-bar app that reads a [Krillion](https://krillion.io) prompt off your screen and floats answers at the top of the screen. Press a number key to type an answer into the game.

- **⌥⌘K**: Krillion mode (daily dive). Ranks answers by how likely each one is to be the Krillion. It's calibrated on real past Krillions (Dives #135–#145, built into the prompt): rarer wins, then fun and validity. In small closed sets (countries, currencies), the rarest member wins.
- **⌥⌘P**: Puffer Party mode. Watches the prompt panel, gets safe answers as soon as a prompt appears, and hides answers already said on screen.
- **⇧⌥⌘K / ⇧⌥⌘P**: draw the prompt box for each mode.
- **1–9, 0**: type that answer (only while the bar is showing). **Esc** hides the bar or stops Party mode.
- **Tab / ⇧Tab** (daily, while the bar is showing): next or previous 10 answers.
- **⌘R** (daily, while the bar is showing): ask for more answers that aren't in the list yet. New ones get a pink dot.
- **Record a Krillion…** (menu): after a dive, enter the real Krillion. It's saved to `~/Library/Application Support/KrillionHunter/history.txt` and used as an example in later hunts and in the backtest.

Daily mode asks five things in parallel: likely Krillions, "wait, that counts?" twists (Queen Victoria as a Disney villain, Bazooka as a wind instrument), deep cuts, known answers, and the obvious ones. The ranker scores a sweet spot of rarity rather than "rarest wins", because past Krillions range from near-unknown pages to Queen Victoria. Pick **Best (Opus)** in the gear menu to run the two most important requests on Opus.

Speed: each mode sends several small requests to Claude in parallel, one per rarity band, and each writes short `answer|…` lines instead of JSON. Daily mode looks up Wikipedia page views while answers are still streaming in.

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

### Backtest

`tools/backtest.sh` replays the past prompts (each with its own Krillion hidden from the examples) and reports how often the real Krillion lands in the list and in the top 10:

```sh
tools/backtest.sh gen results.jsonl          # ~385 Claude Code requests for 77 prompts
tools/backtest.sh score results.jsonl --legacy --tune
```

`score` is free to rerun: it re-ranks the saved answers, so ranker changes can be tested without asking Claude again.

Debug log: `~/Library/Logs/KrillionHunter.log`
