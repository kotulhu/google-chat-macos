import SwiftUI

/// Keep hover state local to the emoji so moving between reactions does not
/// invalidate the feed or change the measured height of a message.
struct ReactionChip: View {
    let reaction: MessageReaction
    let myUserID: String
    let members: [String: String]
    let avatars: [String: URL]
    let accessToken: String
    @ObservedObject var resolver: NameResolver
    let toggle: () -> Void

    @State private var overChip = false
    @State private var overList = false
    @State private var presented = false
    private var hovering: Bool { overChip || overList }

    var body: some View {
        Button {
            presented = false
            toggle()
        } label: {
            Text("\(reaction.emoji) \(reaction.count)")
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(reaction.isMine ? Color.accentColor.opacity(0.25) : Color(NSColor.controlBackgroundColor))
                .clipShape(Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { overChip = $0 }
        .task(id: hovering) {
            let show = hovering
            guard show != presented else { return }
            // Leave enough time to cross the popover arrow and scroll long lists.
            do { try await Task.sleep(for: .milliseconds(show ? 260 : 210)) }
            catch { return }
            guard !Task.isCancelled, show == hovering else { return }
            presented = show
        }
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            ReactionPeople(reaction: reaction, myUserID: myUserID, members: members,
                           avatars: avatars, accessToken: accessToken, resolver: resolver)
                .onHover { overList = $0 }
                .onDisappear { overList = false }
        }
        .onDisappear {
            presented = false
            overChip = false
            overList = false
        }
    }
}

private struct ReactionPeople: View {
    let reaction: MessageReaction
    let myUserID: String
    let members: [String: String]
    let avatars: [String: URL]
    let accessToken: String
    @ObservedObject var resolver: NameResolver

    private func title(_ id: String) -> String {
        if id == "users/me" || id == myUserID { return L.str("you") }
        if let name = resolver.profiles[id]?.displayName, !name.isEmpty { return name }
        if let member = members[id], !member.isEmpty, member != id { return member }
        return resolver.displayName(for: id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(reaction.emoji)
                Text(L.str("reaction.people")).font(.headline)
                Spacer()
                Text(String(reaction.count)).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(reaction.userIds, id: \.self) { id in
                        let name = title(id)
                        HStack(spacing: 8) {
                            AvatarImage(url: avatars[id] ?? resolver.avatarURL(for: id),
                                        name: name, accessToken: accessToken)
                                .frame(width: 24, height: 24)
                            Text(name).lineLimit(1).truncationMode(.middle).help(name)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    }
                }
            }
            .frame(height: CGFloat(min(8, reaction.count)) * 32)
        }
        .padding(12)
        .frame(width: 270)
        .contentShape(Rectangle())
        .task(id: reaction.userIds) {
            let missing = reaction.userIds.filter {
                $0 != myUserID && $0 != "users/me" && resolver.profiles[$0] == nil
            }
            await resolver.resolve(userIds: Set(missing))
        }
    }
}
