// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import PVOnboarding
import PVOnboardingCore
import SkinKitWidgets
import SwiftUI

/// The first thing a new user sees: the animated room, the About screen's moving logo and the three ways forward
/// (add a game, add a remote source, later), with the fork's credit underneath. Full screen over the empty library.
/// Tall screens stack it in one column; a landscape phone and the TV put the hero beside the actions.
struct LibraryWelcomeView: View {
  let onImport: () -> Void
  let onAddSource: () -> Void
  let onDismiss: () -> Void

  #if os(tvOS)
  private enum Action: Hashable { case importGame, addSource, later }
  @FocusState private var focused: Action?
  #else
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  #endif

  var body: some View {
    ZStack {
      ICubeRoom(style: .animated)
      SwimmingDolphinsView(count: 3, direction: .leftToRight, maxSize: 120, opacity: 0.14)
        .allowsHitTesting(false)
      layout
        .padding(.horizontal, ICubeDesign.Spacing.l.rawValue)
        .padding(.vertical, ICubeDesign.Spacing.m.rawValue)
    }
    #if os(tvOS)
    .defaultFocus($focused, .importGame)
    #endif
  }

  @ViewBuilder private var layout: some View {
    if usesColumns {
      HStack(spacing: ICubeDesign.Welcome.columnGap) {
        hero
          .frame(maxWidth: ICubeDesign.Welcome.columnWidth)
        VStack(spacing: ICubeDesign.Spacing.m.rawValue) {
          actions
          credit
        }
        .frame(maxWidth: ICubeDesign.Welcome.columnWidth)
        #if os(tvOS)
        .focusSection()
        #endif
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      // A small phone, or a large text size, scrolls instead of clipping.
      ViewThatFits(in: .vertical) {
        column
        ScrollView { column }
      }
    }
  }

  private var usesColumns: Bool {
    #if os(tvOS)
    true
    #else
    verticalSizeClass == .compact
    #endif
  }

  private var column: some View {
    VStack(spacing: ICubeDesign.Spacing.l.rawValue) {
      hero
      actions
      credit
    }
    .frame(maxWidth: ICubeDesign.Welcome.columnWidth)
    .frame(maxWidth: .infinity)
  }

  private var hero: some View {
    VStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      ICubeAnimatedLogo(height: ICubeDesign.Logo.welcomeHeight)
      Text(L("Welcome to iCube"))
        .icubeText(.title)
        .foregroundStyle(ICubeDesign.titleGradient)
        .multilineTextAlignment(.center)
      Text(L("Get started by importing a game or adding a remote source."))
        .icubeText(.body)
        .foregroundStyle(ICubeDesign.color(.textSecondary))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var actions: some View {
    VStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      #if os(tvOS)
      // tvOS has no document picker: games arrive through the upload page.
      WelcomeActionCard(title: L("Upload via Wi-Fi…"), detail: L("Send games from a browser on the same Wi-Fi."),
                        systemImage: "wifi", isPrimary: true, action: onImport)
        .focused($focused, equals: .importGame)
      WelcomeActionCard(title: L("Add Remote Source"), detail: L("Browse games on a network share."),
                        systemImage: "externaldrive.badge.plus", isPrimary: false, action: onAddSource)
        .focused($focused, equals: .addSource)
      #else
      WelcomeActionCard(title: L("Import Game"), detail: L("Add ROMs from Files or other apps."),
                        systemImage: "square.and.arrow.down", isPrimary: true, action: onImport)
      WelcomeActionCard(title: L("Add Remote Source"), detail: L("Browse games on a network share."),
                        systemImage: "externaldrive.badge.plus", isPrimary: false, action: onAddSource)
      #endif
      laterButton
    }
  }

  @ViewBuilder private var laterButton: some View {
    #if os(tvOS)
    Button(action: onDismiss) {
      Text(L("Maybe Later"))
        .icubeText(.nav)
        .foregroundStyle(ICubeDesign.color(.textSecondary))
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(ICubeRowButtonStyle())
    .focused($focused, equals: .later)
    #else
    Button(action: onDismiss) {
      Text(L("Maybe Later"))
        .icubeText(.nav)
        .foregroundStyle(ICubeDesign.color(.textSecondary))
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: ICubeDesign.IconBadge.size)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    #endif
  }

  /// iCube is a downstream fork; credit the projects it builds on.
  private var credit: some View {
    VStack(spacing: ICubeDesign.Spacing.xxs.rawValue) {
      Text(L("iCube is a fork of DolphiniOS, based on the Dolphin emulator."))
        .icubeText(.detail)
        .foregroundStyle(ICubeDesign.color(.textTertiary))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      #if os(iOS)
      HStack(spacing: ICubeDesign.Spacing.m.rawValue) {
        if let url = URL(string: "https://dolphinios.oatmealdome.me") {
          Link("DolphiniOS", destination: url)
        }
        if let url = URL(string: "https://dolphin-emu.org") {
          Link("Dolphin", destination: url)
        }
      }
      .icubeText(.detail)
      .fontWeight(.semibold)
      .tint(ICubeDesign.color(.accent))
      #endif
    }
  }
}

/// One way forward: an icon badge, a one-line title and a detail line on the card surface. The primary card's
/// badge is filled with the accent; the others are tinted.
private struct WelcomeActionCard: View {
  let title: String
  let detail: String
  let systemImage: String
  let isPrimary: Bool
  let action: () -> Void

  #if os(tvOS)
  private static let badgeSize = ICubeDesign.TileBadge.size
  private static let glyphFont = ICubeDesign.TileBadge.glyphFont(prominent: false)
  #else
  private static let badgeSize = ICubeDesign.IconBadge.size
  private static let glyphFont = ICubeDesign.standard.font(.body).weight(.semibold)
  #endif

  var body: some View {
    Button(action: action) {
      HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
        badge
        VStack(alignment: .leading, spacing: ICubeDesign.Spacing.xxs.rawValue) {
          Text(title)
            .icubeText(.body)
            .fontWeight(.semibold)
            .foregroundStyle(ICubeDesign.color(.textPrimary))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
          Text(detail)
            .icubeText(.detail)
            .foregroundStyle(ICubeDesign.color(.textSecondary))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right")
          .icubeText(.detail)
          .fontWeight(.semibold)
          .foregroundStyle(ICubeDesign.color(.textTertiary))
      }
      .padding(ICubeDesign.Spacing.m.rawValue)
      .frame(maxWidth: .infinity, alignment: .leading)
      .icubeCardSurface(cornerRadius: ICubeDesign.Card.rowCornerRadius)
      .consoleWidget(.card)
      .contentShape(RoundedRectangle(cornerRadius: ICubeDesign.Card.rowCornerRadius, style: .continuous))
    }
    .buttonStyle(ICubeCardButtonStyle())
  }

  private var badge: some View {
    let accent = ICubeDesign.color(.accent)
    return RoundedRectangle(cornerRadius: ICubeDesign.Radius.small.rawValue, style: .continuous)
      .fill(isPrimary ? accent : accent.opacity(ICubeDesign.IconBadge.tintOpacity))
      .frame(width: Self.badgeSize, height: Self.badgeSize)
      .overlay {
        Image(systemName: systemImage)
          .font(Self.glyphFont)
          .foregroundStyle(isPrimary ? Color.white : accent)
      }
  }
}

/// The empty library's heading, in the welcome's language: the moving logo over a title and a message.
struct LibraryEmptyHeader: View {
  let title: String
  let message: String

  var body: some View {
    VStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      ICubeAnimatedLogo(height: ICubeDesign.Logo.emptyStateHeight)
      Text(title)
        .icubeText(.title)
        .foregroundStyle(ICubeDesign.titleGradient)
        .multilineTextAlignment(.center)
      Text(message)
        .icubeText(.body)
        .foregroundStyle(ICubeDesign.color(.textSecondary))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: ICubeDesign.Welcome.columnWidth)
  }
}

struct ICubeSetup: View {
  let session: FlowCoordinator
  let discover: () -> Void
  let onImport: () -> Void
  let onSource: () -> Void
  let onFinish: () -> Void
  var replay = false
  @State var share = true
  @State var sync = CloudSyncCoordinator.shared.isEnabled

