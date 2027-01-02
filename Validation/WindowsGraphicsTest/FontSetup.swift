import Foundation

@main
struct FontSetup {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 5 else { throw CocoaError(.fileReadInvalidFileName) }
        let prefix = URL(fileURLWithPath: args[1], isDirectory: true)
        let wine = URL(fileURLWithPath: args[2])
        let fonts = WineFontPack(directory: URL(fileURLWithPath: args[3], isDirectory: true))
        if args[4] == "stage" {
            try fonts.stageFonts(in: prefix)
        } else {
            _ = try fonts.install(in: prefix) { arguments in
                let job = Process()
                job.executableURL = wine
                job.arguments = arguments
                try job.run()
                job.waitUntilExit()
                return job.terminationStatus
            }
        }
    }
}
