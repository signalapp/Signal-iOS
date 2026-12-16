//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import BonMot
import SignalServiceKit

public protocol OWSTableViewControllerDelegate: AnyObject {
    func tableViewWillBeginDragging(_ tableView: UITableView)
}

// This class offers a convenient way to build table views
// when performance is not critical, e.g. when the table
// only holds a screenful or two of cells and it's safe to
// retain a view model for each cell in memory at all times.
open class OWSTableViewController2: OWSViewController, OWSNavigationChildController, OWSTableViewDelegate,
    UITableViewDataSource, UITableViewDelegate
{
    public weak var delegate: OWSTableViewControllerDelegate?

    public var contents: OWSTableContents {
        get {
            _contents
        }
        set {
            _contents = newValue
            applyContents()
        }
    }

    private var _contents = OWSTableContents()

    public func setContents(_ contents: OWSTableContents, shouldReload: Bool = true) {
        _contents = contents
        applyContents(shouldReload: shouldReload)
    }

    open var tableViewStyle: UITableView.Style { .insetGrouped }

    public lazy var tableView: UITableView = {
        let tableView = OWSTableView(frame: .zero, style: tableViewStyle)
        tableView.tableViewDelegate = self
        return tableView
    }()

    private lazy var topHeaderView = topHeader()

    /// View to be displayed above scrollable content, fixed in place.
    /// View will be pinned to the top, leading and trailing edges of the view controller's root view.
    /// Callers should use view's layout margins to constrain its contents.
    /// Alternatively, callers could wrap content using `OWSTableViewController2.buildHeaderFooterView(for:...)`
    open func topHeader() -> UIView? { nil }

    private lazy var bottomFooterView = bottomFooter()

    public final var bottomFooterHeight: CGFloat { bottomFooterView?.height ?? 0 }

    /// View to be displayed below scrollable content, fixed in place.
    /// View will be pinned to the bottom, leading and trailing edges of the view controller's root view.
    /// Callers should use view's layout margins to constrain its contents.
    /// Alternatively, callers could wrap content using `OWSTableViewController2.buildHeaderFooterView(for:...)`
    open func bottomFooter() -> UIView? { nil }

    /// Whether or not this table view should avoid being hidden behind the
    /// keyboard.
    public var shouldAvoidKeyboard = false {
        didSet {
            guard isViewLoaded else { return }
            updateBottomEdgeConstraints()
            setRootViewBackgroundColorIfNecessary()
        }
    }

    public enum SelectionBehavior {
        case actionWithAutoDeselect
        case toggleSelectionWithAction
    }

    public var selectionBehavior: SelectionBehavior = .actionWithAutoDeselect

    public var defaultSeparatorInsetLeading: CGFloat = OWSTableViewController2.cellHInnerMargin

    public var defaultSeparatorInsetTrailing: CGFloat = 0

    public var defaultCellHeight: CGFloat = 50

    public var overrideCellBackgroundColor: UIColor?

    private static let cellIdentifier = "cellIdentifier"
    private static let sectionHeaderReuseIdentifier = "header"
    private static let sectionFooterReuseIdentifier = "footer"

    override public init() {
        super.init()

        // We also do this in applyTheme(), but we also need to do it here
        // for the case where we push multiple table views at the same time.
        Self.removeBackButtonText(viewController: self)
    }

    override open func viewDidLoad() {
        super.viewDidLoad()

        tableView.delegate = self
        tableView.dataSource = self
        tableView.estimatedRowHeight = defaultCellHeight
        tableView.estimatedSectionHeaderHeight = 44
        tableView.estimatedSectionFooterHeight = 44
        tableView.preservesSuperviewLayoutMargins = true
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.sectionIndexColor = .Signal.label
        tableView.separatorColor = .clear
        tableView.separatorInset = .zero
        tableView.separatorStyle = .none
        view.addSubview(tableView)

        // Pin top edge of tableView.
        if let topHeaderView {
            topHeaderView.preservesSuperviewLayoutMargins = true
            topHeaderView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topHeaderView)
            NSLayoutConstraint.activate([
                topHeaderView.topAnchor.constraint(equalTo: view.layoutMarginsGuide.topAnchor),
                topHeaderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                topHeaderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

                tableView.topAnchor.constraint(equalTo: topHeaderView.bottomAnchor),
            ])

            if #available(iOS 26, *) {
                let interaction = UIScrollEdgeElementContainerInteraction()
                interaction.edge = .top
                interaction.scrollView = tableView
                topHeaderView.addInteraction(interaction)
            }
        } else {
            NSLayoutConstraint.activate([
                tableView.topAnchor.constraint(equalTo: view.topAnchor),
            ])
        }

        // Pin leading & trailing edges of tableView.
        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        tableView.setContentHuggingVerticalLow()
        tableView.setCompressionResistanceVerticalLow()

        // Pin bottom edge of tableView.
        if let bottomFooterView {
            bottomFooterView.preservesSuperviewLayoutMargins = true
            bottomFooterView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bottomFooterView)
            NSLayoutConstraint.activate([
                bottomFooterView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                bottomFooterView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])

            if #available(iOS 26, *) {
                let interaction = UIScrollEdgeElementContainerInteraction()
                interaction.edge = .bottom
                interaction.scrollView = tableView
                bottomFooterView.addInteraction(interaction)
            }
        }

        updateBottomEdgeConstraints()
        setRootViewBackgroundColorIfNecessary()

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.cellIdentifier)
        tableView.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: Self.sectionHeaderReuseIdentifier)
        tableView.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: Self.sectionFooterReuseIdentifier)
        tableView.register(HostingHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: HostingHeaderFooterView.reuseId)

        applyContents()
        applyTheme()
    }

    override open func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let bottomInset: CGFloat
        if let bottomFooterView, bottomFooterView.isHidden == false {
            bottomInset = bottomFooterView.frame.height - bottomFooterView.safeAreaInsets.bottom
        } else {
            bottomInset = 0
        }
        tableView.contentInset.bottom = bottomInset
        tableView.verticalScrollIndicatorInsets.bottom = bottomInset
    }

    public enum BackgroundStyle {
        case `default`
        case clear
        case none
    }

    /// In order for iOS 26 resizable sheets to maintain their background
    /// transition from glass to solid, `.none` must mean the background is
    /// never set, not that it is set to `.clear` or `nil`, as setting it at any
    /// point will remove the system dynamic background.
    public var backgroundStyle: BackgroundStyle = .default

    private func applyTheme() {
        switch backgroundStyle {
        case .default:
            tableView.backgroundColor = Self.tableBackgroundColor
        case .clear:
            tableView.backgroundColor = nil
        case .none:
            break
        }

        setRootViewBackgroundColorIfNecessary()
        updateNavbarStyling()
    }

    private var bottomEdgeConstraints: [NSLayoutConstraint]?

    private func updateBottomEdgeConstraints() {
        if let bottomEdgeConstraints {
            NSLayoutConstraint.deactivate(bottomEdgeConstraints)
            self.bottomEdgeConstraints = nil
        }

        // Pin bottom edge of tableView.
        var bottomEdgeConstraints = [NSLayoutConstraint]()
        if let bottomFooterView {
            if shouldAvoidKeyboard {
                bottomEdgeConstraints.append(
                    bottomFooterView.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
                )
            } else {
                bottomEdgeConstraints.append(
                    bottomFooterView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                )
            }
        }
        if shouldAvoidKeyboard {
            bottomEdgeConstraints.append(
                tableView.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            )
        } else {
            bottomEdgeConstraints.append(
                tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            )
        }
        NSLayoutConstraint.activate(bottomEdgeConstraints)

        self.bottomEdgeConstraints = bottomEdgeConstraints

        guard hasViewAppeared else {
            return
        }
    }

    private func setRootViewBackgroundColorIfNecessary() {
        guard backgroundStyle == .default else { return }

        // There are certain configurations where table view does not
        // extend to top or bottom (or both) edges of the view controller's root view.
        // In those scenarios it is necessary to match root view's background color
        // with table view's background color.
        // We don't set background color by default because that'll interfere
        // with backgrounds provided by a container, like a glass sheet.
        if topHeaderView != nil || bottomFooterView != nil || shouldAvoidKeyboard {
            view.backgroundColor = .Signal.groupedBackground
        }
    }

    /// Reloads table contents when content size category changes.
    ///
    /// Does not reload header/footer views. Subclasses that use header/footer
    /// views that need to update in response to content size category changes
    /// should override this method to do so manually.
    override open func contentSizeCategoryDidChange() {
        super.contentSizeCategoryDidChange()

        // Reload when content size might need to change.
        applyContents()
    }

    // MARK: - OWSNavigationChildController

    private var usesSolidNavbarStyle: Bool {
        tableView.contentOffset.y <= 20 - tableView.adjustedContentInset.top
    }

    open var preferredNavigationBarStyle: OWSNavigationBarStyle { usesSolidNavbarStyle ? .solid : .blur }

    open var navbarBackgroundColorOverride: UIColor? { usesSolidNavbarStyle ? Self.tableBackgroundColor : nil }

    // MARK: -

    private var hasViewAppeared = false

    override open func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        applyTheme()

        hasViewAppeared = true
    }

    private func section(for index: Int) -> OWSTableSection? {
        guard let section = contents.sections[safe: index] else {
            owsFailDebug("Missing section: \(index)")
            return nil
        }
        return section
    }

    private func item(for indexPath: IndexPath) -> OWSTableItem? {
        guard let section = contents.sections[safe: indexPath.section] else {
            owsFailDebug("Missing section: \(indexPath.section)")
            return nil
        }
        guard let item = section.items[safe: indexPath.row] else {
            owsFailDebug("Missing item: \(indexPath.row)")
            return nil
        }
        return item
    }

    public var shouldDeferInitialLoad = true

    private func applyContents(shouldReload: Bool = true) {
        if let title = contents.title?.nilIfEmpty {
            self.title = title
        }

        var shouldReload = shouldReload
        if shouldDeferInitialLoad {
            shouldReload = (
                shouldReload &&
                    self.isViewLoaded &&
                    tableView.width > 0,
            )
        }

        if shouldReload {
            tableView.reloadData()
        }
    }

    public static func buildHeaderFooterView(
        for wrappedView: UIView,
        vMargin: CGFloat = 0,
    ) -> UIView {
        buildHeaderFooterView(
            for: wrappedView,
            topMargin: vMargin,
            bottomMargin: vMargin,
        )
    }

    public static func buildHeaderFooterView(
        for wrappedView: UIView,
        topMargin: CGFloat = 0,
        bottomMargin: CGFloat = 0,
    ) -> UIView {
        let wrapperView = UIView()

        // `leading` and `trailing` will be inherited from the superview (VC's root view).
        wrapperView.directionalLayoutMargins.top = topMargin
        wrapperView.directionalLayoutMargins.bottom = bottomMargin

        wrappedView.translatesAutoresizingMaskIntoConstraints = false
        wrapperView.addSubview(wrappedView)
        NSLayoutConstraint.activate([
            wrappedView.topAnchor.constraint(equalTo: wrapperView.layoutMarginsGuide.topAnchor),
            wrappedView.leadingAnchor.constraint(equalTo: wrapperView.layoutMarginsGuide.leadingAnchor),
            wrappedView.trailingAnchor.constraint(equalTo: wrapperView.layoutMarginsGuide.trailingAnchor),
            wrappedView.bottomAnchor.constraint(equalTo: wrapperView.layoutMarginsGuide.bottomAnchor),
        ])
        return wrapperView
    }

    // MARK: - UITableViewDataSource, UITableViewDelegate

    public func tableView(_ tableView: UITableView, numberOfRowsInSection sectionIndex: Int) -> Int {
        guard let section = self.section(for: sectionIndex) else {
            owsFailDebug("Missing section: \(sectionIndex)")
            return 0
        }
        return section.items.count
    }

    public func numberOfSections(in tableView: UITableView) -> Int {
        contents.sections.count
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let item = self.item(for: indexPath) else {
            owsFailDebug("Missing item: \(indexPath)")
            let cell = OWSTableItem.newCell()
            configureCellBackground(cell, indexPath: indexPath)
            return cell
        }

        item.tableViewController = self

        if let cell = item.getOrBuildCustomCell(tableView) {
            configureCellBackground(cell, indexPath: indexPath)
            return cell
        }

        guard let cell: UITableViewCell = tableView.dequeueReusableCell(withIdentifier: Self.cellIdentifier) else {
            owsFailDebug("Missing cell: \(indexPath)")
            let cell = OWSTableItem.newCell()
            configureCellBackground(cell, indexPath: indexPath)
            return cell
        }

        if let title = item.title {
            cell.textLabel?.text = title
        }

        // Use the general configureCell(), after which we'll manually configure
        // the cell background further.
        OWSTableItem.configureCell(cell)
        configureCellBackground(cell, indexPath: indexPath)

        return cell
    }

    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard let item = self.item(for: indexPath) else {
            owsFailDebug("Missing item: \(indexPath)")
            return
        }

        if let willDisplayBlock = item.willDisplayBlock {
            willDisplayBlock(cell)
        }
    }

    private func configureCellBackground(_ cell: UITableViewCell, indexPath: IndexPath) {
        guard let section = contents.sections[safe: indexPath.section] else {
            owsFailDebug("Missing section: \(indexPath.section)")
            return
        }

        cell.backgroundView?.removeFromSuperview()
        cell.backgroundView = nil
        cell.selectedBackgroundView?.removeFromSuperview()
        cell.backgroundColor = .clear
        cell.contentView.backgroundColor = .clear

        guard section.hasBackground else { return }

        let cellBackgroundColor: UIColor
        let cellSelectedBackgroundColor: UIColor
        if let customCell = cell as? CustomBackgroundColorCell {
            cellBackgroundColor = customCell.customBackgroundColor
            cellSelectedBackgroundColor = customCell.customSelectedBackgroundColor
        } else {
            cellBackgroundColor = self.cellBackgroundColor
            cellSelectedBackgroundColor = Self.cellSelectedBackgroundColor
        }

        cell.backgroundView = buildCellBackgroundView(
            indexPath: indexPath,
            section: section,
            backgroundColor: cellBackgroundColor,
        )

        let selectedBackground = UIView()
        selectedBackground.backgroundColor = cellSelectedBackgroundColor
        cell.selectedBackgroundView = selectedBackground

        cell.layoutMargins = UIEdgeInsets(
            hMargin: Self.cellHInnerMargin,
            vMargin: Self.cellVInnerMargin,
        )
    }

    private func configureCellSeparatorLayer(
        separatorLayer: CAShapeLayer,
        view: UIView,
        sectionSeparatorInsetLeading: CGFloat?,
        sectionSeparatorInsetTrailing: CGFloat?,
        separatorColor: UIColor,
    ) {
        separatorLayer.frame = view.bounds
        separatorLayer.fillColor = separatorColor.cgColor

        var separatorFrame = view.bounds
        let separatorThickness = hairlineWidth

        separatorFrame.y = separatorFrame.height - separatorThickness
        separatorFrame.size.height = separatorThickness

        let separatorInsetLeading = sectionSeparatorInsetLeading ?? self.defaultSeparatorInsetLeading
        let separatorInsetTrailing = sectionSeparatorInsetTrailing ?? self.defaultSeparatorInsetTrailing

        separatorFrame.x += separatorInsetLeading
        separatorFrame.size.width -= separatorInsetLeading + separatorInsetTrailing
        separatorLayer.path = UIBezierPath(rect: separatorFrame).cgPath
    }

    private func buildCellBackgroundView(
        indexPath: IndexPath,
        section: OWSTableSection,
        backgroundColor: UIColor,
    ) -> UIView {
        let isLastInSection = indexPath.row == tableView(tableView, numberOfRowsInSection: indexPath.section) - 1

        var separatorLayer: CAShapeLayer?

        let backgroundView = OWSLayerView(frame: .zero) { [weak self] view in
            guard let self else { return }

            if let separatorLayer {
                self.configureCellSeparatorLayer(
                    separatorLayer: separatorLayer,
                    view: view,
                    sectionSeparatorInsetLeading: section.separatorInsetLeading,
                    sectionSeparatorInsetTrailing: section.separatorInsetTrailing,
                    separatorColor: Self.separatorColor,
                )
            }
        }

        if
            section.hasSeparators,
            !isLastInSection
        {
            let separator = CAShapeLayer()
            separatorLayer = separator

            backgroundView.layer.addSublayer(separator)
        }

        backgroundView.backgroundColor = backgroundColor

        return backgroundView
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard let item = self.item(for: indexPath) else {
            owsFailDebug("Missing item: \(indexPath)")
            return defaultCellHeight
        }
        if let customRowHeight = item.customRowHeight {
            return customRowHeight
        }
        return UITableView.automaticDimension
    }

    /// Approximate cell corner rounding. Now that we use native inset grouped
    /// tables, this is only an approximation and its use should be avoided.
    public static let cellRounding: CGFloat = if #available(iOS 26, *) { 22 } else { 10 }

    public static var defaultHOuterMargin: CGFloat {
        CurrentAppContext().isCurrentlyOnPlusSizeScreen ? 20 : 16
    }

    // The distance from the cell border to the cell content.
    public static var cellHInnerMargin: CGFloat {
        CurrentAppContext().isCurrentlyOnPlusSizeScreen ? 20 : 16
    }

    // The distance from the cell border to the cell content.
    public static var cellVInnerMargin: CGFloat { 13 }

    public var tableViewContentWidth: CGFloat {
        // Use `view` and not `tableView` because `tableView` might not have its final frame yet.
        view.width - view.directionalLayoutMargins.totalWidth
    }

    public static var useNativeSectionTitleAppearance: Bool { if #available(iOS 26, *) { true } else { false } }

    public static var defaultHeaderFont: UIFont { .dynamicTypeHeadlineClamped }

    public static var defaultHeaderTextColor: UIColor {
        useNativeSectionTitleAppearance ? .Signal.secondaryLabel : .Signal.label
    }

    public static var defaultHeaderTextStyle: BonMot.StringStyle {
        BonMot.StringStyle([
            .font(defaultHeaderFont),
            .color(defaultHeaderTextColor),
        ])
    }

    public static var defaultFooterFont: UIFont { .dynamicTypeFootnoteClamped }

    public static var defaultFooterTextColor: UIColor { .Signal.secondaryLabel }

    public static var defaultFooterTextStyle: BonMot.StringStyle {
        BonMot.StringStyle([
            .font(defaultFooterFont),
            .color(defaultFooterTextColor),
        ])
    }

    public static var headerTextInsets: NSDirectionalEdgeInsets {
        // On iOS 15-18 section header titles have a little different horizontal margins.
        let hInset: CGFloat = Self.useNativeSectionTitleAppearance ? 0 : -Self.cellHInnerMargin / 2

        // These are reverse engineered to reproduce appearance of standard UIKit
        // section header displayed when using `tableView(_:titleForHeaderInSection:)`.
        return NSDirectionalEdgeInsets(
            top: 18,
            leading: hInset,
            bottom: 8,
            trailing: hInset,
        )
    }

    public static var footerTextInsets: NSDirectionalEdgeInsets {
        // These are reverse engineered to reproduce appearance of standard UIKit
        // section header displayed when using `tableView(_:titleForFooterInSection:)`.
        NSDirectionalEdgeInsets(
            top: 8,
            leading: 0,
            bottom: 8,
            trailing: 0,
        )
    }

    public static var standaloneHeaderTextInsets: NSDirectionalEdgeInsets {
        var insets = OWSTableViewController2.headerTextInsets
        insets.leading += OWSTableViewController2.cellHInnerMargin
        insets.trailing += OWSTableViewController2.cellHInnerMargin
        return insets
    }

    public static func headerContentConfiguration(
        text: String? = nil,
        style: UITableView.Style = .insetGrouped,
    ) -> UIListContentConfiguration {
        var config: UIListContentConfiguration
        if #available(iOS 18, *) {
            config = .header()
        } else {
            config = switch style {
            case .plain:
                .plainHeader()
            case .grouped, .insetGrouped:
                .groupedHeader()
            @unknown default:
                .groupedHeader()
            }
        }
        config.text = text
        config.textProperties.transform = .none
        config.textProperties.color = defaultHeaderTextColor
        config.textProperties.font = defaultHeaderFont
        config.directionalLayoutMargins = headerTextInsets
        return config
    }

    public static func footerContentConfiguration(
        text: String? = nil,
        style: UITableView.Style = .insetGrouped,
    ) -> UIListContentConfiguration {
        var config: UIListContentConfiguration
        if #available(iOS 18, *) {
            config = .footer()
        } else {
            config = switch style {
            case .plain:
                .plainFooter()
            case .grouped, .insetGrouped:
                .groupedFooter()
            @unknown default:
                .groupedFooter()
            }
        }
        config.text = text
        config.textProperties.color = defaultFooterTextColor
        config.textProperties.font = defaultFooterFont
        config.directionalLayoutMargins = footerTextInsets
        return config
    }

    private func headerContentConfiguration(for section: OWSTableSection) -> UIListContentConfiguration? {
        // UIListContentConfiguration does support attributed text,
        // but section.headerAttributedTitle might contains hyperlinks
        // which require UITextView.
        guard let headerTitle = section.headerTitle else { return nil }

        return Self.headerContentConfiguration(text: headerTitle, style: tableViewStyle)
    }

    private func footerContentConfiguration(for section: OWSTableSection) -> UIListContentConfiguration? {
        // UIListContentConfiguration does support attributed text,
        // but section.footerAttributedTitle often contains hyperlinks
        // which require UITextView.
        guard let footerTitle = section.footerTitle else { return nil }

        return Self.footerContentConfiguration(text: footerTitle, style: tableViewStyle)
    }

    private func buildEmptyHeaderFooterView(height: CGFloat) -> UIView {
        let view = UIView()
        view.autoSetDimension(.height, toSize: height)
        return view
    }

    private func buildHeaderOrFooterTextView() -> UITextView {
        let textView = LinkingTextView()
        switch backgroundStyle {
        case .default:
            textView.backgroundColor = Self.tableBackgroundColor
        case .clear:
            textView.backgroundColor = .clear
        case .none:
            break
        }
        return textView
    }

    private func buildHeaderTextView(forSection section: OWSTableSection) -> UITextView? {
        let textView: UITextView
        if let text = section.headerTitle?.nilIfEmpty {
            textView = buildHeaderTextView(text: text)
        } else if let attributedText = section.headerAttributedTitle?.nilIfEmpty {
            textView = buildHeaderTextView(attributedText: attributedText)
        } else {
            return nil
        }
        textView.delegate = section.headerTextViewDelegate
        return textView
    }

    public func buildHeaderTextView(text: String) -> UITextView {
        let textView = buildHeaderTextView()
        textView.text = text
        return textView
    }

    public func buildHeaderTextView(attributedText: NSAttributedString) -> UITextView {
        let textView = buildHeaderTextView()
        textView.attributedText = attributedText
        return textView
    }

    public func buildHeaderTextView() -> UITextView {
        let textView = buildHeaderOrFooterTextView()
        textView.textColor = Self.defaultHeaderTextColor
        textView.font = Self.defaultHeaderFont
        textView.textContainerInset = .zero // all insets controlled via `headerTextInsets`
        textView.accessibilityTraits.insert(.header)
        return textView
    }

    private func buildFooterTextView(forSection section: OWSTableSection) -> UITextView? {
        let textView: UITextView
        if let text = section.footerTitle?.nilIfEmpty {
            textView = buildFooterTextView(text: text)
        } else if let attributedText = section.footerAttributedTitle?.nilIfEmpty {
            textView = buildFooterTextView(attributedText: attributedText)
        } else {
            return nil
        }
        textView.delegate = section.footerTextViewDelegate
        return textView
    }

    public func buildFooterTextView(text: String) -> UITextView {
        let textView = buildFooterTextView()
        textView.text = text
        return textView
    }

    public func buildFooterTextView(attributedText: NSAttributedString) -> UITextView {
        let textView = buildFooterTextView()
        textView.attributedText = attributedText
        return textView
    }

    public func buildFooterTextView() -> UITextView {
        let textView = buildHeaderOrFooterTextView()
        textView.textColor = Self.defaultFooterTextColor
        textView.font = Self.defaultFooterFont
        textView.linkTextAttributes = [.foregroundColor: UIColor.Signal.label]
        textView.textContainerInset = .zero // all insets controlled via `footerTextInsets`
        return textView
    }

    public func tableView(_ tableView: UITableView, viewForHeaderInSection sectionIndex: Int) -> UIView? {
        guard let section = contents.sections[safe: sectionIndex] else {
            owsFailDebug("Missing section: \(sectionIndex)")
            return nil
        }

        // Don't bother dequeueing a reusable header if we know there's nothing to display.
        guard section.hasHeader else {
            return nil
        }

        // Standard UITableViewHeaderFooterView for plain text.
        // Only use those when using standard horizontal margins for header text (iOS 26+)
        // because custom margins are negative and are not supported by UIListContentConfiguration.
        if
            !section.addBetaLabel,
            Self.useNativeSectionTitleAppearance,
            let contentConfiguration = headerContentConfiguration(for: section),
            let headerFooterView = tableView.dequeueReusableHeaderFooterView(withIdentifier: Self.sectionHeaderReuseIdentifier)
        {
            headerFooterView.contentConfiguration = contentConfiguration
            return headerFooterView
        }

        let hostedView: UIView
        let insets: NSDirectionalEdgeInsets
        if let customHeaderView = section.customHeaderView {
            hostedView = customHeaderView
            insets = .zero
        } else if let textView = buildHeaderTextView(forSection: section) {
            if section.addBetaLabel {
                hostedView = BetaLabel.append(after: textView).wrappedInContainerView(alignment: .leading)
            } else {
                hostedView = textView
            }
            insets = Self.headerTextInsets
        } else {
            // `section.hasHeader` check above should make this branch unreachable.
            owsFailDebug("Invalid section configuration.")
            return nil
        }

        // Do not embed `UITableViewHeaderFooterView` in another `UITableViewHeaderFooterView`.
        if let headerFooterView = hostedView as? UITableViewHeaderFooterView {
            if #unavailable(iOS 17) {
                headerFooterView.backgroundConfiguration = .clear()
            }
            return headerFooterView
        }

        guard
            let headerView = tableView.dequeueReusableHeaderFooterView(
                withIdentifier: HostingHeaderFooterView.reuseId,
            ) as? HostingHeaderFooterView
        else {
            owsFailDebug("Could not dequeue header view.")
            return nil
        }
        headerView.host(
            hostedView,
            insets: insets,
            edgesRespectingLayoutMargins: section.headerViewEdgesRespectingLayoutMargins,
        )

        return headerView
    }

    public func tableView(_ tableView: UITableView, viewForFooterInSection sectionIndex: Int) -> UIView? {
        guard let section = contents.sections[safe: sectionIndex] else {
            owsFailDebug("Missing section: \(sectionIndex)")
            return nil
        }

        // Don't bother dequeueing a reusable footer if we know there's nothing to display.
        guard section.hasFooter else {
            return nil
        }

        // Standard UITableViewHeaderFooterView for plain text.
        // Unlike section header titles, footer text uses default horizontal margins on all iOS versions.
        // That means we can always use UIListContentConfiguration.
        if
            let contentConfiguration = footerContentConfiguration(for: section),
            let headerFooterView = tableView.dequeueReusableHeaderFooterView(withIdentifier: Self.sectionFooterReuseIdentifier)
        {
            headerFooterView.contentConfiguration = contentConfiguration
            if #unavailable(iOS 17) {
                // Remove UIKit default background color. Later iOS versions have clear background by default.
                headerFooterView.backgroundConfiguration = .clear()
            }
            return headerFooterView
        }

        let hostedView: UIView
        let insets: NSDirectionalEdgeInsets
        if let customFooterView = section.customFooterView {
            hostedView = customFooterView
            insets = .zero
        } else if let textView = buildFooterTextView(forSection: section) {
            hostedView = textView
            insets = Self.footerTextInsets
        } else {
            // `section.hasFooter` check above should make this branch unreachable.
            owsFailDebug("Invalid section configuration.")
            return nil
        }

        // Do not embed `UITableViewHeaderFooterView` in another `UITableViewHeaderFooterView`.
        if let headerFooterView = hostedView as? UITableViewHeaderFooterView {
            if #unavailable(iOS 17) {
                // Remove UIKit default background color. Later iOS versions have clear background by default.
                headerFooterView.backgroundConfiguration = .clear()
            }
            return headerFooterView
        }

        guard
            let footerView = tableView.dequeueReusableHeaderFooterView(
                withIdentifier: HostingHeaderFooterView.reuseId,
            ) as? HostingHeaderFooterView
        else {
            owsFailDebug("Could not dequeue footer view.")
            return nil
        }
        footerView.host(
            hostedView,
            insets: insets,
            edgesRespectingLayoutMargins: section.footerViewEdgesRespectingLayoutMargins,
        )

        return footerView
    }

    public func tableView(_ tableView: UITableView, heightForHeaderInSection sectionIndex: Int) -> CGFloat {
        guard let section = contents.sections[safe: sectionIndex] else {
            owsFailDebug("Missing section: \(sectionIndex)")
            return 0
        }

        // Pre-defined section header height.
        if let customHeaderHeight = section.customHeaderHeight {
            owsAssertDebug(customHeaderHeight > 0)
            owsAssertDebug(!section.hasHeader)
            return customHeaderHeight
        }

        // For sections without background or without rows we don't want
        // standard empty header spacing.
        if section.hasHeader == false, (section.items.isEmpty || section.hasBackground == false) {
            return .leastNonzeroMagnitude
        }

        // Self-sizing header.
        // This works even if `tableView(:viewForHeaderInSection:)` returns `nil`.
        // It is critical that we don't call `tableView(:viewForHeaderInSection:)`
        // to check if there's a section header or not because doing so breaks things.
        return UITableView.automaticDimension
    }

    public func tableView(_ tableView: UITableView, heightForFooterInSection sectionIndex: Int) -> CGFloat {
        guard let section = contents.sections[safe: sectionIndex] else {
            owsFailDebug("Missing section: \(sectionIndex)")
            return 0
        }

        // Pre-defined section footer height.
        if let customFooterHeight = section.customFooterHeight {
            owsAssertDebug(customFooterHeight > 0)
            owsAssertDebug(!section.hasFooter)
            return customFooterHeight
        }

        // For sections without background or without rows we don't want
        // standard empty footer spacing.
        if section.hasFooter == false, (section.items.isEmpty || section.hasBackground == false) {
            return .leastNonzeroMagnitude
        }

        // Self-sizing footer.
        // This works even if `tableView(:viewForFooterInSection:)` returns `nil`.
        // It is critical that we don't call `tableView(:viewForFooterInSection:)`
        // to check if there's a section footer or not because doing so breaks things.
        return UITableView.automaticDimension
    }

    // Called before the user changes the selection. Return a new indexPath, or nil, to change the proposed selection.
    public func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        guard let item = self.item(for: indexPath) else {
            owsFailDebug("Missing item: \(indexPath)")
            return nil
        }
        if item.actionBlock != nil {
            return indexPath
        } else {
            return nil
        }
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        switch selectionBehavior {
        case .actionWithAutoDeselect:
            tableView.deselectRow(at: indexPath, animated: false)
        case .toggleSelectionWithAction:
            break
        }

        performAction(indexPath: indexPath)
    }

    public func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
        switch selectionBehavior {
        case .actionWithAutoDeselect:
            return
        case .toggleSelectionWithAction:
            performAction(indexPath: indexPath)
        }
    }

    private func performAction(indexPath: IndexPath) {
        guard let item = self.item(for: indexPath) else {
            owsFailDebug("Missing item: \(indexPath)")
            return
        }
        if let actionBlock = item.actionBlock {
            actionBlock()
        }
    }

    public func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        guard let section = contents.sections[safe: indexPath.section] else {
            owsFailDebug("Missing section: \(indexPath.section)")
            return true
        }
        return !section.shouldDisableCellSelection
    }

    // MARK: - Index

    // tell table which section corresponds to section title/index (e.g. "B",1))
    public func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        guard let sectionForSectionIndexTitleBlock = contents.sectionForSectionIndexTitleBlock else {
            return 0
        }
        return sectionForSectionIndexTitleBlock(title, index)
    }

    // return list of section titles to display in section index view (e.g. "ABCD...Z#")
    public func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        guard let sectionIndexTitlesForTableViewBlock = contents.sectionIndexTitlesForTableViewBlock else {
            return nil
        }
        return sectionIndexTitlesForTableViewBlock()
    }

    // MARK: - Presentation

    public func present(fromViewController: UIViewController) {
        let navigationController = OWSNavigationController(rootViewController: self)
        navigationItem.rightBarButtonItem = .doneButton(dismissingFrom: self)
        fromViewController.present(navigationController, animated: true, completion: nil)
    }

    // MARK: - UIScrollViewDelegate

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        delegate?.tableViewWillBeginDragging(tableView)
    }

    // MARK: - Colors

    public static var tableBackgroundColor: UIColor {
        .Signal.groupedBackground
    }

    public var cellBackgroundColor: UIColor {
        if let overrideCellBackgroundColor {
            return overrideCellBackgroundColor
        }
        return Self.defaultCellBackgroundColor
    }

    public static var defaultCellBackgroundColor: UIColor {
        UIColor.Signal.secondaryGroupedBackground
    }

    public static var cellSelectedBackgroundColor: UIColor {
        UIColor(
            light: UIColor(rgbHex: 0xD4D4D6),
            lightHighContrast: UIColor(rgbHex: 0xC6C6CA),
            dark: UIColor(rgbHex: 0x3A3A3D),
            darkHighContrast: UIColor(rgbHex: 0x525257),
        )
    }

    public static var separatorColor: UIColor {
        .Signal.opaqueSeparator
    }

    @available(iOS, deprecated: 26, message: "No longer needed")
    public static func removeBackButtonText(viewController: UIViewController) {
        if #available(iOS 26, *) { return }
        // We never want to show titles on back buttons, so we replace it with
        // blank spaces. We pad it out slightly so that it's more tappable.
        viewController.navigationItem.backBarButtonItem = .init(title: "   ", style: .plain, target: nil, action: nil)
    }

    private func updateNavbarStyling() {
        if lifecycle == .appeared {
            owsNavigationController?.updateNavbarAppearance(animated: true)
        }
    }

    open func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateNavbarStyling()
    }

    override open var isEditing: Bool {
        get { tableView.isEditing }
        set { tableView.isEditing = newValue }
    }

    override public func setEditing(_ editing: Bool, animated: Bool) {
        tableView.setEditing(editing, animated: animated)
    }

    public func setEditing(_ editing: Bool) {
        tableView.setEditing(editing, animated: false)
    }

    // MARK: -

    override open func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        guard isViewLoaded else {
            return
        }

        // There is a subtle difference in when the split view controller
        // transitions between collapsed and expanded state on iPad vs
        // when it does on iPhone. We reloadData here in order to ensure
        // the background color of all of our cells is updated to reflect
        // the current state, so it's important that we're only doing this
        // once the state is ready, otherwise there will be a flash of the
        // wrong background color. For iPad, this moment is _before_ the
        // transition occurs. For iPhone, this moment is _during_ the
        // transition. We reload in the right places accordingly.
        if UIDevice.current.isIPad {
            applyContents()
        }

        coordinator.animate { [weak self] _ in
            self?.applyContents()
        } completion: { [weak self] _ in
            self?.applyContents()
        }
    }

    public func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        if
            let item = self.item(for: indexPath),
            let contextMenuActionProvider = item.contextMenuActionProvider
        {
            return UIContextMenuConfiguration(actionProvider: contextMenuActionProvider)
        }
        return nil
    }

    // MARK: - OWSTableViewDelegate

    func tableViewDidChangeWidth() {
        applyContents()
    }
}

