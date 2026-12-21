# Omarchy Screen Guide

A voice-and-vision desktop helper for Omarchy (Hyprland). It looks at your screen and guides you through any task in any app or website, one step at a time.

## Why

Learning a new app or website often means hunting for the right button. Omarchy Screen Guide sees what you see and points at exactly what to click next.

## Features

- Works with any app or website on your desktop
- Points at the exact button or field to use
- Asks before risky actions such as sending, deleting or paying
- Stops as soon as the task is done

## Usage

Press **Super + H** to open the guide. Describe what you want to do, and it looks at your screen and shows you one step at a time.

## Requirements

- Omarchy (Hyprland) on Linux

## Location

The plugin lives in `~/.config/omarchy/plugins/animesh.assist`.

## License

MIT. See [LICENSE](LICENSE).


## Install

1. Clone the repo into your Omarchy config plugins folder: ~/.config/omarchy/plugins/animesh.assist
2. Restart Omarchy or reload Hyprland.
3. Press Super + H to open the guide.

## Privacy

The guide sends screenshots of your screen to Claude to decide the next step. It only acts on what you ask, and it asks before anything risky such as sending, deleting or paying.

Session logs are kept locally in the plugin folder so you can review past steps.
