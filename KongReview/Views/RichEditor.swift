import SwiftUI
import AppKit
import WebKit
import KongReviewCore

/// Default to visual editing; each field can independently reveal its HTML source.
struct RichEditor: View {
    @Binding var text: String
    var mode: RichEditorMode = .markdown
    var font: RichEditorFont = .body
    var placeholder: String = ""
    var toolbar = true
    var autoHeight = false
    var minHeight: CGFloat = 70
    var focus = false
    var slot = "editor"
    var onSubmit: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    var onTab: ((Bool) -> Void)? = nil
    var handle: RichEditorHandle? = nil
    var formatting: CardFormattingState? = nil
    var fieldName = ""
    @State private var toolsMode: EditorToolMode?
    @State private var localHandle = RichEditorHandle()
    var onAttribution: (() -> Void)? = nil
    /// 4.1.2：札记编辑器——输入 [[ 后列出札记题目（只在文字编辑模式下）
    var wikiCompletion: ((String) -> [WikiSuggestion])? = nil
    @State private var measuredHeight: CGFloat = 70
    @State private var showsSource = false
    @State private var switching = false
    @State private var htmlCheckSource: String?
    @State private var showsHTMLCheck = false
    @State private var htmlCheckStored = ""
    @State private var htmlIssueCount = 0
    @Environment(LibraryStore.self) private var store: LibraryStore?
    var body: some View {
        @Bindable var editor = handle ?? localHandle
        let contentMinimum = max(24,minHeight - 28 - (showsSource && toolbar ? 30 : 0))
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text(showsSource ? "HTML 源码" : "文字").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !showsSource, store != nil {
                    Button { editor.coordinator?.chooseImage() } label: { Image(systemName: "photo") }
                        .help("插入图片…").accessibilityLabel("插入图片")
                }
                Button { editor.showsFind.toggle() } label: { Image(systemName:"magnifyingglass") }.help("查找与替换当前字段 ⌘F").accessibilityLabel("查找与替换当前字段").accessibilityIdentifier("editor-find-"+slot)
                Button { editor.openOutline() } label: { Image(systemName:"list.bullet.indent") }.help("正文目录与快速定位").accessibilityLabel("正文目录与快速定位")
                Menu {
                    Button("格式清理预览…") { openTools(.cleanup,editor:editor) }
                    Button("检查链接与媒体…") { openTools(.resources,editor:editor) }
                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().help("正文整理工具").accessibilityLabel("正文整理工具").accessibilityIdentifier("editor-tools-"+slot)
                if showsSource {
                    Button(htmlIssueCount == 0 ? "检查 HTML" : "HTML 提醒 · \(htmlIssueCount)") {
                        htmlCheckStored = text
                        htmlCheckSource = (handle ?? localHandle).textView?.string ?? text
                        showsHTMLCheck = true
                    }
                        .foregroundStyle(htmlIssueCount == 0 ? Color.secondary : Color.red)
                        .font(.caption).help("检查标签、引号和链接，并预览建议修正")
                }
                Button { toggleMode() } label: {
                    Image(systemName:"chevron.left.forwardslash.chevron.right")
                        .foregroundStyle(showsSource ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain).handCursor().disabled(switching)
                .help(showsSource ? "切换为文字编辑" : "编辑 HTML 源码")
                .accessibilityLabel(showsSource ? "切换为文字编辑" : "编辑 HTML 源码").accessibilityIdentifier("editor-mode-"+slot)
            }.padding(.horizontal,8).padding(.vertical,4)
                .background(EditorFindPresenter(handle:editor,fieldName:fieldName.isEmpty ? placeholder : fieldName).frame(width:0,height:0))
                .background(EditorOutlinePresenter(handle:editor,fieldName:fieldName.isEmpty ? placeholder : fieldName).frame(width:0,height:0))
            if showsSource {
            if toolbar {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:6) {
                        Text("HTML 源码").font(.caption).foregroundStyle(.secondary)
                        ForEach(["p","strong","em","h2","ul","blockquote","a","br"],id:\.self) { tag in
                            Button("<\(tag)>") { (handle ?? localHandle).textView?.applyHTML(tag) }.help("插入 \(tag) 标签")
                        }
                    }.controlSize(.small).padding(5)
                }.fixedSize(horizontal:false,vertical:true)
            }
            HTMLSourceEditorRep(text:$text,measuredHeight:$measuredHeight,autoHeight:autoHeight,minHeight:contentMinimum,
                focus:focus,placeholder:placeholder,slot:slot,handle:handle ?? localHandle,formatting:formatting,fieldName:fieldName,
                onSubmit:onSubmit,onCancel:onCancel,onTab:onTab)
                .frame(minHeight:contentMinimum)
                .frame(height:autoHeight ? max(contentMinimum,measuredHeight) : nil)
            } else {
                VisualEditorRep(text:$text,mode:.card,font:font,placeholder:placeholder,toolbar:toolbar,
                    autoHeight:autoHeight,focus:focus,slot:"visual-" + slot,
                    onSubmit:onSubmit,onCancel:onCancel,onTab:onTab,handle:handle ?? localHandle,
                    formatting:formatting,fieldName:fieldName,store:store,wikiCompletion:wikiCompletion)
                    .frame(minHeight:contentMinimum)
                    .frame(height:autoHeight ? max(contentMinimum,WebHeights.shared.values["visual-" + slot] ?? contentMinimum) : nil)
            }
        }
        .alert("无法插入图片", isPresented: Binding(get: { editor.imageError != nil }, set: { if !$0 { editor.imageError = nil } })) {
            Button("好") { editor.imageError = nil }
        } message: { Text(editor.imageError ?? "") }
        .onChange(of:editor.mediaPulse) { _,_ in openTools(.resources,editor:editor) }
        .onChange(of:editor.attributionPulse) { _,_ in DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { onAttribution?() } }
        .onChange(of:editor.showsFind) { _, visible in if !visible { editor.clearFind() } }
        .task(id:EditorFindRefresh(query:editor.findQuery,sensitive:editor.findCaseSensitive,text:text,source:showsSource,visible:editor.showsFind)) {
            guard editor.showsFind else { return }
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
            editor.refreshFind()
        }
        .sheet(item:$editor.pasteProposal) { proposal in
            EditorPasteView(proposal:proposal,handle:editor,store:store,didAdopt:onAttribution)
        }
        .sheet(item:$editor.mutation) { mutation in EditorMutationPreview(mutation:mutation,handle:editor) }
        .sheet(item:$toolsMode,onDismiss:{ editor.selectedResourceValue = "" }) { mode in
            if let source = editor.toolSnapshot {
                if mode == .cleanup { EditorCleanupView(original:source,sourceMode:editor.toolSourceMode,handle:editor,store:store,storedBaseline:editor.toolBaseline) }
                else { EditorResourcesView(original:source,fieldName:fieldName.isEmpty ? placeholder : fieldName,store:store,handle:editor,baseline:editor.toolBaseline,initialOccurrence:editor.selectedResourceOccurrence,initialMedia:editor.selectedResourceValue) { range in
                    guard editor.toolSnapshot == source, text == editor.toolBaseline else { return }
                    editor.pendingSelection = range; showsSource = true
                    editor.revealSourceSelection(range,in:source)
                } }
            }
        }
        .task(id:showsSource ? text : "") {
            guard showsSource else { return }
            do { try await Task.sleep(for:.milliseconds(350)) } catch { return }
            let source = (handle ?? localHandle).textView?.string ?? text
            let report = await Task.detached(priority:.utility) { HTMLDiagnostics.inspect(source) }.value
            guard !Task.isCancelled else { return }
            htmlIssueCount = report.issues.count
        }
        .sheet(isPresented:$showsHTMLCheck) {
            HTMLCheckView(text:$text,original:htmlCheckSource ?? text,storedOriginal:htmlCheckStored)
        }
    }
    private func openTools(_ mode: EditorToolMode,editor: RichEditorHandle) {
        editor.toolBaseline = text
        if mode == .resources {
            editor.snapshot { _, _ in
                editor.toolBaseline = text
                editor.toolSnapshot = editor.textView?.string ?? HTMLSourceCodec.editable(text)
                editor.toolSourceMode = true; toolsMode = mode
            }
            return
        }
        editor.snapshot { value,sourceMode in
            guard let value else { editor.findError = "编辑器尚未就绪，请稍后重试。"; return }
            editor.toolBaseline = text
            editor.toolSnapshot = value; editor.toolSourceMode = sourceMode; toolsMode = mode
        }
    }
    private func toggleMode() {
        (handle ?? localHandle).clearFind()
        if showsSource { showsSource = false; return }
        let editor = handle ?? localHandle
        guard let web = editor.webView, editor.coordinator?.ready == true else { showsSource = true; return }
        switching = true
        // Flush input before dismantling WebKit. Change messages arrive before this callback.
        web.evaluateJavaScript("krFlush(); true;") { _, error in
            switching = false
            if error == nil { showsSource = true }
        }
    }
}

