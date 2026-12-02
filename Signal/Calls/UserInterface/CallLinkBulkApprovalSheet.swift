//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Combine
import LibSignalClient
import SignalServiceKit
import SignalUI
import UIKit

class CallLinkBulkApprovalSheet: InteractiveSheetViewController, UITableViewDelegate {
    fileprivate enum Constants {
        static let sheetHeaderBottomPadding: CGFloat = 8
        static let avatarSizeClass = ConversationAvatarView.Configuration.SizeClass.thirtySix
        static var avatarWidth: CGFloat { avatarSizeClass.size.width }
        static let avatarSpacing: CGFloat = 12

        static let denyButtonColor = UIColor.Signal.red
        static let approveButtonColor = UIColor.Signal.green
        static let selectedButtonColor = UIColor.Signal.primaryFill

        static let denyAllButtonTitle = OWSLocalizedString(
            "CALL_LINK_REQUEST_SHEET_DENY_ALL_BUTTON",
            comment: "Title for button to deny all requests to join a call.",
        )
        static let approveAllButtonTitle = OWSLocalizedString(
            "CALL_LINK_REQUEST_SHEET_APPROVE_ALL_BUTTON",
            comment: "Title for button to approve all requests to join a call.",
        )
    }

    override var interactiveScrollViews: [UIScrollView] { [tableView] }

    override var sheetBackgroundColor: UIColor {
        UIColor.Signal.secondaryBackground
    }

    override var placeOnGlassIfAvailable: Bool { true }

    typealias Request = CallLinkApprovalRequest

    private var viewModel: CallLinkApprovalViewModel
    private var subscriptions = Set<AnyCancellable>()

    // MARK: Views

    private let sheetHeader: UILabel = {
        let label = UILabel()
        label.font = .dynamicTypeHeadline
        label.textColor = .Signal.label
        label.textAlignment = .center
        label.text = OWSLocalizedString(
            "CALL_LINK_REQUEST_SHEET_HEADER",
            comment: "Header for the sheet displaying a list of requests to join a call.",
        )
        return label
    }()

    private lazy var sheetFooter: UIStackView = {
        let stackView = UIStackView()
        stackView.axis = .horizontal
        stackView.isLayoutMarginsRelativeArrangement = true
        stackView.preservesSuperviewLayoutMargins = true
        stackView.directionalLayoutMargins.top = 8
        stackView.directionalLayoutMargins.bottom = 0
        return stackView
    }()

    private lazy var tableView: UITableView = {
        let tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.delegate = self
        tableView.backgroundColor = .clear
        tableView.preservesSuperviewLayoutMargins = true
        tableView.separatorInsetReference = .fromAutomaticInsets
        tableView.separatorInset.leading = Constants.avatarWidth + Constants.avatarSpacing
        return tableView
    }()

    private lazy var tableHeader = TableHeader(frame: .zero)

    private class TableHeader: UIView {
        var requestCount: Int = 0 {
            didSet { updateText() }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)

            preservesSuperviewLayoutMargins = true
            directionalLayoutMargins.top = 36

            addSubview(label)
            label.autoPinEdgesToSuperviewMargins()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private lazy var label: UILabel = {
            let label = UILabel()
            label.font = .dynamicTypeHeadline
            label.textColor = .Signal.label
            return label
        }()

        private func updateText() {
            label.text = String.localizedStringWithFormat(
                OWSLocalizedString(
                    "CALL_LINK_REQUEST_HEADER_COUNT_%d",
                    tableName: "PluralAware",
                    comment: "Header for a table section which lists users requesting to join a call. Embeds {{ number of requests }}",
                ),
                requestCount,
            )
        }
    }

    // MARK: init

