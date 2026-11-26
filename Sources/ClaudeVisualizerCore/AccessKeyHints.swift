import Foundation

/// How every hint tells someone to create a key: the CLI's own help and
/// next steps, the app's answers over the control socket (`doctor`, the
/// network settings, "Require a key from this Mac too") and the test host.
///
/// `keys create` prints the secret once, on standard output, so an agent or
/// a script that runs the bare command gets the secret in its transcript or
/// log. Every hint therefore gives only the private-file form, and the same
/// one everywhere (docs/AGENT-SETUP.md):
///
///     (umask 077 && set -C && visualizer keys create NAME --scope SCOPE --yes > "$HOME/visualizer-NAME-key.txt")
///
/// * `--yes` because a key hands out access (#192): `keys create` refuses
///   without it, so whoever runs it has checked with the person first;
/// * the file is in the home folder, never the current folder, which for an
///   agent is usually a git checkout where `git add -A` would commit it;
/// * `umask 077` makes a new file readable by this user only, and `set -C`
///   refuses to write over a file that already exists (whose old, maybe
///   looser, permissions `>` would keep, and whose key a failed run would
///   empty);
/// * the person, not the agent, opens the file, uses the key and deletes it.
///
/// Settings' own wording for people (Create key…) is not a hint here.
public enum AccessKeyHints {
    /// The private-file form of `keys create` for one scope (`SCOPE` when
    /// the hint is about any scope). `NAME` is the placeholder the person
    /// replaces, in both places.
    public static func privateFileCommand(scope: String) -> String {
        "(umask 077 && set -C && visualizer keys create NAME --scope \(scope) --yes > \"$HOME/visualizer-NAME-key.txt\")"
    }

    /// What every hint says after the command.
    public static let secretSentence = "The secret is printed once, into that file only. "
        + "Do not print or read the file yourself: the person opens it, uses the key, then deletes it."

    /// A whole hint: the lead, the private-file command, and the sentence.
    public static func create(scope: String, lead: String = "Create one with") -> String {
        "\(lead): \(privateFileCommand(scope: scope)). \(secretSentence)"
    }
}
