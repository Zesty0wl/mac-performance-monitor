import AppKit
import MacPerfMonitorCore
import MacPerfMonitorRemote
import SwiftUI

/// Settings > Sharing: who may view this Mac, and which Macs this one views.
struct SharingSettingsView: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @State private var newAddress = ""
    @State private var addressProblem: String?
    @State private var showsCode = false
    @State private var isAdding = false
    @State private var removing: PairedViewer?

    var body: some View {
        Form {
            if let problem = remote.problem {
                Section { WarningBanner(text: LocalizedStringKey(problem)) }
            }
            sharing
            if remote.isSharing {
                addresses
                viewers
            }
            macs
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsCode, onDismiss: remote.closePairing) { PairingCodeSheet() }
        .sheet(isPresented: $isAdding) { AddMacSheet() }
        .confirmationDialog(
            t("Remove %@?", removing?.name ?? ""),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { viewer in
            Button("Remove", role: .destructive) { remote.removeViewer(viewer.id) }
        } message: { _ in
            Text("It stops seeing this Mac at once, and needs a new code to pair again.")
        }
    }

    private var sharing: some View {
        Section {
            Toggle(
                "Share this Mac's performance data",
                isOn: Binding(get: { remote.isSharing }, set: { remote.setSharing($0) })
            )
            .accessibilityIdentifier("sharing.enabled")
            note(
                "Macs you pair can see this Mac's readings, history, warnings, and the names and paths of its processes, in Explorer. They cannot change anything. Data goes only to paired Macs on your local network, encrypted."
            )
            if remote.isSharing { state }
        } header: {
            Text("This Mac")
        }
    }

    @ViewBuilder private var state: some View {
        switch remote.hostState {
        case .listening(let port):
            let names = remote.connectedViewers.map(\.name)
            LabeledContent("Status") {
                Label(
                    names.isEmpty
                        ? t("Ready on port %@", String(port))
                        : t("Being viewed by %@", names.joined(separator: ", ")),
                    systemImage: names.isEmpty ? "checkmark.circle" : "eye.fill"
                )
                .foregroundStyle(names.isEmpty ? Color.secondary : .green)
            }
        case .failed(let reason):
            LabeledContent("Status") {
                Text(t("Sharing could not start: %@", reason)).foregroundStyle(.orange)
            }
        case .starting, .stopped: LabeledContent("Status", value: t("Starting\u{2026}"))
        }
    }

    private var addresses: some View {
        Section {
            ForEach(remote.rules, id: \.self) { rule in
                HStack {
                    Text(verbatim: rule.description).monospacedDigit()
                    Spacer()
                    Button {
                        remote.setRules(remote.rules.filter { $0 != rule })
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain).help("Remove this address")
                    .accessibilityLabel(t("Remove %@", rule.description))
                }
            }
            if remote.rules.isEmpty {
                Text("No Mac can connect until an address is allowed.").foregroundStyle(.orange)
            }
            HStack {
                TextField(
                    "Address or range", text: $newAddress, prompt: Text(verbatim: "192.168.1.0/24")
                )
                .onSubmit(addAddress)
                Button("Add", action: addAddress).disabled(newAddress.isEmpty)
            }
            if let addressProblem {
                Text(addressProblem).font(.caption).foregroundStyle(.orange)
            }
            let missing = LocalNetwork.suggestedRules().filter { !remote.rules.contains($0) }
            if !missing.isEmpty {
                Button("Allow this Mac's networks") { remote.setRules(remote.rules + missing) }
                    .help(missing.map(\.description).joined(separator: ", "))
            }
        } header: {
            Text("Allowed Addresses")
        } footer: {
            note(
                "Only Macs at these addresses can connect, and they must also be paired. Internet addresses are never allowed."
            )
        }
    }

    private var viewers: some View {
        Section {
            ForEach(remote.viewers) { viewer in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(viewer.name)
                            if viewer.isAcknowledged == false {
                                Text("New").font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(.orange.opacity(0.2), in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                        }
                        if remote.connected.contains(viewer.id) {
                            Text("Connected now").font(.caption).foregroundStyle(.green)
                        } else if let seen = viewer.lastSeen {
                            Text(
                                t(
                                    "Last connected %@",
                                    seen.formatted(date: .abbreviated, time: .shortened))
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        // The name is the viewer's own claim. These are not.
                        Text(
                            verbatim: [viewer.address, String(viewer.id.description.prefix(8))]
                                .compactMap { $0 }.joined(separator: "  \u{B7}  ")
                        )
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .help("The address it paired from, and the start of its key.")
                        if isDuplicate(viewer) {
                            Text("Another viewer has the same name.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Button("Remove\u{2026}") { removing = viewer }.controlSize(.small)
                }
            }
            if !remote.newViewers.isEmpty {
                Button("I Recognise These Viewers") { remote.acknowledgeViewers() }
            }
            Button("Pair a Viewer\u{2026}") {
                remote.openPairing()
                showsCode = true
            }
            .disabled({ if case .listening = remote.hostState { false } else { true } }())
            .accessibilityIdentifier("sharing.pair")
        } header: {
            Text("Paired Viewers")
        }
    }

    private func isDuplicate(_ viewer: PairedViewer) -> Bool {
        remote.viewers.contains {
            $0.id != viewer.id
                && $0.name.localizedCaseInsensitiveCompare(viewer.name) == .orderedSame
        }
    }

    private var macs: some View {
        Section {
            ForEach(remote.macs) { MacSettingsRow(mac: $0) }
            Button("Add a Mac\u{2026}") { isAdding = true }
        } header: {
            Text("Macs You View")
        } footer: {
            note(
                "Open Explorer to see them. With notifications on, this Mac keeps checking for new warnings and tells you if a Mac goes offline."
            )
        }
    }

    private func addAddress() {
        guard !newAddress.isEmpty else { return }
        addressProblem = remote.addRule(newAddress)
        if addressProblem == nil { newAddress = "" }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MacSettingsRow: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @ObservedObject var mac: RemoteMac
    @State private var confirms = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(mac.name)
                Text(mac.record.chip).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(
                "Notifications",
                isOn: Binding(
                    get: { mac.record.notifies }, set: { remote.setNotifies($0, for: mac) })
            )
            .toggleStyle(.checkbox)
            Button("Remove\u{2026}") { confirms = true }.controlSize(.small)
        }
        .confirmationDialog(t("Remove %@?", mac.name), isPresented: $confirms) {
            Button("Remove", role: .destructive) { remote.removeMac(mac.id) }
        } message: {
            Text(
                "You will need a new pairing code to see it again. Its history stays on that Mac.")
        }
    }
}

private struct PairingCodeSheet: View {
    @EnvironmentObject private var remote: RemoteMonitoring
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair a Viewer").font(.title3.weight(.semibold))
            if let code = remote.code {
                Text(
                    "On the other Mac, open Explorer, choose Add a Mac and paste this code. Anyone with the code can pair until it is used, so send it privately."
                )
                .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: code.text)
                    // Not selectable: a plain copy would reach other devices and
                    // clipboard histories, which the button avoids.
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("sharing.code")
                HStack(spacing: 4) {
                    Text("Works once. Time left:")
                    Text(timerInterval: Date()...max(Date(), code.expires), countsDown: true)
                        .monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
            } else if let name = remote.lastPaired {
                Label(t("%@ can now view this Mac", name), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Text("The code has ended without being used.")
            }
            HStack {
                Spacer()
                if let code = remote.code {
                    Button(copied ? "Copied" : "Copy Code") {
                        // Kept off other devices, and marked for clipboard
                        // managers to leave out of their history.
                        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
                        let item = NSPasteboardItem()
                        item.setString(code.text, forType: .string)
                        item.setString(
                            "", forType: .init("org.nspasteboard.ConcealedType"))
                        NSPasteboard.general.writeObjects([item])
                        copied = true
                    }
                } else {
                    Button("New Code") {
                        copied = false
                        remote.openPairing()
                    }
                }
                Button(remote.code == nil ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 440)
    }
}
