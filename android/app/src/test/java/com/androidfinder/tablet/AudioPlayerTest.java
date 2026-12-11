package com.androidfinder.tablet;

import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class AudioPlayerTest {
    private static final int RATE = 48000;

    private static int ms(int ms) {
        return RATE * ms / 1000;
    }

    private static byte[] pcm(int... samples) {
        byte[] b = new byte[samples.length * 2];
        for (int i = 0; i < samples.length; i++) {
            b[2 * i] = (byte) samples[i];
            b[2 * i + 1] = (byte) (samples[i] >> 8);
        }
        return b;
    }

    @Test
    public void aboveTargetOnlySilenceIsDropped() {
        assertFalse(AudioPlayer.shouldDrop(false, true, ms(150), RATE, true));
        assertTrue(AudioPlayer.shouldDrop(false, true, ms(151), RATE, true));
        // The start of a sound is never cut while catching up.
        assertFalse(AudioPlayer.shouldDrop(false, true, ms(399), RATE, false));
    }

    @Test
    public void linkStallDropsEverythingUntilBackUnderTarget() {
        assertFalse(AudioPlayer.stalled(false, ms(400), RATE));
        assertTrue(AudioPlayer.stalled(false, ms(401), RATE));
        assertTrue(AudioPlayer.stalled(true, ms(60), RATE));
        assertFalse(AudioPlayer.stalled(true, ms(59), RATE));
        assertTrue(AudioPlayer.shouldDrop(true, true, ms(100), RATE, false));
    }

    @Test
    public void neverDropsBeforeTheTrackConsumes() {
        // play() start-up backlog: the head has not moved yet.
        assertFalse(AudioPlayer.shouldDrop(false, false, ms(300), RATE, true));
        assertFalse(AudioPlayer.shouldDrop(true, false, ms(500), RATE, false));
    }

    @Test
    public void silenceIsWithinPlusMinus8() {
        assertTrue(AudioPlayer.isSilent(pcm(0, 0, 8, -8), 8));
        assertFalse(AudioPlayer.isSilent(pcm(0, 9, 0, 0), 8));
        assertFalse(AudioPlayer.isSilent(pcm(0, 0, -9, 0), 8));
        assertFalse(AudioPlayer.isSilent(pcm(0, 0, 0, -32768), 8));
        // Only the first len bytes count (the reader reuses a larger buffer).
        assertTrue(AudioPlayer.isSilent(pcm(0, 0, 1000, 1000), 4));
    }
}
