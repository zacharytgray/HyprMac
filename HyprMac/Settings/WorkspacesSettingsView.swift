// "Workspaces" section of Settings: names and icons for workspaces 1–10, whether a
// sent window takes you along, app pins, and the scratchpads: main, each custom one, and the layout they share.

import SwiftUI

struct WorkspacesSettingsView: View {
    @ObservedObject var config = UserConfig.shared
    private struct IconTarget: Identifiable { let id: Int }
    @State private var iconSheetFor: IconTarget?
    @State private var keySheetFor: ScratchpadDefinition?
    @State private var pendingMove: PendingMove?
    @State private var deleting: ScratchpadDefinition?
    @State private var nameDrafts: [Int: String] = [:]
    @FocusState private var focusedName: Int?

    var body: some View {
        VStack(spacing: HyprSpacing.lg) {
            namesCard
            sendingCard
            pinsCard
            scratchpadsGroup
            SectionResetFooter(title: "Reset Workspaces to defaults",
                               message: "Clears workspace names, icons and app pins, turns following a sent window back on, deletes custom scratchpads and their keys, and puts scratchpads back to tiling with a 6% margin. A copy of your settings is kept beside config.json.") {
                config.resetToDefaults(.workspaces)
            }
        }
        // the capture is the value before the change: the field that lost focus
        .onChange(of: focusedName) { [focusedName] _ in commitName(focusedName) }
        .onDisappear { commitName(focusedName) }
    }

    // MARK: names

