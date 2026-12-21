//
//  ProfileView.swift
//  Daily
//
//  Created by Muhammadjon on 3/11/25.
//

import ComposableArchitecture
import SwiftUI

struct ProfileView: View {
    var preferencesClient: PreferencesClient?
    @ObservedObject private var auth = AuthService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editor: Editor?
    @AppStorage("articleFontSize") private var fontSizeIndex = 2

    private struct Editor: Identifiable {
        let id: UUID
        let store: StoreOf<PreferencesFeature>
    }
    @State private var showSignOutConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var deleteErrorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: AppSpacing.xl) {
                    profileHeader

                    // Settings rows
                    VStack(spacing: 0) {
                        settingsRow(
                            icon: "person.text.rectangle",
                            title: "Personalization",
                            subtitle: "Fine-tune your briefing preferences"
                        ) {
                            HapticService.impact(.light)
                            let client = preferencesClient ?? PreferencesClient.live(auth: auth)
                            let presentation = $editor
                            let id = UUID()
                            editor = Editor(id: id, store: Store(initialState: PreferencesFeature.State()) {
                                PreferencesFeature()
                            } withDependencies: {
                                $0.preferencesClient = client
                                $0.dismiss = DismissEffect {
                                    if presentation.wrappedValue?.id == id { presentation.wrappedValue = nil }
                                }
                            })
                        }
                        .accessibilityIdentifier("profile.preferences")

                        HairlineDivider()
                            .padding(.leading, 56)

                        Picker(selection: $fontSizeIndex) {
                            ForEach(ArticleTextSize.labels.indices, id: \.self) { index in
                                Text(ArticleTextSize.labels[index]).tag(index)
                            }
                        } label: {
                            Label("Article text size", systemImage: "textformat.size")
                        }
                        .padding(AppSpacing.md)
                    }
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous))

                    // Sign out
                    Button {
                        HapticService.impact(.medium)
                        showSignOutConfirmation = true
                    } label: {
                        HStack {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(AppTypography.iconButton)
                            Text("Sign Out")
                                .font(AppTypography.body)
                        }
                        .foregroundColor(BrandColors.error)
                        .frame(maxWidth: .infinity)
                        .padding(AppSpacing.md)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous))
                    }

                    deleteAccountButton

                    // Version
                    Text("Daily v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                        .font(AppTypography.caption2)
                        .foregroundColor(BrandColors.textQuaternary)
                        .padding(.top, AppSpacing.md)
                }
                .padding(.horizontal, AppSpacing.lg)
                .padding(.vertical, AppSpacing.xl)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .font(AppTypography.body)
                }
            }
            .sheet(item: $editor) { editor in
                PreferencesView(store: editor.store)
            }
            .alert("Sign Out", isPresented: $showSignOutConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Sign Out", role: .destructive) {
                    auth.signOut()
                    dismiss()
                }
            } message: {
                Text("Are you sure you want to sign out?")
            }
            .alert("Delete Account", isPresented: $showDeleteConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { deleteAccount() }
            } message: {
                Text("This permanently deletes your account, your saved stories and everything Daily has learned about your reading. It can't be undone.")
            }
            .alert("Couldn't Delete Account",
                   isPresented: Binding(get: { deleteErrorMessage != nil },
                                        set: { if !$0 { deleteErrorMessage = nil } })) {
                Button("OK", role: .cancel) { deleteErrorMessage = nil }
            } message: {
                Text(deleteErrorMessage ?? "")
            }
        }
    }

    /// Apple requires an in-app path to delete the account for any app that
    /// offers account creation (App Store Review Guideline 5.1.1(v)). Kept
    /// visually quieter than Sign Out — destructive, but not a trap.
    private var deleteAccountButton: some View {
        Button {
            HapticService.impact(.medium)
            showDeleteConfirmation = true
        } label: {
            HStack(spacing: AppSpacing.xs) {
                if isDeleting {
                    ProgressView().controlSize(.small)
                }
                Text(isDeleting ? "Deleting…" : "Delete Account")
                    .font(AppTypography.footnote)
            }
            .foregroundColor(BrandColors.textTertiary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.sm)
        }
        .disabled(isDeleting)
        .accessibilityHint("Permanently deletes your account and all of its data")
    }

    private func deleteAccount() {
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                try await auth.deleteAccount()
                dismiss()
            } catch {
                deleteErrorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn't reach the server. Please try again."
            }
        }
    }

    private var profileHeader: some View {
        VStack(spacing: AppSpacing.md) {
            if let photoURL = auth.currentUser?.photo_url,
               let url = URL(string: photoURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .foregroundColor(BrandColors.textTertiary)
                    }
                }
                .frame(width: 80, height: 80)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color(.separator), lineWidth: 0.5))
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 80, height: 80)
                    .foregroundColor(BrandColors.textTertiary)
            }

            VStack(spacing: AppSpacing.xs) {
                if let displayName = auth.currentUser?.display_name {
                    Text(displayName)
                        .font(AppTypography.title2)
                        .foregroundColor(BrandColors.textPrimary)
                }

                if let email = auth.currentUser?.email {
                    Text(email)
                        .font(AppTypography.subheadline)
                        .foregroundColor(BrandColors.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppSpacing.lg)
    }

    private func settingsRow(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.md) {
                Image(systemName: icon)
                    .font(AppTypography.iconButton)
                    .foregroundColor(BrandColors.textSecondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(AppTypography.body)
                        .foregroundColor(BrandColors.textPrimary)
                    Text(subtitle)
                        .font(AppTypography.footnote)
                        .foregroundColor(BrandColors.textSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(AppTypography.navIcon)
                    .foregroundColor(BrandColors.textTertiary)
            }
            .padding(AppSpacing.md)
        }
    }
}

#Preview {
    ProfileView()
}
