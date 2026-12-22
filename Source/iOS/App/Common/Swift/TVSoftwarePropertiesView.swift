import SwiftUI

struct TVSoftwarePropertiesView: View, Identifiable {
  let id = UUID()
  let item: TVGameItem
  @Environment(\.dismiss) private var dismiss
  #if os(iOS)
  @AppStorage(VirtualConsoleFamily.enabledKey) private var virtualConsoleSkins = true
  @State private var controlsLayout: SkinFamilyOverrideStore.Choice = .auto
  #endif
  @State private var profilesVersion: Int = 0
  /// Developer, publisher and release date from the shared lookup databases, when they know the game.
  @State private var lookupInfo: GameLookupInfo?

  var body: some View {
    Group {
      #if os(iOS)
      iosBody
      #else
      tvBody
      #endif
    }
    .task(id: item.id) {
      lookupInfo = await GameLookup.live.info(gameID: item.gameID, platform: item.platform)
    }
  }

  /// The cards for what the lookup databases added; none when they do not know the game.
  @ViewBuilder private var lookupCards: some View {
    if let developer = lookupInfo?.developer { PropertyCard(title: L("Developer"), value: developer) }
    if let publisher = lookupInfo?.publisher { PropertyCard(title: L("Publisher"), value: publisher) }
    if let released = lookupInfo?.released { PropertyCard(title: L("Released"), value: released) }
    if let genres = lookupInfo?.genres { PropertyCard(title: L("Genre"), value: genres) }
  }