// MARK: -

private protocol OWSTableViewDelegate: AnyObject {
    func tableViewDidChangeWidth()
}

// MARK: -

private class OWSTableView: UITableView {
    fileprivate weak var tableViewDelegate: OWSTableViewDelegate?

    override var frame: CGRect {
        didSet {
            let didChangeWidth = frame.width != oldValue.width
            if didChangeWidth {
                tableViewDelegate?.tableViewDidChangeWidth()
            }
        }
    }

    override var bounds: CGRect {
        didSet {
            let didChangeWidth = bounds.width != oldValue.width
            if didChangeWidth {
                tableViewDelegate?.tableViewDidChangeWidth()
            }
        }
    }

    private var lastHorizontalLayoutMargins: (leading: CGFloat, trailing: CGFloat)?

    override func layoutMarginsDidChange() {
        super.layoutMarginsDidChange()

        // Only horizontal margins affect cell layout. Vertical margins
        // change with things like the keyboard showing, and reloading
        // then would rebuild every cell mid-animation (making them slide in)
        let margins = directionalLayoutMargins
        if
            let lastHorizontalLayoutMargins,
            lastHorizontalLayoutMargins.leading == margins.leading,
            lastHorizontalLayoutMargins.trailing == margins.trailing
        {
            return
        }

        lastHorizontalLayoutMargins = (margins.leading, margins.trailing)
        tableViewDelegate?.tableViewDidChangeWidth()
    }
}

