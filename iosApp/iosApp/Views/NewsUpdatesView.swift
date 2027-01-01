import SwiftUI

/// "News & Updates" screen for the Lunamux iOS app.
///
/// Reached from the always-visible bell icon in the Hosts/Sessions toolbars. At the
/// top is a band with the app's own version: the newest there is, with a button to
/// the store it comes from and one about what is new, or the one that is running.
/// Under it is the news, as one list; an item is dismissed with its cross or a swipe
/// to either side. A bar at the bottom says when it was checked last, checks again,
/// and brings back what was dismissed. The design is Omnivern's, in this app's own
/// navigation bar.
///
/// State and words come from the app-wide `NewsUpdatesViewModel.shared`. Mirrors the
/// Android `NewsUpdatesScreen`.
struct NewsUpdatesView: View {
    @State private var viewModel = NewsUpdatesViewModel.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        List {
            versionBand
                .bareRow()

            if viewModel.newsItems.isEmpty {
                Text("No news right now")
                    .font(.subheadline)
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .bareRow()
            }

            ForEach(viewModel.newsItems) { item in
                NewsRow(
                    item: item,
                    isFirst: item.id == viewModel.newsItems.first?.id,
                    onLearnMore: { openURL($0) },
                    onDismiss: { viewModel.dismissNews(id: item.id) }
                )
                .bareRow()
                .swipeActions(edge: .trailing, allowsFullSwipe: true) { dismissButton(item) }
                .swipeActions(edge: .leading, allowsFullSwipe: true) { dismissButton(item) }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: viewModel.newsItems.map(\.id))
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { checkedBar }
        .navigationTitle("News & Updates")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(Palette.background, for: .navigationBar)
        .toolbarColorScheme(
            Palette.backgroundIsDark(systemIsDark: colorScheme == .dark) ? .dark : .light,
            for: .navigationBar
        )
        .onDisappear { viewModel.markSeen() }
    }

    /// The version there is, or the one that is running.
    private var versionBand: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Image("AppMark")
                    .resizable()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(viewModel.name)
                        .font(.headline)
                        .foregroundStyle(Palette.textPrimary)
                    Text(viewModel.under)
                        .font(.subheadline)
                        .foregroundStyle(Palette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if let notes = viewModel.notesURL {
                    Button("What's new") { openURL(notes) }
                        .buttonStyle(.plain)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.headerAccent)
                        .frame(minHeight: 44)
                }
            }
            if viewModel.hasNewVersion, let url = viewModel.updateURL {
                Button { openURL(url) } label: {
                    HStack(spacing: 8) {
                        Text(viewModel.updateLabel)
                        Image(systemName: "arrow.up.right")
                            .imageScale(.small)
                    }
                    .font(.headline)
                    .foregroundStyle(Palette.background)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Palette.headerAccent, in: .rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(Palette.surface)
    }

    /// When it was checked last, "Check now", and "Restore dismissed" while there is
    /// something to restore.
    private var checkedBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.textSecondary.opacity(0.25)).frame(height: 0.5)
            HStack(spacing: 0) {
                Text(viewModel.checkedText)
                if viewModel.checkNowAvailable {
                    CheckNowButton(isChecking: viewModel.checkInProgress) { viewModel.requestCheckNow() }
                }
                Spacer()
                if viewModel.restorable {
                    Button("Restore dismissed") { viewModel.restoreAll() }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 2)
        }
        .background(Palette.background)
    }

    /// What a swipe to either side uncovers.
    ///
    /// - Parameter item: the news item that is swiped.
    /// - Returns: the button that dismisses it.
    private func dismissButton(_ item: NewsItemLocal) -> some View {
        Button { viewModel.dismissNews(id: item.id) } label: {
            Label("Dismiss", systemImage: "checkmark")
        }
        .tint(Palette.headerAccent)
    }
}

private extension View {
    /// A row of a plain list with nothing of the list's own around it.
    func bareRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// The arrow that checks now, and turns for as long as that takes.
private struct CheckNowButton: View {
    let isChecking: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TimelineView(.animation(paused: !isChecking)) { time in
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(
                        isChecking
                            ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
                            : 0
                    ))
            }
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isChecking)
        .accessibilityLabel("Check now")
    }
}

/// One news item: its date, a "New" mark until the screen has been left once, title,
/// plain-text body, and a "Learn more" link when it has one.
private struct NewsRow: View {
    let item: NewsItemLocal
    let isFirst: Bool
    let onLearnMore: (URL) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirst {
                Rectangle().fill(Palette.textSecondary.opacity(0.25)).frame(height: 0.5)
            }
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    if item.date != nil || item.isNew {
                        HStack(spacing: 10) {
                            if let date = item.date {
                                Text(date)
                                    .font(.footnote)
                                    .foregroundStyle(Palette.textSecondary)
                            }
                            if item.isNew {
                                Text("New")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Palette.textPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 1)
                                    .background(Palette.headerAccent.opacity(0.22), in: .capsule)
                            }
                        }
                    }
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(Palette.textPrimary)
                    Text(item.body)
                        .font(.subheadline)
                        .foregroundStyle(Palette.textPrimary.opacity(0.8))
                    if let url = item.url {
                        Button { onLearnMore(url) } label: {
                            HStack(spacing: 4) {
                                Text("Learn more")
                                Image(systemName: "arrow.up.right")
                                    .imageScale(.small)
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.headerAccent)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, -10)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss: \(item.title)")
                .padding(.top, -12)
                .padding(.trailing, -14)
            }
            .padding(.vertical, 18)
        }
        .padding(.horizontal, 20)
    }
}
