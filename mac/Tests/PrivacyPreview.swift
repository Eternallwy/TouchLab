import Foundation
import ImageIO

// Render a synthetic page without creating windows or requesting screen access.
@main struct PrivacyPreview {
    static func main() throws {
        guard CommandLine.arguments.count == 4,
              let width = Int(CommandLine.arguments[1]), let height = Int(CommandLine.arguments[2]),
              let page = PrivacyPage.image(width: width, height: height),
              let output = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[3]) as CFURL,
                                                            "public.png" as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(output, page, nil)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    }
}
