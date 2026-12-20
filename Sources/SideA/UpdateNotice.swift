import SideACore

extension Updates {
    func notice() -> UpdateNotice? {
        let refreshingVersion: String? = {
            switch phase {
            case .quiescingHandoff(let artifact, _, _),
                 .applyingSparkle(let artifact, _, _),
                 .applyingRecovery(let artifact, _, _):
                return artifact.version
            default:
                return nil
            }
        }()
        let readyVersion: String? = {
            switch phase {
            case .stagedQuietWait(let artifact, _),
                 .promptingQuitRefresh(let artifact, _):
                return artifact.version
            default:
                return nil
            }
        }()
        return UpdateNotice(
            readyVersion: readyVersion,
            refreshingVersion: refreshingVersion,
            needsRelocation: needsRelocation,
            needsWritableFolder: needsWritableFolder,
            rolledBack: rolledBack,
            updatedVersion: updated()
        )
    }
}
