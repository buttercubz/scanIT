import ReconStudioUI
import SwiftUI

@main
enum Main {
    static func main() {
        // Conectada a una IA, la app se arranca como servidor MCP («ReconStudio mcp») y no abre ventanas.
        ReconStudioMain.serveMCPIfAsked()
        ReconStudioApp.main()
    }
}

struct ReconStudioApp: App {
    var body: some Scene { ReconStudioScene() }
}
