import SwiftUI

/// What passed between the user and the agents (2026-12-10; `Conversation` on the Mac): the words
/// hands-free sent an agent, on the right, and what the agents said back, on the left, newest at
/// the bottom — Spaceterm's Control transcript, for every agent. Unlike Recently heard, nothing
/// that reached no agent. A page beside the main one, swiped to.
struct TranscriptView: View {
    @ObservedObject var model: AppModel

    /// Spaceterm's transcript colours.
    enum Ink {
        static let background = Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x2e / 255)
        static let border = Color(red: 0x31 / 255, green: 0x32 / 255, blue: 0x44 / 255)
        static let text = Color(red: 0xcd / 255, green: 0xd6 / 255, blue: 0xf4 / 255)
        static let dim = Color(red: 0x7f / 255, green: 0x84 / 255, blue: 0x9c / 255)
        static let you = Color(red: 0x31 / 255, green: 0x32 / 255, blue: 0x44 / 255)
        static let agent = Color(red: 0x18 / 255, green: 0x18 / 255, blue: 0x25 / 255)
        static let missed = Color(red: 0xf3 / 255, green: 0x8b / 255, blue: 0xa8 / 255)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Transcript").font(.headline).foregroundStyle(Ink.text)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
                .overlay(alignment: .bottom) { Ink.border.frame(height: 1) }
            if model.conversation.isEmpty {
                Spacer()
                Text(model.speakerConnected
                     ? "Nothing yet. What you say to the agents, and what they say back, shows here."
                     : "Not connected to the Mac.")
                    .font(.subheadline).foregroundStyle(Ink.dim).multilineTextAlignment(.center).padding(32)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(Array(model.conversation.enumerated()), id: \.element.id) { index, entry in
                            if index == 0 || !Calendar.current.isDate(entry.date, inSameDayAs: model.conversation[index - 1].date) {
                                Text(Self.day(entry.date)).font(.caption.weight(.semibold)).foregroundStyle(Ink.dim)
                                    .padding(.top, 10)
                            }
                            bubble(entry)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    // Clear of the page dots.
                    .padding(.bottom, 40)
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .background(Ink.background.ignoresSafeArea())
    }

    @ViewBuilder private func bubble(_ entry: AppModel.ConversationEntry) -> some View {
        let mine = entry.fromUser
        let time = entry.date.formatted(date: .omitted, time: .shortened)
        let who = mine ? "To \(model.name(of: entry.to) ?? entry.to)" : (model.name(of: entry.from) ?? entry.from)
        VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(who).fontWeight(.semibold)
                Text(time)
                if entry.unheard { Text("not heard").foregroundStyle(Ink.missed) }
            }
            .font(.caption2).foregroundStyle(Ink.dim)
            Text(entry.text)
                .font(.subheadline)
                .foregroundStyle(entry.unheard ? Ink.dim : Ink.text)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12).fill(mine ? Ink.you : Ink.agent))
                .overlay { if !mine { RoundedRectangle(cornerRadius: 12).stroke(Ink.border, lineWidth: 1) } }
        }
        .frame(maxWidth: UIScreen.main.bounds.width * 0.8, alignment: mine ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    static func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}
