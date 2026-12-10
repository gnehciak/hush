import Cocoa

// MARK: Menu bar

func buildMenu(_ c: Controller) -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [NSMenuItem]) {
        let holder = NSMenuItem()
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        holder.submenu = menu
        main.addItem(holder)
    }
    func item(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command,
              target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }

    submenu("Hush", [
        item("About Hush", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp),
        item("Check for Updates…", #selector(Controller.checkForUpdates(_:)), target: c),
        item("Open at Login", #selector(Controller.toggleLogin(_:)), target: c),
        .separator(),
        item("Hide Hush", #selector(NSApplication.hide(_:)), "h", target: NSApp),
        item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: NSApp),
        item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
        .separator(),
        item("Quit Hush", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
    ])
    submenu("Edit", [
        item("Undo", Selector(("undo:")), "z"),
        item("Redo", Selector(("redo:")), "z", [.command, .shift]),
        .separator(),
        item("Cut", #selector(NSText.cut(_:)), "x"),
        item("Copy", #selector(NSText.copy(_:)), "c"),
        item("Paste", #selector(NSText.paste(_:)), "v"),
        item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]),
        item("Select All", #selector(NSText.selectAll(_:)), "a"),
        .separator(),
        item("Find…", #selector(NSResponder.performTextFinderAction(_:)), "f"),
    ])
    submenu("View", [
        item("Reload", #selector(Controller.reload(_:)), "r", target: c),
        .separator(),
        item("Actual Size", #selector(Controller.actualSize(_:)), "0", target: c),
        item("Zoom In", #selector(Controller.zoomIn(_:)), "=", target: c),
        item("Zoom Out", #selector(Controller.zoomOut(_:)), "-", target: c),
        .separator(),
        item("Show Extras", #selector(Controller.toggleClean(_:)), "e", [.command, .shift], target: c),
        item("Use Less Memory", #selector(Controller.toggleLowMemory(_:)), target: c),
        item("Hibernate When Hidden", #selector(Controller.toggleHibernate(_:)), target: c),
        .separator(),
        item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
    ])
    submenu("Go", [
        item("Back", #selector(Controller.back(_:)), "[", target: c),
        item("Forward", #selector(Controller.forward(_:)), "]", target: c),
        item("Home", #selector(Controller.goHome(_:)), "h", [.command, .shift], target: c),
    ])
    submenu("Window", [
        item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        item("Zoom", #selector(NSWindow.performZoom(_:))),
        item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        .separator(),
        item("Hush", #selector(Controller.showMain(_:)), "1", target: c),
    ])
    if let find = main.items[1].submenu?.items.last {
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
    }
    NSApp.windowsMenu = main.items[4].submenu
    return main
}