struct RichEditorFrame: ViewModifier {
    func body(content: Content) -> some View {
        content.background(ReviewPalette.card,in:RoundedRectangle(cornerRadius:8))
            .clipShape(RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).stroke(ReviewPalette.hair))
    }
}
extension View { func richEditorFrame() -> some View { modifier(RichEditorFrame()) } }

@MainActor @Observable final class RichEditorHandle {
    var selectedResourceOccurrence = 0
    var selectedResourceValue = ""
    var imageError: String?
    var mediaPulse = 0
    var attributionPulse = 0
    var pasteProposal: EditorPasteProposal?
    var showsOutline = false
    var outlineEntries: [EditorOutlineEntry] = []
    var outlineBaseline = ""
    var outlinePosition: NSRange?
    var showsFind = false
    var findQuery = ""
    var findReplacement = ""
    var findCaseSensitive = false
    var findCount = 0
    var findIndex = 0
    var findTruncated = false
    var findError: String?
    var findRequest = UUID()
    var mutation: EditorMutation?
    var toolSnapshot: String?
    var toolSourceMode = false
    var toolBaseline = ""
    var valueReader: (() -> String?)?
    var pendingSelection: NSRange?
    weak var textView: HTMLSourceTextView?
    weak var webView: WKWebView?
    weak var coordinator: VisualEditorRep.Coordinator?
    func focus(selectAll: Bool = false) {
        if let webView {
            webView.window?.makeFirstResponder(webView)
            if coordinator?.ready == true {
                webView.evaluateJavaScript(selectAll ? "krSelectAll();" : "krFocus();",completionHandler:nil)
            } else { coordinator?.wantsFocus = true; coordinator?.pendingSelectAll = selectAll }
            return
        }
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        if selectAll { textView.selectAll(nil) }
    }
}

