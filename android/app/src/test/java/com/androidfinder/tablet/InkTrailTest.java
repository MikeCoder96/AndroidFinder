package com.androidfinder.tablet;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class InkTrailTest {

    @Test
    public void fadeIsFullThenLinearToZero() {
        assertEquals(1f, InkTrail.fade(0), 0f);
        assertEquals(1f, InkTrail.fade(InkTrail.FULL_MS), 0f);
        assertEquals(0.5f, InkTrail.fade((InkTrail.FULL_MS + InkTrail.INK_MS) / 2), 0.01f);
        assertEquals(0f, InkTrail.fade(InkTrail.INK_MS), 0f);
        assertEquals(0f, InkTrail.fade(10_000), 0f);
    }

    @Test
    public void widthFollowsClampedPressure() {
        assertEquals(1.5f, InkTrail.width(0f, 2f), 1e-4f);
        assertEquals(4f, InkTrail.width(1f, 2f), 1e-4f);
        assertEquals(4f, InkTrail.width(3f, 2f), 1e-4f);
        assertEquals(1.5f, InkTrail.width(-1f, 2f), 1e-4f);
    }

    @Test
    public void pruneKeepsTheOlderEndOfAFadingSegment() {
        InkTrail t = new InkTrail(16);
        t.add(0, 0, 1, 0, true);
        t.add(1, 0, 1, 10, false);
        t.add(2, 0, 1, 100, false);
        // At 105: point 0 (age 105) and point 1 (age 95) are expired; point 1 is the older end
        // of the young segment 1→2, so it stays.
        assertEquals(2, t.prune(105));
        assertEquals(10, t.time(0));
        assertTrue(t.startsStroke(0));
        assertEquals(0, t.prune(190));
    }

    @Test
    public void pruneDropsAnExpiredStrokeEndBeforeANewStroke() {
        InkTrail t = new InkTrail(16);
        t.add(0, 0, 1, 0, true);
        t.add(5, 5, 1, 95, true);
        assertEquals(1, t.prune(100));
        assertEquals(95, t.time(0));
    }

    @Test
    public void fullRingOverwritesTheOldest() {
        InkTrail t = new InkTrail(3);
        for (int i = 0; i < 5; i++) t.add(i, 0, 1, i, i == 0);
        assertEquals(3, t.size());
        assertEquals(2f, t.x(0), 0f);
        assertEquals(4f, t.x(2), 0f);
        assertTrue(t.startsStroke(0));
        assertFalse(t.startsStroke(1));
    }

    @Test
    public void copyFromLinearisesAWrappedRing() {
        InkTrail a = new InkTrail(4);
        for (int i = 0; i < 6; i++) a.add(i, -i, i / 10f, 100 + i, i == 3);
        InkTrail b = new InkTrail(4);
        b.copyFrom(a);
        assertEquals(4, b.size());
        for (int i = 0; i < 4; i++) {
            assertEquals(a.x(i), b.x(i), 0f);
            assertEquals(a.y(i), b.y(i), 0f);
            assertEquals(a.pressure(i), b.pressure(i), 0f);
            assertEquals(a.time(i), b.time(i));
            assertEquals(a.startsStroke(i), b.startsStroke(i));
        }
        assertTrue(b.startsStroke(1)); // point 3
    }
}
