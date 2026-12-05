// "Mainnet | Testnet": the network switch at the top of Home's balance card, and the band Home shows on Testnet
// (docs/DESIGN-stellar-native.md §2.6). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import StellarKit
import SwiftUI

/// The network the app is on, and the switch to the other: two segments, Mainnet then Testnet, the one on filled.
///
/// - A switch keeps the account and its key: the root makes the session for the new network (`LiteNetworkChoice`).
/// - The first switch to Testnet asks first, saying that test assets have no value.
/// - Mainnet before this build can run on it (no pins or API yet) shows dimmed, and a tap says it isn't available yet.
struct StellarNetworkPill: View {
    private var choice: LiteNetworkChoice { LiteNetworkChoice.shared }
    @State private var askingTestnet = false
    @State private var unavailable: StellarNetwork?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(LiteGate.networks, id: \.name) { network in
                segment(network)
            }
        }
        .padding(2)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: liteTr(Self.networkLabel)))
        .alert(Text(verbatim: liteTr(Self.testnetTitle)), isPresented: $askingTestnet) {
            Button {
                choice.noteTestnetSeen()
                switchTo(.testnet)
            } label: {
                Text(verbatim: liteTr(Self.testnetConfirm))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: liteTr(Self.testnetMessage))
        }
        .alert(Text(verbatim: liteTr(Self.unavailableTitle)), isPresented: Binding(get: { unavailable != nil }, set: { if !$0 { unavailable = nil } })) {
            Button("Done", role: .cancel) {}
        } message: {
            Text(verbatim: liteTr(Self.unavailableMessage))
        }
    }

    private func segment(_ network: StellarNetwork) -> some View {
        let on = choice.selected == network
        let can = choice.canSelect(network)
        return Button {
            tapped(network)
        } label: {
            Self.name(network)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(on ? Self.tint(network) : Color.secondary)
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background {
                    if on { Capsule().fill(Color(.secondarySystemGroupedBackground)).shadow(color: .black.opacity(0.08), radius: 1, y: 1) }
                }
                .opacity(can || on ? 1 : 0.45)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func tapped(_ network: StellarNetwork) {
        guard choice.selected != network else { return }
        Haptics.tap()
        if !choice.canSelect(network) {
            unavailable = network
        } else if choice.needsTestnetNote(for: network) {
            askingTestnet = true
        } else {
            switchTo(network)
        }
    }

    private func switchTo(_ network: StellarNetwork) {
        withAnimation(.snappy) { _ = choice.select(network) }
    }

    /// The segment's word: Mainnet, or the Testnet badge's own word.
    static func name(_ network: StellarNetwork) -> Text {
        network == .mainnet ? Text(verbatim: liteTr(mainnetResource)) : TestnetBadge.name
    }

    /// The word on the network that is on: Testnet in the attention colour, as its badge; Mainnet in the primary one.
    static func tint(_ network: StellarNetwork) -> Color { network == .mainnet ? .primary : .attention }

    static var mainnetResource: LocalizedStringResource {
        LocalizedStringResource("Mainnet", table: "Lite", comment: "[tight] Home's network switch, and a review's network line: Stellar's main network, where assets have real value. One short word if possible")
    }

    static var networkLabel: LocalizedStringResource {
        LocalizedStringResource("Stellar network", table: "Lite", comment: "VoiceOver: Home's switch between Stellar's main network and its test network. Stellar is a network's name, never translated")
    }

    static var testnetTitle: LocalizedStringResource {
        LocalizedStringResource("Switch to Testnet?", table: "Lite", comment: "The question before the first switch to Stellar's test network, from Home's network switch")
    }

    static var testnetMessage: LocalizedStringResource {
        LocalizedStringResource("Testnet is Stellar's test network. Test XLM and other test assets have no value, and nothing you do there touches your Mainnet account's funds.", table: "Lite", comment: "Under the question before the first switch to Stellar's test network. Stellar and XLM are names, never translated; Testnet and Mainnet as the switch names them")
    }

    static var testnetConfirm: LocalizedStringResource {
        LocalizedStringResource("Use Testnet", table: "Lite", comment: "The button that switches to Stellar's test network, after the note that test assets have no value")
    }

    static var unavailableTitle: LocalizedStringResource {
        LocalizedStringResource("Mainnet isn't available yet", table: "Lite", comment: "A tap on Mainnet in Home's network switch, in a build that can't use Stellar's main network yet")
    }

    static var unavailableMessage: LocalizedStringResource {
        LocalizedStringResource("This version of DyorHQ runs on Testnet only. Mainnet comes in an update.", table: "Lite", comment: "Under the title that Mainnet isn't available yet. DyorHQ is the app's name, never translated")
    }
}

/// Home's band on Testnet: the network named in the attention colour, so nobody takes test balances for real ones.
struct StellarTestnetBand: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "flask")
                .accessibilityHidden(true)
            Text(verbatim: liteTr(Self.text))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Color.attention)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.attention.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    static var text: LocalizedStringResource {
        LocalizedStringResource("You're on Testnet. Test assets have no value.", table: "Lite", comment: "A band at the top of Stellar Home while the app is on Stellar's test network. Testnet as Home's network switch names it")
    }
}
#endif
