//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class GroupDataDeletionUnsupportedMembersView: UIView {
    struct Member {
        let name: String
        let avatarDataSource: ConversationAvatarDataSource
    }

    private static let maxListHeight: CGFloat = 240

    init(members: [Member]) {
        super.init(frame: .zero)

        let tableView = MemberTableView(members: members)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tableView)

        let rowHeight = MemberCell.rowHeight
        tableView.rowHeight = rowHeight

        let contentHeight = rowHeight * CGFloat(members.count)
        let listHeight = if contentHeight <= Self.maxListHeight {
            contentHeight
        } else {
            (floor(Self.maxListHeight / rowHeight) - 0.5) * rowHeight
        }

        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: topAnchor),
            tableView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            tableView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tableView.heightAnchor.constraint(equalToConstant: listHeight),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private class MemberTableView: UITableView, UITableViewDataSource {
    typealias Member = GroupDataDeletionUnsupportedMembersView.Member

    private let members: [Member]

    init(members: [Member]) {
        self.members = members

        super.init(frame: .zero, style: .plain)

        dataSource = self
        backgroundColor = .clear
        separatorStyle = .none
        allowsSelection = false
        alwaysBounceVertical = false

        register(MemberCell.self, forCellReuseIdentifier: MemberCell.reuseIdentifier)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return members.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(MemberCell.self, for: indexPath)
        if let member = members[safe: indexPath.row] {
            cell.configure(member: member)
        } else {
            owsFailDebug("Unexpected indexPath")
        }
        return cell
    }
}

private class MemberCell: UITableViewCell, ReusableTableViewCell {
    static let reuseIdentifier = "GroupDataDeletionUnsupportedMemberCell"

    private static let avatarDiameter: CGFloat = 32
    private static let verticalMargin: CGFloat = 8

    static var rowHeight: CGFloat {
        max(avatarDiameter, ceil(UIFont.dynamicTypeBody.lineHeight)) + 2 * verticalMargin
    }

    private let avatarView = ConversationAvatarView(sizeClass: .thirtyTwo, localUserDisplayMode: .asUser, badged: false)
    private let nameLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        backgroundColor = .clear
        selectionStyle = .none

        nameLabel.font = .dynamicTypeBody
        nameLabel.textColor = UIColor.Signal.label
        nameLabel.lineBreakMode = .byTruncatingTail

        let stackView = UIStackView(arrangedSubviews: [avatarView, nameLabel])
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 12
        contentView.addSubview(stackView)

        contentView.preservesSuperviewLayoutMargins = false
        contentView.insetsLayoutMarginsFromSafeArea = false
        contentView.layoutMargins = UIEdgeInsets(top: Self.verticalMargin, leading: 12, bottom: Self.verticalMargin, trailing: 12)
        stackView.autoPinEdgesToSuperviewMargins()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(member: GroupDataDeletionUnsupportedMembersView.Member) {
        nameLabel.text = member.name
        avatarView.updateWithSneakyTransactionIfNecessary { config in
            config.dataSource = member.avatarDataSource
        }
    }
}
