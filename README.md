# Tecc

A native Mac app that carries out what you type or say, by working your Mac through an AI model.

This is early work. Its window shows which macOS access is missing, lets you choose the AI model, and stores your API key in the login keychain. Press Option-Space in any app and type a request, or hold it and say it. The microphone button in the bar keeps the microphone on: then you just talk, and Tecc begins when you pause. Everything it hears counts as a request, also from other people or a film. It does not listen while it works or speaks, nor while the Mac is locked or asleep, and a small microphone next to the camera shows that it is on.

Tecc works with Claude, which is the default, and with Gemini. Each needs an API key of its own, and an account with credit.

While a request runs, Tecc sends an image of the display you are working on to the AI service after each group of steps, and the bar shows that the screen is shared. Passwords, Keychain Access, 1Password, Bitwarden and Tecc itself are left out of the images. When you move the mouse, Tecc gives way and goes on afterwards. If you click, scroll or type, it waits for you to press Continue. Escape, Stop or Close ends the request.

What happens to what is sent depends on the service:

- Anthropic can keep it for up to 30 days when you use Claude Opus 5.6.
- Google uses it to improve its products on the free tier, and that would include images of your screen, so the Gemini key has to be of the paid tier. Tecc asks Google not to store the requests.

## Build

Needs an Apple silicon Mac with macOS 27 and Xcode 27.

```sh
controller/setup.sh
swift test
scripts/build-app.sh
open build/Tecc.app
```

`controller/setup.sh` downloads the part that works the Mac, NVIDIA NOCA and a Python for it, into `controller/`. It is needed once, and again when it changes. The app is signed locally. With an "Apple Development" certificate, which Xcode makes for any Apple account, macOS should keep the access you gave across rebuilds, and not ask about the saved key again. A certificate of your own named "Tecc Local Signing" also keeps the access, but macOS asks about the key after each rebuild. Without either it is signed ad hoc, and macOS may ask for access again after each rebuild.

## Approvals

The rules that decide when Tecc must ask you to press Allow recognise English labels only for now.

Return, or a line break in typed text, needs Allow, because it can send a message or run a command. The exceptions are text in Notes, TextEdit and Pages, clearly named search and address fields, and renaming in Finder. Terminals, and code editors with a terminal in them, have none, and pasting there needs Allow too.

## Limits

- Besides Tecc itself, only four apps are left out of the images and of Tecc's reach: Passwords, Keychain Access, 1Password and Bitwarden. Any other password manager is visible to the AI service like every other app.
- Tecc types nothing while a password field, or another app, protects the keyboard. Some apps do that all the time, such as a terminal with Secure Keyboard Entry turned on. Tecc cannot type until that ends.
- Longer text is typed in pieces. If the focus moves to another ordinary field in the meantime, the rest goes there.
- Mouse and keyboard tools count as you: if one moves the mouse, Tecc gives way, and if one presses Escape, the request ends.

## macOS access

Tecc needs these, granted in System Settings under Privacy & Security:

- Device Control and Data Access, called Accessibility in the past, to read controls and to send clicks and key presses (the app lists the second as "Keyboard and Mouse Control")
- Screen & System Audio Recording, to see the screen (the app lists it as "Screen Recording")
- Input Monitoring, to notice when you move the mouse or press Escape twice, which stops it

macOS does not ask again after you chose Deny. Turn Tecc on there yourself. You may need to quit and reopen Tecc after that, above all for Screen & System Audio Recording.

## Third-party software

The build bundles [NVIDIA NOCA](https://github.com/NVIDIA/NOCA) (Apache-2.0) to control the Mac.

## License

Tecc is Apache-2.0. See [LICENSE](LICENSE). It uses and patches NVIDIA NOCA, whose license and notices are in [licenses/noca/](licenses/noca/).