    private var namesCard: some View {
        SettingsCard("Names and icons",
                     footer: "A name replaces the number in the switch HUD, the menu bar and the workspace pickers. Leave it empty to keep the number. An icon shows beside it in the switch HUD and the workspace overview, and in the menu bar.") {
            // 1–5 left, 6–10 right
            HStack(alignment: .top, spacing: HyprSpacing.lg) {
                nameColumn(Array(Constants.workspaceRange.prefix(5)))
                nameColumn(Array(Constants.workspaceRange.dropFirst(5)))
            }
            .padding(HyprSpacing.md)
            SettingsRow("Show workspace icons", icon: "face.smiling",
                        subtitle: "Off hides them and keeps the ones you picked.",
                        divider: config.showWorkspaceIcons) {
                Toggle("", isOn: $config.showWorkspaceIcons)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
            if config.showWorkspaceIcons {
                SettingsRow("In the menu bar", icon: "menubar.rectangle",
                            subtitle: "For workspaces that have an icon.",
                            divider: config.menuBarWorkspaceIcons != .number) {
                    SettingsSegmented(options: MenuBarIconMode.allCases.map { ($0, $0.displayName) },
                                      selection: $config.menuBarWorkspaceIcons)
                }
                if config.menuBarWorkspaceIcons != .number {
                    SettingsRow("Match the menu bar's color", icon: "circle.lefthalf.filled",
                                subtitle: "Shows app icons, emoji and pictures there as plain white or black shapes.",
                                divider: false) {
                        Toggle("", isOn: $config.menuBarIconsInBarColor)
                            .toggleStyle(HyprToggleStyle())
                            .labelsHidden()
                    }
                }
            }
        }
        .sheet(item: $iconSheetFor) { WorkspaceIconSheet(workspace: $0.id) }
    }

    private func iconButton(_ workspace: Int) -> some View {
        let icon = config.workspaceIcons[String(workspace)].flatMap(WorkspaceIcon.init(saved:))
        return Button { iconSheetFor = IconTarget(id: workspace) } label: {
            Group {
                if let icon, icon.isAvailable {
                    WorkspaceIconView(icon: icon, size: 13).foregroundStyle(Color.settingsText)
                } else {
                    Image(systemName: "plus").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.settingsTextFaint)
                }
            }
            .frame(width: 26, height: 24)
            .background(
                RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                    .fill(Color.settingsBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                    .strokeBorder(Color.settingsHairline, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Choose an icon for workspace \(workspace)")
        .accessibilityLabel("Icon for workspace \(workspace)")
    }

    private func nameColumn(_ workspaces: [Int]) -> some View {
        VStack(spacing: 6) {
            ForEach(workspaces, id: \.self) { workspace in
                HStack(spacing: HyprSpacing.sm) {
                    Text("\(workspace)")
                        .font(.hyprMonoSm)
                        .foregroundStyle(Color.hyprCyan)
                        .frame(width: 18, alignment: .trailing)
                    iconButton(workspace)
                    // a hand-drawn placeholder: the system one is too bright on navy
                    TextField("", text: nameBinding(workspace))
                        .textFieldStyle(.plain)
                        .font(.hyprBody)
                        .foregroundStyle(Color.settingsText)
                        .background(alignment: .leading) {
                            if (config.workspaceNames[String(workspace)] ?? "").isEmpty {
                                Text("No name")
                                    .font(.hyprBody)
                                    .foregroundStyle(Color.settingsTextFaint)
                                    .allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("Name for workspace \(workspace)")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                                .fill(Color.settingsBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                                .strokeBorder(Color.settingsHairline, lineWidth: 0.5)
                        )
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // empty removes the key
    private func nameBinding(_ workspace: Int) -> Binding<String> {
        Binding(get: { config.workspaceNames[String(workspace)] ?? "" },
                set: { config.workspaceNames[String(workspace)] = $0.isEmpty ? nil : $0 })
    }

    // MARK: sending windows

    private var sendingCard: some View {
        SettingsCard("Sending windows") {
            SettingsRow("Follow a window to its new workspace", icon: "arrow.right.square",
                        subtitle: "Sending a window to a workspace also takes you there, with the window focused. Turn it off to stay where you are.",
                        divider: false) {
                Toggle("", isOn: $config.followWindowToWorkspace)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
        }
    }

    // MARK: pins

    private var pinsCard: some View {
        SettingsCard("Pin apps",
                     footer: "New windows from a pinned app open on its workspace or in its scratchpad, and HyprMac shows it. Retile All also moves the app's open windows there, and a scratchpad pin applies at launch too. A custom scratchpad owns every window of its apps.") {
            let sorted = config.windowRules.sorted {
                appDisplayName(for: $0.bundleID).localizedCaseInsensitiveCompare(
                    appDisplayName(for: $1.bundleID)) == .orderedAscending
            }
            if sorted.isEmpty {
                SettingsRow("No pinned apps", icon: "pin.slash", tint: .settingsTextMuted,
                            subtitle: "New windows open on the display they appear on.") { EmptyView() }
            }
            ForEach(sorted, id: \.id) { rule in
                pinnedRow(rule)
            }
            SettingsRow("Pin an app", icon: "plus.circle", divider: false) {
                Button("Choose…") { pickPinnedApp() }
                    .buttonStyle(.settings)
            }
        }
    }

    private func pinnedRow(_ rule: WindowRule) -> some View {
        HStack(spacing: HyprSpacing.md) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 22, height: 22)
            } else {
                Image(systemName: "app").font(.system(size: 16)).foregroundStyle(Color.settingsTextFaint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(appDisplayName(for: rule.bundleID))
                    .font(.hyprBody)
                    .foregroundStyle(Color.settingsText)
                Text(rule.bundleID)
                    .font(.hyprMonoXs)
                    .foregroundStyle(Color.settingsTextFaint)
            }
            Spacer()
            Text("opens on")
                .font(.hyprCaption)
                .foregroundStyle(Color.settingsTextMuted)
            SettingsMenuPicker(options: homeOptions,
                               selection: Binding(get: { rule.workspace },
                                                  set: { setPinnedWorkspace($0, for: rule.bundleID) }))
            Button {
                config.windowRules.removeAll { $0.bundleID == rule.bundleID }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(Color.red.opacity(0.75))
            }
            .buttonStyle(.borderless)
            .help("Unpin this app")
        }
        .padding(.horizontal, HyprSpacing.md)
        .padding(.vertical, HyprSpacing.sm)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.settingsHairline.opacity(0.7))
                .frame(height: 1)
                .padding(.leading, HyprSpacing.md + 22 + HyprSpacing.md)
        }
    }

    private var homeOptions: [(value: Int, label: String)?] {
        ScratchpadSettings.homeOptions(scratchpads: config.scratchpads, workspaceNames: config.workspaceNames)
    }

    private func setPinnedWorkspace(_ workspace: Int, for bundleID: String) {
        guard let home = WindowRule(bundleID: bundleID, workspace: workspace).home else { return }
        config.setHome(home, forBundleID: bundleID)
    }

    // one rule per app: picking an app that already has one leaves it as is
    private func pickPinnedApp() {
        let ids = chooseApps(title: "Select Applications to Pin")
        let added = WindowRule.newRules(forBundleIDs: ids, existing: config.windowRules)
        if !added.isEmpty { config.windowRules.append(contentsOf: added) }
    }

    private func chooseApps(title: String) -> [String] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
    }

    // MARK: scratchpads

    // magenta tray: the scratchpad icon everywhere else. main first, then each
    // custom one, then "New scratchpad", then the settings they share
    private var scratchpadsGroup: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.sm) {
            mainScratchpadCard
            ForEach(config.scratchpads) { scratchpad in
                customScratchpadCard(scratchpad)
            }
            newScratchpadCard
            scratchpadLayoutCard
                .padding(.top, HyprSpacing.xs)
        }
        .id(SettingsAnchor.scratchpads)
        .sheet(item: $keySheetFor) { ScratchpadKeySheet(scratchpad: $0) }
        .alert(pendingMove?.question ?? "", isPresented: movePresented, presenting: pendingMove) { move in
            Button("Move") { config.setHomes(move.bundleIDs, to: move.target) }
            Button("Cancel", role: .cancel) {}
        } message: { move in
            if let detail = move.detail { Text(detail) }
        }
        .confirmationDialog(deleting.map { ScratchpadSettings.deleteQuestion(name: $0.name) } ?? "",
                            isPresented: deletePresented, presenting: deleting) { scratchpad in
            Button("Delete", role: .destructive) { config.deleteScratchpad(scratchpad.id) }
            Button("Cancel", role: .cancel) {}
        } message: { scratchpad in
            if let detail = ScratchpadSettings.deleteDetail(
                hasApps: !ScratchpadSettings.apps(in: id(of: scratchpad), rules: config.windowRules).isEmpty,
                hasKey: config.scratchpadKey(scratchpad.id) != nil) {
                Text(detail)
            }
        }
    }

    private var mainScratchpadCard: some View {
        SettingsCard("Scratchpads") {
            SettingsRow("Main", icon: "tray.fill", tint: .hyprMagenta,
                        subtitle: "Holds any window you send it, and the apps pinned to it.") {
                EmptyView()
            } detail: {
                ShortcutHint("Show it", action: .toggleScratchpad)
                ShortcutHint("Send any window", action: .moveToScratchpad)
            }
            let apps = sortedApps(in: .main)
            if apps.isEmpty {
                SettingsRow("No pinned apps", icon: "app.dashed", tint: .settingsTextMuted,
                            subtitle: "Windows you send here stay until you take them out.") {
                    EmptyView()
                }
            }
            ForEach(apps, id: \.self) { bundleID in
                appRow(bundleID, removeLabel: "Unpin from the main scratchpad")
            }
            SettingsRow("Add an app", icon: "plus.circle", divider: false) {
                Button("Choose…") { addApps(to: .main, named: "the main scratchpad") }
                    .buttonStyle(.settings)
            }
        }
    }

    private func customScratchpadCard(_ scratchpad: ScratchpadDefinition) -> some View {
        let scratchpadID = id(of: scratchpad)
        let apps = sortedApps(in: scratchpadID)
        let key = config.scratchpadKey(scratchpad.id)
        return SettingsCard {
            nameRow(scratchpad)
            SettingsRow("Key", icon: "keyboard", tint: key == nil ? .settingsTextMuted : .hyprCyan,
                        subtitle: key == nil ? "Set a key to summon this scratchpad." : nil) {
                HStack(spacing: HyprSpacing.sm) {
                    if let key {
                        KeybadgeView(bind: key, fontSize: 10.5, softKeys: true)
                        Button("Change…") { keySheetFor = scratchpad }
                            .buttonStyle(.settings)
                    } else {
                        Text("No key")
                            .font(.hyprCaption)
                            .foregroundStyle(Color.settingsTextFaint)
                        Button("Record…") { keySheetFor = scratchpad }
                            .buttonStyle(.settings)
                    }
                }
            }
            if apps.isEmpty {
                SettingsRow("No apps yet", icon: "app.dashed", tint: .settingsTextMuted,
                            subtitle: "Add the apps that live here. Every window of theirs opens in \(scratchpad.name).") {
                    EmptyView()
                }
            }
            ForEach(apps, id: \.self) { bundleID in
                appRow(bundleID, removeLabel: "Remove from \(scratchpad.name)")
            }
            SettingsRow("Add an app", icon: "plus.circle", divider: false) {
                Button("Choose…") { addApps(to: scratchpadID, named: scratchpad.name) }
                    .buttonStyle(.settings)
            }
        }
    }

    // the name sits where a card title would, in the workspace name field
    // style, at primary weight so the card reads as that scratchpad
    private func nameRow(_ scratchpad: ScratchpadDefinition) -> some View {
        HStack(spacing: HyprSpacing.md) {
            Image(systemName: "tray")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.hyprMagenta)
                .frame(width: 18)
            TextField("", text: nameBinding(scratchpad))
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.settingsText)
                .focused($focusedName, equals: scratchpad.id)
                .onSubmit { commitName(scratchpad.id) }
                .background(alignment: .leading) {
                    if (nameDrafts[scratchpad.id] ?? scratchpad.name).isEmpty {
                        Text("Name")
                            .font(.hyprBody)
                            .foregroundStyle(Color.settingsTextFaint)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Name for \(scratchpad.name)")
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                        .fill(Color.settingsBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                        .strokeBorder(Color.settingsHairline, lineWidth: 0.5)
                )
                .frame(maxWidth: 260)
            Spacer(minLength: HyprSpacing.md)
            Button("Delete…") { deleting = scratchpad }
                .buttonStyle(.settingsDestructive)
        }
        .padding(.horizontal, HyprSpacing.md)
        .padding(.vertical, HyprSpacing.sm + 1)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.settingsHairline.opacity(0.7))
                .frame(height: 1)
                .padding(.leading, HyprSpacing.md + 18 + HyprSpacing.md)
        }
    }

    private var newScratchpadCard: some View {
        SettingsCard {
            SettingsRow("New scratchpad", icon: "plus.circle", tint: .hyprMagenta,
                        subtitle: config.scratchpads.isEmpty
                            ? "Give a set of apps their own layer and key. The key brings them up together and opens any that aren't running."
                            : nil,
                        divider: false) {
                Button("Create") { createScratchpad() }
                    .buttonStyle(.settings)
            }
        }
    }

    private var scratchpadLayoutCard: some View {
        SettingsCard("Layout",
                     footer: "These apply to every scratchpad. The margin keeps the dimmed edge in view; 0% uses the whole screen. Windows that can't fit the tiled layout float either way.") {
            SettingsRow("Tile windows in scratchpads", icon: "square.grid.2x2", tint: .hyprMagenta,
                        subtitle: "Windows in a scratchpad tile in its layer instead of floating.") {
                Toggle("", isOn: $config.scratchpadTileByDefault)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
            SettingsRow("Scratchpad margin", icon: "rectangle.center.inset.filled", tint: .hyprMagenta,
                        divider: false) {
                SettingsSlider(value: Binding(get: { Double(config.scratchpadRegionInset) },
                                              set: { config.scratchpadRegionInset = CGFloat($0) }),
                               range: 0...0.15, step: 0.01, label: { String(format: "%.0f%%", $0 * 100) })
            }
        }
    }

    // MARK: scratchpad rows and actions

    private func appRow(_ bundleID: String, removeLabel: String) -> some View {
        HStack(spacing: HyprSpacing.md) {
            appIcon(bundleID)
            VStack(alignment: .leading, spacing: 2) {
                Text(appDisplayName(for: bundleID))
                    .font(.hyprBody)
                    .foregroundStyle(Color.settingsText)
                Text(bundleID)
                    .font(.hyprMonoXs)
                    .foregroundStyle(Color.settingsTextFaint)
            }
            Spacer()
            Button("Remove") { config.setHome(nil, forBundleID: bundleID) }
                .buttonStyle(.settings)
                .help(removeLabel)
                .accessibilityLabel("\(removeLabel): \(appDisplayName(for: bundleID))")
        }
        .padding(.horizontal, HyprSpacing.md)
        .padding(.vertical, HyprSpacing.sm)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.settingsHairline.opacity(0.7))
                .frame(height: 1)
                .padding(.leading, HyprSpacing.md + 18 + HyprSpacing.md)
        }
    }

    // 18 wide, the SettingsRow icon column, so names line up with row titles
    private func appIcon(_ bundleID: String) -> some View {
        Group {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
            } else {
                Image(systemName: "app").font(.system(size: 14)).foregroundStyle(Color.settingsTextFaint)
            }
        }
        .frame(width: 18, height: 18)
    }

