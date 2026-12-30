package com.agy.bridge;

import android.app.Activity;
import android.content.Context;

public final class CustomImportManager {
    private static final CustomImportManager INSTANCE = new CustomImportManager();
    private CustomImportManager() {}
    public static CustomImportManager getInstance(Context context) { return INSTANCE; }
    public void requestImportPlugin(Activity activity) {}
    public void requestImportSkill(Activity activity) {}
}