    init(viewModel: CallLinkApprovalViewModel) {
        self.viewModel = viewModel
        super.init()

        overrideUserInterfaceStyle = .dark

        contentView.addSubview(sheetHeader)
        sheetHeader.autoPinEdges(toSuperviewMarginsExcludingEdge: .bottom)

        contentView.addSubview(tableView)
        tableView.autoPinEdge(.top, to: .bottom, of: sheetHeader, withOffset: Constants.sheetHeaderBottomPadding)
        tableView.autoPinWidthToSuperview()

        let denyAllButton = UIButton(
            configuration: Self.bulkActionButtonConfiguration(
                title: Constants.denyAllButtonTitle,
                backgroundColor: .clear,
            ),
            primaryAction: UIAction { [weak self] _ in
                self?.didTapDenyAll()
            },
        )

        let approveAllButton = UIButton(
            configuration: Self.bulkActionButtonConfiguration(
                title: Constants.approveAllButtonTitle,
                backgroundColor: .Signal.accent,
            ),
            primaryAction: UIAction { [weak self] _ in
                self?.didTapApproveAll()
            },
        )

        contentView.addSubview(sheetFooter)
        sheetFooter.autoPinEdge(.top, to: .bottom, of: tableView)
        sheetFooter.autoPinEdge(toSuperviewMargin: .bottom)
        sheetFooter.autoPinWidthToSuperview()
        sheetFooter.addArrangedSubview(denyAllButton)
        sheetFooter.addArrangedSubview(.hStretchingSpacer())
        sheetFooter.addArrangedSubview(approveAllButton)

        tableView.register(RequestCell.self)

        viewModel.$requests
            .removeDuplicates()
            .sink { [weak self] requests in
                self?.updateSnapshot(requests: requests)
            }
            .store(in: &subscriptions)

        tableView
            .publisher(for: \.contentSize)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.updateSheetSize()
            }
            .store(in: &subscriptions)
    }

    private static func bulkActionButtonConfiguration(
        title: String,
        backgroundColor: UIColor,
    ) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .prominentGlass()
        } else {
            configuration = .filled()
        }
        configuration.title = title
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = backgroundColor
        configuration.baseForegroundColor = .Signal.label
        configuration.titleTextAttributesTransformer = .defaultFont(.dynamicTypeHeadlineClamped)
        configuration.contentInsets = .init(hMargin: 16, vMargin: 15) // `largeButtonContentInsets`
        return configuration
    }

    // MARK: Presentation

    private weak var fromViewController: UIViewController?

    func present(
        from viewController: UIViewController,
        dismissalDelegate: (any SheetDismissalDelegate)? = nil,
    ) {
        self.fromViewController = viewController
        self.dismissalDelegate = dismissalDelegate
        viewController.present(self, animated: true)
    }

    // MARK: Sheet sizing

    /// `minimizedHeight` doesn't animate, so don't update it after the sheet is presented.
    private var shouldUpdateMinimizedHeight = true
    private var viewHasAppeared = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.viewHasAppeared = true
    }

    private var desiredSheetHeight: CGFloat {
        InteractiveSheetViewController.Constants.handleHeight
            + contentView.layoutMargins.totalHeight
            + sheetHeader.height
            + Constants.sheetHeaderBottomPadding
            + tableView.contentSize.height
            + tableView.contentInset.totalHeight
            + sheetFooter.height
    }

    private func updateSheetSize() {
        let desiredHeight = desiredSheetHeight
        self.preferredSize = desiredHeight

        if shouldUpdateMinimizedHeight {
            self.minimizedHeight = desiredHeight
        }
        self.tableView.isScrollEnabled = self.maxHeight < desiredHeight
    }

    private lazy var preferredSize: CGFloat = self.maximumAllowedHeight()

    override func maximumPreferredHeight() -> CGFloat {
        min(preferredSize, maximumAllowedHeight())
    }

    // MARK: Actions

    private func didTapDenyAll() {
        let requestsAtTimeOfPrompt = self.viewModel.requests
        self.performWithActionSheetConfirmation(
            title: String.localizedStringWithFormat(
                OWSLocalizedString(
                    "CALL_LINK_DENY_ALL_REQUESTS_CONFIRMATION_TITLE_%ld",
                    tableName: "PluralAware",
                    comment: "Title for confirmation sheet when denying all requests to join a call.",
                ),
                requestsAtTimeOfPrompt.count,
            ),
            message: String.localizedStringWithFormat(
                OWSLocalizedString(
                    "CALL_LINK_DENY_ALL_REQUESTS_CONFIRMATION_BODY_%ld",
                    tableName: "PluralAware",
                    comment: "Body for confirmation sheet when denying all requests to join a call.",
                ),
                requestsAtTimeOfPrompt.count,
            ),
            confirmButtonTitle: Constants.denyAllButtonTitle,
        ) { [viewModel] in
            viewModel.bulkDeny(requests: requestsAtTimeOfPrompt)
        }
    }

    private func didTapApproveAll() {
        let requestsAtTimeOfPrompt = self.viewModel.requests
        guard !requestsAtTimeOfPrompt.isEmpty else {
            return self.dismiss(animated: true)
        }

        self.performWithActionSheetConfirmation(
            title: String.localizedStringWithFormat(
                OWSLocalizedString(
                    "CALL_LINK_APPROVE_ALL_REQUESTS_CONFIRMATION_TITLE_%ld",
                    tableName: "PluralAware",
                    comment: "Title for confirmation sheet when approving all requests to join a call.",
                ),
                requestsAtTimeOfPrompt.count,
            ),
            message: String.localizedStringWithFormat(
                OWSLocalizedString(
                    "CALL_LINK_APPROVE_ALL_REQUESTS_CONFIRMATION_BODY_%ld",
                    tableName: "PluralAware",
                    comment: "Body for confirmation sheet when approving all requests to join a call.",
                ),
                requestsAtTimeOfPrompt.count,
            ),
            confirmButtonTitle: Constants.approveAllButtonTitle,
        ) { [viewModel] in
            viewModel.bulkApprove(requests: requestsAtTimeOfPrompt)
        }
    }

    private func performWithActionSheetConfirmation(
        title: String,
        message: String,
        confirmButtonTitle: String,
        action: @escaping () -> Void,
    ) {
        guard let fromViewController else {
            return owsFailDebug("Missing parent view controller")
        }

        let actionSheet = ActionSheetController(
            title: title,
            message: message,
        )
        actionSheet.overrideUserInterfaceStyle = .dark
        actionSheet.addAction(.init(title: confirmButtonTitle) { _ in action() })
        actionSheet.addAction(.cancel)

        self.dismiss(animated: true) {
            fromViewController.presentActionSheet(actionSheet)
        }
    }

    // MARK: Table contents

    private typealias DiffableDataSource = UITableViewDiffableDataSource<Section, Aci>
    private typealias Snapshot = NSDiffableDataSourceSnapshot<Section, Aci>

    enum Section: Hashable {
        case requests
    }

    private lazy var dataSource = DiffableDataSource(
        tableView: self.tableView,
    ) { [weak self] tableView, indexPath, itemIdentifier in
        let cell = tableView.dequeueReusableCell(RequestCell.self)
        cell?.approvalViewModel = self?.viewModel
        cell?.rowModel = self?.rowModelsByID[itemIdentifier]
        return cell
    }

    fileprivate class RowModel: ObservableObject {
        let request: Request
        @Published var status: Status

        init(request: Request, status: Status) {
            self.request = request
            self.status = status
        }

        enum Status {
            case pending
            case approved
            case denied
        }
    }

    private var rowModels: [RowModel] = [] {
        didSet {
            rowModels.forEach { requestStatus in
                rowModelsByID[requestStatus.request.aci] = requestStatus
            }
        }
    }

    private var rowModelsByID: [Aci: RowModel] = [:]

    private func updateSnapshot(requests: [Request]) {
        let pendingRequests = requests.filter { request in
            (rowModelsByID[request.aci]?.status ?? .pending) == .pending
        }

        if self.tableHeader.requestCount != pendingRequests.count, self.viewHasAppeared {
            self.shouldUpdateMinimizedHeight = false
        }

        self.tableHeader.requestCount = pendingRequests.count

        // We want to keep users in this list after they're approved or denied,
        // so remove only pending users who are no longer in the peek info.
        let newRequests = Set(requests.map(\.aci))
        self.rowModels.removeAll { requestStatus in
            requestStatus.status == .pending && !newRequests.contains(requestStatus.request.aci)
        }

        let existingRequests = Set(self.rowModels.map(\.request.aci))
        self.rowModels += requests
            .filter { !existingRequests.contains($0.aci) }
            .map { RowModel(request: $0, status: .pending) }

        let requests = self.rowModels.map(\.request.aci)

        var snapshot = Snapshot()
        snapshot.appendSections([.requests])
        snapshot.appendItems(requests, toSection: .requests)
        dataSource.apply(snapshot)
    }

    // MARK: UITableViewDelegate

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        self.tableHeader
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard
            let aci = dataSource.itemIdentifier(for: indexPath),
            let rowModel = rowModelsByID[aci]
        else {
            return owsFailDebug("Missing request object")
        }
        viewModel.performRequestAction.send((.viewDetails, rowModel.request))
    }
}

