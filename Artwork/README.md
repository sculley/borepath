# Borepath artwork

[AppIcon.png](AppIcon.png) is the transparent 1254 × 1254 source. The macOS build script uses `sips` and `iconutil` to create the app icon at standard sizes.

[Pass.svg](Pass.svg) is the editable mountain illustration. It contains both palettes. The [SwiftUI resources](../Sources/Borepath/Art) are 1500 × 336 PNG exports at 3× in light and dark mode. To update them, render the SVG in a browser at its intrinsic 500 × 112 size with a device scale factor of 3 and the matching preferred color scheme.

## Icon prompt

Created with the built-in ImageGen tool.

```text
Use case: logo-brand
Asset type: final macOS app icon for Borepath, a tiny SSH tunnel utility. Square 1024 by 1024, transparent outside the icon.
Create a beautifully crafted, iconic macOS Big Sur style app tile. Straight-on, perfectly centered, upright squircle with a very softly beveled edge and subtle cast shadow, occupying about 82% of the square canvas width with equal transparent padding, the entire shape in frame. Tile background is deep saturated ultramarine to bright periwinkle blue with a gentle top-left highlight. Motif: a bold and very simple ivory white three-dimensional arched railway tunnel portal, seen directly from the front. A single wide vibrant mint-aqua swooping ribbon path emerges from the darker blue opening, sweeping gracefully toward the lower left, like a track of light traveling through the tunnel. The foot of the ribbon stays within the tile. Negative space, friendly geometric shapes, very crisp silhouette, tactile satin materials, elegant soft studio shadows and highlights. Aim for the polish and immediate legibility of a premium independent Mac utility even at 32 pixels. Two or three big shapes only. No text or letters, no rim around the tile, no symbols or arrows or tiny details, no trains, no landscape, no surrounding composition or wallpaper.
```
