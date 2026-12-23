# Tecc

A native Mac app that will carry out typed requests on your Mac through a live AI model.

This is early work. So far it opens a window that shows which macOS access is missing and asks for it. It does not yet carry out requests.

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

## macOS access

Tecc needs these, granted in System Settings under Privacy & Security:

- Accessibility, to read controls and to send clicks and key presses (the app lists the second as "Keyboard and Mouse Control")
- Screen Recording, to see the screen

You may need to quit and reopen Tecc after granting Screen Recording.

## Third-party software

Tecc will bundle [NVIDIA NOCA](https://github.com/NVIDIA/NOCA) (Apache-2.0) to control the Mac.

## License

Tecc is Apache-2.0. See [LICENSE](LICENSE). It uses and patches NVIDIA NOCA, whose license and notices are in [licenses/noca/](licenses/noca/).
