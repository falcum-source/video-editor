import SwiftUI

/// The selected tab opens onto its panel. Keep the full header as a touch target
/// even though the visible tab starts below the top of the strip.
struct WorkspaceStrip: View {
    static let surface = Color(red: 0.086, green: 0.102, blue: 0.141)
    static let edge = Color(red: 0.176, green: 0.200, blue: 0.259)

    var body: some View {
        Color(red: 0.114, green: 0.133, blue: 0.180)
            .overlay(alignment: .bottom) { Rectangle().fill(Self.edge).frame(height: 1) }
            .allowsHitTesting(false)
    }
}

struct WorkspaceTab: View {
    let title: String
    let selected: Bool
    var compactSymbol: String?

    var body: some View {
        Group {
            if let compactSymbol {
                Image(systemName: compactSymbol).font(.system(size: 16, weight: .medium))
            } else {
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        // A fixed weight and identical insets keep adjacent drag targets still.
        .font(.caption.weight(.medium))
        .foregroundStyle(selected ? Color.white : Color(red: 0.79, green: 0.82, blue: 0.88))
        .padding(.horizontal, 9)
        .padding(.top, 6)
        .frame(minWidth: 44, minHeight: 44)
        .background {
            if selected {
                WorkspaceStrip.edge
                    .overlay { WorkspaceStrip.surface.padding([.top, .horizontal], 1) }
                    .padding(.top, 7)
                    .padding(.horizontal, 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}