// MARK: - TextViewWithPlaceholderDelegate

extension TextViewWithPlaceholderDelegate where Self: OWSTableViewController2 {
    /// Creates an ``OWSTableItem`` with the text view.
    /// - Parameters:
    ///   - textView: The ``TextViewWithPlaceholder`` to use in the cell.
    ///   - minimumHeight: An optional minimum height to constrain the text view to.
    ///   - dataDetectorTypes: The types of data that convert to tappable URLs in the text view.
    /// - Returns: An ``OWSTableItem`` with the `textView` embedded.
    public func textViewItem(
        _ textView: TextViewWithPlaceholder,
        minimumHeight: CGFloat? = nil,
        dataDetectorTypes: UIDataDetectorTypes? = nil,
    ) -> OWSTableItem {
        .init(customCellBlock: { [weak self] in
            guard let self else { return OWSTableItem.newCell() }

            let cell = OWSTableItem.newCell()
            cell.selectionStyle = .none
            cell.contentView.addSubview(textView)

            /// `UITextView` has default top and bottom insets of 8 which we
            /// need to subtract off. See ``TextViewWithPlaceholder``'s
            /// `buildTextView()`  for why they can't just be set to 0.
            textView.autoPinEdgesToSuperviewMargins(with: .init(hMargin: 0, vMargin: -8))

            if let minimumHeight {
                textView.autoSetDimension(
                    .height,
                    toSize: minimumHeight,
                    relation: .greaterThanOrEqual,
                )
            }

            if let dataDetectorTypes {
                textView.dataDetectorTypes = dataDetectorTypes
            }

            if textView.delegate == nil {
                textView.delegate = self
            }

            return cell
        }, actionBlock: {
            textView.becomeFirstResponder()
        })
    }

