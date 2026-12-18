import OscuruCore
import OscuruFlow
import SwiftUI
import UIKit

/// Home's styles and photos, in the system's collection view: the styles in a row that scrolls
/// sideways, then the photos, three squares a row, split into the days they were taken, as in
/// Photos. Choosing photos is the collection view's own: after Select, a tap chooses a photo, a
/// finger run sideways chooses what it passes (two fingers work anywhere, and start choosing), and
/// a day's header chooses it whole. A photo or a style pressed shows the system's menu.
struct LibraryCollection: UIViewControllerRepresentable {
    let model: AppModel
    /// Newest first, as the library keeps them.
    let photos: [PhotoDocument]
    let styles: [Style]
    /// What changes when a style's picture is made again, by style.
    let styleVersions: [String: String]
    /// Nil while photos open on a tap; otherwise the chosen ones.
    @Binding var selection: Set<String>?
    /// The style being put on the chosen photos: it stays bright while the others rest.
    let applying: Style?
    /// Photos the assistant is working on, or being shared or saved: each shows that it is.
    let working: Set<String>
    /// Photos about to be deleted once the person says so, asked from a photo pressed: the question
    /// comes out of that photo.
    let deleting: (ids: [String], from: String)?
    let act: (LibraryAction) -> Void

    func makeUIViewController(context: Context) -> LibraryController { LibraryController(content: self) }

    func updateUIViewController(_ controller: LibraryController, context: Context) { controller.update(self) }
}

/// What Home's styles and photos ask Home to do.
enum LibraryAction {
    case open(String)
    case newStyle
    case useStyle(Style)
    case renameStyle(Style)
    case deleteStyle(Style)
    case share([String], original: Bool)
    case save([String])
    case select([String])
    /// Delete these, asked from the photo pressed.
    case delete([String], from: String)
    case confirmDelete
    case cancelDelete
}

final class LibraryController: UIViewController, UICollectionViewDelegate {
    enum Section: Hashable {
        case styles
        case empty
        case day(Date)
    }

    enum Item: Hashable {
        case newStyle
        case style(String)
        case empty
        case photo(String)
    }

    private static let dayHeader = "library.day"
    private static let gap: CGFloat = 2

    private var content: LibraryCollection
    private var photos: [String: PhotoDocument] = [:]
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    /// What each cell showed when it was last drawn, so that only the ones that changed are drawn again.
    private var drawn: [Item: String] = [:]
    /// The question before photos are deleted, while it is asked.
    private weak var deleteQuestion: UIAlertController?
    /// Home has heard of the delete the question asks about (so when Home lets go of it, the question goes).
    private var homeIsDeleting = false
    /// The question, when the photo's menu was still in the way: asked as soon as the menu has gone.
    private var waitingQuestion: UIAlertController?

