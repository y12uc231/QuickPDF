import AppKit

/// Right-hand panel with two tabs: the annotation list and the citation checker.
final class InspectorController: NSViewController {
    enum Tab: Int { case annotations, citations }

    let annotations: CommentsListController
    let citations: CitationsController
    private(set) var tab: Tab = .annotations
    var onTabChange: ((Tab) -> Void)?
    private let tabs = NSSegmentedControl(labels: ["Annotations", "Citations"], trackingMode: .selectOne, target: nil, action: nil)
    private let content = NSView()

    init(annotations: CommentsListController, citations: CitationsController) {
        self.annotations = annotations
        self.citations = citations
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = 0
        let root = NSView()
        for v in [tabs, content] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let safe = root.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            tabs.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            content.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 4),
            content.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
        ])
        view = root
        embed(annotations)
    }

    private func embed(_ vc: NSViewController) {
        guard vc.view.superview !== content else { return }
        content.subviews.forEach { $0.removeFromSuperview() }
        if vc.parent == nil { addChild(vc) }
        vc.view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(vc.view)
        NSLayoutConstraint.activate([
            vc.view.topAnchor.constraint(equalTo: content.topAnchor),
            vc.view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            vc.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            vc.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
    }

    func show(_ t: Tab) {
        loadViewIfNeeded()
        tab = t
        tabs.selectedSegment = t.rawValue
        embed(t == .annotations ? annotations : citations)
        if t == .citations { citations.scanIfNeeded() }
        onTabChange?(t)
    }

    @objc private func tabChanged() { show(Tab(rawValue: tabs.selectedSegment) ?? .annotations) }
}
