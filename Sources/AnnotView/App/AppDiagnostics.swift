import AppKit

enum AppDiagnostics {
    @MainActor
    static func copy(documentManager dm: PDFDocumentManager, appearance: AppAppearance, updater: AppUpdater) {
        let b = Bundle.main
        let version = b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let build = b.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unversioned"
        let page = (dm.document != nil && (0..<dm.pageCount).contains(dm.selectedPageIndex)) ? "\(dm.selectedPageIndex + 1)" : "None"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "Unknown"
        #endif
        let report = """
        AnnotView \(version) (\(build))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Architecture: \(arch)
        Appearance: \(appearance.label)
        Updates: \(updater.diagnosticStatus)
        Document open: \(dm.document != nil)
        Pages: \(dm.pageCount)
        Current page: \(page)
        Annotations loaded: \(dm.annotations.count)
        Loading annotations: \(dm.isLoadingAnnotations)
        Saving annotations: \(dm.isSavingAnnotation)
        Updating review states: \(dm.updatingAnnotationIDs.count)
        Error currently present: \(dm.errorMessage != nil)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }
}
