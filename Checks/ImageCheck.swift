import AppKit
import Foundation

@main
struct ImageCheck {
    static func main() {
        guard CommandLine.arguments.count == 2, let path = CommandLine.arguments.dropFirst().first else {
            print("Usage: image-check /absolute/path/to/prompt.png")
            exit(2)
        }
        let url = URL(fileURLWithPath: path)
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            print("Cannot read image"); exit(2)
        }
        let regions: [TextRegion]
        do { regions = try Detector.recognize(cgImage) }
        catch {
            print("OCR ENGINE ERROR: \(String(reflecting: error))")
            print("\(error as NSError)")
            exit(3)
        }
        let frame = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        guard let plan = OCRMatcher.plan(regions, rules: ApprovalRules(), frame: frame).plan else {
            print("NO MATCH. Text recognized:")
            for region in regions { print("\(region.confidence): \(region.text)") }
            exit(1)
        }
        print("MATCH: \(plan.description), image pixel position (\(coordinateKey(plan.primary.center.x)), \(coordinateKey(plan.primary.center.y)))")
        print("Offline recognition only. No screenshot capture or mouse action was performed.")
    }
}
