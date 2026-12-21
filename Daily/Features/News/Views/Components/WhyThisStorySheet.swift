//
//  WhyThisStorySheet.swift
//  Daily
//
//  Long-press sheet from any story row. Per DESIGN.md: "Per-row reasoning lives
//  in a long-press sheet."
//

import SwiftUI

/// Sheet shown on long-press of any story row. Displays the paraphrased reason
/// (already-sanitized — see ProvenanceLine) and six corrective actions, all
/// six of the taste verbs the backend accepts (`feedback_signals.FEEDBACK_DELTAS`
/// / `reader_feedback.DELTAS`): More like this · Important to me · Less of
/// this · Not relevant · I already knew this · Hide this source.
///
/// S10 batch E: the backend has always accepted all six; only three ever
/// reached a view. Action handlers are caller-owned closures; this view does
/// not wire to the taste model directly.
struct WhyThisStorySheet: View {
    @Environment(\.pixelLength) private var pixelLength

    let reason: String
    var onMoreLikeThis: () -> Void = {}
    var onImportant: () -> Void = {}
    var onLessOfThis: () -> Void = {}
    var onWrongReason: () -> Void = {}
    var onAlreadyKnew: () -> Void = {}
    var onHide: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.lg) {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    Text("Why this story")
                        .font(AppTypography.metaCaps)
                        .tracking(0.8)
                        .textCase(.uppercase)
                        .foregroundStyle(EditionPalette.inkBlue)

                    Text(reason)
                        .font(AppTypography.dek)
                        .italic()
                        .foregroundStyle(EditionPalette.ink60)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 0) {
                    actionRow("More like this") { onMoreLikeThis(); dismiss() }
                    EditionDivider()
                    actionRow("Important to me") { onImportant(); dismiss() }
                    EditionDivider()
                    actionRow("Less of this") { onLessOfThis(); dismiss() }
                    EditionDivider()
                    actionRow("Not relevant") { onWrongReason(); dismiss() }
                    EditionDivider()
                    actionRow("I already knew this") { onAlreadyKnew(); dismiss() }
                    EditionDivider()
                    actionRow("Hide this source") { onHide(); dismiss() }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous)
                        .stroke(EditionPalette.sepia, lineWidth: pixelLength)
                )
            }
            .padding(AppSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(EditionPalette.paper)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func actionRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(AppTypography.bodyReading)
                    .foregroundStyle(EditionPalette.ink)
                Spacer()
            }
            .padding(.horizontal, AppSpacing.md)
            .padding(.vertical, AppSpacing.smLg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#Preview("Cold start") {
    Color.gray.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            WhyThisStorySheet(
                reason: "You told me you wanted more tech and startups in your daily edition."
            )
        }
}

#Preview("Earned") {
    Color.gray.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            WhyThisStorySheet(
                reason: "You've been reading distributed-systems pieces this week and tuned for Erlang on Tuesday."
            )
        }
}

#Preview("Dark") {
    Color.gray.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            WhyThisStorySheet(
                reason: "You told me you wanted more tech and startups in your daily edition."
            )
        }
        .preferredColorScheme(.dark)
}
