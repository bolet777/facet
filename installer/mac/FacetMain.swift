import AppKit

@main
struct FacetMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = FacetAppDelegate()
        app.delegate = delegate
        app.run()
    }
}