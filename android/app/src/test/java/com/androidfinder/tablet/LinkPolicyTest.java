package com.androidfinder.tablet;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class LinkPolicyTest {
    private static final String[] KINDS = {Link.USB, Link.USB_ADB, Link.WIFI};

    private enum Outcome { ACCEPT, REFUSE, PREEMPT }

    /** What a new connection over {@code kind} gets while {@code active} (null: idle) runs. */
    private static Outcome decide(String mode, boolean cable, String active, String kind) {
        if (!LinkPolicy.allowed(mode, kind, cable)) return Outcome.REFUSE;
        if (active == null) return Outcome.ACCEPT;
        return LinkPolicy.preempts(mode, kind, active, cable) ? Outcome.PREEMPT : Outcome.REFUSE;
    }

    private static void expect(String mode, boolean cable, String active, Outcome usb, Outcome adb, Outcome wifi) {
        Outcome[] want = {usb, adb, wifi};
        for (int i = 0; i < KINDS.length; i++) {
            assertEquals(mode + " cable=" + cable + " active=" + active + " new=" + KINDS[i],
                    want[i], decide(mode, cable, active, KINDS[i]));
        }
    }

    private static final Outcome A = Outcome.ACCEPT, R = Outcome.REFUSE, P = Outcome.PREEMPT;

    @Test
    public void automaticPrefersTheCable() {
        for (boolean cable : new boolean[] {false, true}) {
            expect(LinkPolicy.AUTO, cable, null, A, A, cable ? R : A);
            expect(LinkPolicy.AUTO, cable, Link.USB, R, R, R);
            expect(LinkPolicy.AUTO, cable, Link.USB_ADB, R, R, R);
            expect(LinkPolicy.AUTO, cable, Link.WIFI, P, P, R);
        }
        // Without a Mac on the cable (e.g. accessory permission never granted) Wi-Fi works.
        assertTrue(LinkPolicy.allowed(LinkPolicy.AUTO, Link.WIFI, false));
        assertFalse(LinkPolicy.allowed(LinkPolicy.AUTO, Link.WIFI, true));
    }

    @Test
    public void usbOnlyRefusesWifi() {
        for (boolean cable : new boolean[] {false, true}) {
            expect(LinkPolicy.USB, cable, null, A, A, R);
            expect(LinkPolicy.USB, cable, Link.USB, R, R, R);
            expect(LinkPolicy.USB, cable, Link.USB_ADB, R, R, R);
            expect(LinkPolicy.USB, cable, Link.WIFI, P, P, R); // left over from before the switch
        }
    }

    @Test
    public void wifiOnlyRefusesUsb() {
        for (boolean cable : new boolean[] {false, true}) {
            expect(LinkPolicy.WIFI, cable, null, R, R, A);
            expect(LinkPolicy.WIFI, cable, Link.WIFI, R, R, R);
            expect(LinkPolicy.WIFI, cable, Link.USB, R, R, P); // left over from before the switch
            expect(LinkPolicy.WIFI, cable, Link.USB_ADB, R, R, P);
        }
    }

    @Test
    public void settingChangeEndsSessionsThatNoLongerApply() {
        assertFalse(LinkPolicy.allowed(LinkPolicy.WIFI, Link.USB, true));
        assertFalse(LinkPolicy.allowed(LinkPolicy.USB, Link.WIFI, false));
        assertFalse(LinkPolicy.allowed(LinkPolicy.AUTO, Link.WIFI, true));
        assertTrue(LinkPolicy.allowed(LinkPolicy.AUTO, Link.USB, true));
        assertEquals("Switched to Wi-Fi", LinkPolicy.switchReason(LinkPolicy.WIFI));
        assertEquals("Switched to the USB cable", LinkPolicy.switchReason(LinkPolicy.USB));
        assertEquals("Switched to the USB cable", LinkPolicy.switchReason(LinkPolicy.AUTO));
    }

    @Test
    public void accessoryAndAdvertising() {
        assertTrue(LinkPolicy.opensAccessory(LinkPolicy.AUTO));
        assertTrue(LinkPolicy.opensAccessory(LinkPolicy.USB));
        assertFalse(LinkPolicy.opensAccessory(LinkPolicy.WIFI));
        assertTrue(LinkPolicy.advertises(LinkPolicy.AUTO));
        assertFalse(LinkPolicy.advertises(LinkPolicy.USB));
        assertTrue(LinkPolicy.advertises(LinkPolicy.WIFI));
        assertTrue(LinkPolicy.isMode("auto"));
        assertFalse(LinkPolicy.isMode("cable"));
    }
}