    /// A default handler for
    /// `TextViewWithPlaceholderDelegate.textViewDidUpdateSelection(_:)`
    /// when used within an ``OWSTableViewController2``.
    public func _textViewDidUpdateSelection(_ textView: TextViewWithPlaceholder) {
        textView.scrollToFocus(in: tableView, animated: true)
    }

    /// A default handler for
    /// `TextViewWithPlaceholderDelegate.textViewDidUpdateText(_:)`
    /// when used with an ``OWSTableViewController2``.
    public func _textViewDidUpdateText(_ textView: TextViewWithPlaceholder) {
        // Kick the tableview so it recalculates sizes
        UIView.performWithoutAnimation {
            tableView.performBatchUpdates(nil) { _ in
                // And when the size changes have finished, make sure we're
                // scrolled to the focused line.
                textView.scrollToFocus(in: self.tableView, animated: false)
            }
        }
    }

    // MARK: Default implementation

    public func textViewDidUpdateSelection(_ textView: TextViewWithPlaceholder) {
        _textViewDidUpdateSelection(textView)
    }

    public func textViewDidUpdateText(_ textView: TextViewWithPlaceholder) {
        _textViewDidUpdateText(textView)
    }
}

private extension AppContext {

    var isCurrentlyOnPlusSizeScreen: Bool {
        guard let mainWindow, let screen = mainWindow.windowScene?.screen else { return false }

        guard mainWindow.traitCollection.userInterfaceIdiom == .phone else { return false }

        switch screen.nativeBounds.height {
        case 960:
            //  iPad in iPhone compatibility mode (using old iPhone 4 screen size)
            return false
        case 1136:
            // iPhone SE (1st Gen), iPod Touch 7th GenCan you
            return false
        case 1334:
            // iPhone 6/6S/7/8
            return false
        case 1792:
            // iPhone XR
            return true
        case 1920, 2208:
            // iPhone 6+/6S+/7+/8+//
            return true
        case 2034:
            // iPhone Duo outer
            return true
        case 2340:
            // iPhone 12 Mini
            return false
        case 2436:
            // iPhone X, iPhone XS
            return false
        case 2532:
            // iPhone 12 Pro
            return false
        case 2556:
            // iPhone 14 Pro
            // iPhone 16
            return false
        case 2622:
            // iPhone 16 Pro
            // iPhone 17/Pro
            return false
        case 2688:
            // iPhone X Max
            return true
        case 2736:
            // iPhone Air
            return true
        case 2778:
            // iPhone 12 Pro Max
            return true
        case 2796:
            // iPhone 14 Pro Max
            // iPhone 16 Plus
            return true
        case 2670, 2853:
            // iPhone Duo inner
            return true
        case 2868:
            // iPhone 16/17 Pro Max
            return true
        default:
            // Verify all our IOS_DEVICE_CONSTANT tags make sense when adding a new device size.
            owsFailDebug("Unknown device. Screen size is [\(screen.nativeBounds.size)]")
            return false
        }
    }
}

