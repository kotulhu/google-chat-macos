import SwiftUI

struct MessagePinsButton: View {
    @ObservedObject var model: ChatViewModel
    let space: String
    let jump: (Message) -> Void
    @AppStorage(PinCache.minutesKey) private var minutes = PinCache.defaultMinutes
    @State private var showing = false
    private var cache: PinCache { model.pinCache[space] ?? PinCache() }

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: cache.items.isEmpty ? "pin" : "pin.fill")
                if !cache.items.isEmpty { Text(String(cache.items.count)).monospacedDigit() }
                if cache.error != nil { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
        }
        .help(L.str("pins.title"))
        .accessibilityLabel(L.str("pins.title"))
        .popover(isPresented: $showing) { list }
        .task(id: minutes) {
            while !Task.isCancelled {
                await model.refreshPins(space, minutes: minutes)
                let remaining = cache.remaining(minutes: minutes)
                let wait = cache.busy ? 1 : (remaining > 0 ? remaining : 60)
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L.str("pins.title")).font(.headline)
                Spacer()
                if cache.busy { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.refreshPins(space, minutes: minutes, force: true) }
                } label: { Image(systemName: "arrow.clockwise") }
                .disabled(cache.busy)
                .help(L.str("pins.refresh"))
            }.padding(12)
            Divider()
            if let error = cache.error {
                Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding()
            }
            if cache.items.isEmpty {
                if !cache.busy && cache.error == nil {
                    Text(L.str("pins.empty")).foregroundStyle(.secondary).padding()
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(cache.items) { pin in
                            PinnedRow(model: model, space: space, pin: pin) { row in
                                showing = false
                                jump(row)
                            }
                            Divider()
                        }
                    }
                }.frame(height: min(380, CGFloat(cache.items.count) * 110))
            }
        }.frame(width: 390)
    }
}

private struct PinnedRow: View {
    @ObservedObject var model: ChatViewModel
    let space: String
    let pin: MessagePin
    let select: (Message) -> Void
    @State private var failed = false

    private var row: Message? {
        model.messages.first { $0.id == pin.message } ?? model.pinCache[space]?.details[pin.message]
    }

    var body: some View {
        HStack {
            if let row {
                Button { select(row) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.authorName).font(.headline)
                        Text(row.text.isEmpty ? (row.attachments.first?.name ?? row.forwardedMessage?.text ?? L.str("pins.media")) : row.text)
                            .lineLimit(2)
                        Text(row.timestamp.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary).font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else if failed {
                Text(L.str("load.failed")).foregroundStyle(.secondary)
                Spacer()
            } else {
                ProgressView().controlSize(.small)
                Spacer()
            }
            Button {
                Task { await model.changePin(pin.message, in: space, remove: pin) }
            } label: { Image(systemName: "pin.slash") }
            .help(L.str("pins.remove"))
            .disabled(model.pinCache[space]?.busy == true)
        }
        .padding(12)
        .task(id: model.pinCache[space]?.fetched) {
            guard row == nil else { return }
            failed = false
            do { try await model.pinDetail(pin, space: space) }
            catch { if !Task.isCancelled { failed = true } }
        }
    }
}
