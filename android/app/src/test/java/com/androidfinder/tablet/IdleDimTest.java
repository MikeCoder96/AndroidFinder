package com.androidfinder.tablet;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class IdleDimTest {

    @Test
    public void offNeverDims() {
        assertFalse(IdleDim.shouldDim(10_000_000L, 0L, 0));
    }

    @Test
    public void dimsOnlyAfterTheChosenMinutes() {
        long last = 1_000_000L;
        assertFalse(IdleDim.shouldDim(last, last, 2));
        assertFalse(IdleDim.shouldDim(last + 2 * 60_000L - 1, last, 2));
        assertTrue(IdleDim.shouldDim(last + 2 * 60_000L, last, 2));
        assertTrue(IdleDim.shouldDim(last + 60 * 60_000L, last, 2));
        assertFalse(IdleDim.shouldDim(last + 9 * 60_000L, last, 10));
        assertTrue(IdleDim.shouldDim(last + 60_000L, last, 1));
    }

    @Test
    public void recentActivityUndims() {
        long now = 5_000_000L;
        assertTrue(IdleDim.shouldDim(now, now - 3 * 60_000L, 2));
        assertFalse(IdleDim.shouldDim(now, now - 1_000L, 2));
        // Activity stamped by another thread just after "now" was read.
        assertFalse(IdleDim.shouldDim(now, now + 5, 2));
    }

    @Test
    public void options() {
        assertTrue(IdleDim.isOption(IdleDim.DEFAULT_MINUTES));
        assertTrue(IdleDim.isOption(0));
        assertFalse(IdleDim.isOption(3));
        assertEquals("Off", IdleDim.label(0));
        assertEquals("5 min", IdleDim.label(5));
    }

    @Test
    public void deviceIdIsSixteenHexOfSha256() {
        // SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223…
        assertEquals("ba7816bf8f01cfea", DeviceIdentity.idFromAndroidId("abc"));
        assertTrue(DeviceIdentity.idFromAndroidId("9774d56d682e549c").matches("[0-9a-f]{16}"));
    }
}
