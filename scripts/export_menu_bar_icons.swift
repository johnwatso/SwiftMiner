import CoreImage
import Foundation

// Render the Icon Composer layers as monochrome masks at 8x before downsampling.
// Both layers share a canvas. Centre the artwork in an 18 pt menu bar image.
let context = CIContext()
let bounds = CGRect(x: 0, y: 0, width: 144, height: 144)
let catalog = URL(fileURLWithPath: "Sources/SwiftMiner/Resources/MenuBar.xcassets")

func layer(_ name: String) -> CIImage {
    let url = URL(fileURLWithPath: "SwiftMiner.icon/Assets/\(name).png")
    let source = CIImage(contentsOf: url)!
    let mask = source.transformed(by: CGAffineTransform(
        scaleX: 160 / source.extent.width, y: 160 / source.extent.height
    ), highQualityDownsample: true).transformed(by: CGAffineTransform(translationX: -6, y: -4))
    return CIImage(color: .black).cropped(to: bounds)
        .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: mask])
}

func subtract(_ cutout: CIImage, from image: CIImage) -> CIImage {
    image.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: cutout])
}

let pickaxe = layer("pickaxe")
// Shift the gem slightly right to keep its far edge visible at 1x.
let gem = layer("gem").transformed(by: CGAffineTransform(translationX: 3, y: 0))
// Leave a clear gap along the handle so it stays distinct from the gem.
let gap = pickaxe.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 8])
let interior = gem.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 12])
for (name, stone) in [("MenuBarIdle", subtract(interior, from: gem)), ("MenuBarActive", gem)] {
    let icon = pickaxe.composited(over: subtract(gap, from: stone)).cropped(to: bounds)
    for scale in [1, 2] {
        let size = CGFloat(scale) / 8
        let image = icon.transformed(by: CGAffineTransform(scaleX: size, y: size), highQualityDownsample: true)
        let suffix = scale == 1 ? "" : "@2x"
        try context.writePNGRepresentation(of: image, to: catalog.appendingPathComponent(
            "\(name).imageset/\(name)\(suffix).png"
        ), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}