  #if os(iOS)
  /// iOS layout: compact header + adaptive property grid inside a NavigationStack
  private var iosBody: some View {
    NavigationStack {
      GeometryReader { proxy in
        let isCompact = proxy.size.width < 600
        let coverWidth: CGFloat = isCompact ? 140 : 220
        let columns: [GridItem] = isCompact
          ? [GridItem(.flexible(), spacing: 16)]
          : [GridItem(.flexible(), spacing: 20), GridItem(.flexible(), spacing: 20)]

        ScrollView {
          VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 16) {
              Image(uiImage: item.coverImage)
                .resizable()
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(width: coverWidth)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 10, x: 0, y: 6)

              VStack(alignment: .leading, spacing: 8) {
                Text(item.title)
                  .font(.system(size: isCompact ? 22 : 28, weight: .bold))
                  .lineLimit(3)
                Text(combinedId)
                  .font(.system(size: 14, weight: .medium))
                  .foregroundColor(.secondary)
                Toggle(L("Favorite"), isOn: Binding(get: { item.isFavorite }, set: { item.isFavorite = $0 }))
              }
              .frame(maxWidth: .infinity, alignment: .leading)
            }

            LazyVGrid(columns: columns, spacing: 12) {
              let fileSizeText = ByteCountFormatter.string(fromByteCount: Int64(item.fileSize), countStyle: .file)

              PropertyCard(title: L("Internal Name"), value: internalName)
              PropertyCard(title: L("Game ID"), value: item.gameID)

              PropertyCard(title: L("Disc"), value: String(item.discNumber + 1))
              PropertyCard(title: L("Revision"), value: String(item.revision))

              PropertyCard(title: L("Manufacturer"), value: item.makerLong)
              PropertyCard(title: L("Region"), value: item.countryName)

              lookupCards

              PropertyCard(title: L("Title ID (Hex)"), value: item.titleIDHex ?? "-")
              PropertyCard(title: L("GameTDB ID"), value: item.gametdbID)

              PropertyCard(title: L("Apploader Date"), value: item.apploaderDateString ?? "-")
              PropertyCard(title: L("File Size"), value: fileSizeText)
            }

            // Game Settings: this title's saved settings (`GameProfiles`), not a Dolphin input profile.
            VStack(alignment: .leading, spacing: 12) {
              Text(L("Game Settings")).font(.headline)
              Picker(L("Controls layout"), selection: $controlsLayout) {
                ForEach(SkinFamilyOverrideStore.Choice.allCases, id: \.self) { choice in
                  Text(choice.title).tag(choice)
                }
              }
              .pickerStyle(.menu)
              .disabled(!virtualConsoleSkins)
              .onAppear { controlsLayout = SkinFamilyOverrideStore.override(for: item) }
              .onChange(of: controlsLayout) { _, choice in
                SkinFamilyOverrideStore.set(choice, for: item)
              }
              HStack(spacing: 12) {
                if GameProfiles.shared.profile(for: item.gameID) != nil {
                  Button(L("Apply Recommended")) {
                    if let rec = GameProfiles.shared.profile(for: item.gameID) {
                      GameProfiles.shared.setProfile(rec, for: item.gameID)
                      GameProfiles.shared.applyProfileIfAvailable(for: item)
                      profilesVersion &+= 1
                    }
                  }
                  .buttonStyle(.bordered)
                }
                Toggle(L("Widescreen Hack"), isOn: Binding(get: { DOLConfigBridge.gfxWidescreenHack() }, set: { enabled in
                  // Over a running game's profile the sheet edits this run, as before; "Save as Game
                  // Settings" then stores it. Otherwise it is the global setting.
                  if TVEmulationBridge.isRunning(), GameProfiles.shared.profile(for: item.gameID)?.widescreenHack != nil {
                    DOLConfigBridge.setCurrentRunGfxWidescreenHack(enabled)
                  } else {
                    DOLConfigBridge.setGfxWidescreenHack(enabled)
                  }
                }))
              }
              // Per-game sensor bar sensitivity (SYSCONF)
              VStack(alignment: .leading) {
                HStack { Text(L("Sensor Bar Sensitivity"))
                  Spacer()
                  Text("\(DOLConfigBridge.sysconfSensorBarSensitivity())").foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { Double(DOLConfigBridge.sysconfSensorBarSensitivity()) }, set: { DOLConfigBridge.setSysconfSensorBarSensitivity(Int($0.rounded())) }), in: 1 ... 5, step: 1)
              }
              // Shader preset chooser with preview
              HStack {
                NavigationLink(destination: ShaderPickerView(selectedPresetPath: Binding(get: { ShaderQuickApply.currentPath }, set: { UserDefaults.standard.set($0, forKey: "shader_preset_path")
                  NotificationCenter.default.post(name: Notification.Name("DOLShaderSettingsDidChange"), object: nil)
                }))) {
                  Text(L("Shader Preset"))
                  Spacer()
                  Text(ShaderQuickApply.currentPath?.split(separator: "/").last.map(String.init) ?? L("None")).foregroundStyle(.secondary)
                }
              }
              Divider()
              HStack(spacing: 12) {
                Button(L("Save as Game Settings")) {
                  let snap = GameProfiles.shared.buildProfileFromCurrentSettings()
                  GameProfiles.shared.setProfile(snap, for: item.gameID)
                  GameProfiles.shared.applyProfileIfAvailable(for: item)
                  profilesVersion &+= 1
                }
                .buttonStyle(.borderedProminent)
                Button(L("Clear Game Settings")) {
                  GameProfiles.shared.clearProfile(for: item.gameID)
                  // Force update for the toggles and pickers to reflect cleared state
                  DOLConfigBridge.clearCurrentRunGfxWidescreenHack()
                  profilesVersion &+= 1
                }
                .buttonStyle(.bordered)
                if GameProfiles.shared.hasSavedProfile(for: item.gameID) {
                  Text(L("Saved")).font(.caption).foregroundStyle(.secondary)
                }
              }
              // Optional diff view
              if let prof = GameProfiles.shared.profile(for: item.gameID) {
                let diff = GameProfiles.shared.diffCurrentSettings(from: prof)
                if !diff.isEmpty {
                  VStack(alignment: .leading, spacing: 6) {
                    Text(L("Differences from Saved Settings")).font(.subheadline).foregroundStyle(.secondary)
                    ForEach(Array(diff.enumerated()), id: \.offset) { pair in
                      let row = pair.element
                      HStack { Text(row.0)
                        Spacer()
                        Text(row.1).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(row.2).foregroundStyle(.secondary)
                      }
                    }
                  }
                }
              }
            }
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .id(profilesVersion)
          }
          .padding(16)
        }
        .background(
          Image(uiImage: item.coverImage)
            .resizable()
            .scaledToFill()
            .blur(radius: 20)
            .opacity(0.35)
            .ignoresSafeArea()
        )
      }
      .navigationTitle(L("Properties"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .navigationBarTrailing) { Button(L("Done")) { dismiss() } }
      }
    }
  }
  #endif

  /// tvOS layout preserved from previous implementation
  private var tvBody: some View {
    // Background composed as a single view and applied via .background to avoid ZStack ordering issues
    let backgroundView = Image(uiImage: item.coverImage)
      .resizable()
      .scaledToFill()
      .blur(radius: 25)
      .opacity(0.8)
      .ignoresSafeArea()
      .allowsHitTesting(false)

    return ScrollView {
      HStack(spacing: 80) {
        // Left: Game cover with shadow (mirroring PauseMenuView)
        VStack(alignment: .leading, spacing: 16) {
          Image(uiImage: item.coverImage)
            .resizable()
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .frame(width: 220, height: 330)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.6), radius: 20, x: 0, y: 10)

          // Optional: small ID under the cover (like Pause)
          VStack(alignment: .leading, spacing: 6) {
            Text(item.title)
              .font(.system(size: 24, weight: .bold))
              .foregroundColor(.white)
              .lineLimit(2)
            Text(item.gameID)
              .font(.system(size: 14, weight: .medium))
              .foregroundColor(.white.opacity(0.7))
          }
        }
        .frame(width: 220)

        // Right: Title + rounded container with property grid
        VStack(alignment: .leading, spacing: 24) {
          VStack(alignment: .leading, spacing: 8) {
            Text(item.title)
              .font(.system(size: 44, weight: .bold))
              .foregroundColor(.white)
              .lineLimit(2)
              .minimumScaleFactor(0.8)
            Text(combinedId)
              .font(.system(size: 16, weight: .medium))
              .foregroundColor(.white.opacity(0.7))
          }

          VStack(alignment: .leading, spacing: 12) {
            // Prepare formatted values
            let fileSizeText = ByteCountFormatter.string(fromByteCount: Int64(item.fileSize), countStyle: .file)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 20), GridItem(.flexible(), spacing: 20)], spacing: 16) {
              // Core identifiers
              PropertyCard(title: L("Internal Name"), value: internalName)
              PropertyCard(title: L("Game ID"), value: item.gameID)

              // Disc/Revision
              PropertyCard(title: L("Disc"), value: String(item.discNumber + 1))
              PropertyCard(title: L("Revision"), value: String(item.revision))

              // Publisher/Manufacturer and Region
              PropertyCard(title: L("Manufacturer"), value: item.makerLong)
              PropertyCard(title: L("Region"), value: item.countryName)

              lookupCards

              // IDs
              PropertyCard(title: L("Title ID (Hex)"), value: item.titleIDHex ?? "-")
              PropertyCard(title: L("GameTDB ID"), value: item.gametdbID)

              // Other
              PropertyCard(title: L("Apploader Date"), value: item.apploaderDateString ?? "-")
              PropertyCard(title: L("File Size"), value: fileSizeText)
            }
          }
        }
        .frame(maxWidth: 900, alignment: .leading)
      }
      .padding(.horizontal, 60)
      .padding(.vertical, 50)
    }
    .background(backgroundView)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay(alignment: .topTrailing) {
      Button(L("Close")) { dismiss() }
        .buttonStyle(.borderedProminent)
        .padding(24)
    }
    #if os(tvOS)
    .onExitCommand {
      dismiss()
    }
    #endif
  }

  private var internalName: String {
    let name = item.title
    let disc = item.discNumber
    let rev = item.revision
    if disc > 0 {
      return "\(name) (Disc \(disc + 1), Revision \(rev))"
    } else {
      return "\(name) (Revision \(rev))"
    }
  }

  private var combinedId: String {
    if let titleHex = item.titleIDHex, !titleHex.isEmpty {
      return "\(item.gameID) (\(titleHex))"
    }
    return item.gameID
  }
}

// MARK: - Property Card Component

private struct PropertyCard: View {
  let title: String
  let value: String

  var body: some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.system(size: 14, weight: .medium))
          .foregroundColor(.white.opacity(0.7))
          .textCase(.uppercase)

        Text(value)
          .font(.system(size: 16, weight: .semibold))
          .foregroundColor(.white)
          .multilineTextAlignment(.leading)
          .lineLimit(3)
      }

      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(.white.opacity(0.05))
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(.white.opacity(0.1), lineWidth: 1)
        )
    )
    .shadow(color: .black.opacity(0.2), radius: 8, x: 0, y: 4)
  }
}
