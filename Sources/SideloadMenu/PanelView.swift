import AppKit
import SideloadCore
import SwiftUI

extension MenuTone {
    var color: Color {
        switch self {
        case .plain: .primary
        case .good: .green
        case .due: .orange
        case .failed: .red
        case .neutral: .secondary
        }
    }
}

/// The 360 pt panel (design section 12; owner's round 3 layout): header, strip, Apps, doctor result, footer. The header and
/// the footer are pinned; the middle scrolls once the panel would be taller than the screen (`MenuPanelLayout`).
struct PanelView: View {
    var model: MenuModel

    private static let spacing: CGFloat = 12
    private static let padding: CGFloat = 14

    // A window-style `MenuBarExtra` sizes itself to its content's ideal size, and a bare `ScrollView` reports a collapsed or
    // unbounded one. So the middle's natural height is measured inside the scroll view and handed back as an explicit frame,
    // capped by `MenuPanelLayout` against the screen the panel is on. The first values are placeholders until the first pass.
    @State private var contentHeight: CGFloat = 200
    @State private var headerHeight: CGFloat = 30
    @State private var footerHeight: CGFloat = 150
    @State private var screenHeight: CGFloat? = NSScreen.main?.visibleFrame.height

    private var scrollHeight: CGFloat {
        CGFloat(
            MenuPanelLayout.scrollHeight(
                content: contentHeight, header: headerHeight, footer: footerHeight,
                spacing: Self.spacing, padding: Self.padding,
                screenVisibleHeight: screenHeight.map { Double($0) }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            header
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { headerHeight = $0 }
            middle
            VStack(alignment: .leading, spacing: Self.spacing) {
                Divider()
                FooterView(model: model)
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { footerHeight = $0 }
        }
        .padding(Self.padding)
        .frame(width: 360)
        // The window-style panel signals "opened" by becoming key; `onAppear` covers the first showing.
        .onAppear {
            model.reload()
            model.refreshLoginItem()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            note in
            // The panel hangs under the status item, so its window knows which screen it opened on.
            if let height = (note.object as? NSWindow)?.screen?.visibleFrame.height {
                screenHeight = height
            }
            model.reload()
            model.refreshLoginItem()
        }
    }

    private enum ScrollTarget: Hashable { case top, doctor }

    private var middle: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    content
                    AddDeviceRow(model: model)
                    DoctorResultView(model: model).id(ScrollTarget.doctor)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(ScrollTarget.top)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: scrollHeight)
            // The action card is at the top and the doctor result at the bottom of the middle: bring them into view when
            // they open, since the owner may have scrolled the other way to reach the control that opened them.
            .onChange(of: model.actionState.scrollKey) { _, key in
                if key != 0 { scroll(proxy, to: .top, anchor: .top) }
            }
            .onChange(of: model.doctor) { _, doctor in
                if doctor != .idle { scroll(proxy, to: .doctor, anchor: .bottom) }
            }
        }
    }

    /// Scrolls after this pass's layout, and again once the new content height has been measured and applied.
    private func scroll(_ proxy: ScrollViewProxy, to target: ScrollTarget, anchor: UnitPoint) {
        DispatchQueue.main.async { proxy.scrollTo(target, anchor: anchor) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            proxy.scrollTo(target, anchor: anchor)
        }
    }

    private var header: some View {
        HStack {
            Text("sideload").font(.system(size: 13, weight: .semibold))
            Spacer()
            Button {
                model.reload(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .help("Check status now")
            .accessibilityLabel("Check status now")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.panel {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading…").foregroundStyle(.secondary)
            }
        case .failed(let issue):
            IssueView(title: "sideload could not read its state", issue: issue)
        case .firstRun(let issue):
            ActionCardView(model: model)
            IssueView(title: "Welcome to sideload", issue: issue)
        case .loaded(let snapshot):
            LoadedView(snapshot: snapshot, model: model)
        }
    }
}

/// Code, message and fix, as the output contract has them.
struct IssueView: View {
    var title: String
    var issue: MenuIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.semibold)
            Text(issue.message).foregroundStyle(.secondary).font(.callout)
            if let fix = issue.fix {
                Text(fix).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            }
            Text(issue.code).font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct LoadedView: View {
    var snapshot: MenuSnapshot
    var model: MenuModel

    var body: some View {
        ActionCardView(model: model)
        StripView(strip: snapshot.strip)
        ForEach(Array(snapshot.notices.enumerated()), id: \.offset) { _, notice in
            Text("\(notice.message) \(notice.fix ?? "")")
                .font(.caption).foregroundStyle(.orange)
        }
        if snapshot.showsApps {
            HStack(alignment: .firstTextBaseline) {
                Text("Apps").font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
                if snapshot.checkingApps { ProgressView().controlSize(.mini) }
                Spacer()
                Text("signing lasts \(FreeInstallExpiry.windowDays) days").font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(snapshot.devices) { device in
                DeviceCardView(device: device, snapshot: snapshot, model: model)
            }
        }
    }
}

struct StripView: View {
    var strip: MenuStrip

    var body: some View {
        HStack(spacing: 4) {
            Text(strip.freeText)
            Text("·").foregroundStyle(.secondary)
            Text(strip.paidText).foregroundStyle(.secondary).font(.callout)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

extension View {
    /// A card on the panel's system material.
    func card() -> some View {
        padding(.horizontal, 12).padding(.vertical, 9)
            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
    }
}

extension MenuActionState {
    /// Changes when a different kind of card opens; 0 for none. Typing in a card's field does not change it.
    fileprivate var scrollKey: Int {
        switch self {
        case .idle: 0
        case .confirming: 1
        case .running: 2
        case .addingDevice: 3
        case .addingSource: 4
        case .removingSource: 5
        case .finished: 6
        }
    }
}