struct HTMLSourceEditorRep: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let autoHeight: Bool
    let minHeight: CGFloat
    let focus: Bool
    let placeholder: String
    let slot: String
    let handle: RichEditorHandle
    let formatting: CardFormattingState?
    let fieldName: String
    let onSubmit: (() -> Void)?
    let onCancel: (() -> Void)?
    let onTab: ((Bool) -> Void)?
    @Environment(\.isEnabled) private var enabled
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> SourceScrollView {
        let scroll = SourceScrollView()
        scroll.contentView = SourceClipView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = !autoHeight; scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder; scroll.passScroll = autoHeight
        let view = HTMLSourceTextView(frame:NSRect(x:0,y:0,width:400,height:minHeight))
        view.isRichText = false; view.isEditable = enabled; view.isSelectable = true; view.allowsUndo = true
        view.font = .monospacedSystemFont(ofSize:13,weight:.regular); view.textColor = .textColor; view.drawsBackground = false
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false; view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width:10,height:10)
        view.isHorizontallyResizable = false; view.isVerticallyResizable = true
        view.autoresizingMask = [.width]; view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width:400,height:CGFloat.greatestFiniteMagnitude)
        view.minSize = NSSize(width:0,height:minHeight); view.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel((fieldName.isEmpty ? placeholder : fieldName) + " HTML 源码")
        view.setAccessibilityIdentifier("editor-source-"+slot)
        view.setAccessibilityHelp("直接编辑 HTML 标签和正文，命令回车保存；粘贴保留源码。")
        context.coordinator.lastStored = text
        view.string = HTMLSourceCodec.editable(text)
        scroll.documentView = view
        scroll.fitSourceWidth()
        view.setSelectedRange(NSRange(location:0,length:0))
        handle.textView = view
        formatting?.attach(slot:slot,name:fieldName,textView:view)
        let c = context.coordinator
        handle.valueReader = { [weak c] in c?.parent.text }
        view.changed = { [weak c, weak view] value in
            guard let c, let view else { return }; c.lastStored = value; c.parent.text = value; c.measure(view)
        }
        view.resized = { [weak c,weak view] in if let view { c?.measure(view) } }
        view.focused = { [weak c] in guard let c else { return }; c.parent.formatting?.activate(c.parent.slot) }
        configure(view)
        DispatchQueue.main.async { [weak c,weak view] in
            guard let view else { return }
            (view.enclosingScrollView as? SourceScrollView)?.fitSourceWidth()
            c?.measure(view)
            if c?.parent.focus == true { view.window?.makeFirstResponder(view) }
            if let selection = c?.parent.handle.pendingSelection, NSMaxRange(selection) <= (view.string as NSString).length {
                view.setSelectedRange(selection); view.scrollRangeToVisible(selection); c?.parent.handle.pendingSelection = nil
            }
            c?.parent.handle.refreshFind()
        }
        return scroll
    }
    func updateNSView(_ scroll: SourceScrollView, context: Context) {
        let c = context.coordinator; c.parent = self
        guard let view = scroll.documentView as? HTMLSourceTextView else { return }
        view.isEditable = enabled; configure(view)
        if text != c.lastStored {
            c.lastStored = text; view.string = HTMLSourceCodec.editable(text); view.undoManager?.removeAllActions()
        }
        handle.textView = view; formatting?.attach(slot:slot,name:fieldName,textView:view)
        c.measure(view)
        if let selection = handle.pendingSelection, NSMaxRange(selection) <= (view.string as NSString).length {
            handle.pendingSelection = nil
            DispatchQueue.main.async { [weak view] in view?.setSelectedRange(selection); view?.scrollRangeToVisible(selection) }
        }
    }
    private func configure(_ view: HTMLSourceTextView) { view.submit = onSubmit; view.cancel = onCancel; view.tabOut = onTab
        view.openFind = { [weak handle] in handle?.showsFind = true }
        view.didPaste = { [weak handle] in handle?.attributionPulse += 1 }
        view.formattedPaste = { [weak handle,weak view] html,plain in
            guard let view else { return }
            handle?.receivePaste(html:html,plain:plain,original:view.string,selection:view.selectedRange(),source:true)
        } }
    static func dismantleNSView(_ scroll: SourceScrollView, coordinator: Coordinator) {
        guard let view = scroll.documentView as? HTMLSourceTextView else { return }
        coordinator.parent.formatting?.detach(slot:coordinator.parent.slot,textView:view)
        if coordinator.parent.handle.textView === view {
            coordinator.parent.handle.textView = nil
            if coordinator.parent.handle.webView == nil { coordinator.parent.handle.valueReader = nil }
        }
        view.changed = nil; view.resized = nil; view.focused = nil; view.formattedPaste = nil; view.didPaste = nil
    }
    @MainActor final class Coordinator {
        var parent: HTMLSourceEditorRep
        var lastStored = ""
        init(_ parent: HTMLSourceEditorRep) { self.parent = parent }
        func measure(_ view: NSTextView) {
            guard parent.autoHeight,let layout = view.layoutManager,let container = view.textContainer else { return }
            layout.ensureLayout(for:container)
            let height = max(parent.minHeight,ceil(layout.usedRect(for:container).height + view.textContainerInset.height*2 + 4))
            guard abs(parent.measuredHeight-height)>1 else { return }
            DispatchQueue.main.async { [weak self] in self?.parent.measuredHeight = height }
        }
    }
}
/// Source always wraps within the viewport. AppKit can otherwise scroll horizontally
/// to reveal the insertion point while SwiftUI is still assigning the initial width.
final class SourceClipView: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to:NSPoint(x:0,y:newOrigin.y))
    }
    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(NSPoint(x:0,y:newOrigin.y))
    }
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        bounds.origin.x = 0
        return bounds
    }
}
final class SourceScrollView: NSScrollView {
    var passScroll = false
    private var fittingWidth = false
    override func tile() {
        super.tile()
        fitSourceWidth()
    }
    func fitSourceWidth() {
        guard !fittingWidth, let view = documentView as? NSTextView,
              contentView.bounds.width > 0 else { return }
        fittingWidth = true
        defer { fittingWidth = false }
        let width = contentView.bounds.width
        if abs(view.frame.width - width) > 0.5 {
            view.setFrameSize(NSSize(width:width,height:view.frame.height))
        }
        // Inset belongs to NSTextView; the text container must exclude both edges.
        let textWidth = max(1,width - view.textContainerInset.width * 2)
        if let container = view.textContainer, abs(container.containerSize.width - textWidth) > 0.5 {
            container.containerSize = NSSize(width:textWidth,height:container.containerSize.height)
        }
        if contentView.bounds.origin.x != 0 {
            contentView.scroll(to:NSPoint(x:0,y:contentView.bounds.origin.y))
            reflectScrolledClipView(contentView)
        }
    }
    override func scrollWheel(with event: NSEvent) { if passScroll { nextResponder?.scrollWheel(with:event) } else { super.scrollWheel(with:event) } }
}
final class HTMLSourceTextView: NSTextView {
    var changed: ((String)->Void)?
    var resized: (()->Void)?
    var focused: (()->Void)?
    var submit: (()->Void)?
    var cancel: (()->Void)?
    var tabOut: ((Bool)->Void)?
    var openFind: (()->Void)?
    var didPaste: (()->Void)?
    var formattedPaste: ((String,String)->Void)?
    override func didChangeText() { super.didChangeText(); changed?(string) }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); resized?() }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { focused?() }; return ok }
    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        if let formattedPaste,let html = NSPasteboard.general.string(forType:.html),!html.isEmpty {
            formattedPaste(html,NSPasteboard.general.string(forType:.string) ?? Markdown.plainText(fromHTML:html)); return
        }
        if let value = NSPasteboard.general.string(forType:.string) ?? NSPasteboard.general.string(forType:.html) { insertText(value,replacementRange:selectedRange()); didPaste?() }
    }
    override func keyDown(with event: NSEvent) {
        // Candidate selection/cancellation belongs to the input method until composition ends.
        if hasMarkedText() { super.keyDown(with:event); return }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.modifierFlags.contains(.command) {
            if key == "f", let openFind { openFind(); return }
            if key == "\r", let submit { submit(); return }
            let tags = ["b":"strong","i":"em","u":"u","1":"h1","2":"h2","3":"h3","e":"code","k":"a"]
            if let tag = tags[key] { applyHTML(tag); return }
        }
        if event.keyCode == 53, let cancel { cancel(); return }
        if event.keyCode == 48,let tabOut { tabOut(event.modifierFlags.contains(.shift)); return }
        super.keyDown(with:event)
    }
    func applyHTML(_ command: String) {
        guard isEditable else { return }
        let map = ["bold":"strong","italic":"em","strike":"s","quote":"blockquote","code":"code"]
        let tag = map[command] ?? command
        let range = selectedRange(), ns = string as NSString
        guard range.location != NSNotFound, NSMaxRange(range)<=ns.length else { return }
        let selected = ns.substring(with:range)
        let prefix: String, suffix: String
        switch tag {
        case "br","hr": prefix = "<\(tag)>"; suffix = ""
        case "ul","ol": prefix = "<\(tag)>\n<li>"; suffix = "</li>\n</\(tag)>"
        case "a": prefix = "<a href=\"https://\">"; suffix = "</a>"
        case "clear":
            insertText(Markdown.plainText(fromHTML:selected),replacementRange:range); return
        default: prefix = "<\(tag)>"; suffix = "</\(tag)>"
        }
        window?.makeFirstResponder(self)
        insertText(prefix+selected+suffix,replacementRange:range)
        setSelectedRange(NSRange(location:range.location+(prefix as NSString).length,length:(selected as NSString).length))
    }
    func insertHTMLLink(_ url: String) {
        guard isEditable else { return }
        let range = selectedRange(), selected = (string as NSString).substring(with:range)
        let value = url.isEmpty ? Markdown.plainText(fromHTML:selected) : "<a href=\"" + HTMLSourceCodec.attribute(url) + "\">" + (selected.isEmpty ? HTMLSourceCodec.attribute(url) : selected) + "</a>"
        window?.makeFirstResponder(self); insertText(value,replacementRange:range)
    }
}

enum HTMLSourceCodec {
    static func hasContent(_ text: String) -> Bool {
        !Markdown.plainText(fromHTML:text).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
        text.range(of:#"<(?:img|audio|video)\b"#,options:[.regularExpression,.caseInsensitive]) != nil
    }
    static func editable(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if Markdown.looksLikeHTML(text) || Markdown.containsHTMLTag(text) { return text }
        return Markdown.html(text)
    }
    static func canWrapCloze(_ source: String, range: NSRange) -> Bool {
        let ns = source as NSString
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range)<=ns.length else { return false }
        let pattern = #"<[^>]*>|&(?:#[0-9]+|#x[0-9a-fA-F]+|[A-Za-z]+);"#
        let matches = (try? NSRegularExpression(pattern:pattern))?.matches(in:source,range:NSRange(location:0,length:ns.length)) ?? []
        for match in matches where NSIntersectionRange(range,match.range).length > 0 {
            if ns.substring(with:match.range).hasPrefix("<") { return false }
            if NSIntersectionRange(range,match.range) != match.range { return false }
        }
        return true
    }
    static func attribute(_ text: String) -> String {
        text.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"\"",with:"&quot;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
    }
}
