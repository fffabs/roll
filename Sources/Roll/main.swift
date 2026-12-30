import AppKit

let args = CommandLine.arguments
MainActor.assumeIsolated {
    let app = NSApplication.shared
    if let i = args.firstIndex(of: "--soak"), args.count > i + 1 { exit(Snapshot.soak(Int(args[i + 1]) ?? 1) ? 0 : 1) }
    if let i = args.firstIndex(where: { $0 == "--snapshot" || $0 == "--icon" }) {
        do {
            let r = try Renderer()
            if args[i] == "--icon", args.count > i + 1 { Snapshot.icon(args[i + 1], renderer: r) }
            else if args.count > i + 2 { Snapshot.run(args[i + 1], args[i + 2], renderer: r) }
        } catch { print(error); exit(1) }
        exit(0)
    }
    if let i = args.firstIndex(of: "--selftest"), args.count > i + 1 {
        app.setActivationPolicy(.accessory)
        let t = SelfTest(out: args[i + 1], notch: args.contains("--notch"))
        DispatchQueue.main.async { Task { @MainActor in await t.run() } }
        withExtendedLifetime(t) { app.run() }
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
