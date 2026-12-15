//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit

public class BetaLabel: UIView {

    private enum Constants {
        static let insets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        static let spacingAfterTitle: CGFloat = 8
    }

    public init() {
        super.init(frame: .zero)

        backgroundColor = .Signal.secondaryFill

        let label = UILabel()
        label.text = CommonStrings.betaLabel
        label.font = .dynamicTypeFootnoteClamped.semibold()
        label.textColor = .Signal.secondaryLabel
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: Constants.insets.top),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Constants.insets.bottom),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Constants.insets.leading),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Constants.insets.trailing),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    public static func append(after view: UIView) -> UIView {
        let stack = UIStackView(arrangedSubviews: [view, BetaLabel()])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = Constants.spacingAfterTitle
        return stack
    }
}
