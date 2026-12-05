import SwiftUI

struct LibraryRefreshNotice: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("重试", action: retry)
                .font(.footnote.weight(.semibold))
                .frame(minHeight: 44)
        }
        .listRowBackground(Color.clear)
    }
}
