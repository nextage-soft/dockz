import SwiftUI

/// Drawn over a Docker page whose engine cannot be used (see EngineCover).
struct EngineCoverView: View {
    let cover: EngineCover
    let start: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if cover.busy {
                ProgressView().controlSize(.large)
            } else {
                Image(systemName: cover.action == .startVM ? "power" : "bolt.horizontal.circle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.tertiary)
            }
            Text(cover.title).font(.title3.weight(.medium))
            if !cover.hint.isEmpty {
                Text(cover.hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            switch cover.action {
            case .startVM:
                Button("Start VM", action: start).buttonStyle(.borderedProminent).padding(.top, 4)
            case .retry:
                Button("Try Again", action: retry).padding(.top, 4)
            case nil:
                EmptyView()
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}
