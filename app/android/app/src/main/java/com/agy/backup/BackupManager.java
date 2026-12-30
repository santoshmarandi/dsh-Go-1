package com.agy.backup;

import android.app.Activity;
import android.content.Context;

public final class BackupManager {
    private static final BackupManager INSTANCE = new BackupManager();
    private BackupManager() {}
    public static BackupManager getInstance(Context context) { return INSTANCE; }
    public String getStateJson() {
        return "{\"type\":\"idle\",\"message\":\"\",\"percent\":0,\"conversations\":true,\"skillsPlugins\":true,\"projects\":true}";
    }
    public void setOptions(boolean c, boolean s, boolean p) {}
    public void requestExport(Activity a, boolean c, boolean s, boolean p) {}
    public void requestRestore(Activity a) {}
    public void refreshStatsAsync(boolean force) {}
}
