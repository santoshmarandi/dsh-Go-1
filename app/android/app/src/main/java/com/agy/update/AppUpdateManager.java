package com.agy.update;

import android.content.Context;
import com.agy.runtime.RuntimeConfig;

public final class AppUpdateManager {
    private static final AppUpdateManager INSTANCE = new AppUpdateManager();
    private AppUpdateManager() {}
    public static AppUpdateManager getInstance(Context context) { return INSTANCE; }
    public String getInstalledVersion() { return RuntimeConfig.CORE_VERSION; }
    public String getStateJson() { return "{\"type\":\"idle\"}"; }
    public void checkForUpdates(boolean manual) {}
    public void applyUpdate() {}
}
