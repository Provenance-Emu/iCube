// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Switch for the homebrew browser. Every entry point checks it, so a build that cannot ship the
/// browser (an App Store review objection) drops it by flipping this one constant.
enum HomebrewBrowser {
  static let isEnabled = true

  /// Where the catalogue comes from; shown on every screen.
  static let attribution = "Catalogue from Dolphin Depot. iCube does not host or modify these programs."

  /// How many titles each category shows on the first screen.
  static let rootSectionCount = 4

  /// Where a person reports a title that is objectionable, broken or infringing (App Review
  /// guideline 4.7.1). The same support address the website lists.
  static let reportAddress = "provenance.emu+icube-support@gmail.com"

  /// A mail draft to `reportAddress` that names the title, so the report says which one it is.
  static func reportURL(for title: HomebrewTitle) -> URL? {
    var components = URLComponents()
    components.scheme = "mailto"
    components.path = reportAddress
    let subject = "Report homebrew title: \(title.name) (\(title.slug))"
    let body = "Title: \(title.name)\nCatalogue ID: \(title.slug)\nAuthor: \(title.author)\n\nWhat is wrong with this title?\n"
    components.percentEncodedQuery = "subject=\(mailEncoded(subject))&body=\(mailEncoded(body))"
    return components.url
  }

  /// Percent-encodes everything but ASCII unreserved characters, so `+`, `&` and `=` in a title's
  /// name cannot change the draft's fields and non-ASCII names still make a valid URL.
  private static func mailEncoded(_ text: String) -> String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
  }
}
