import Foundation

@main
struct WindowSmoke {
    static func main() {
        func pick(_ titles: [String], _ cwd: String) -> Int? {
            Switcher.vscodeWindow(titles: titles, cwd: cwd, home: "/Users/me")
        }
        let d = " \u{2014} "
        precondition(pick(["main.py\(d)api", "README.md\(d)web"], "/Users/me/src/web") == 1)
        precondition(pick(["web"], "/Users/me/src/web") == 0)                          // no editor open
        precondition(pick(["a.ts\(d)mono", "api"], "/Users/me/mono/packages/ui") == 0)   // session in a subfolder
        precondition(pick(["a.ts\(d)web (Workspace)"], "/Users/me/web") == 0)
        precondition(pick(["a.ts\(d)web", "b.ts\(d)web"], "/Users/me/web") == nil)      // cannot tell
        precondition(pick(["a.ts\(d)web [SSH: lab]"], "/Users/me/web") == nil)
        precondition(pick(["a.ts\(d)website"], "/Users/me/web") == nil)
        precondition(pick(["a.ts\(d)me"], "/Users/me/web") == nil)                     // stops below home
        precondition(pick([], "/Users/me/web") == nil)
    }
}
