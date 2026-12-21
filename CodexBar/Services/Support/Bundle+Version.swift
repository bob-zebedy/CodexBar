import Foundation

nonisolated extension Bundle {
    var shortVersionString: String? {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// 缺少版本号时显示 `--`, 缺少构建号时只显示版本号
    var displayVersionLabel: String {
        Self.displayVersionLabel(
            version: shortVersionString,
            build: object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    static func displayVersionLabel(version: String?, build: String?) -> String {
        guard let version else { return "--" }
        let label = "v\(version)"
        guard let build, !build.isEmpty else { return label }
        return "\(label) (Build \(build))"
    }
}
