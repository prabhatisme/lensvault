import Foundation
import LensVaultCore

@main
struct LensVaultMCPMain {
    static func main() {
        let dbPath = ProcessInfo.processInfo.environment["LENSVAULT_DB_PATH"]
            ?? DatabaseStore.defaultDatabaseURL.path

        do {
            let store = try DatabaseStore(path: dbPath)
            let router = MCPToolRouter(store: store)

            while let line = readLine(strippingNewline: true) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                let response = router.handleJSONLine(trimmed)
                print(response)
                fflush(stdout)
            }
        } catch {
            fputs("LensVaultMCP error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
