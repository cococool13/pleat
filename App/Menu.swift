import AppKit

@MainActor
enum Menu {
    static func make() -> NSMenu {
        let bar = NSMenu()
        add(to: bar, "Pleat", [
            item("About Pleat", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(AppDelegate.showUpdates(_:))),
            .separator(),
            item("Hide Pleat", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Pleat", #selector(NSApplication.terminate(_:)), "q"),
        ])
        add(to: bar, "File", [
            item("Open…", #selector(AppDelegate.openDocument(_:)), "o"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        add(to: bar, "Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        return bar
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        NSMenuItem(title: title, action: action, keyEquivalent: key)
    }

    private static func add(to bar: NSMenu, _ title: String, _ items: [NSMenuItem]) {
        let menu = NSMenu(title: title)
        menu.items = items
        let holder = NSMenuItem()
        holder.submenu = menu
        bar.addItem(holder)
    }
}