public class HostingHeaderFooterView: UITableViewHeaderFooterView {
    static let reuseId = "HostingHeaderFooterView"
    private weak var hostedView: UIView?

    override public func prepareForReuse() {
        super.prepareForReuse()

        // Only remove it if it's still ours: another container may have taken it already.
        if let hostedView, hostedView.superview === contentView {
            hostedView.removeFromSuperview()
        }
        hostedView = nil
    }

    public func host(
        _ view: UIView,
        insets: NSDirectionalEdgeInsets = .zero,
        edgesRespectingLayoutMargins edges: NSDirectionalRectEdge = [.leading, .trailing],
    ) {
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)

        let topAnchor = edges.contains(.top) ? contentView.layoutMarginsGuide.topAnchor : contentView.topAnchor
        let leadingAnchor = edges.contains(.leading) ? contentView.layoutMarginsGuide.leadingAnchor : contentView.leadingAnchor
        let trailingAnchor = edges.contains(.trailing) ? contentView.layoutMarginsGuide.trailingAnchor : contentView.trailingAnchor
        let bottomAnchor = edges.contains(.bottom) ? contentView.layoutMarginsGuide.bottomAnchor : contentView.bottomAnchor

        let bottomConstraint = view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom)
        bottomConstraint.priority = .required - 10
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
            bottomConstraint,
        ])

        hostedView = view
    }
}

