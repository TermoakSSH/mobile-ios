import SwiftUI

/// "Mosh" of a host or group (0.8): its group's (`nil`), when possible, or
/// SSH only; and its UDP ports, once it applies or they have a value.
struct MoshFields: View {
    @Binding var mosh: Bool?
    @Binding var ports: String
    /// What the group (or the parent group) gives.
    let inherited: Bool
    var inheritedPorts: String?
    /// The host is reached through a jump host, a proxy or a private network.
    var indirect = false
    /// The ports are not valid.
    var error: String?

    private var on: Bool { mosh ?? inherited }

    var body: some View {
        Section {
            Picker("mosh.label", selection: $mosh) {
                Text("mosh.inherit").tag(Bool?.none)
                Text("mosh.on").tag(Bool?.some(true))
                Text("mosh.off").tag(Bool?.some(false))
            }
            if on || !ports.isEmpty {
                HStack {
                    Text("mosh.ports")
                    Spacer()
                    TextField(text: $ports, prompt: Text(verbatim: inheritedPorts ?? "60001:60999")) { Text("mosh.ports") }
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 140)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundColor(Brand.red)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(hint)
                if on && indirect { Text("mosh.route_hint").foregroundColor(Brand.amber) }
                if on { Text("mosh.ports_hint") }
            }
        }
    }

    private var hint: LocalizedStringKey {
        if on { return mosh == nil ? "mosh.inherited_hint" : "mosh.on_hint" }
        return "mosh.off_hint"
    }
}
