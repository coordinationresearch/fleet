/// Something of the launcher's that keeps to a file of its own: it follows the questions in `LauncherModel`, or puts a line
/// or a control on the panel. A launcher without one has nothing of it, on the same code path.
protocol LauncherPart: AnyObject {
    /// An answer to a Claude question is about to go from the panel. The question doesn't count as being answered yet.
    func answerBegan(_ question: Ask, in model: LauncherModel)
    /// That answer went, or didn't.
    func answerEnded(_ question: String, in model: LauncherModel)
    /// The questions changed, or were read again.
    func asksChanged(in model: LauncherModel)
    /// Whether it has something under the empty field that can't wait for ↓.
    func shows(in model: LauncherModel) -> Bool
    /// ⌘D, or nil when it takes no such key now.
    func call(in model: LauncherModel) -> Effect?
}

extension LauncherPart {
    func answerBegan(_ question: Ask, in model: LauncherModel) {}
    func answerEnded(_ question: String, in model: LauncherModel) {}
    func asksChanged(in model: LauncherModel) {}
    func shows(in model: LauncherModel) -> Bool { false }
    func call(in model: LauncherModel) -> Effect? { nil }
}
