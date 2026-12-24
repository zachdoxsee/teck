# Tecc

A native Mac app that will carry out typed requests on your Mac through a live AI model.

This is early work. Its window shows which macOS access is missing and stores your Gemini API key in the login keychain. Press Option-Space in any app and type a request.

While a request runs, Tecc sends about one image a second of the display you are working on to Google, and the bar shows "Sharing screen". Passwords, Keychain Access, 1Password, Bitwarden and Tecc itself are left out of the images. Moving the mouse, pressing Escape twice, Stop or Close ends the request.

## Build

Needs an Apple silicon Mac with macOS 27 and Xcode 27.

```sh
swift test
scripts/build-app.sh
open build/Tecc.app
```

The app is signed locally (ad hoc), so macOS may ask for access again after a rebuild.

## Approvals

The rules that decide when Tecc must ask you to press Allow recognise English labels only for now.

Return, or a line break in typed text, needs Allow, because it can send a message or run a command. The exceptions are text in Notes, TextEdit and Pages, clearly named search and address fields, and renaming in Finder. Terminals, and code editors with a terminal in them, have none, and pasting there needs Allow too.

## macOS access

Tecc needs these, granted in System Settings under Privacy & Security:

- Accessibility, to read controls and to send clicks and key presses (the app lists the second as "Keyboard and Mouse Control")
- Screen Recording, to see the screen
- Input Monitoring, to notice when you move the mouse or press Escape twice, which stops it

You may need to quit and reopen Tecc after granting Screen Recording.

## Third-party software

Tecc will bundle [NVIDIA NOCA](https://github.com/NVIDIA/NOCA) (Apache-2.0) to control the Mac.

## License

Tecc is Apache-2.0. See [LICENSE](LICENSE). It uses and patches NVIDIA NOCA, whose license and notices are in [licenses/noca/](licenses/noca/).
