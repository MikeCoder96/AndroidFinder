package com.androidfinder.tablet;

import android.hardware.usb.UsbAccessory;
import android.hardware.usb.UsbManager;

/** The Mac as a USB accessory (AOA 2): the strings it identifies with (res/xml/accessory_filter.xml). */
final class Accessory {
    static final String MANUFACTURER = "AndroidFinder";
    static final String MODEL = "AndroidFinder Mac";

    private Accessory() {
    }

    static boolean matches(String manufacturer, String model) {
        return MANUFACTURER.equals(manufacturer) && MODEL.equals(model);
    }

    /** From USB_STATE: a host has configured the port in accessory mode. */
    static boolean modeActive(boolean connected, boolean configured, boolean accessoryFunction) {
        return connected && configured && accessoryFunction;
    }

    /** The attached AndroidFinder Mac, or null. */
    static UsbAccessory find(UsbManager usb) {
        UsbAccessory[] list = usb == null ? null : usb.getAccessoryList();
        if (list == null) return null;
        for (UsbAccessory a : list) {
            if (a != null && matches(a.getManufacturer(), a.getModel())) return a;
        }
        return null;
    }
}
