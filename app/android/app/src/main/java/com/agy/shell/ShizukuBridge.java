package com.agy.shell;

import android.content.Context;

public final class ShizukuBridge {
    public ShizukuBridge(Context context) {}
    public boolean isAvailable() { return false; }
    public String exec(String cmd) { return ""; }
    public boolean postNotification(String title, String message, String tag) { return false; }
    public boolean cancelNotification(String tag) { return false; }
    public void applyBackgroundSurvivabilityTweaksAsync() {}
}
