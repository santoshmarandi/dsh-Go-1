package com.agy.theme;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.webkit.WebView;

public final class ThemeManager {
    private static final String PREFS = "agy_theme_prefs";
    private static final String KEY_MODE = "mode";

    private final Context appContext;
    private int mode;

    public ThemeManager(Context context) {
        this.appContext = context.getApplicationContext();
        SharedPreferences p = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        this.mode = p.getInt(KEY_MODE, ThemeColors.MODE_SYSTEM);
    }

    public int mode() {
        return mode;
    }

    public boolean isDark() {
        if (mode == ThemeColors.MODE_DARK) return true;
        if (mode == ThemeColors.MODE_LIGHT) return false;
        return ThemeColors.isSystemDark(appContext);
    }

    public String getTheme() {
        return isDark() ? "dark" : "light";
    }

    public int backgroundColor() {
        return isDark() ? ThemeColors.BG_DARK : ThemeColors.BG_LIGHT;
    }

    public int getBackgroundColor() {
        return backgroundColor();
    }

    public boolean setTheme(String theme) {
        if ("dark".equalsIgnoreCase(theme)) {
            mode = ThemeColors.MODE_DARK;
        } else if ("light".equalsIgnoreCase(theme)) {
            mode = ThemeColors.MODE_LIGHT;
        } else {
            mode = ThemeColors.MODE_SYSTEM;
        }
        appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().putInt(KEY_MODE, mode).apply();
        return true;
    }

    public boolean setThemeByUser(String theme) {
        return setTheme(theme);
    }

    public void onVisualThemeChanged(String visual) {
    }

    public void applyToActivity(Activity activity) {
        if (activity == null) return;
        try {
            activity.getWindow().getDecorView().setBackgroundColor(backgroundColor());
        } catch (Throwable ignored) {}
    }

    public void applyToWebView(WebView webView) {
        if (webView == null) return;
        try {
            webView.setBackgroundColor(backgroundColor());
        } catch (Throwable ignored) {}
    }
}
