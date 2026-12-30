<h1 align="center">
  <img src="docs/assets/flock-icon.png" width="96" alt=""><br>
  Flock
</h1>

<p align="center">A highly opinionated, keyboard-first, macOS-native home for your coding agents.</p>

Most of my work nowadays involves coding agents, and increasingly often several at once.
Keeping track of and navigating between all those sessions used to be a pain, until I found Herdr.

Herdr is great.
The keyboard shortcuts in particular make for a really fast, keyboard-first workflow.
However, I do find reading text in a terminal for long stretches pretty tiring.
So I tried a bunch of alternatives, but none of them quite checked all the boxes.

Then I realized that software is essentially free these days...

I didn't want to tackle the whole backend stack just yet, so I built a native macOS GUI in Swift (yes, I like native Apple UIs) that hooked into Herdr and read the agents' transcript files.
This worked out quite well because if anything went wrong, I could just switch back to Herdr without losing track of any of my sessions.

After a few weeks, I realized I wasn't using vanilla Herdr at all anymore and just kept patching it to add support for the front-end features I wanted.
So I rebuilt the app from scratch, only using Herdr Core for the terminal backend.

And thus _Flock_ was born.

Codex, Claude Code, and Antigravity all look and feel the same in Flock, which makes switching between them pretty much effortless.


Flock is highly opinionated and designed around exactly how I like to work.
If you don't like it, just have your agents tailor it to your needs.

## Some Features

- Keyboard-first throughout, from launching agents to navigating sessions and queuing up follow-ups
- Direct integrations with Codex, Claude Code, and Antigravity, all with the same interface and common shortcuts
- Native macOS app written in Swift
- Persistent background server that keeps sessions running across app restarts
- Notifications with a preview of the agent's reply. Click a notification to jump straight to the session.

## Installation

Flock requires macOS 26 or later on Apple silicon.

1. Download [Flock.dmg](https://github.com/lkm-schulz/flock/releases/latest/download/Flock.dmg) from GitHub Releases.
2. Open the disk image and drag Flock to Applications.
3. Open Flock from Applications.

Flock releases are ad hoc signed and are not notarized by Apple.
If macOS cannot verify the developer and you trust the download, follow [Apple’s instructions for opening an app from an unknown developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).

## Contributing

Check existing issues and pull requests before reporting a bug or requesting a feature.
Pull requests are welcome.
Please follow the [development guidelines](Development.md).
