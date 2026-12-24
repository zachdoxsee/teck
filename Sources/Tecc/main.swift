import AppKit
import TeccCore

/// The menus whose shortcuts have to work: quitting, and pasting the key.
@MainActor
func makeMainMenu() -> NSMenu {
    let app = NSMenu()
    app.addItem(withTitle: "Quit Tecc", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let menu = NSMenu()
    for submenu in [app, edit] {
        let item = NSMenuItem()
        item.submenu = submenu
        menu.addItem(item)
    }
    return menu
}

if let name = ComputerModelChoice.named(in: CommandLine.arguments), ComputerModelChoice(rawValue: name) == nil {
    let names = ComputerModelChoice.allCases.map(\.rawValue).joined(separator: ", ")
    FileHandle.standardError.write(Data("Tecc knows these models: \(names)\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let delegate: any NSApplicationDelegate = if CommandLine.arguments.contains("--self-test") {
    SelfTest()
} else if CommandLine.arguments.contains("--measure") {
    Measure()
} else {
    AppDelegate()
}
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = makeMainMenu()
app.run()
