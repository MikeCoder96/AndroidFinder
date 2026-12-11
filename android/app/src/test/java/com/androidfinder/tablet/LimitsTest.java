package com.androidfinder.tablet;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public class LimitsTest {

    private static String sizes(List<Limits.Rung> ladder) {
        StringBuilder sb = new StringBuilder();
        for (Limits.Rung r : ladder) sb.append(sb.length() == 0 ? "" : " ").append(r);
        return sb.toString();
    }

    // ------------------------------------------------------------------ ladder

    @Test
    public void ladderTabS8Ultra() {
        List<Limits.Rung> l = Limits.ladder(2960, 1848);
        assertEquals("2960x1848 2560x1600 2220x1386 1920x1200 1480x924", sizes(l));
        assertTrue(l.get(3).recommended);
        assertEquals(sizes(l), sizes(Limits.ladder(1848, 2960))); // orientation independent
    }

    @Test
    public void ladder1920x1200() {
        assertEquals("1920x1200 1664x1040 1440x900 1280x800 960x600", sizes(Limits.ladder(1920, 1200)));
    }

    @Test
    public void ladder2560x1600() {
        assertEquals("2560x1600 2240x1400 1920x1200 1664x1040 1280x800", sizes(Limits.ladder(2560, 1600)));
    }

    @Test
    public void ladderCapsAtTheMacsLimitKeepingAspect() {
        // 3200x2000 fits; a 5120x3200 panel is capped to 3840x2400 and deduplicated.
        assertEquals("3200x2000 2752x1720 2400x1500 2112x1320 1600x1000", sizes(Limits.ladder(3200, 2000)));
        List<Limits.Rung> big = Limits.ladder(5120, 3200);
        assertEquals("3840x2400 3328x2080 2560x1600", sizes(big));
        for (Limits.Rung r : big) {
            assertTrue(r.width <= Limits.HOST_MAX_W && r.height <= Limits.HOST_MAX_H);
            assertEquals(0, r.width % 2);
            assertEquals(0, r.height % 2);
        }
        // A wider-than-16:10 panel above the cap keeps its aspect.
        Limits.Rung top = Limits.ladder(4000, 2000).get(0);
        assertEquals(3840, top.width);
        assertEquals(1920, top.height);
    }

    @Test
    public void ladderDropsRungsBelowTheMacsMinimum() {
        for (Limits.Rung r : Limits.ladder(1280, 800)) {
            assertTrue(r.width >= Limits.HOST_MIN_W && r.height >= Limits.HOST_MIN_H);
        }
        assertEquals("1280x800 1088x680 960x600 832x520 640x400", sizes(Limits.ladder(1280, 800)));
    }

    // ------------------------------------------------------------------ refresh

    private static int[] refresh(Integer... modeRates) {
        return Limits.refreshOptions(Limits.panelRates(Arrays.asList(modeRates)));
    }

    @Test
    public void refreshLists() {
        assertArrayEquals(new int[]{30, 60, 120}, refresh(60, 120));
        assertArrayEquals(new int[]{30, 60, 120}, refresh(120));      // R/2 heuristic adds 60
        assertArrayEquals(new int[]{30, 60}, refresh(60));
        assertArrayEquals(new int[]{30, 60, 90}, refresh(60, 90));
        assertArrayEquals(new int[]{30, 90}, refresh(90));            // 60 does not divide 90
        assertArrayEquals(new int[]{30, 48, 72}, refresh(144));       // 144 > 120; 72 = 144/2, 48 = 144/3
        assertArrayEquals(new int[]{30, 60, 90, 120}, refresh(60, 90, 120));
    }

    @Test
    public void refreshListIsCappedAtFive() {
        int[] r = refresh(60, 90, 100, 120, 144);
        assertTrue(r.length <= Limits.MAX_REFRESH_OPTIONS);
        assertEquals(30, r[0]);
        assertTrue(Arrays.stream(r).anyMatch(x -> x == 60));
        assertEquals(120, r[r.length - 1]);
    }

    // ------------------------------------------------------------------ host / codec limits

    @Test
    public void h264LevelRule() {
        assertEquals(185L * 116 * 120, Limits.h264MacroblocksPerSecond(2960, 1848, 120));
        assertFalse(Limits.hostSupports(Codecs.H264, 2960, 1848, 120));
        assertTrue(Limits.hostSupports(Codecs.H264, 2960, 1848, 60));
        assertTrue(Limits.hostSupports(Codecs.H264, 1920, 1200, 120));   // 120*75*120 = 1,080,000
        assertTrue(Limits.hostSupports(Codecs.H264, 2560, 1600, 120));   // 160*100*120 = 1,920,000
        assertTrue(Limits.hostSupports(Codecs.HEVC, 2960, 1848, 120));
        assertFalse(Limits.hostSupports(Codecs.AV1, 3842, 2400, 60));
        assertFalse(Limits.hostSupports(Codecs.AV1, 1920, 1200, 144));
    }

    private static final Limits.Decoder HW_OK = new Limits.Decoder(true, true, 300, 1920L * 1200);
    private static final Limits.Decoder HW_CAPS_NO = new Limits.Decoder(true, false, 300, 1920L * 1200);
    /** Software decoder measured at 150 fps on the 1920×1200 clip. */
    private static final Limits.Decoder SW = new Limits.Decoder(false, false, 150, 1920L * 1200);

    @Test
    public void evaluateHardware() {
        assertNull(Limits.evaluate(Codecs.HEVC, 2960, 1848, 120, HW_OK, false));
        Limits.Verdict v = Limits.evaluate(Codecs.H264, 2960, 1848, 120, HW_OK, false);
        assertNotNull(v);
        assertFalse(v.warningOnly);
        assertTrue(Limits.Verdict.blocks(v));
        assertTrue(v.reason.contains("H.264"));
        assertNotNull(Limits.evaluate(Codecs.HEVC, 2960, 1848, 120, HW_CAPS_NO, false));
        assertNotNull(Limits.evaluate(Codecs.HEVC, 1920, 1200, 60, null, false));
    }

    @Test
    public void evaluateSoftwareUsesTheEstimateNotTheCaps() {
        // 150 fps at 2.3 MP → 1920×1200@120 estimated 150 ≥ 132 → no objection.
        assertNull(Limits.evaluate(Codecs.AV1, 1920, 1200, 120, SW, false));
        // 2960×1848: 150 × 2.304/5.470 ≈ 63 fps < 66 needed for 60 Hz → a warning, not a block.
        Limits.Verdict v = Limits.evaluate(Codecs.AV1, 2960, 1848, 60, SW, false);
        assertNotNull(v);
        assertTrue(v.warningOnly);
        assertFalse(Limits.Verdict.blocks(v));
        assertEquals("software AV1 ≈63 fps estimated", v.reason);
        // A capability check that measured it smooth wins over the estimate.
        assertNull(Limits.evaluate(Codecs.AV1, 2960, 1848, 60, SW, true));
        // Not measured yet: offered.
        assertNull(Limits.evaluate(Codecs.AV1, 2960, 1848, 120, new Limits.Decoder(false, null, 0, 0), false));
    }

    // ------------------------------------------------------------------ selection / defaults

    @Test
    public void chooseValidMovesToTheHighestAllowedResolutionAtTheSameRefresh() {
        List<Limits.Rung> ladder = Limits.ladder(2960, 1848);
        int[] fps = {30, 60, 120};
        Limits.Allowed h264 = (w, h, f) -> Limits.hostSupports(Codecs.H264, w, h, f);
        assertArrayEquals(new int[]{2560, 1600, 120}, Limits.chooseValid(ladder, fps, 2960, 1848, 120, h264));
        assertArrayEquals(new int[]{2960, 1848, 60}, Limits.chooseValid(ladder, fps, 2960, 1848, 60, h264));
        // Nothing at 120 → keep the size, highest refresh that works.
        Limits.Allowed only60 = (w, h, f) -> f <= 60;
        assertArrayEquals(new int[]{2960, 1848, 60}, Limits.chooseValid(ladder, fps, 2960, 1848, 120, only60));
        assertNull(Limits.chooseValid(ladder, fps, 2960, 1848, 60, (w, h, f) -> false));
    }

    @Test
    public void defaults() {
        Map<String, String> s = new LinkedHashMap<>();
        s.put(Codecs.AV1, "software");
        s.put(Codecs.HEVC, "hardware");
        s.put(Codecs.H264, "hardware");
        assertEquals(Codecs.HEVC, Limits.defaultCodec(s));
        s.put(Codecs.HEVC, "unusable");
        assertEquals(Codecs.H264, Limits.defaultCodec(s));
        s.put(Codecs.AV1, "hardware");
        assertEquals(Codecs.AV1, Limits.defaultCodec(s));
        Map<String, String> swOnly = new LinkedHashMap<>();
        swOnly.put(Codecs.AV1, "software");
        swOnly.put(Codecs.H264, "software");
        assertEquals(Codecs.AV1, Limits.defaultCodec(swOnly));

        List<Limits.Rung> ladder = Limits.ladder(2960, 1848);
        assertEquals("2960x1848", Limits.defaultRung(ladder, true).toString());
        assertEquals("1920x1200", Limits.defaultRung(ladder, false).toString());
        assertEquals(60, Limits.defaultFps(new int[]{30, 60, 120}));
        assertEquals(48, Limits.defaultFps(new int[]{30, 48, 72}));
    }
}
