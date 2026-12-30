package com.agy.theme;

import android.content.Context;
import android.content.res.Configuration;

public final class ThemeColors {
    public static final int MODE_SYSTEM = 0;
    public static final int MODE_DARK = 1;
    public static final int MODE_LIGHT = 2;

    public static final int BG_DARK = 0xFF101012;
    public static final int BG_LIGHT = 0xFFFFFFFF;

    private ThemeColors() {}

    public static boolean isSystemDark(Context context) {
        if (context == null) return true;
        int mask = context.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return mask == Configuration.UI_MODE_NIGHT_YES;
    }
}