    init(content: LibraryCollection) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
        collectionView.backgroundColor = .black
        collectionView.alwaysBounceVertical = true
        collectionView.delegate = self
        collectionView.allowsSelectionDuringEditing = true
        collectionView.allowsMultipleSelectionDuringEditing = true
        view = collectionView
        dataSource = makeDataSource()
        update(content)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        followScrolling()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        followScrolling()
    }

    /// The navigation bar and the toolbar follow this scroll: the large title folds away, and the
    /// bars' edges soften what passes under them.
    private func followScrolling() {
        var controller: UIViewController? = self
        while let current = controller, !(current is UINavigationController) {
            current.setContentScrollView(collectionView, for: .top)
            current.setContentScrollView(collectionView, for: .bottom)
            controller = current.parent
        }
    }

    // MARK: Content

    func update(_ content: LibraryCollection) {
        self.content = content
        photos = Dictionary(content.photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard isViewLoaded else { return }
        let choosing = content.selection != nil
        if collectionView.isEditing != choosing { collectionView.isEditing = choosing }
        applySnapshot()
        showSelection()
        drawChanged()
        followDeleting()
    }

    private func applySnapshot() {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.styles])
        snapshot.appendItems([.newStyle] + content.styles.map { .style($0.id) }, toSection: .styles)
        if content.photos.isEmpty {
            snapshot.appendSections([.empty])
            snapshot.appendItems([.empty], toSection: .empty)
        } else {
            for (day, ids) in LibraryController.days(of: content.photos) {
                snapshot.appendSections([.day(day)])
                snapshot.appendItems(ids.map { .photo($0) }, toSection: .day(day))
            }
        }
        let current = dataSource.snapshot()
        guard snapshot.sectionIdentifiers != current.sectionIdentifiers || snapshot.itemIdentifiers != current.itemIdentifiers else { return }
        dataSource.apply(snapshot, animatingDifferences: !current.itemIdentifiers.isEmpty)
    }

    /// The photos in the days they were taken, newest day first.
    private static func days(of photos: [PhotoDocument]) -> [(Date, [String])] {
        var days: [(Date, [String])] = []
        for photo in photos {
            let day = Calendar.current.startOfDay(for: photo.takenAt)
            if days.last?.0 == day {
                days[days.count - 1].1.append(photo.id)
            } else {
                days.append((day, [photo.id]))
            }
        }
        return days
    }

    /// Draws again the cells and day headers on screen whose content changed: a new thumbnail, the
    /// assistant at work, choosing begun or ended, a style renamed.
    private func drawChanged() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let item = dataSource.itemIdentifier(for: indexPath), drawn[item] != signature(of: item) else { continue }
            collectionView.cellForItem(at: indexPath)?.setNeedsUpdateConfiguration()
        }
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: LibraryController.dayHeader) {
            if let header = collectionView.supplementaryView(forElementKind: LibraryController.dayHeader, at: indexPath) as? UICollectionViewCell {
                drawDayHeader(header, at: indexPath)
            }
        }
    }

    private func signature(of item: Item) -> String {
        let choosing = content.selection != nil
        switch item {
        case .photo(let id):
            guard let photo = photos[id] else { return "" }
            return "\(photo.thumbnailStamp)|\(photo.name)|\(content.working.contains(id))|\(choosing)"
        case .style(let id):
            let name = content.styles.first { $0.id == id }?.name ?? ""
            return "\(name)|\(content.styleVersions[id] ?? "")|\(choosing)|\(content.applying?.id == id)|\(content.photos.isEmpty)"
        case .newStyle:
            return "\(choosing)"
        case .empty:
            return ""
        }
    }

    // MARK: Layout

    private func makeLayout() -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            switch self?.dataSource?.sectionIdentifier(for: index) {
            case .styles?: return LibraryController.stylesSection()
            case .empty?: return LibraryController.emptySection(environment)
            default: return LibraryController.daySection(environment)
            }
        }
    }

    /// The styles, in a row that scrolls sideways.
    private static func stylesSection() -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(widthDimension: .absolute(StyleTile.side), heightDimension: .estimated(StyleTile.side + 26))
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
        let section = NSCollectionLayoutSection(group: group)
        section.orthogonalScrollingBehavior = .continuous
        section.interGroupSpacing = 12
        section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 16, bottom: 16, trailing: 16)
        return section
    }

    /// A day: its header, then its photos, three squares a row with hairline gaps. Each row is drawn
    /// out exactly: three squares, a gap between each.
    private static func daySection(_ environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let side = (environment.container.effectiveContentSize.width - 2 * gap) / 3
        let row = NSCollectionLayoutGroup.custom(
            layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(side))
        ) { _ in
            (0..<3).map { column in NSCollectionLayoutGroupCustomItem(frame: CGRect(x: CGFloat(column) * (side + gap), y: 0, width: side, height: side)) }
        }
        let section = NSCollectionLayoutSection(group: row)
        section.interGroupSpacing = gap
        section.boundarySupplementaryItems = [
            NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)), elementKind: dayHeader, alignment: .top)
        ]
        return section
    }

    /// No photos yet: a note where they will be.
    private static func emptySection(_ environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(max(320, environment.container.effectiveContentSize.height * 0.55)))
        return NSCollectionLayoutSection(group: .vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)]))
    }

    // MARK: Cells

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Section, Item> {
        let photoCell = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in
            cell.backgroundConfiguration = .clear()
            cell.configurationUpdateHandler = { [weak self] cell, state in self?.drawPhoto(id, in: cell, selected: state.isSelected) }
        }
        let styleCell = UICollectionView.CellRegistration<UICollectionViewCell, Item> { [weak self] cell, _, item in
            cell.backgroundConfiguration = .clear()
            cell.configurationUpdateHandler = { [weak self] cell, _ in self?.drawStyle(item, in: cell) }
        }
        let emptyCell = UICollectionView.CellRegistration<UICollectionViewCell, Item> { cell, _, _ in
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                ContentUnavailableView(.libraryEmptyTitle, systemImage: "photo.on.rectangle.angled", description: Text(.libraryEmptyMessage))
            }
        }
        let dayHeader = UICollectionView.SupplementaryRegistration<UICollectionViewCell>(elementKind: LibraryController.dayHeader) { [weak self] header, _, indexPath in
            self?.drawDayHeader(header, at: indexPath)
        }
        let dataSource = UICollectionViewDiffableDataSource<Section, Item>(collectionView: collectionView) { collectionView, indexPath, item in
            switch item {
            case .photo(let id):
                return collectionView.dequeueConfiguredReusableCell(using: photoCell, for: indexPath, item: id)
            case .newStyle, .style:
                return collectionView.dequeueConfiguredReusableCell(using: styleCell, for: indexPath, item: item)
            case .empty:
                return collectionView.dequeueConfiguredReusableCell(using: emptyCell, for: indexPath, item: item)
            }
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: dayHeader, for: indexPath)
        }
        return dataSource
    }

    private func drawPhoto(_ id: String, in cell: UICollectionViewCell, selected: Bool) {
        guard let photo = photos[id] else { return }
        let choosing = content.selection != nil
        let working = content.working.contains(id)
        let url = content.model.library.thumbnailURL(id)
        // What VoiceOver says of it beyond its name.
        var notes: [String] = []
        if working { notes.append(String(localized: .libraryWorking)) }
        let shot = photo.info.frames ?? 0
        if shot > 1 { notes.append("\(String(localized: .cameraFrames)) ×\(shot)") }
        cell.contentConfiguration = UIHostingConfiguration {
            Thumbnail(url: url, stamp: photo.thumbnailStamp, isRaw: photo.info.isRaw, frames: shot, working: working, selected: choosing ? selected : nil)
                // A cell drawn again for another photo starts afresh.
                .id(id)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(photo.name)
                .accessibilityValue(notes.joined(separator: ", "))
                .accessibilityAddTraits(choosing && selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("library.photo")
        }
        .margins(.all, 0)
        drawn[.photo(id)] = signature(of: .photo(id))
    }

    private func drawStyle(_ item: Item, in cell: UICollectionViewCell) {
        let choosing = content.selection != nil
        switch item {
        case .newStyle:
            cell.contentConfiguration = UIHostingConfiguration {
                StyleTile(title: String(localized: .styleNew), isNew: true)
                    .opacity(choosing ? 0.35 : 1)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("library.newStyle")
            }
            .margins(.all, 0)
        case .style(let id):
            guard let style = content.styles.first(where: { $0.id == id }) else { return }
            let store = content.model.styleStore
            let resting = choosing && content.applying?.id != id
            cell.contentConfiguration = UIHostingConfiguration {
                StyleTile(title: style.name, version: content.styleVersions[id] ?? "") {
                    guard let url = store.pictureURL(id) else { return nil }
                    return await Task.detached { UIImage(contentsOfFile: url.path)?.cgImage }.value
                }
                .id(id)
                .opacity(resting ? 0.35 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(style.name)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("library.style")
            }
            .margins(.all, 0)
        case .photo, .empty:
            return
        }
        drawn[item] = signature(of: item)
    }

    private func drawDayHeader(_ header: UICollectionViewCell, at indexPath: IndexPath) {
        guard case .day(let day)? = dataSource.sectionIdentifier(for: indexPath.section) else { return }
        let ids = dataSource.snapshot().itemIdentifiers(inSection: .day(day)).compactMap { item -> String? in
            if case .photo(let id) = item { return id }
            return nil
        }
        let wholeDay = content.selection.map { $0.isSuperset(of: ids) }
        header.contentConfiguration = UIHostingConfiguration {
            DayHeader(title: LibraryController.title(of: day), wholeDay: wholeDay) { [weak self] in
                guard let self, let chosen = self.content.selection else { return }
                self.content.selection = wholeDay == true ? chosen.subtracting(ids) : chosen.union(ids)
            }
        }
        .margins(.all, 0)
    }

    /// Today, Yesterday, a weekday within the last week, then the date (with the year when it is not this one).
    private static func title(of day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: .libraryToday) }
        if calendar.isDateInYesterday(day) { return String(localized: .libraryYesterday) }
        let today = calendar.startOfDay(for: Date())
        let text: String
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: today), day >= weekAgo, day < today {
            text = day.formatted(.dateTime.weekday(.wide))
        } else if calendar.isDate(day, equalTo: today, toGranularity: .year) {
            text = day.formatted(.dateTime.weekday(.abbreviated).day().month(.wide))
        } else {
            text = day.formatted(.dateTime.day().month(.wide).year())
        }
        // Some languages write weekdays and months in lower case; a heading starts with a capital.
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    // MARK: Choosing

    /// The photos chosen in the collection view.
    private var chosen: Set<String> {
        Set((collectionView.indexPathsForSelectedItems ?? []).compactMap { indexPath -> String? in
            if case .photo(let id)? = dataSource.itemIdentifier(for: indexPath) { return id }
            return nil
        })
    }

    /// Shows the chosen photos as chosen, when they were chosen some other way (Select All, a day's
    /// header, a menu) or no longer are.
    private func showSelection() {
        let wanted = content.selection ?? []
        let shown = chosen
        guard wanted != shown else { return }
        for id in shown.subtracting(wanted) {
            if let indexPath = dataSource.indexPath(for: .photo(id)) { collectionView.deselectItem(at: indexPath, animated: false) }
        }
        for id in wanted.subtracting(shown) {
            if let indexPath = dataSource.indexPath(for: .photo(id)) { collectionView.selectItem(at: indexPath, animated: false, scrollPosition: []) }
        }
    }

    /// Tells Home what is chosen now.
    private func reportSelection() {
        let now = chosen
        if content.selection != now { content.selection = now }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .photo?: return true
        case .newStyle?: return !collectionView.isEditing
        case .style?: return !collectionView.isEditing && !content.photos.isEmpty
        default: return false
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        if case .photo = item, collectionView.isEditing {
            reportSelection()
            return
        }
        collectionView.deselectItem(at: indexPath, animated: true)
        switch item {
        case .photo(let id):
            content.act(.open(id))
        case .newStyle:
            content.act(.newStyle)
        case .style(let id):
            if let style = content.styles.first(where: { $0.id == id }) { content.act(.useStyle(style)) }
        case .empty:
            break
        }
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        if collectionView.isEditing { reportSelection() }
    }

    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        if case .photo? = dataSource.itemIdentifier(for: indexPath) { return true }
        return false
    }

    func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        // Two fingers start choosing, as in Photos.
        if content.selection == nil { content.selection = chosen }
    }

    // MARK: Menus

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        let items = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        let ids = items.compactMap { item -> String? in
            if case .photo(let id) = item { return id }
            return nil
        }
        if !ids.isEmpty {
            // Several chosen photos pressed: the one under the finger.
            let under = collectionView.indexPathForItem(at: point).flatMap { dataSource.itemIdentifier(for: $0) }
            let pressed: String
            if case .photo(let id)? = under, ids.contains(id) { pressed = id } else { pressed = ids[0] }
            return photoMenu(ids, pressed: pressed)
        }
        if case .style(let id)? = items.first, content.selection == nil, let style = content.styles.first(where: { $0.id == id }) {
            return styleMenu(style)
        }
        return nil
    }

    func collectionView(_ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        guard let animator else { return askWaitingQuestion() }
        animator.addCompletion { [weak self] in self?.askWaitingQuestion() }
    }

    // MARK: Deleting

    /// Asks before deleting, over the photo pressed, at once: straight from the menu's Delete, as
    /// Photos does, with Home told at the same moment (its answer, Delete or Cancel, goes to Home).
    private func askBeforeDeleting(_ ids: [String], from pressed: String) {
        let cell = dataSource.indexPath(for: .photo(pressed)).flatMap { collectionView.cellForItem(at: $0) }
        let question = UIAlertController(
            title: String(localized: .libraryDeleteTitle(ids.count)), message: String(localized: .libraryDeleteMessage),
            preferredStyle: cell == nil ? .alert : .actionSheet
        )
        let act = content.act
        question.addAction(UIAlertAction(title: String(localized: .commonDelete), style: .destructive) { _ in act(.confirmDelete) })
        question.addAction(UIAlertAction(title: String(localized: .commonCancel), style: .cancel) { _ in act(.cancelDelete) })
        if let cell, let popover = question.popoverPresentationController {
            // Over the photo, centred on it, with no arrow.
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
            popover.permittedArrowDirections = []
        }
        question.view.accessibilityIdentifier = "library.deleteQuestion"
        deleteQuestion = question
        act(.delete(ids, from: pressed))
        if presentedViewController == nil {
            present(question, animated: true)
        } else {
            waitingQuestion = question
        }
    }

    private func askWaitingQuestion() {
        guard let question = waitingQuestion else { return }
        waitingQuestion = nil
        if presentedViewController == nil, view.window != nil { present(question, animated: true) }
    }

    /// When Home lets go of the delete some other way, the question goes too.
    private func followDeleting() {
        if content.deleting != nil {
            homeIsDeleting = true
            return
        }
        guard homeIsDeleting else { return }
        homeIsDeleting = false
        waitingQuestion = nil
        if let question = deleteQuestion, question.presentingViewController != nil, !question.isBeingDismissed { question.dismiss(animated: true) }
    }

    /// A pressed photo (or the chosen ones, pressed while choosing): what the selection bar does,
    /// and choosing it to choose more. One photo shows large above its menu.
    private func photoMenu(_ ids: [String], pressed: String) -> UIContextMenuConfiguration {
        let preview: UIContextMenuContentPreviewProvider? = ids.count == 1 ? { [weak self] in self?.preview(of: ids[0]) } : nil
        return UIContextMenuConfiguration(identifier: nil, previewProvider: preview) { [weak self] _ in
            guard let self else { return nil }
            let act = self.content.act
            let share = UIMenu(
                title: String(localized: .shareTitle), image: UIImage(systemName: "square.and.arrow.up"),
                children: [
                    UIAction(title: String(localized: .shareDeveloped), subtitle: String(localized: .shareDevelopedFooter)) { _ in act(.share(ids, original: false)) },
                    UIAction(title: String(localized: .shareOriginal), subtitle: String(localized: .shareOriginalFooter)) { _ in act(.share(ids, original: true)) },
                ])
            var items: [UIMenuElement] = [
                share,
                UIAction(title: String(localized: .saveTitle), image: UIImage(systemName: "square.and.arrow.down"), identifier: UIAction.Identifier("photo.menu.save")) { _ in
                    act(.save(ids))
                },
            ]
            if self.content.selection == nil {
                items.append(
                    UIAction(title: String(localized: .librarySelect), image: UIImage(systemName: "checkmark.circle"), identifier: UIAction.Identifier("photo.menu.select")) { _ in
                        act(.select(ids))
                    })
            }
            items.append(
                UIAction(title: String(localized: .commonDelete), image: UIImage(systemName: "trash"), identifier: UIAction.Identifier("photo.menu.delete"), attributes: .destructive) { [weak self] _ in
                    self?.askBeforeDeleting(ids, from: pressed)
                })
            return UIMenu(children: items)
        }
    }

    /// The photo at its own shape: the thumbnail at once, then a sharper picture.
    private func preview(of id: String) -> UIViewController {
        let model = content.model
        let controller = UIHostingController(rootView: PressPreview(thumbnail: model.library.thumbnailURL(id)) { await model.preview(of: id) })
        controller.sizingOptions = .preferredContentSize
        return controller
    }

    private func styleMenu(_ style: Style) -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: .commonRename), image: UIImage(systemName: "pencil")) { _ in self?.content.act(.renameStyle(style)) },
                UIAction(title: String(localized: .commonDelete), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.content.act(.deleteStyle(style)) },
            ])
        }
    }
}