  static func makeSession(hasGames: Bool, replay: Bool = false) -> FlowCoordinator {
    let cloud = CloudSyncCoordinator.shared.unavailableReason == nil && FileManager.default.ubiquityIdentityToken != nil
    return FlowCoordinator(.setup(steps: [
      FlowStep(id: "devices.upgrade", kind: .whatsNew(.running), condition: { $0.previousVersion == nil }),
      FlowStep(id: "welcome", kind: .onboarding),
      FlowStep(id: "saves", kind: .onboarding, condition: { _ in cloud }),
      FlowStep(id: "devices", kind: .onboarding),
      FlowStep(id: "performance", kind: .onboarding),
      FlowStep(id: "games", kind: .onboarding, needsLocalNetwork: true)
    ], prefix: "iCube.setup", legacyKey: "onboarding_seen_v1", hasPriorData: hasGames, replay: replay))
  }

  var body: some View {
    FlowHost(session, onFinish: onFinish) { step, flow in
      switch step.id {
      case "welcome":
        FlowPage(flow, symbol: "cube", title: L("Welcome to iCube"),
                 detail: L("Set up saves and nearby libraries, then add your first game."))
      case "saves":
        FlowPage(flow, symbol: "icloud", title: L("Keep your saves"),
                 detail: L("Sync saves, states and settings across your devices."),
                 onContinue: { CloudSyncCoordinator.shared.isEnabled = sync }) {
          Toggle(L("iCloud Sync"), isOn: $sync)
        }
      case "devices", "devices.upgrade":
        FlowPage(flow, symbol: "network", title: L("Your devices"),
                 detail: L("Find libraries on your local network. Sharing lets paired devices browse and copy your games."),
                 onContinue: {
                   let selection = share
                   if selection {
                     flow.allowLocalNetwork()
                     discover()
                   }
                   if selection != ContinuityManager.shared.sharesLibrary {
                     Task { await ContinuityManager.shared.setSharesLibrary(selection) }
                   }
                 }) {
          Toggle(L("Share My Library"), isOn: $share)
          Text(ContinuityManager.transportSecurityNotice)
        }
        .onAppear {
          if step.id == "devices.upgrade" || replay {
            share = ContinuityManager.shared.sharesLibrary
          }
        }
      case "performance":
        FlowPage(flow, symbol: "speedometer", title: L("Performance"),
                 detail: L("Start with the default graphics settings. If a game runs slowly, try lowering the internal resolution before changing other options."))
      case "games" where replay:
        FlowPage(flow, symbol: "plus.circle", title: L("Add games"),
                 detail: L("Return to the library to add a remote source or upload games over Wi-Fi."), primary: L("Done"))
      default:
        LibraryWelcomeView(onImport: {
                             onImport()
                             flow.next()
                           },
                           onAddSource: {
                             onSource()
                             flow.next()
                           }, onDismiss: { flow.next() })
          .onAppear(perform: discover)
      }
    }
  }
}

struct ICubeSetupReplay: View {
  @State private var session = ICubeSetup.makeSession(hasGames: false, replay: true)
  @Environment(\.dismiss) private var dismiss
  @Environment(\.settingsPaneBack) private var paneBack
  @State private var finished = false

  var body: some View {
    if finished {
      // A sidebar leaf stays mounted when focus returns to the sidebar.
      Button(L("Setup Guide")) {
        session = ICubeSetup.makeSession(hasGames: false, replay: true)
        finished = false
      }
    } else {
      ICubeSetup(session: session, discover: {}, onImport: {}, onSource: {},
                 onFinish: finish, replay: true, share: ContinuityManager.shared.sharesLibrary)
    }
  }

  private func finish() {
    guard paneBack != nil else {
      dismiss()
      return
    }
    finished = true
    #if os(tvOS)
    paneBack?()
    #endif
  }
}
