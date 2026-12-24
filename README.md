# Tecc

A native Mac app that will carry out typed requests on your Mac through a live AI model.

This is early work. Its window shows which macOS access is missing and stores your Gemini API key in the login keychain. Press Option-Space in any app and type a request.

While a request runs, Tecc sends about one image a second of the display you are working on to Google, and the bar shows "Sharing screen". Passwords, Keychain Access, 1Password, Bitwarden and Tecc itself are left out of the images. Each time the model looks at a window, Tecc also sends the app's name, the window's title and the names of its controls. Moving the mouse, pressing Escape twice, Stop or Close ends the request. While Tecc asks you to press Allow, moving the mouse does not end it, so that you can reach the button.

Tecc needs a Gemini API key of the paid tier. On the free tier, Google uses what is sent to improve its products, and that would include images of your screen. Tecc asks Google not to store the session and cancels it at the end. If the connection drops unexpectedly, Google may keep the session, with images of your screen, for up to about an hour.

## Build

Needs an Apple silicon Mac with macOS 27 and Xcode 27.

```sh
controller/setup.sh
swift test
scripts/build-app.sh
open build/Tecc.app
```

`controller/setup.sh` downloads the part that works the Mac, NVIDIA NOCA and a Python for it, into `controller/`. It is needed once, and again when it changes. The app is signed locally. If your keychain has a code signing certificate named "Tecc Local Signing", the build uses it and macOS should keep the access you gave across rebuilds. Without one it is signed ad hoc, and macOS may ask for access again after each rebuild.

## Approvals

The rules that decide when Tecc must ask you to press Allow recognise English labels only for now.

Return, or a line break in typed text, needs Allow, because it can send a message or run a command. The exceptions are text in Notes, TextEdit and Pages, clearly named search and address fields, and renaming in Finder. Terminals, and code editors with a terminal in them, have none, and pasting there needs Allow too.

## Limits

- Besides Tecc itself, only four apps are left out of the images and of Tecc's reach: Passwords, Keychain Access, 1Password and Bitwarden. Any other password manager is visible to Google like every other app.
- Tecc types nothing while a password field, or another app, protects the keyboard. Some apps do that all the time, such as a terminal with Secure Keyboard Entry turned on. Tecc cannot type until that ends.
- Longer text is typed in pieces. If the focus moves to another ordinary field in the meantime, the rest goes there.
- Mouse and keyboard tools count as you: if one moves the mouse or presses Escape twice, the request ends.

## macOS access

Tecc needs these, granted in System Settings under Privacy & Security:

- Accessibility, to read controls and to send clicks and key presses (the app lists the second as "Keyboard and Mouse Control")
- Screen & System Audio Recording, to see the screen (the app lists it as "Screen Recording")
- Input Monitoring, to notice when you move the mouse or press Escape twice, which stops it

macOS does not ask again after you chose Deny. Turn Tecc on there yourself. You may need to quit and reopen Tecc after that, above all for Screen & System Audio Recording.

## Third-party software

Tecc will bundle [NVIDIA NOCA](https://github.com/NVIDIA/NOCA) (Apache-2.0) to control the Mac.

## License

Tecc is Apache-2.0. See [LICENSE](LICENSE). It uses and patches NVIDIA NOCA, whose license and notices are in [licenses/noca/](licenses/noca/).
