import PVLoadingViews
import SwiftUI

/// A delightful loading animation featuring the cute dolphin logo
struct DolphinLoadingView: View {
  let message: String
  let showMessage: Bool

  init(message: String = L("Loading..."), showMessage: Bool = true) {
    self.message = message
    self.showMessage = showMessage
  }

  var body: some View {
    LogoLoadingView(logo: Image("DolphinLogo"), tint: Color("DolphinTint"), footer: "© iCube Team", message: message, showMessage: showMessage)
  }
}

struct CompactDolphinLoader: View {
  var body: some View {
    CompactLogoLoader(logo: Image("DolphinLogo"))
  }
}

#if DEBUG
struct DolphinLoadingView_Previews: PreviewProvider {
  static var previews: some View {
    VStack(spacing: 40) {
      DolphinLoadingView(message: "Loading games...")
      CompactDolphinLoader()
    }
    .padding()
    .previewLayout(.sizeThatFits)
  }
}
#endif
