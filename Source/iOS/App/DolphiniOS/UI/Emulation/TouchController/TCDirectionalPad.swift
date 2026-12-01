// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UIKit

class TCDirectionalPad: UIView {
  #if os(iOS)
  let hapticGenerator = UIImpactFeedbackGenerator(style: .medium)
  #endif

  var dpadNoPressed: UIImage?
  var dpadOnePressed: UIImage?
  var dpadTwoPressed: UIImage?

  @IBInspectable var directionalPadType: Int = 6 // default: GC D-Pad

  var port: Int = 0
  var isPressed: Bool = false

  override init(frame: CGRect) {
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  override func awakeFromNib() {
    super.awakeFromNib()
    sharedInit()
  }

  func sharedInit() {
    // Load image
    dpadNoPressed = getImage(imageName: "gcwii_dpad")
    dpadOnePressed = getImage(imageName: "gcwii_dpad_pressed_one_direction")
    dpadTwoPressed = getImage(imageName: "gcwii_dpad_pressed_two_directions")

    // Create the image view
    let imageView = UIImageView(frame: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
    imageView.image = dpadNoPressed
    imageView.center = convert(center, from: superview)
    imageView.isUserInteractionEnabled = true

    let pressHandler = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
    pressHandler.minimumPressDuration = 0
    imageView.addGestureRecognizer(pressHandler)

    addSubview(imageView)

    // Set background color to transparent
    backgroundColor = UIColor.clear
  }

  func getImage(imageName: String) -> UIImage {
    // In Interface Builder, the default bundle is not Dolphin's, so we must specify
    // the bundle for the image to load correctly
    return UIImage(named: imageName, in: Bundle(for: type(of: self)), compatibleWith: nil)!
  }

  @objc func handleLongPress(gesture: UILongPressGestureRecognizer) {
    guard let imageView = gesture.view as? UIImageView else { return }
    let point = gesture.location(in: self)
    var buttonPresses: [Bool] = [false, false, false, false]

    // Defect #7: a system-cancelled touch (interruption, overlay rebuild under the
    // finger) reports .cancelled/.failed, not .ended; treating those the same as
    // .ended releases the pad instead of leaving the last-pressed direction held.
    if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
      imageView.image = dpadNoPressed
      isPressed = false
    } else {
      if !isPressed {
        #if os(iOS)
        hapticGenerator.impactOccurred()
        #endif
        isPressed = true
      }

      // Get button boundary
      let buttonBounds = gesture.view!.frame.width / 3

      // Up
      if point.y <= buttonBounds {
        buttonPresses[0] = true
      } else if point.y >= buttonBounds * 2 { // Down
        buttonPresses[1] = true
      }

      // Left
      if point.x <= buttonBounds {
        buttonPresses[2] = true
      } else if point.x >= buttonBounds * 2 { // Right
        buttonPresses[3] = true
      }

      var rotation: CGFloat = 0

      // TODO: is there a better way to structure this?
      // Left and Up
      if buttonPresses[2], buttonPresses[0] {
        imageView.image = dpadTwoPressed
        rotation = 0
      } else if buttonPresses[0], buttonPresses[3] { // Up and Right
        imageView.image = dpadTwoPressed
        rotation = 90
      } else if buttonPresses[3], buttonPresses[1] { // Right and Down
        imageView.image = dpadTwoPressed
        rotation = 180
      } else if buttonPresses[1], buttonPresses[2] { // Down and Left
        imageView.image = dpadTwoPressed
        rotation = 270
      } else if buttonPresses[0] { // Up
        imageView.image = dpadOnePressed
        rotation = 0
      } else if buttonPresses[1] { // Down
        imageView.image = dpadOnePressed
        rotation = 180
      } else if buttonPresses[2] { // Left
        imageView.image = dpadOnePressed
        rotation = 270
      } else if buttonPresses[3] { // Right
        imageView.image = dpadOnePressed
        rotation = 90
      } else {
        imageView.image = dpadNoPressed
      }

      let radians = rotation * (CGFloat.pi / 180)
      imageView.transform = CGAffineTransform.identity.rotated(by: radians)
    }

    #if os(iOS)
    // Send button values
    for (i, press) in buttonPresses.enumerated() {
      TCManagerInterface.setButtonStateFor(directionalPadType + i, controller: port, state: press)
    }
    #endif
  }
}
