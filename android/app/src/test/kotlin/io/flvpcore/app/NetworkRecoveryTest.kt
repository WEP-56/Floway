package io.flvpcore.app

import org.junit.Assert.*
import org.junit.Test

class NetworkRecoveryTest {
    @Test fun newNetworkWinsOverDelayedCompletion() {
        val state = NetworkRecovery()
        state.start(1, 1, 100)
        assertTrue(state.change(1, 2, 200))
        assertTrue(state.begin(1, 2))
        assertTrue(state.change(1, 3, 300))
        assertFalse(state.complete(1, 2, true))
        assertFalse(state.change(1, 2, 200))
        assertEquals(300L, state.handle)
        assertTrue(state.begin(1, 3))
        assertTrue(state.complete(1, 3, true))
        assertEquals("ready", state.phase)
    }
    @Test fun stoppedSessionRejectsRetryAndOldServiceEvents() {
        val state = NetworkRecovery()
        state.start(1, 1, 100)
        state.change(1, 2, 200)
        state.begin(1, 2)
        state.stop()
        assertFalse(state.begin(1, 2))
        assertFalse(state.complete(1, 2, true))
        assertFalse(state.change(1, 3, 300))
        state.start(2, 1, 400)
        assertFalse(state.change(1, 4, 500))
        assertFalse(state.complete(1, 2, false))
        assertEquals("ready", state.phase)
    }
    @Test fun offlineWaitsAndNewNetworkResetsFailedAttempts() {
        val state = NetworkRecovery()
        state.start(1, 1, 100)
        state.change(1, 2, 0)
        assertEquals("waiting", state.phase)
        assertFalse(state.begin(1, 2))
        state.change(1, 3, 200)
        state.begin(1, 3)
        state.complete(1, 3, false)
        assertEquals("failed", state.phase)
        assertEquals(1, state.attempts)
        state.change(1, 4, 300)
        assertEquals(0, state.attempts)
    }
    @Test fun onlyAutomaticGenerationsOfTheSameSnapshotCanRebase() {
        val state = NetworkRecovery()
        state.start(1, 1, 100)
        state.recordGeneration(1, 4, 5, 8)
        state.recordGeneration(1, 5, 6, 8)
        assertTrue(state.canRebase(4, 8, 6))
        assertFalse(state.canRebase(3, 8, 6))
        assertFalse(state.canRebase(4, 7, 6))
        assertFalse(state.canRebase(4, 8, 7))
        state.stop()
        assertFalse(state.canRebase(4, 8, 6))
        state.start(2, 1, 200)
        state.recordGeneration(1, 6, 7, 8)
        assertFalse(state.canRebase(6, 8, 7))
    }
}
