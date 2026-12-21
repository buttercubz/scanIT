import ReconStudioUI
import SwiftUI

@main
enum Main {
    static func main() {
        // Connected to an AI, the app is launched as an MCP server ("ReconStudio mcp") and opens no windows.
        ReconStudioMain.serveMCPIfAsked()
        ReconStudioApp.main()
    }
}

struct ReconStudioApp: App {
    var body: some Scene { ReconStudioScene() }
}
