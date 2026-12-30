package com.agy.install;

import android.content.Context;
import java.io.File;

public final class EnvInstaller {
    private EnvInstaller() {}
    public static boolean isInstalled(Context context) { return false; }
    public static boolean isUpToDate(Context context) { return true; }
    public static boolean install(Context context) { return false; }
    public static File prefix(Context context) { return new File(context.getFilesDir(), "agy-home/usr"); }
}
