import AppKit
import SwiftUI

extension View {
    func dashboardLink() -> some View {
        buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Brand.blue)
    }

    func dashboardSurface() -> some View {
        padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Brand.line))
    }
}

private extension DashboardModel.Destination {
    var symbol: String {
        switch self {
        case .home: "house"
        case .chats: "bubble.left"
        case .agents: "cpu"
        case .projects: "folder"
        case .skills: "sparkles"
        case .automations: "clock"
        case .memory: "bookmark"
        case .connections: "link"
        case .settings: "slider.horizontal.3"
        }
    }
}

struct DashboardShell: View {
    static let idealSize = CGSize(width: 1080, height: 680)
    @ObservedObject var model: DashboardModel
    @ObservedObject var setup: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage(PlaybackMode.key) private var playback = false
    @AppStorage(PlaybackMode.preferenceKey) private var playbackPreference = PlaybackMode.Preference.automatic
    @State private var hovered: DashboardModel.Destination?
    private let sections = ["Overview", "Usage", "AI & Model", "Background", "Shortcuts"]
    private var home: Bool { model.destination == .home }
    private var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Brand.line).frame(width: 1)
            VStack(spacing: 0) {
                header
                    .frame(maxWidth: 710)
                    .padding(.horizontal, 34).padding(.top, 36).padding(.bottom, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        content
                    }
                    .frame(maxWidth: 710, alignment: .leading)
                    .padding(.horizontal, 34).padding(.vertical, 2).padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                .id(model.destination.rawValue + "/" + model.page)
                if !model.status.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "info.circle").foregroundStyle(Brand.blue)
                        Text(model.status).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button { model.status = "" } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).accessibilityLabel("Dismiss message")
                    }
                    .padding(.vertical, 12).padding(.horizontal, 22).background(Brand.raised)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(reduced ? nil : .easeOut(duration: 0.14), value: model.destination)
        }
        .background(Brand.bg).foregroundStyle(Brand.text)
        .onAppear { model.refresh(settings: true) }
        .onReceive(Timer.publish(every: 8, tolerance: 1, on: .main, in: .common).autoconnect()) { _ in
            if home && model.windowVisible() { model.refresh() }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 29, height: 29)
                Text("clinqy").font(Brand.pixel(22))
            }
            .accessibilityElement(children: .combine)
            .padding(.leading, 6).padding(.bottom, 20)
            Rectangle().fill(Brand.line).frame(height: 1).padding(.horizontal, 4).padding(.bottom, 12)
            Button { launch(.find, "") } label: {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").frame(width: 18)
                    Text("Search").font(Brand.mono(12))
                    Spacer()
                    Text("⌘K").font(Brand.mono(11))
                }.foregroundStyle(Brand.soft).padding(.horizontal, 12).frame(height: 33)
                    .background(Brand.raised, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Brand.line))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).keyboardShortcut("k", modifiers: .command)
                .accessibilityLabel("Search workspace").help("Find chats, files and saved items")
                .padding(.bottom, 12)
            ForEach(DashboardModel.Destination.allCases, id: \.self) { item in
                let active = model.destination == item
                Button { select(item) } label: {
                    HStack(spacing: 11) {
                        Image(systemName: item.symbol).font(.system(size: 14))
                            .foregroundStyle(active ? Brand.blue : Brand.soft).frame(width: 18)
                        Text(item.rawValue).font(Brand.mono(13, active ? .semibold : .medium))
                            .foregroundStyle(active || hovered == item ? Brand.text : Brand.soft)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 37, alignment: .leading)
                    .background(active ? Brand.blue.opacity(0.11) : hovered == item ? Brand.text.opacity(0.055) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { if $0 { hovered = item } else if hovered == item { hovered = nil } }
                .accessibilityIdentifier("sidebar." + item.rawValue)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer(minLength: 10)
            if playback {
                Button { select(.settings) } label: {
                    Label(playbackPreference == .automatic ? "Video detected" : "Playback mode", systemImage: "play.tv")
                        .font(Brand.mono(11.5)).foregroundStyle(Brand.blue)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10).frame(height: 28)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Mac screen tools are paused. Open Settings to manage playback.")
            }
            Divider()
            Button { show("AI & Model") } label: {
                HStack(spacing: 10) {
                    Image(systemName: "cpu").foregroundStyle(Brand.soft)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.currentProvider.displayName).font(.system(size: 13, weight: .medium))
                        Text(model.modelName).font(Brand.mono(11)).foregroundStyle(Brand.soft)
                            .truncationMode(.middle)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Brand.soft)
                }.padding(10).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Manage provider and model")
                .accessibilityLabel("Manage provider, " + model.currentProvider.displayName)
        }
        .padding(.horizontal, 12).padding(.top, 48).padding(.bottom, 12)
        .frame(width: 208).background(Brand.text.opacity(0.025))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(model.destination.rawValue).font(Brand.pixel(30)).accessibilityAddTraits(.isHeader)
                    if !home {
                        Button { select(.home) } label: {
                            Label("Dashboard", systemImage: "arrow.left").font(.caption)
                        }.dashboardLink().accessibilityLabel("Back to Dashboard")
                    }
                }
                Spacer()
                if home {
                    Button { launch(.live, "") } label: {
                        Label("Live Companion", systemImage: "waveform")
                    }.brand(primary: true).fixedSize()
                } else if let app, app.hasCompanion {
                    Button { app.showCompanion() } label: { CompanionFace(mood: .idle, width: 43) }
                        .buttonStyle(.plain).accessibilityLabel("Open companion").help("Open menu bar companion")
                }
            }
            if home {
                HStack(spacing: 0) {
                    ForEach(sections, id: \.self) { title in
                        let active = title == model.page
                        Button { model.page = title } label: {
                            Text(title).font(.system(size: 12, weight: .semibold))
                                .lineLimit(1).frame(maxWidth: .infinity, minHeight: 26)
                                .background(active ? Brand.text.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityIdentifier("dashboard." + title)
                    }
                }.padding(2).background(Brand.text.opacity(0.078), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityElement(children: .contain).accessibilityLabel("Dashboard section")
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.destination {
        case .home:
            DashboardContentView(model: model, setup: { showSetup(nil) }, launch: launch, select: select)
        case .chats:
            DashboardChats(launch: launch, project: { select(.projects) })
        case .agents:
            HStack {
                Button("Tasks & Recovery") { app?.showTasks() }.brand(primary: true)
                Button("Today") { launch(.today, "") }.brand()
                Spacer()
                Button("Open chats") { launch(.chats, "") }.dashboardLink()
            }
            DashboardActivity(mode: .metrics)
            DashboardActivity(mode: .history)
        case .projects: DashboardProjects()
        case .skills: DashboardLibrary(section: .skills, launch: launch)
        case .automations: DashboardLibrary(section: .automations, launch: launch)
        case .memory: DashboardLibrary(section: .memory, launch: launch)
        case .connections: DashboardLibrary(section: .connections, launch: launch, manageProvider: { show("AI & Model") })
        case .settings: DashboardSettings(show: show, launch: launch, setup: showSetup)
        }
    }

    private func select(_ item: DashboardModel.Destination) {
        if item == .home { model.page = "Overview" }
        model.destination = item
    }

    private func show(_ section: String) {
        model.page = section
        model.destination = .home
    }

    private func showSetup(_ step: OnboardingModel.Step?) {
        setup.endProviderEdit()
        setup.refreshConfiguration()
        if let step { setup.step = step }
        setup.showingDashboard = false
    }

    private func launch(_ shortcut: WorkspaceShortcut, _ text: String) {
        if app?.openDashboardShortcut(shortcut, text: text) != true {
            model.status = "Couldn’t open this view. Finish dictation or check your active chat and try again."
        }
    }
}
