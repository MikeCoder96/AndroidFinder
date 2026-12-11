package com.androidfinder.tablet;

/**
 * The secondary USB note on the home screen. AndroidFinder runs over USB as an accessory (AOA)
 * with no setup; USB debugging only matters for developer tools.
 */
enum UsbSetup {
    DEBUGGING_ON(R.string.usb_debugging_on),
    DEBUGGING_OFF(R.string.usb_debugging_off);

    final int note;

    UsbSetup(int note) {
        this.note = note;
    }

    /** From Settings.Global.ADB_ENABLED. */
    static UsbSetup of(boolean adb) {
        return adb ? DEBUGGING_ON : DEBUGGING_OFF;
    }
}
