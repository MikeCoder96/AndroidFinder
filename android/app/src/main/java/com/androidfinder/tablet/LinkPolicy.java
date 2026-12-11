package com.androidfinder.tablet;

/**
 * Which link a session may run over, from the "Connect over" setting. Pure, so every case is
 * unit-tested. Link kinds are {@link Link#USB} (accessory), {@link Link#USB_ADB} (TCP from
 * loopback through adb: counts as USB) and {@link Link#WIFI}.
 *
 * <p>{@code cable}: the Mac is on the cable and usable — the accessory is open, or the port is in
 * accessory mode with permission granted and the open is about to happen.
 */
final class LinkPolicy {
    /** The cable wins while a Mac is on it; Wi-Fi otherwise. */
    static final String AUTO = "auto";
    /** Accessory and adb only; not advertised on Wi-Fi. */
    static final String USB = "usb";
    /** Wi-Fi only; the accessory is not opened and adb connections are refused. */
    static final String WIFI = "wifi";
    static final String[] MODES = {AUTO, USB, WIFI};

    static final String REASON_TO_USB = "Switched to the USB cable";
    static final String REASON_TO_WIFI = "Switched to Wi-Fi";

    private LinkPolicy() {
    }

    static boolean isMode(String mode) {
        for (String m : MODES) if (m.equals(mode)) return true;
        return false;
    }

    static boolean isUsb(String kind) {
        return Link.USB.equals(kind) || Link.USB_ADB.equals(kind);
    }

    /** A session over {@code kind} may run (start, or keep running). */
    static boolean allowed(String mode, String kind, boolean cable) {
        switch (mode) {
            case USB: return isUsb(kind);
            case WIFI: return Link.WIFI.equals(kind);
            default: return isUsb(kind) || !cable;
        }
    }

    /**
     * A new connection over {@code newKind} ends the session running over {@code activeKind}
     * (otherwise it is refused while that session runs): only a USB link replacing one that is
     * not allowed, or Wi-Fi in Automatic.
     */
    static boolean preempts(String mode, String newKind, String activeKind, boolean cable) {
        if (!allowed(mode, newKind, cable)) return false;
        if (!allowed(mode, activeKind, cable)) return true;
        return AUTO.equals(mode) && isUsb(newKind) && !isUsb(activeKind);
    }

    /** Open the USB accessory when a Mac puts the port in accessory mode. */
    static boolean opensAccessory(String mode) {
        return !WIFI.equals(mode);
    }

    /** Advertise on the network (NSD) while listening. */
    static boolean advertises(String mode) {
        return !USB.equals(mode);
    }

    /** Reason a session ends because the setting changed to {@code mode}. */
    static String switchReason(String mode) {
        return WIFI.equals(mode) ? REASON_TO_WIFI : REASON_TO_USB;
    }
}