// MARK: -

#if DEBUG

private class OWSTablePreviewViewController: OWSTableViewController2 {

    private enum MenuOption: String, CaseIterable {
        case first = "First option"
        case second = "Second option"
        case third = "Third option"
    }

    private var selectedMenuOption: MenuOption = .first

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Table"

        updateTableContents()
    }

    private func updateTableContents() {
        let contents = OWSTableContents()

        let section = OWSTableSection()
        section.add(.disclosureItem(
            withText: "Disclosure item",
            actionBlock: {
                print("Tapped disclosure item.")
            },
        ))
        section.add(.switch(
            withText: "Switch item",
            isOn: { true },
            actionBlock: { uiSwitch in
                print("Toggled switch item: \(uiSwitch.isOn).")
            },
        ))
        section.add(.menuPicker(
            withText: "Menu picker item",
            menuTitle: "Options",
            menuOptions: MenuOption.allCases.map { option in
                OWSTableItem.MenuPickerOption<MenuOption>(
                    title: option.rawValue,
                    value: option,
                    onSelect: { [weak self] in
                        print("Selected menu picker option: \(option).")
                        self?.selectedMenuOption = option
                        self?.updateTableContents()
                    },
                )
            },
            selectedMenuOption: selectedMenuOption,
        ))
        contents.add(section)

        self.contents = contents
    }
}

@available(iOS 17, *)
#Preview("Table") {
    UINavigationController(rootViewController: OWSTablePreviewViewController())
}

#endif
