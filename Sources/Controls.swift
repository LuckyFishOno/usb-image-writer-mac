import AppKit

// MARK: - UI building blocks

let pageColor = NSColor(calibratedRed: 0.961, green: 0.961, blue: 0.969, alpha: 1)
let lineColor = NSColor(calibratedWhite: 0.87, alpha: 1)

// MARK: - PageView

final class PageView: NSView {

  // MARK: Lifecycle

  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  var onDrop: ((URL) -> Void)?
  var canDrop: () -> Bool = { true }

  override func draw(_ r: NSRect) {
    pageColor.setFill()
    r.fill()
  }

  func url(_ info: NSDraggingInfo) -> URL? {
    info.draggingPasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    )?.first as? URL
  }

  override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
    canDrop() && url(info) != nil ? .copy : []
  }

  override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
    guard canDrop(), let u = url(info) else { return false }
    onDrop?(u)
    return true
  }

}

// MARK: - CardView

final class CardView: NSView {
  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
    NSColor.white.setFill()
    p.fill()
    lineColor.setStroke()
    p.stroke()
  }
}

// MARK: - DropZone

final class DropZone: NSView {
  var onClick: (() -> Void)?

  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
    NSColor(calibratedWhite: 0.985, alpha: 1).setFill()
    p.fill()
    p.setLineDash([5, 4], count: 2, phase: 0)
    p.lineWidth = 1.2
    NSColor(calibratedWhite: 0.78, alpha: 1).setStroke()
    p.stroke()
  }

  override func mouseDown(with _: NSEvent) {
    onClick?()
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

// MARK: - Pill

final class Pill: NSView {

  // MARK: Lifecycle

  init(_ s: String) {
    text = NSAttributedString(
      string: s,
      attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.controlAccentColor]
    )
    super.init(frame: .zero)
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  let text: NSAttributedString

  override var intrinsicContentSize: NSSize {
    NSSize(width: ceil(text.size().width) + 14, height: 18)
  }

  override func draw(_: NSRect) {
    NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    text.draw(at: NSPoint(x: 7, y: (bounds.height - text.size().height) / 2))
  }

}

// MARK: - StepBadge

final class StepBadge: NSView {

  // MARK: Lifecycle

  init(_ number: Int, done: Bool) {
    self.number = number
    self.done = done
    super.init(frame: .zero)
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  let number: Int
  let done: Bool

  override var intrinsicContentSize: NSSize {
    NSSize(width: 20, height: 20)
  }

  override func draw(_: NSRect) {
    let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
    if done {
      NSColor.controlAccentColor.setFill()
      circle.fill()
    } else {
      NSColor(calibratedWhite: 0.6, alpha: 1).setStroke()
      circle.lineWidth = 1.2
      circle.stroke()
    }
    let s = NSAttributedString(
      string: done ? "✓" : "\(number)",
      attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .bold),
        .foregroundColor: done
          ? NSColor.white
          : NSColor(calibratedWhite: 0.4, alpha: 1),
      ]
    )
    s.draw(at: NSPoint(x: (bounds.width - s.size().width) / 2, y: (bounds.height - s.size().height) / 2))
  }

}

// MARK: - OptionRow

final class OptionRow: NSView {
  var selected = false
  var enabled = true
  var onClick: (() -> Void)?

  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
    if selected {
      NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
      p.fill()
    }
    (selected ? NSColor.controlAccentColor : lineColor).setStroke()
    p.lineWidth = selected ? 1.5 : 1
    p.stroke()
    let c = NSRect(x: 14, y: bounds.height - 30, width: 16, height: 16)
    let ring = NSBezierPath(ovalIn: c)
    if selected {
      NSColor.controlAccentColor.setFill()
      ring.fill()
      NSColor.white.setFill()
      NSBezierPath(ovalIn: c.insetBy(dx: 5, dy: 5)).fill()
    } else {
      NSColor.white.setFill()
      ring.fill()
      NSColor(calibratedWhite: 0.7, alpha: 1).setStroke()
      ring.lineWidth = 1
      ring.stroke()
    }
  }

  override func mouseDown(with _: NSEvent) {
    if enabled {
      onClick?()
    }
  }

  override func resetCursorRects() {
    if enabled {
      addCursorRect(bounds, cursor: .pointingHand)
    }
  }

  override func isAccessibilityElement() -> Bool {
    true
  }

  override func accessibilityRole() -> NSAccessibility.Role? {
    .radioButton
  }

  override func accessibilityValue() -> Any? {
    selected
  }

  override func accessibilityPerformPress() -> Bool {
    if enabled {
      onClick?()
    }
    return enabled
  }
}

func label(_ s: String, _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor) -> NSTextField {
  let f = NSTextField(labelWithString: s)
  f.font = .systemFont(ofSize: size, weight: weight)
  f.textColor = color
  return f
}

func wrapping(_ s: String, _ width: CGFloat, _ size: CGFloat = 12, _ color: NSColor = .secondaryLabelColor) -> NSTextField {
  let f = NSTextField(wrappingLabelWithString: s)
  f.font = .systemFont(ofSize: size)
  f.textColor = color
  f.preferredMaxLayoutWidth = width
  f.translatesAutoresizingMaskIntoConstraints = false
  f.widthAnchor.constraint(equalToConstant: width).isActive = true
  return f
}

func symbol(_ name: String, _ color: NSColor, _ size: CGFloat = 14) -> NSImageView {
  let v = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(
    pointSize: size,
    weight: .medium
  )) ?? NSImage())
  v.contentTintColor = color
  v.setContentHuggingPriority(.required, for: .horizontal)
  return v
}

func levelSymbol(_ level: Level?) -> (String, NSColor) {
  switch level {
  case .ok: return ("checkmark.circle.fill", .systemGreen)
  case .warn: return ("exclamationmark.triangle.fill", .systemOrange)
  case .bad: return ("xmark.octagon.fill", .systemRed)
  case .info: return ("info.circle.fill", .systemBlue)
  case nil: return ("arrow.right.circle", .secondaryLabelColor)
  }
}

func vstack(_ views: [NSView], _ spacing: CGFloat, _ alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
  let s = NSStackView(views: views)
  s.orientation = .vertical
  s.spacing = spacing
  s.alignment = alignment
  return s
}

func hstack(_ views: [NSView], _ spacing: CGFloat, _ alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
  let s = NSStackView(views: views)
  s.orientation = .horizontal
  s.spacing = spacing
  s.alignment = alignment
  return s
}

func pin(_ child: NSView, in parent: NSView, _ inset: NSEdgeInsets) {
  child.translatesAutoresizingMaskIntoConstraints = false
  parent.addSubview(child)
  NSLayoutConstraint.activate([
    child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset.left),
    child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset.right),
    child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset.top),
    child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset.bottom),
  ])
}

func spacer() -> NSView {
  let v = NSView()
  v.setContentHuggingPriority(.defaultLow, for: .horizontal)
  return v
}
