// Draws the app icon: a sheet of paper folded into pleats.
// Usage: swift scripts/make-icon.swift   (from the repo root)
import AppKit

let set = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

func gray(_ white: CGFloat) -> CGColor { CGColor(gray: white, alpha: 1) }
let lit = CGColor(srgbRed: 1.0, green: 0.50, blue: 0.33, alpha: 1)
let shaded = CGColor(srgbRed: 0.80, green: 0.30, blue: 0.17, alpha: 1)

func draw(_ g: CGContext) {
    // macOS icon grid: an 824 pt rounded square centred on a 1024 canvas.
    let plate = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
    g.saveGState()
    g.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.3))
    g.addPath(plate)
    g.setFillColor(gray(0.16))
    g.fillPath()
    g.restoreGState()

    // Four panels, alternately facing the light. The zigzag edges are the folds.
    let left: CGFloat = 252, width: CGFloat = 130, bottom: CGFloat = 318, height: CGFloat = 460, fold: CGFloat = 72
    for index in 0 ..< 4 {
        let x = left + CGFloat(index) * width
        let near: CGFloat = index.isMultiple(of: 2) ? 0 : -fold, far: CGFloat = index.isMultiple(of: 2) ? -fold : 0
        g.move(to: CGPoint(x: x, y: bottom + near))
        g.addLine(to: CGPoint(x: x + width + 0.5, y: bottom + far))
        g.addLine(to: CGPoint(x: x + width + 0.5, y: bottom + height + far))
        g.addLine(to: CGPoint(x: x, y: bottom + height + near))
        g.closePath()
        g.setFillColor(index.isMultiple(of: 2) ? lit : shaded)
        g.fillPath()
    }
}

var images: [[String: String]] = []
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let pixels = points * scale
    let g = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    g.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw(g)
    let name = "icon_\(points)@\(scale)x.png"
    let png = NSBitmapImageRep(cgImage: g.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: set.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys]).write(to: set.appendingPathComponent("Contents.json"))
