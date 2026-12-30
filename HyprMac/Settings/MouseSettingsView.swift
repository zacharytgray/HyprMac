// "Mouse" section of Settings: focus follows mouse, hover speed, the cursor
// on workspace switches, the trackpad swipe and the Hypr+drag gesture.

import SwiftUI

struct MouseSettingsView: View {
    @ObservedObject var config = UserConfig.shared
    // read on appear and whenever HyprMac comes back from System Settings
    @State private var trackpad = TrackpadGestureSettings.current()

    var body: some View {
        VStack(spacing: HyprSpacing.lg) {
            focusCard
            pointerCard
            gesturesCard
            dragInputCard
            SectionResetFooter(title: "Reset Mouse to defaults",
                               message: "Turns focus follows mouse on at Medium speed, lets switches move the cursor again and turns the trackpad swipe on, with its direction back to Inverted. Turns two-finger resizing back on.") {
                config.resetToDefaults(.mouse)
            }
        }
    }

    // low to high, plus the saved rate when it is none of them
    private var hoverOptions: [(value: Int, label: String)] {
        var options = HoverResponseRate.allCases.reversed().map { ($0.rawValue, $0.title) }
        if HoverResponseRate(rawValue: config.mouseHoverPollHz) == nil {
            options.append((config.mouseHoverPollHz, "Custom"))
        }
        return options
    }

    private var focusCard: some View {
        SettingsCard("Focus") {
            SettingsRow("Focus follows mouse", icon: "cursorarrow.motionlines",
                        subtitle: "The window under the pointer takes focus, no click needed.") {
                Toggle("", isOn: $config.focusFollowsMouse)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
            SettingsRow("Hover speed", icon: "speedometer",
                        subtitle: "\(HoverResponseRate.displayName(for: config.mouseHoverPollHz)). Higher reacts sooner.",
                        divider: false) {
                SettingsSegmented(options: hoverOptions, selection: $config.mouseHoverPollHz)
            }
            .disabled(!config.focusFollowsMouse)
            .opacity(config.focusFollowsMouse ? 1 : 0.5)
        }
    }

    private var pointerCard: some View {
        SettingsCard("Pointer") {
            SettingsRow("Keep the cursor in place on workspace switches", icon: "cursorarrow",
                        subtitle: "A switch to another display still moves it, to that display's center.",
                        divider: false) {
                Toggle("", isOn: $config.keepCursorOnWorkspaceSwitch)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
        }
    }

    private var dragInputCard: some View {
        SettingsCard("Dragging windows") {
            SettingsRow("Resize with two fingers on a trackpad", icon: "hand.draw",
                        subtitle: "Hold Hypr and slide, no press needed. Apps don't get that scroll.",
                        divider: false) {
                Toggle("", isOn: $config.dragTwoFingerResize)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            }
        }
    }

    private var gesturesCard: some View {
        SettingsCard("Gestures") {
            SettingsRow("Swipe between workspaces", icon: "hand.draw",
                        subtitle: "Three fingers sideways on the trackpad. A quick flick switches to the next workspace on the focused display. A slower swipe opens the overview there: keep sliding to pick another, and lift to switch. A three-finger swipe set up in another app, such as BetterTouchTool, also fires.") {
                Toggle("", isOn: $config.swipeBetweenWorkspaces)
                    .toggleStyle(HyprToggleStyle())
                    .labelsHidden()
            } detail: {
                if config.swipeBetweenWorkspaces {
                    HStack(spacing: 10) {
                        SettingsSegmented(options: [(SwipeDirection.natural, "Natural"), (.inverted, "Inverted")],
                                          selection: $config.swipeDirection)
                            .fixedSize()
                        Text(config.swipeDirection == .natural
                             ? "The cards move with your fingers: swipe left for the next workspace."
                             : "The selection moves with your fingers: swipe left for the one to its left.")
                            .font(.hyprCaption)
                            .foregroundStyle(Color.settingsTextMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)
                }
                if config.swipeBetweenWorkspaces, let note = trackpad.note {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(note, systemImage: "exclamationmark.circle")
                            .font(.hyprCaption)
                            .foregroundStyle(Color.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(trackpad.settingsButtonTitle) {
                            NSWorkspace.shared.open(trackpad.settingsURL)
                        }
                        .buttonStyle(.settings)
                    }
                    .padding(.top, 4)
                }
            }
            .onAppear { trackpad = .current() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                trackpad = .current()
            }
            SettingsRow("Swap tiles by dragging", icon: "hand.draw",
                        subtitle: "Hold Hypr and drag a tile by its title bar onto another, on any display.",
                        divider: false) {
                HStack(spacing: 3) {
                    HyprKeyChip(fontSize: 10)
                    KeyChip("drag", fontSize: 10, onGlass: true)
                }
            }
        }
    }
}
