package com.agy.host;

import android.content.Context;

public final class HostModePrefs {
    public static final String OFFICIAL_ANDROID_APP_PKG = "com.google.android.apps.antigravity";

    private HostModePrefs() {}

    public static boolean isCompanionHostMode(Context context) { return false; }
    public static boolean isRemoteControlEnabled(Context context) { return false; }
    public static String getRemoteControlHostname(Context context) { return ""; }
    public static String setRemoteControlHostname(Context context, String name) { return ""; }
    public static void setCompanionHostMode(Context context, boolean hostMode, boolean remote) {}
    public static void setCompanionHostMode(Context context, boolean hostMode, boolean remote, String hostname) {}
}
