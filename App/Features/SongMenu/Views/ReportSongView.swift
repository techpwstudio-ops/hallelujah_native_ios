import SwiftUI

/// `showReportSheet` (`lib/sheets/song/report_song_sheet.dart`): "Enter
/// Reason" heading, a 6-8 line free-text box (`ColorTheme.dark` fill, radius 8,
/// hint `#808080`), then a filled white "Report" button and an outlined
/// "Cancel" button, 16pt apart. A refused report (an empty or blank box, or the
/// server's own rejection such as a reason under 3 characters) stays in the
/// sheet as an inline error under the box, not a toast: the full player's
/// toast layer sits beneath this sheet, so a toast there is never seen.
struct ReportSongView: View {
    let viewModel: SongMenuViewModel
    let onOutcome: (SongMenuOutcome) -> Void

    @State private var reason = ""
    @State private var errorMessage: String?
    @Environment(\.appTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Enter Reason")
                .typography(TypographyToken(size: 16, weight: .medium, lineHeightMultiple: 1.4))
                .foregroundStyle(theme.color(.textPrimary))
            Spacer().frame(height: 8)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $reason)
                    .scrollContentBackground(.hidden)
                    .typography(Typography.bodyMedium)
                    .foregroundStyle(theme.color(.textPrimary))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 0)
                if reason.isEmpty {
                    Text("Enter Reason")
                        .typography(Typography.bodySmall)
                        .foregroundStyle(Color(red: 0.5, green: 0.5, blue: 0.5))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 140)
            .background(theme.color(.surfaceInput), in: RoundedRectangle(cornerRadius: Dimens.cornerRadius))
            if let errorMessage {
                Text(errorMessage)
                    .typography(Typography.labelSmall)
                    .foregroundStyle(theme.color(.statusError))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
            Spacer().frame(height: 24)
            AppButton(label: "Report", action: send, isLoading: viewModel.isBusy)
            Spacer().frame(height: 16)
            AppButton.secondary("Cancel", enabled: !viewModel.isBusy) { onOutcome(.dismiss) }
            Spacer().frame(height: 24)
        }
        .padding(.horizontal, Dimens.paddingLarge)
        .padding(.vertical, Spacing.md)
        // The error describes the text it was raised for; clear it once the user edits.
        .onChange(of: reason) { _, _ in errorMessage = nil }
    }

    private func send() {
        Task {
            switch await viewModel.report(reason: reason) {
            case .notice(let message):
                errorMessage = message
            case let outcome:
                onOutcome(outcome)
            }
        }
    }
}
