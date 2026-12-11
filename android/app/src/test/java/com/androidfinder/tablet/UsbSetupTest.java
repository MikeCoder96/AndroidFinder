package com.androidfinder.tablet;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class UsbSetupTest {

    @Test
    public void debuggingIsOnlyANote() {
        assertEquals(UsbSetup.DEBUGGING_ON, UsbSetup.of(true));
        assertEquals(R.string.usb_debugging_on, UsbSetup.of(true).note);
        assertEquals(UsbSetup.DEBUGGING_OFF, UsbSetup.of(false));
        assertEquals(R.string.usb_debugging_off, UsbSetup.of(false).note);
    }

    @Test
    public void accessoryMatchesTheMacStrings() {
        assertTrue(Accessory.matches("AndroidFinder", "AndroidFinder Mac"));
        assertFalse(Accessory.matches("AndroidFinder", "Other"));
        assertFalse(Accessory.matches(null, "AndroidFinder Mac"));
    }

    @Test
    public void accessoryModeNeedsAConfiguredHost() {
        assertTrue(Accessory.modeActive(true, true, true));
        assertFalse(Accessory.modeActive(true, true, false)); // e.g. switched back to MTP
        assertFalse(Accessory.modeActive(true, false, true));
        assertFalse(Accessory.modeActive(false, false, true));
    }
}