// MARK: - RequestCell

private class RequestCell: UITableViewCell, ReusableTableViewCell {
    static var reuseIdentifier: String = "RequestCell"

    private typealias Constants = CallLinkBulkApprovalSheet.Constants
    typealias RowModel = CallLinkBulkApprovalSheet.RowModel

    var rowModel: RowModel? {
        didSet {
            loadRequestContents()
        }
    }

    var approvalViewModel: CallLinkApprovalViewModel?

    private var requestStatusSubscription: AnyCancellable?

    private var avatarView = ConversationAvatarView(
        sizeClass: Constants.avatarSizeClass,
        localUserDisplayMode: .asUser,
        badged: true,
    )

    private lazy var nameLabel: UILabel = {
        let label = UILabel()
        label.font = .dynamicTypeBodyClamped
        label.textColor = .Signal.label
        return label
    }()

    private static func approveRejectButtonConfiguration(image: UIImage) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .prominentGlass()
        } else {
            configuration = .filled()
        }
        configuration.image = image
        configuration.baseForegroundColor = .Signal.label
        configuration.contentInsets = .init(margin: 6)
        configuration.cornerStyle = .capsule
        return configuration
    }

    private lazy var denyButton = UIButton(
        configuration: RequestCell.approveRejectButtonConfiguration(image: .xBold),
        primaryAction: UIAction { [weak self] _ in
            if let request = self?.rowModel?.request {
                self?.approvalViewModel?.performRequestAction.send((.deny, request))
                self?.rowModel?.status = .denied
            }
        },
    )

    private lazy var approveButton = UIButton(
        configuration: RequestCell.approveRejectButtonConfiguration(image: .checkBold),
        primaryAction: UIAction { [weak self] _ in
            if let request = self?.rowModel?.request {
                self?.approvalViewModel?.performRequestAction.send((.approve, request))
                self?.rowModel?.status = .approved
            }
        },
    )

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        backgroundConfiguration = .clear()

        let hStack = UIStackView()
        hStack.alignment = .center
        hStack.axis = .horizontal
        hStack.spacing = 8

        hStack.addArrangedSubview(avatarView)
        hStack.setCustomSpacing(Constants.avatarSpacing, after: avatarView)

        hStack.addArrangedSubview(nameLabel)

        hStack.addArrangedSubview(denyButton)
        hStack.setCustomSpacing(16, after: denyButton)
        hStack.addArrangedSubview(approveButton)

        contentView.addSubview(hStack)
        hStack.autoPinEdgesToSuperviewMargins()

        denyButton.accessibilityLabel = OWSLocalizedString(
            "CALL_LINK_JOIN_REQUEST_DENY_BUTTON",
            comment: "Button on an action sheet to deny a request to join a call link.",
        )
        approveButton.accessibilityLabel = OWSLocalizedString(
            "CALL_LINK_JOIN_REQUEST_APPROVE_BUTTON",
            comment: "Button on an action sheet to approve a request to join a call link.",
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func loadRequestContents() {
        guard let rowModel else { return }
        avatarView.updateWithSneakyTransactionIfNecessary { configuration in
            configuration.dataSource = .address(rowModel.request.address)
        }
        nameLabel.text = rowModel.request.name

        requestStatusSubscription = rowModel.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                UIView.animate(withDuration: 0.1) {
                    self.statusDidChange(to: status)
                }
            }
    }

    private func statusDidChange(to status: RowModel.Status) {
        switch status {
        case .pending:
            denyButton.alpha = 1
            denyButton.configuration?.baseBackgroundColor = Constants.denyButtonColor

            approveButton.alpha = 1
            approveButton.configuration?.baseBackgroundColor = Constants.approveButtonColor

        case .approved:
            denyButton.alpha = 0

            approveButton.alpha = 1
            approveButton.configuration?.baseBackgroundColor = Constants.selectedButtonColor

        case .denied:
            denyButton.alpha = 1
            denyButton.configuration?.baseBackgroundColor = Constants.selectedButtonColor

            approveButton.alpha = 0
        }
    }
}

// MARK: - Previews

#if DEBUG
@available(iOS 17.0, *)
#Preview {
    SheetPreviewViewController {
        let viewModel = CallLinkApprovalViewModel()
        viewModel.requests = [
            .init(aci: .init(fromUUID: UUID()), name: "Candice"),
            .init(aci: .init(fromUUID: UUID()), name: "Sam"),
            .init(aci: .init(fromUUID: UUID()), name: "Kai"),
        ]

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            viewModel.requests.append(.init(aci: .init(fromUUID: UUID()), name: "Gerte"))
        }

        return CallLinkBulkApprovalSheet(viewModel: viewModel)
    }
}
#endif
