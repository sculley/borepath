import SwiftUI

struct PassHeader: View {
    let active: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Borepath")
                .font(.system(size: 25, weight: .bold, design: .rounded))
            HStack(spacing: 6) {
                Circle().fill(active == 0 ? Color.secondary : .green)
                    .frame(width: 7, height: 7)
                Text(active == 0 ? "No active tunnels" : active == 1 ? "1 tunnel active" : "\(active) tunnels active")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.7))
            }
        }
        .padding(.top, 22)
        .padding(.leading, 21)
        .frame(maxWidth: .infinity, minHeight: 112, maxHeight: 112, alignment: .leading)
        .background {
            Image(nsImage: scheme == .dark ? Self.night : Self.day)
                .resizable()
                .scaledToFill()
                .allowsHitTesting(false)
        }
        .clipped()
    }

    private static let day = artwork("Pass-light")
    private static let night = artwork("Pass-dark")

    private static func artwork(_ name: String) -> NSImage {
        // The signed app stores these directly in Resources. SwiftPM uses a resource bundle.
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return NSImage() }
        return image
    }
}
