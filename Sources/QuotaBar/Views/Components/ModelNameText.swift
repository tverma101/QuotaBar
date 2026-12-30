import SwiftUI

struct ModelNameText: View {
    let name: ModelDisplayName

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name.title)
                .lineLimit(2)
            if let qualifier = name.qualifier {
                Text(qualifier)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}
