package com.androidfinder.tablet;

import android.content.ContentResolver;
import android.content.Context;
import android.os.Build;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/** HELLO `deviceId` / `deviceName` and the NSD service name + TXT `id` (PROTOCOL.md). */
final class DeviceIdentity {
    /** 16 lowercase hex digits, stable per device and app install. */
    final String id;
    /** The user-visible device name (Settings → About), else the model. */
    final String name;

    DeviceIdentity(Context context) {
        ContentResolver cr = context.getContentResolver();
        id = idFromAndroidId(Settings.Secure.getString(cr, Settings.Secure.ANDROID_ID));
        String n = Settings.Global.getString(cr, Settings.Global.DEVICE_NAME);
        name = n == null || n.trim().isEmpty() ? Build.MODEL : n.trim();
    }

    /** First 16 lowercase hex chars of SHA-256(androidId). */
    static String idFromAndroidId(String androidId) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256")
                    .digest(String.valueOf(androidId).getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder(16);
            for (int i = 0; i < 8; i++) {
                sb.append(Character.forDigit((digest[i] >> 4) & 0xF, 16))
                        .append(Character.forDigit(digest[i] & 0xF, 16));
            }
            return sb.toString();
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }
}