    private func sortedApps(in scratchpad: ScratchpadID) -> [String] {
        ScratchpadSettings.apps(in: scratchpad, rules: config.windowRules).sorted {
            appDisplayName(for: $0).localizedCaseInsensitiveCompare(appDisplayName(for: $1)) == .orderedAscending
        }
    }

    private func id(of scratchpad: ScratchpadDefinition) -> ScratchpadID {
        ScratchpadID(workspace: scratchpad.id) ?? .main
    }

    // apps with no home join at once; apps homed elsewhere wait for a yes
    private func addApps(to scratchpad: ScratchpadID, named name: String) {
        let target = AppHome.scratchpad(scratchpad)
        let plan = ScratchpadSettings.planAdding(chooseApps(title: "Select Applications for \(name)"),
                                                 to: target, rules: config.windowRules)
        config.setHomes(plan.add, to: target)
        guard !plan.move.isEmpty else { return }
        let apps = plan.move.map {
            (name: appDisplayName(for: $0.bundleID),
             home: ScratchpadSettings.homeName($0.from, scratchpads: config.scratchpads,
                                               workspaceNames: config.workspaceNames))
        }
        pendingMove = PendingMove(bundleIDs: plan.move.map(\.bundleID), target: target,
                                  question: ScratchpadSettings.moveQuestion(apps: apps, to: name),
                                  detail: ScratchpadSettings.moveDetail(apps: apps))
    }

    private func createScratchpad() {
        commitName(focusedName)
        let scratchpad = config.addScratchpad()
        // after the card exists, so the field can take focus
        DispatchQueue.main.async { focusedName = scratchpad.id }
    }

    // the field edits a draft: saving each keystroke would trim a space the
    // user is still typing, and fill an emptied field with "Scratchpad"
    private func nameBinding(_ scratchpad: ScratchpadDefinition) -> Binding<String> {
        Binding(get: { nameDrafts[scratchpad.id] ?? scratchpad.name },
                set: { nameDrafts[scratchpad.id] = $0 })
    }

    private func commitName(_ id: Int?) {
        guard let id, let draft = nameDrafts.removeValue(forKey: id) else { return }
        config.renameScratchpad(id, to: draft)
    }

    private var movePresented: Binding<Bool> {
        Binding(get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }
}

/// Apps waiting on "Move them to Terminal?".
private struct PendingMove {
    let bundleIDs: [String]
    let target: AppHome
    let question: String
    let detail: String?
}
