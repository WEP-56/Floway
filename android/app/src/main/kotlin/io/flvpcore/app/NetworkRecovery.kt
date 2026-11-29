package io.flvpcore.app

/** Main-thread intent guard. Network callbacks never change explicit run intent. */
class NetworkRecovery {
    @Volatile var active = false
        private set
    @Volatile var epoch = 0L
        private set
    @Volatile var revision = 0L
        private set
    @Volatile var handle = 0L
        private set
    @Volatile var phase = "idle"
        private set
    @Volatile var attempts = 0
        private set
    private var generationFrom = -1L
    private var generationTo = -1L
    private var appliedRevision = -1L

    @Synchronized fun start(epoch: Long, revision: Long, handle: Long) {
        this.epoch = epoch
        this.revision = revision
        this.handle = handle
        active = true
        attempts = 0
        generationFrom = -1L
        generationTo = -1L
        appliedRevision = -1L
        phase = if (handle == 0L) "waiting" else "ready"
    }
    @Synchronized fun change(epoch: Long, revision: Long, handle: Long): Boolean {
        if (!active || this.epoch != epoch || revision <= this.revision) return false
        this.revision = revision
        this.handle = handle
        attempts = 0
        phase = if (handle == 0L) "waiting" else "recovering"
        return true
    }
    @Synchronized fun owns(epoch: Long, revision: Long) = active && this.epoch == epoch && this.revision == revision
    @Synchronized fun begin(epoch: Long, revision: Long): Boolean {
        if (!owns(epoch, revision) || handle == 0L) return false
        phase = "recovering"
        attempts += 1
        return true
    }
    @Synchronized fun complete(epoch: Long, revision: Long, success: Boolean): Boolean {
        if (!owns(epoch, revision)) return false
        phase = if (success) "ready" else "failed"
        return true
    }
    @Synchronized fun stop() { active = false; phase = "idle" }

    // Only automatic rebuilds may bridge a stale generation. A different
    // applied snapshot or an unrelated native transition must still conflict.
    @Synchronized fun recordGeneration(epoch: Long, before: Long, after: Long, applied: Long) {
        if (!active || this.epoch != epoch || after <= before) return
        if (generationTo != before || appliedRevision != applied) generationFrom = before
        generationTo = after
        appliedRevision = applied
    }
    @Synchronized fun canRebase(expected: Long, applied: Long, current: Long): Boolean =
        active && applied == appliedRevision && current == generationTo &&
            expected in generationFrom..generationTo
}
