package com.agy.i18n;

import android.content.Context;
import java.util.Locale;

public final class AppLanguageManager {
    private static final String PREFS = "agy_lang_prefs";
    private static final String KEY_MODE = "mode";

    private AppLanguageManager() {}

    public static String getMode(Context context) {
        if (context == null) return "auto";
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_MODE, "auto");
    }

    public static boolean setMode(Context context, String mode) {
        if (context == null) return false;
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().putString(KEY_MODE, mode == null || mode.isEmpty() ? "auto" : mode).apply();
        return true;
    }

    public static String resolveLanguage(Context context) {
        String mode = getMode(context);
        if (mode != null && !"auto".equals(mode)) return mode;
        String lang = Locale.getDefault().getLanguage();
        return (lang == null || lang.isEmpty()) ? "en" : lang;
    }

    public static String resolveUpstreamLocale(Context context) {
        return resolveLanguage(context);
    }

    public static String tr(Context context, String en, String... args) {
        if (args == null || args.length == 0) return en;
        try {
            return String.format(Locale.US, en, (Object[]) args);
        } catch (Throwable ignored) {
            return en;
        }
    }
}
