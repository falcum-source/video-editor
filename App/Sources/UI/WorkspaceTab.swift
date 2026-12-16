import SwiftUI

/// The dots belong to the tab they move. The whole face is a drag target.
struct WorkspaceTab: View {
    let title: String
    let selected: Bool
    var movable = true
    var compactSymbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if movable {
                WorkspaceGrip()
                    .foregroundStyle(selected ? Studio.sky : Studio.muted)
                    .accessibilityHidden(true)
            }
            if let compactSymbol {
                Image(systemName: compactSymbol).font(.system(size: 16, weight: .semibold))
            } else {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        // Selection changes colour only. A heavier label would shift its neighbours.
        .font(.caption.weight(.semibold))
        .foregroundStyle(selected ? Color.white : Studio.muted)
        .padding(.horizontal, compactSymbol == nil ? 8 : 4)
        .frame(minWidth: 44, minHeight: 44)
        .background {
            let shape = UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8)
            shape.fill((selected ? Studio.header : Studio.card).gradient)
                .overlay { shape.strokeBorder(selected ? Studio.sky.opacity(0.38) : Studio.line) }
                .padding(.top, 4)
                .padding(.horizontal, 1)
        }
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(Studio.sky).frame(height: 2).padding(.horizontal, 1) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

struct WorkspaceGrip: View {
    var body: some View {
        VStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2) {
                    Circle().frame(width: 3, height: 3)
                    Circle().frame(width: 3, height: 3)
                }
            }
        }
    }
}