/// A day's date and, while choosing, a way to choose all of it or none.
private struct DayHeader: View {
    let title: String
    /// Nil while not choosing; otherwise whether the whole day is chosen.
    let wholeDay: Bool?
    let choose: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let wholeDay {
                Button(wholeDay ? .libraryDeselectDay : .librarySelect, action: choose)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("library.selectDay")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

private struct Thumbnail: View {
    let url: URL
    let stamp: Int
    let isRaw: Bool
    /// How many frames the shot was merged from; 1 or less for a photo of one frame.
    let frames: Int
    /// Whether the assistant is working on it, or it is being shared or saved.
    let working: Bool
    /// Nil when not choosing; otherwise whether this photo is chosen.
    let selected: Bool?
    @State private var image: UIImage?

    var body: some View {
        Color(white: 0.12)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill().transition(.opacity)
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    if isRaw {
                        Text(verbatim: "RAW")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .glassEffect(.regular, in: .capsule)
                    }
                    // A shot of several frames: a stack, and how many.
                    if frames > 1 {
                        HStack(spacing: 2) {
                            Image(systemName: "square.stack.fill").font(.system(size: 8, weight: .bold))
                            Text(verbatim: "\(frames)").font(.system(size: 9, weight: .bold)).monospacedDigit()
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .glassEffect(.regular, in: .capsule)
                    }
                }
                .padding(5)
            }
            .overlay(alignment: .topTrailing) {
                if working {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .padding(5)
                        .glassEffect(.regular, in: .circle)
                        .padding(5)
                        .transition(.opacity)
                        .accessibilityLabel(.libraryWorking)
                }
            }
            .overlay {
                if selected == true { Color.black.opacity(0.25) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Color.accentColor)
                        .padding(5)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: selected)
            .animation(.easeInOut(duration: 0.3), value: working)
            .task(id: stamp) {
                let url = url
                // Decoded here, not when it is first drawn.
                image = await Task.detached { UIImage(contentsOfFile: url.path)?.preparingForDisplay() }.value
            }
    }
}

/// A photo pressed for its menu: large, at its own shape. The thumbnail at once, then a sharper picture.
private struct PressPreview: View {
    let thumbnail: URL
    let sharper: @MainActor @Sendable () async -> Data?
    @State private var image: UIImage?

    var body: some View {
        let shown = image ?? UIImage(contentsOfFile: thumbnail.path)
        let aspect = shown.map { $0.size.width / max(1, $0.size.height) } ?? 1
        let edge: CGFloat = 340
        Group {
            if let shown {
                Image(uiImage: shown).resizable().scaledToFill()
            } else {
                Color(white: 0.12)
            }
        }
        .frame(width: aspect >= 1 ? edge : edge * aspect, height: aspect >= 1 ? edge / aspect : edge)
        .clipped()
        .task {
            if let data = await sharper(), let sharp = UIImage(data: data) { image = sharp }
        }
    }
}
