import Foundation
import SwiftUI

@main
enum Main {
    static func main() {
        // Parancssori tesztkapuk (--list, --probe, --selftest, …); különben a felület indul.
        if CLI.handle(CommandLine.arguments) { return }
        DiskToolsApp.main()
    }
}
