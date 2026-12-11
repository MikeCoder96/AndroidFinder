//
//  Main.swift — entry point.
//
//  No arguments (Finder, `open AndroidFinder.app`, a login item) or only GUI flags: the menu-bar
//  app. Anything else: one engine run from the command line (tests, diagnostics), see
//  parseHostOptions in StreamHost.swift.
//

import Foundation

@main
struct Main {
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        // A peer closing a socket must surface as EPIPE, never kill the menu-bar app.
        signal(SIGPIPE, SIG_IGN)

        let args = Array(CommandLine.arguments.dropFirst())

        //   --gui          force the menu-bar app
        //   --show-window  also open the Settings window (screenshots/testing; not shown at login)
        let guiFlags: Set<String> = ["--gui", "--show-window"]
        if args.allSatisfy({ guiFlags.contains($0) }) {
            MainActor.assumeIsolated {
                runGUIApplication(showWindow: args.contains("--show-window"))   // never returns
            }
            return
        }

        if args.contains("--help") || args.contains("-h") {
            print("""
            AndroidFinder — use Android tablets as extended displays for this Mac.

              AndroidFinder                          menu-bar app (what Finder and login start)
              AndroidFinder --cli [options]          every USB tablet (adb), one session each
              AndroidFinder <host[:port]>... [opts]  these tablets (Wi-Fi addresses)

              --usb --wifi (also discover over USB / Wi-Fi)   --service (keep waiting/reconnecting)
              --seconds N   --codec av1|hevc|h264 (override the tablet's choice)
              --benchmark (synthetic motion)   --window N   --preset N   --crf N   --tablet-port N
              --no-inject   --no-battery-saver   --assume-battery (test the on-battery behaviour)
            """)
            exit(0)
        }

        guard let o = parseHostOptions(args) else { exit(2) }
        let engine = DeviceManager(opts: o)
        signalStopHook = { engine.requestStop() }
        installSignalCleanup()
        exit(engine.run())
    }
}
