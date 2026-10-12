import AppKit

@main
@MainActor
struct RenderBrand {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain: "Docklark", code: 1, userInfo: [NSLocalizedDescriptionKey: "Usage: render-brand OUTPUT_DIRECTORY"])
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for dark in [false, true] {
            guard let image = BrandArtwork.image(dark: dark), let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                throw NSError(domain: "Docklark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not render brand artwork"])
            }
            try png.write(to: output.appendingPathComponent(dark ? "Docklark-dark.png" : "Docklark-light.png"))
        }
    }
}
